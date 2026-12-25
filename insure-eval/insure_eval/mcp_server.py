"""Demonstrable MCP server for insure-eval.

Tools: search_submissions, get_submission_evidence, run_eval.
Uses pgvector when DATABASE_URL is set, otherwise the local baselines, and
says which backend answered. Every hit cites submission and page. A question
with no source passage returns an explicit refusal, never a guess.

Run:  pip install -r requirements-insure-eval.txt
      python -m insure_eval.mcp_server
"""
from __future__ import annotations

import os

from fastmcp import FastMCP

from .eval import load_eval_set, score_run
from .local_retrieval import search as local_search

mcp = FastMCP("insure-eval")


def _search(question: str, top_k: int = 10) -> tuple[str, list[dict]]:
    if os.getenv("DATABASE_URL"):
        from .pgvector_retrieval import search as pgvector_search

        return "pgvector", pgvector_search(question, top_k=top_k, mode="rerank")
    return "local baseline (BM25 + TF-IDF + rerank, not pgvector)", local_search(
        question, top_k=top_k, mode="rerank"
    )


@mcp.tool
def search_submissions(question: str, top_k: int = 5) -> dict:
    """Search synthetic insurance submissions; every hit cites submission
    and page. Empty hits means not in the submission: do not guess."""
    backend, hits = _search(question, top_k=top_k)
    return {
        "backend": backend,
        "hits": [
            {"submission_id": h["submission_id"], "page": h["page"],
             "section": h.get("section"), "rule_ids": h.get("rule_ids"),
             "passage": h["chunk_text"]}
            for h in hits
        ],
        "refusal": None if hits else "Not in the submission. Do not guess.",
    }


@mcp.tool
def get_submission_evidence(submission_id: str, page: int) -> dict:
    """Return the exact page-level evidence for one submission and page."""
    backend, hits = _search(f"submission {submission_id}", top_k=10)
    for hit in hits:
        if hit["submission_id"] == submission_id and hit["page"] == page:
            return {"backend": backend, "submission_id": submission_id,
                    "page": page, "passage": hit["chunk_text"],
                    "rule_ids": hit.get("rule_ids")}
    return {"backend": backend, "submission_id": submission_id, "page": page,
            "passage": None, "note": "Not in the submission. Do not guess."}


@mcp.tool
def run_eval(eval_set_path: str = "eval_sets/insure_eval_v1.json") -> dict:
    """Run the insure-eval harness on the local baseline and return the
    scored summary. Pgvector numbers come from run_pgvector_eval."""
    backend, _ = _search("submission SYN-0001", top_k=1)
    result = score_run(
        load_eval_set(eval_set_path),
        run_search=lambda q, top_k=10: local_search(q, top_k=top_k, mode="rerank"),
    )
    summary = {k: v for k, v in result.items() if k != "per_question"}
    summary["backend"] = "local baseline (not pgvector)"
    summary["search_backend_available"] = backend
    return summary


if __name__ == "__main__":
    mcp.run()
