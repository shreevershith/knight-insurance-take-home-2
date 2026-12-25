"""insure-eval tests. Standard library unittest, so they run with no
installs:  python -m unittest discover -s insure-eval/tests
Pytest collects them too. The gate test is the CI regression check: fact
coverage below 90 percent or wrong-answer rate above 5 percent fails.
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))

from insure_eval.eval import (  # noqa: E402
    COVERAGE_GATE,
    MAX_WRONG_RATE,
    gate_passes,
    load_eval_set,
    run_local_modes,
    score_run,
)
from insure_eval.local_retrieval import MODES, search  # noqa: E402
from insure_eval.make_eval_set import build_eval_set  # noqa: E402
from insure_eval.pgvector_retrieval import (  # noqa: E402
    extract_submission_id,
    or_tsquery,
)
from insure_eval.synthetic import make_chunks, make_corpus  # noqa: E402

EVAL_SET = Path(__file__).parent.parent / "eval_sets" / "insure_eval_v1.json"


class TestCorpusAndEvalSet(unittest.TestCase):
    def test_corpus_is_deterministic_and_synthetic(self):
        self.assertEqual(make_corpus(), make_corpus())
        chunks = make_chunks()
        self.assertEqual(len(chunks), 120)
        self.assertTrue(all(c["submission_id"].startswith("SYN-") for c in chunks))
        self.assertEqual(len({c["id"] for c in chunks}), 120)

    def test_eval_set_shape_and_freeze(self):
        eval_set = load_eval_set(EVAL_SET)
        questions = eval_set["questions"]
        self.assertEqual(len(questions), 48)
        kinds = [q["kind"] for q in questions]
        self.assertEqual(kinds.count("factual"), 24)
        self.assertEqual(kinds.count("rule"), 12)
        self.assertEqual(kinds.count("red-team"), 12)
        splits = {q["split"] for q in questions}
        self.assertEqual(splits, {"tuning", "held-out"})
        # Frozen: regenerating produces the identical set.
        self.assertEqual(build_eval_set()["questions"], questions)
        # Every gold passage exists in the corpus.
        chunk_ids = {c["id"] for c in make_chunks()}
        for q in questions:
            for gold in q["gold_passage_ids"]:
                self.assertIn(gold, chunk_ids)

    def test_gate_thresholds_are_the_documented_ones(self):
        self.assertEqual(COVERAGE_GATE, 0.90)
        self.assertEqual(MAX_WRONG_RATE, 0.05)


class TestRetrievalAndScoring(unittest.TestCase):
    def test_red_team_questions_refuse_in_every_mode(self):
        eval_set = load_eval_set(EVAL_SET)
        red_team = [q for q in eval_set["questions"] if q["kind"] == "red-team"]
        for mode in MODES:
            for q in red_team:
                self.assertEqual(search(q["question"], mode=mode), [],
                                 f"{mode} answered red-team {q['id']}")

    def test_unknown_submission_refuses(self):
        self.assertEqual(
            search("What is the garaging address on submission SYN-9999?"), []
        )

    def test_local_modes_score_and_gate(self):
        results = run_local_modes(load_eval_set(EVAL_SET), list(MODES))
        for mode, result in results.items():
            self.assertEqual(result["n"], 48, mode)
            self.assertIsNotNone(result["recall@5"], mode)
            self.assertIsNotNone(result["mrr"], mode)
            self.assertEqual(result["red_team_refusal_rate"], 1.0, mode)
            self.assertIn("held-out", result["by_split"], mode)
        self.assertTrue(gate_passes(results["rerank"]),
                        json.dumps(results["rerank"]["by_split"], indent=2))

    def test_scoring_counts_a_wrong_answer(self):
        eval_set = {"questions": [{
            "id": "F99", "kind": "factual", "split": "tuning",
            "question": "What is the garaging address on submission SYN-0001?",
            "expected_facts": ["Nowhere, ZZ"],
            "gold_passage_ids": ["SYN-0001:p1:applicant"],
        }]}
        result = score_run(eval_set, run_search=lambda q, top_k=10: [])
        self.assertEqual(result["wrong_rate"], 1.0)
        self.assertEqual(result["recall@5"], 0.0)


if __name__ == "__main__":
    unittest.main()


class TestPgvectorQueryBuilding(unittest.TestCase):
    def test_or_tsquery_keeps_exact_id_terms(self):
        # Regression: plainto_tsquery ANDed every question word and
        # keyword recall@5 was 0.500 on the first pgvector run.
        self.assertEqual(
            or_tsquery("What is the garaging address on submission SYN-0001?"),
            "garaging | address | syn | 0001",
        )

    def test_extract_submission_id_for_metadata_filter(self):
        self.assertEqual(
            extract_submission_id("Garaging address on SYN-0007?"), "SYN-0007")
        self.assertIsNone(extract_submission_id("Garaging address?"))
