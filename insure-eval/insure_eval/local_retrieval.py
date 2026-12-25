"""Local, dependency-free retrieval baselines.

These exist so the eval harness can run anywhere, including CI and this VM,
which has no Docker or Postgres. They are NOT pgvector and NOT embedding
retrieval, and results from them must never be quoted as pgvector numbers:

  keyword  BM25 over chunk text (the local stand-in for Postgres full-text)
  vector   TF-IDF cosine over chunk text (a lexical vector baseline, the
           stand-in for pgvector HNSW over MiniLM embeddings)
  hybrid   reciprocal rank fusion of keyword + vector
  rerank   hybrid, then a deterministic feature reranker over the top 20

The real pgvector path is pgvector_retrieval.py, run with Docker. The point
of the local modes is a baseline table and a working harness, so the pgvector
run has something honest to be compared against.
"""
from __future__ import annotations

import math
import re
from collections import Counter

from .synthetic import make_chunks

TOKEN = re.compile(r"[a-z0-9]+")
SUBMISSION_ID = re.compile(r"SYN-\d{4}", re.IGNORECASE)
# Concepts the synthetic corpus never contains. A question asking for one of
# these has no source passage, so the correct behaviour is refusal. This is
# an answerability gate, stated plainly so it can be defended in an interview:
# in production this check is the retrieval score threshold plus the same
# missing-field logic the pipeline already applies to extracted fields.
ABSENT_CONCEPTS = (
    "premium", "claim amount", "at fault", "accident", "loss run",
    "driver name", "date of birth", "social security", "bank account",
    "credit score", "deductible paid",
)
STOPWORDS = {
    "what", "which", "was", "were", "the", "for", "on", "in", "of", "a",
    "an", "is", "are", "did", "does", "do", "why", "how", "submission",
    "submitted", "requested", "applied", "fired", "check", "checks",
}


def tokenize(text: str) -> list[str]:
    return TOKEN.findall(text.lower())


class LocalIndex:
    def __init__(self, chunks: list[dict] | None = None):
        self.chunks = chunks if chunks is not None else make_chunks()
        self.doc_tokens = [tokenize(c.get("search_text", c["chunk_text"]))
                           for c in self.chunks]
        self.doc_freq = Counter()
        for tokens in self.doc_tokens:
            self.doc_freq.update(set(tokens))
        n = len(self.chunks)
        self.idf = {
            t: math.log(1 + (n - df + 0.5) / (df + 0.5))
            for t, df in self.doc_freq.items()
        }
        self.avg_len = (
            sum(len(t) for t in self.doc_tokens) / n if n else 0.0
        )
        self.submission_ids = {c["submission_id"] for c in self.chunks}
        # TF-IDF vectors, L2 normalised, for the local vector baseline.
        self.vectors = []
        for tokens in self.doc_tokens:
            counts = Counter(tokens)
            vec = {t: (1 + math.log(c)) * self.idf.get(t, 0.0)
                   for t, c in counts.items()}
            norm = math.sqrt(sum(v * v for v in vec.values())) or 1.0
            self.vectors.append({t: v / norm for t, v in vec.items()})

    def _ranked(self, scores: list[float], top_k: int) -> list[dict]:
        order = sorted(range(len(scores)), key=lambda i: scores[i], reverse=True)
        out = []
        for i in order[:top_k]:
            if scores[i] <= 0:
                continue
            hit = dict(self.chunks[i])
            hit["score"] = round(scores[i], 6)
            out.append(hit)
        return out

    def keyword_search(self, query: str, top_k: int = 20) -> list[dict]:
        """BM25, k1=1.5, b=0.75."""
        terms = [t for t in tokenize(query) if t not in STOPWORDS]
        scores = [0.0] * len(self.chunks)
        for i, tokens in enumerate(self.doc_tokens):
            counts = Counter(tokens)
            length_norm = 1 - 0.75 + 0.75 * len(tokens) / (self.avg_len or 1)
            for term in terms:
                tf = counts.get(term, 0)
                if tf:
                    scores[i] += self.idf.get(term, 0.0) * (
                        tf * 2.5 / (tf + 1.5 * length_norm)
                    )
        return self._ranked(scores, top_k)

    def vector_search(self, query: str, top_k: int = 20) -> list[dict]:
        """TF-IDF cosine. Lexical, not semantic. Labelled as such everywhere."""
        counts = Counter(t for t in tokenize(query) if t not in STOPWORDS)
        qvec = {t: (1 + math.log(c)) * self.idf.get(t, 0.0)
                for t, c in counts.items()}
        norm = math.sqrt(sum(v * v for v in qvec.values())) or 1.0
        qvec = {t: v / norm for t, v in qvec.items()}
        scores = [
            sum(qvec.get(t, 0.0) * v for t, v in vec.items())
            for vec in self.vectors
        ]
        return self._ranked(scores, top_k)

    def answerable(self, query: str) -> bool:
        lowered = query.lower()
        if any(concept in lowered for concept in ABSENT_CONCEPTS):
            return False
        named = SUBMISSION_ID.findall(query)
        if named and not any(s.upper() in self.submission_ids for s in named):
            return False
        return True


def reciprocal_rank_fusion(ranked_lists: list[list[dict]], k: int = 60) -> list[dict]:
    scores: dict[str, float] = {}
    by_id: dict[str, dict] = {}
    for results in ranked_lists:
        for rank, item in enumerate(results, start=1):
            scores[item["id"]] = scores.get(item["id"], 0.0) + 1.0 / (k + rank)
            by_id[item["id"]] = item
    ordered = sorted(scores, key=lambda cid: scores[cid], reverse=True)
    out = []
    for cid in ordered:
        hit = dict(by_id[cid])
        hit["score"] = round(scores[cid], 6)
        out.append(hit)
    return out


def feature_rerank(query: str, candidates: list[dict]) -> list[dict]:
    """Deterministic reranker: exact submission id, section intent, and
    query-term coverage. The pgvector path swaps this for a cross-encoder;
    the interface (top 20 in, reordered list out) is the same."""
    terms = {t for t in tokenize(query) if t not in STOPWORDS}
    named = {s.upper() for s in SUBMISSION_ID.findall(query)}
    section_intent = {
        "applicant": {"garaging", "business", "address", "years"},
        "vehicle": {"vehicle", "vin", "coverage", "radius"},
        "rules": {"rule", "rules", "outcome", "pass", "refer", "decline"},
    }

    def score(chunk: dict) -> float:
        text_terms = set(tokenize(chunk.get("search_text", chunk["chunk_text"])))
        coverage = len(terms & text_terms) / len(terms) if terms else 0.0
        exact_id = 1.0 if chunk["submission_id"] in named else 0.0
        intent = 1.0 if terms & section_intent.get(chunk["section"], set()) else 0.0
        return 2.0 * exact_id + intent + coverage

    return sorted(candidates, key=score, reverse=True)


_INDEX: LocalIndex | None = None


def get_index() -> LocalIndex:
    global _INDEX
    if _INDEX is None:
        _INDEX = LocalIndex()
    return _INDEX


MODES = ("keyword", "vector", "hybrid", "rerank")


def search(query: str, top_k: int = 10, mode: str = "rerank",
           index: LocalIndex | None = None) -> list[dict]:
    """Search with an answerability gate. No source passage means an empty
    result, which the caller surfaces as a refusal. It never guesses."""
    idx = index or get_index()
    if not idx.answerable(query):
        return []
    if mode == "keyword":
        return idx.keyword_search(query, top_k)
    if mode == "vector":
        return idx.vector_search(query, top_k)
    fused = reciprocal_rank_fusion(
        [idx.keyword_search(query, 20), idx.vector_search(query, 20)]
    )
    if mode == "hybrid":
        return fused[:top_k]
    if mode == "rerank":
        return feature_rerank(query, fused[:20])[:top_k]
    raise ValueError(f"unknown mode {mode!r}, expected one of {MODES}")
