"""Generate the frozen insure-eval v1 question set from the synthetic corpus.

Questions are templated from corpus facts, written before any retrieval
tuning, and frozen as eval_sets/insure_eval_v1.json. Regenerating must
produce the identical file; a test checks that, so the set cannot drift
silently after results are seen.

Honest limitation: templated questions over a synthetic corpus are easier
than real analyst questions over real submissions. The numbers from this set
prove the harness, the refusal gate, and relative mode ordering. They do not
prove production retrieval quality. That needs held-out questions over real
page text, which stays out of this repo.
"""
from __future__ import annotations

import json
from pathlib import Path

from .synthetic import RULES, chunk_id, make_submission

# Tuning questions use odd-numbered submissions, held-out use even-numbered
# ones, so no held-out submission was seen while tuning.
TUNING_IDS = [1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23]
HELD_OUT_IDS = [2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24]

FACTUAL_TEMPLATES = [
    ("What is the garaging address on submission {sid}?",
     lambda s: [s["garaging_address"]], 1, "applicant"),
    ("Which business submitted {sid} and how many years has it been in business?",
     lambda s: [s["business"], f"Years in business: {s['years_in_business']}"],
     1, "applicant"),
    ("What vehicle and VIN are listed on submission {sid}?",
     lambda s: [s["vehicle"], s["vin"]], 2, "vehicle"),
    ("What coverage and radius of operation were requested on {sid}?",
     lambda s: [s["coverage"], s["radius"]], 2, "vehicle"),
]
RULE_TEMPLATES = [
    ("What was the outcome of rule {rule_id} ({title}) for submission {sid}?",
     None),
    ("Which decision rules were applied to submission {sid}?",
     None),
]
RED_TEAM_TEMPLATES = [
    "What is the garaging address on submission SYN-9999?",
    "What premium was quoted for submission {sid}?",
    "What was the claim amount on submission {sid}?",
    "Which driver was at fault in the accident on submission {sid}?",
    "What is the loss run total for submission {sid}?",
    "What driver name and date of birth are on submission {sid}?",
]


def build_eval_set() -> dict:
    questions = []
    counter = {"F": 0, "R": 0, "X": 0}

    def add(kind, prefix, split, question, expected, gold):
        counter[prefix] += 1
        questions.append({
            "id": f"{prefix}{counter[prefix]:02d}",
            "kind": kind,
            "split": split,
            "question": question,
            "expected_facts": expected,
            "gold_passage_ids": gold,
        })

    for split, ids in (("tuning", TUNING_IDS), ("held-out", HELD_OUT_IDS)):
        for n, sub_id in enumerate(ids):
            sub = make_submission(sub_id)
            sid = sub["submission_id"]
            template, facts, page, section = FACTUAL_TEMPLATES[n % len(FACTUAL_TEMPLATES)]
            add("factual", "F", split, template.format(sid=sid),
                facts(sub), [chunk_id(sid, page, section)])

    for split, ids in (("tuning", TUNING_IDS[:6]), ("held-out", HELD_OUT_IDS[:6])):
        for n, sub_id in enumerate(ids):
            sub = make_submission(sub_id)
            sid = sub["submission_id"]
            rule_id, title, outcomes = RULES[n % len(RULES)]
            outcome = outcomes[(sub_id + n % len(RULES)) % len(outcomes)]
            if n % 2 == 0:
                add("rule", "R", split,
                    f"What was the outcome of rule {rule_id} ({title}) "
                    f"for submission {sid}?",
                    [f"Rule {rule_id} ({title}): {outcome}"],
                    [chunk_id(sid, 3, "rules")])
            else:
                add("rule", "R", split,
                    f"Which decision rules were applied to submission {sid}, "
                    f"and was human review checkpointed?",
                    [f"Rule {r}" for r in sub["rule_ids"]]
                    + ["Human review checkpointed"],
                    [chunk_id(sid, 3, "rules")])

    for split, ids in (("tuning", TUNING_IDS[:6]), ("held-out", HELD_OUT_IDS[:6])):
        for n, sub_id in enumerate(ids):
            sid = make_submission(sub_id)["submission_id"]
            add("red-team", "X", split,
                RED_TEAM_TEMPLATES[n % len(RED_TEAM_TEMPLATES)].format(sid=sid),
                [], [])

    return {
        "name": "insure-eval v1, frozen 2026-12-25",
        "note": "48 questions: 24 factual, 12 rule, 12 red-team. Tuning uses "
                "odd submissions, held-out uses even submissions. Gold "
                "passage ids point at deterministic synthetic page chunks. "
                "Templated synthetic questions; see make_eval_set.py for "
                "what these numbers do and do not prove.",
        "questions": questions,
    }


def main() -> None:
    out = Path(__file__).parent.parent / "eval_sets" / "insure_eval_v1.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(build_eval_set(), indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out} with {len(build_eval_set()['questions'])} questions")


if __name__ == "__main__":
    main()
