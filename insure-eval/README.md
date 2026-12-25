# insure-eval

Retrieval evaluation harness for the insurance submission pipeline, plus a
pgvector retrieval path over page-level evidence.

The pipeline already scores extraction accuracy in `eval/run_eval.py`
against expected-values files. This folder measures something different:
given a question about a submission, does retrieval return the right page,
with the right facts, and refuse when there is no source passage?

## What is here

- `insure_eval/synthetic.py` - deterministic synthetic commercial-auto
  submissions, 40 submissions, 3 pages each, 120 page chunks. Synthetic
  only, no real client data, so the repo stays showable.
- `insure_eval/local_retrieval.py` - dependency-free baselines: BM25
  keyword, TF-IDF vector, reciprocal rank fusion hybrid, feature rerank.
  These are not pgvector and not embeddings, and are labelled that way in
  every result file.
- `insure_eval/pgvector_retrieval.py` - the real path: pgvector HNSW cosine
  search, Postgres full-text search, RRF hybrid, cross-encoder rerank.
  MiniLM embeddings (`all-MiniLM-L6-v2`, 384 dimensions), reranker
  `cross-encoder/ms-marco-MiniLM-L-6-v2`.
- `insure_eval/eval.py` - the harness: recall@5, recall@10, MRR, fact
  coverage, wrong-answer rate, red-team refusal rate, latency, reported
  overall and by tuning vs held-out split and by question kind.
- `eval_sets/insure_eval_v1.json` - frozen 48-question set: 24 factual,
  12 rule, 12 red-team. Tuning uses odd submissions, held-out uses even.
- `insure_eval/mcp_server.py` - MCP tools `search_submissions`,
  `get_submission_evidence`, `run_eval`. Uses pgvector when `DATABASE_URL`
  is set, local baselines otherwise, and says which backend answered.
- `schema.sql`, `docker-compose.insure-eval.yml` - local Postgres 16 with
  pgvector, separate from the pipeline stack. Chunks live in an
  `insure_eval` schema alongside the pipeline tables; the pipeline schema
  is not forked. Rule ids are text, matching `RuleResult.rule_id`.

## Run the local baselines (no installs)

```bash
cd insure-eval
python -m unittest discover -s tests -v
python -m insure_eval.eval --set eval_sets/insure_eval_v1.json \
  --mode all --out results/local_baseline_results.json --gate
```

## Run the pgvector path (Docker)

```bash
docker compose -f insure-eval/docker-compose.insure-eval.yml up -d
pip install -r insure-eval/requirements-insure-eval.txt
cd insure-eval
DATABASE_URL=postgresql://insure:insure@localhost:5433/insure_eval \
  python -m insure_eval.run_pgvector_eval
```

That indexes the synthetic corpus, scores keyword, vector, hybrid, and
rerank modes through the same harness, and writes
`results/pgvector_results.json` with the embedding and reranker model
names recorded.

## Grounding rule

Code supplies every number and citation. A question with no source passage
returns an empty result, surfaced as a refusal. It never guesses. The
answerability gate (unknown submission id, concepts absent from the corpus)
is shared by the local and pgvector backends so refusal rates compare
honestly across them.

## What the numbers prove, and what they do not

See `BUILD_NOTES.md`. Short version: templated questions over a synthetic
corpus prove the harness, the refusal gate, and relative mode ordering.
They do not prove production retrieval quality, and local baseline numbers
are not pgvector numbers.
