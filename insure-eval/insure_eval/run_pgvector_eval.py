"""Index the synthetic corpus into pgvector and score every mode.

Run with Docker from the repo root:

  docker compose -f insure-eval/docker-compose.insure-eval.yml up -d
  pip install -r insure-eval/requirements-insure-eval.txt
  DATABASE_URL=postgresql://insure:insure@localhost:5433/insure_eval \
    python -m insure_eval.run_pgvector_eval

Run it from inside insure-eval/ so the package imports resolve, or set
PYTHONPATH=insure-eval. Results land in results/pgvector_results.json with
the embedding and reranker model names recorded, because "which embedding
model" is the first interview question this project will get.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path

from .eval import gate_passes, load_eval_set, score_run
from .pgvector_retrieval import (
    EMBEDDING_MODEL,
    RERANKER_MODEL,
    connect,
    index_chunks,
    search,
)
from .synthetic import CORPUS_SIZE, make_chunks

SCHEMA = Path(__file__).parent.parent / "schema.sql"


def main() -> None:
    parser = argparse.ArgumentParser(description="pgvector eval run")
    parser.add_argument("--set", default="eval_sets/insure_eval_v1.json")
    parser.add_argument("--out", default="results/pgvector_results.json")
    parser.add_argument("--skip-index", action="store_true",
                        help="score against chunks already in the database")
    args = parser.parse_args()

    database_url = os.environ["DATABASE_URL"]
    with connect(database_url) as conn:
        with conn.cursor() as cur:
            cur.execute(SCHEMA.read_text(encoding="utf-8"))
        conn.commit()
        indexed = 0 if args.skip_index else index_chunks(conn)
    print(f"Indexed {indexed} chunks")

    eval_set = load_eval_set(args.set)
    results = {}
    for mode in ("keyword", "vector", "hybrid", "rerank"):
        result = score_run(
            eval_set,
            run_search=lambda q, top_k=10, m=mode: search(
                q, top_k=top_k, mode=m, database_url=database_url
            ),
        )
        result["gate_pass"] = gate_passes(result)
        results[mode] = result
        print(
            f"{mode:8} recall@5={result['recall@5']} mrr={result['mrr']} "
            f"coverage={result['fact_coverage']} wrong={result['wrong_rate']} "
            f"red_team_refusal={result['red_team_refusal_rate']}"
        )

    payload = {
        "harness": "insure-eval",
        "backend": "pgvector HNSW cosine + Postgres full-text, RRF hybrid, "
                   "cross-encoder rerank",
        "embedding_model": EMBEDDING_MODEL,
        "reranker_model": RERANKER_MODEL,
        "eval_set": eval_set.get("name"),
        "n_questions": len(eval_set["questions"]),
        "corpus": f"{CORPUS_SIZE} synthetic submissions, "
                  f"{len(make_chunks())} page chunks",
        "modes": results,
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    print(f"Wrote {out}")


if __name__ == "__main__":
    main()
