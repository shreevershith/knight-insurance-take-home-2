"""pgvector retrieval: vector + keyword hybrid search, fused, reranked.

This is the Phase 1/2 path. It needs Postgres with the pgvector extension
and the optional dependencies in requirements-insure-eval.txt, so imports
are lazy and the local baselines never touch this module.

Grounding rule: code supplies every number and citation; a model writes
words only. A retrieved answer with no source passage is a refusal.

Schema fit: chunks live in their own insure_eval schema alongside the
pipeline tables. submission_id here is the synthetic id (SYN-0001); pointing
this at real Page rows later means chunking Page.text with the real
submission id, document, and page number, not forking the pipeline schema.
Rule ids are text, matching RuleResult.rule_id in app/db.py.
"""
from __future__ import annotations

import os
import re

from .local_retrieval import LocalIndex, reciprocal_rank_fusion
from .synthetic import make_chunks

EMBEDDING_MODEL = os.getenv("EMBEDDING_MODEL", "all-MiniLM-L6-v2")
RERANKER_MODEL = os.getenv(
    "RERANKER_MODEL", "cross-encoder/ms-marco-MiniLM-L-6-v2"
)

_embedder = None
_reranker = None
_gate = None


def embedder():
    global _embedder
    if _embedder is None:
        from sentence_transformers import SentenceTransformer

        _embedder = SentenceTransformer(EMBEDDING_MODEL)
    return _embedder


def reranker():
    global _reranker
    if _reranker is None:
        from sentence_transformers import CrossEncoder

        _reranker = CrossEncoder(RERANKER_MODEL)
    return _reranker


def connect(database_url: str | None = None):
    import psycopg
    from pgvector.psycopg import register_vector

    conn = psycopg.connect(database_url or os.environ["DATABASE_URL"])
    # register_vector fails on a fresh database where the extension does
    # not exist yet, and schema.sql runs after connect, so create the
    # extension first. Idempotent, safe on every connect.
    with conn.cursor() as cur:
        cur.execute("CREATE EXTENSION IF NOT EXISTS vector")
    conn.commit()
    register_vector(conn)
    return conn


def embed(texts: list[str]) -> list[list[float]]:
    return embedder().encode(texts, normalize_embeddings=True).tolist()


def index_chunks(conn, chunks: list[dict] | None = None) -> int:
    """Embed and upsert chunks. Idempotent: rerunning does not duplicate."""
    chunks = chunks if chunks is not None else make_chunks()
    embeddings = embed([c.get("search_text", c["chunk_text"]) for c in chunks])
    with conn.cursor() as cur:
        for chunk, embedding in zip(chunks, embeddings):
            cur.execute(
                """
                INSERT INTO insure_eval.submission_chunks
                    (chunk_id, submission_id, page, section, rule_ids,
                     chunk_text, search_text, embedding)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
                ON CONFLICT (chunk_id) DO UPDATE SET
                    chunk_text = EXCLUDED.chunk_text,
                    search_text = EXCLUDED.search_text,
                    rule_ids = EXCLUDED.rule_ids,
                    embedding = EXCLUDED.embedding
                """,
                (chunk["id"], chunk["submission_id"], chunk["page"],
                 chunk["section"], chunk["rule_ids"], chunk["chunk_text"],
                 chunk.get("search_text", chunk["chunk_text"]), embedding),
            )
    conn.commit()
    return len(chunks)


_COLUMNS = ("chunk_id", "submission_id", "page", "section", "rule_ids",
            "chunk_text", "search_text")


def _rows(cur) -> list[dict]:
    out = []
    for row in cur.fetchall():
        hit = dict(zip(_COLUMNS, row[:7]))
        hit["id"] = hit.pop("chunk_id")
        hit["score"] = float(row[7])
        out.append(hit)
    return out


_QUERY_STOPWORDS = {
    "what", "which", "was", "were", "the", "for", "on", "in", "of", "a",
    "an", "and", "is", "are", "did", "does", "do", "why", "how", "submission",
    "submitted", "requested", "applied", "fired", "check", "checks",
}


def or_tsquery(query: str) -> str:
    """Build an OR tsquery from sanitized query terms.

    plainto_tsquery ANDs every term, so a natural question whose words
    do not all appear in the chunk returns nothing. First pgvector run,
    Dec 25 2026: keyword recall@5 0.500 with plainto_tsquery. OR terms
    plus ts_rank is the standard keyword half of hybrid search: chunks
    matching more terms, including the exact submission id tokens,
    rank higher instead of being filtered out.
    """
    terms = [t for t in re.findall(r"[a-z0-9]+", query.lower())
             if t not in _QUERY_STOPWORDS]
    return " | ".join(dict.fromkeys(terms)) or "''"


def vector_search(conn, query_embedding, top_k: int = 20) -> list[dict]:
    """pgvector HNSW, cosine distance. Lower distance is closer, so the
    score returned is negative distance to keep higher-is-better."""
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT chunk_id, submission_id, page, section, rule_ids,
                   chunk_text, search_text, -(embedding <=> %s::vector) AS score
            FROM insure_eval.submission_chunks
            ORDER BY embedding <=> %s::vector
            LIMIT %s
            """,
            (query_embedding, query_embedding, top_k),
        )
        return _rows(cur)


def keyword_search(conn, query: str, top_k: int = 20) -> list[dict]:
    """Postgres full-text search, the keyword half of hybrid."""
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT chunk_id, submission_id, page, section, rule_ids,
                   chunk_text, search_text, ts_rank(fts, to_tsquery('english', %s))
            FROM insure_eval.submission_chunks
            WHERE fts @@ to_tsquery('english', %s)
            ORDER BY 8 DESC
            LIMIT %s
            """,
            (or_tsquery(query), or_tsquery(query), top_k),
        )
        return _rows(cur)


def _answerable(query: str) -> bool:
    global _gate
    if _gate is None:
        _gate = LocalIndex()
    return _gate.answerable(query)


def search(query: str, top_k: int = 10, mode: str = "rerank",
           database_url: str | None = None) -> list[dict]:
    """Modes: keyword, vector, hybrid, rerank. Same answerability gate as
    the local baselines, so red-team refusal is comparable across backends."""
    if not _answerable(query):
        return []
    with connect(database_url) as conn:
        if mode == "keyword":
            return keyword_search(conn, query, top_k)
        query_embedding = embed([query])[0]
        if mode == "vector":
            return vector_search(conn, query_embedding, top_k)
        fused = reciprocal_rank_fusion(
            [vector_search(conn, query_embedding, 50),
             keyword_search(conn, query, 50)]
        )
    if mode == "hybrid":
        return fused[:top_k]
    if mode == "rerank":
        if not fused:
            return []
        pairs = [(query, c.get("search_text", c["chunk_text"]))
                 for c in fused[:50]]
        scores = reranker().predict(pairs)
        ranked = sorted(zip(fused[:50], scores),
                        key=lambda pair: pair[1], reverse=True)
        return [chunk for chunk, _ in ranked[:top_k]]
    raise ValueError(f"unknown mode {mode!r}")
