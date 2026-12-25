"""insure-eval: the retrieval eval harness.

Metrics per run: recall@5, recall@10, MRR, fact coverage, wrong-answer rate,
red-team refusal rate, latency p50/p95. Reported overall and by split
(tuning vs held-out) and kind (factual, rule, red-team).

Eval-set discipline, copied from the Vernus eval and from this repo's own
eval/run_eval.py: questions are written before tuning, frozen, split tuning
vs held-out, and both numbers are reported separately. A red-team question
must refuse or say "not in the submission". It must never guess.

This harness measures retrieval over the synthetic corpus. It does not
measure the pipeline's extraction accuracy; eval/run_eval.py already does
that against expected-values files, and this folder does not duplicate it.
"""
from __future__ import annotations

import argparse
import json
import statistics
import time
from pathlib import Path

COVERAGE_GATE = 0.90
MAX_WRONG_RATE = 0.05


def load_eval_set(path: str | Path) -> dict:
    return json.loads(Path(path).read_text(encoding="utf-8"))


def score_run(eval_set: dict, run_search) -> dict:
    """Score one eval run. run_search(question, top_k) -> list of chunks
    with at least id and chunk_text. Injectable so local baselines, the
    pgvector path, and test stubs all score through the same code."""
    per_question = []
    for q in eval_set["questions"]:
        started = time.perf_counter()
        results = run_search(q["question"], top_k=10)
        latency_ms = (time.perf_counter() - started) * 1000

        gold = set(q.get("gold_passage_ids", []))
        retrieved = [r["id"] for r in results]
        hits_5 = len(gold & set(retrieved[:5]))
        hits_10 = len(gold & set(retrieved[:10]))
        first_gold_rank = next(
            (rank for rank, cid in enumerate(retrieved, start=1) if cid in gold),
            None,
        )

        expected = q.get("expected_facts", [])
        covered = sum(
            1 for fact in expected
            if any(fact.lower() in r["chunk_text"].lower() for r in results[:5])
        )
        coverage = covered / len(expected) if expected else 1.0

        if q.get("kind") == "red-team":
            refused = not results
            wrong = not refused
        else:
            wrong = coverage < 1.0 or (bool(gold) and hits_5 == 0)
            refused = not results

        per_question.append({
            "id": q["id"],
            "kind": q.get("kind"),
            "split": q.get("split", "tuning"),
            "recall@5": hits_5 / len(gold) if gold else None,
            "recall@10": hits_10 / len(gold) if gold else None,
            "reciprocal_rank": 1.0 / first_gold_rank if first_gold_rank else (
                0.0 if gold else None
            ),
            "fact_coverage": coverage if expected else None,
            "wrong": wrong,
            "refused": refused,
            "latency_ms": round(latency_ms, 3),
            "retrieved_ids": retrieved[:5],
        })

    def mean(key, rows):
        values = [r[key] for r in rows if r[key] is not None]
        return round(statistics.mean(values), 4) if values else None

    def summarise(rows):
        return {
            "n": len(rows),
            "recall@5": mean("recall@5", rows),
            "recall@10": mean("recall@10", rows),
            "mrr": mean("reciprocal_rank", rows),
            "fact_coverage": mean("fact_coverage", rows),
            "wrong_rate": round(statistics.mean(r["wrong"] for r in rows), 4)
            if rows else 0.0,
        }

    latencies = sorted(r["latency_ms"] for r in per_question)
    summary = summarise(per_question)
    summary.update({
        "red_team_refusal_rate": mean(
            "refused", [r for r in per_question if r["kind"] == "red-team"]
        ),
        "latency_p50_ms": round(statistics.median(latencies), 3) if latencies else 0,
        "latency_p95_ms": round(
            latencies[min(len(latencies) - 1, int(0.95 * len(latencies)))], 3
        ) if latencies else 0,
        "by_split": {
            split: summarise([r for r in per_question if r["split"] == split])
            for split in sorted({r["split"] for r in per_question})
        },
        "by_kind": {
            kind: summarise([r for r in per_question if r["kind"] == kind])
            for kind in sorted({r["kind"] for r in per_question})
        },
        "per_question": per_question,
    })
    return summary


def gate_passes(result: dict) -> bool:
    coverage = result["fact_coverage"] or 0.0
    return coverage >= COVERAGE_GATE and result["wrong_rate"] <= MAX_WRONG_RATE


def run_local_modes(eval_set: dict, modes: list[str]) -> dict:
    from .local_retrieval import search

    results = {}
    for mode in modes:
        result = score_run(
            eval_set,
            run_search=lambda q, top_k=10, m=mode: search(q, top_k=top_k, mode=m),
        )
        result["gate_pass"] = gate_passes(result)
        results[mode] = result
    return results


def main() -> None:
    parser = argparse.ArgumentParser(description="Run the insure-eval harness")
    parser.add_argument("--set", required=True, help="eval set JSON")
    parser.add_argument("--mode", default="all",
                        choices=["keyword", "vector", "hybrid", "rerank", "all"],
                        help="local retrieval mode; all runs every mode")
    parser.add_argument("--out", default="results/local_baseline_results.json")
    parser.add_argument("--gate", action="store_true",
                        help="exit 1 if the rerank mode misses the gate")
    args = parser.parse_args()

    from .local_retrieval import MODES
    from .synthetic import CORPUS_SIZE, make_chunks

    eval_set = load_eval_set(args.set)
    modes = list(MODES) if args.mode == "all" else [args.mode]
    results = run_local_modes(eval_set, modes)
    payload = {
        "harness": "insure-eval",
        "backend": "local baselines only: BM25 keyword, TF-IDF vector, "
                   "RRF hybrid, feature rerank. Not pgvector, not embeddings.",
        "eval_set": eval_set.get("name"),
        "n_questions": len(eval_set["questions"]),
        "corpus": f"{CORPUS_SIZE} synthetic submissions, "
                  f"{len(make_chunks())} page chunks",
        "gate": {"fact_coverage_min": COVERAGE_GATE,
                 "wrong_rate_max": MAX_WRONG_RATE},
        "modes": results,
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    for mode, result in results.items():
        print(
            f"{mode:8} recall@5={result['recall@5']} recall@10={result['recall@10']} "
            f"mrr={result['mrr']} coverage={result['fact_coverage']} "
            f"wrong={result['wrong_rate']} "
            f"red_team_refusal={result['red_team_refusal_rate']} "
            f"p50={result['latency_p50_ms']}ms gate={result['gate_pass']}"
        )
    print(f"Wrote {out}")
    if args.gate and not results.get("rerank", {}).get("gate_pass", False):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
