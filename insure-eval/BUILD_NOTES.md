# insure-eval build notes

Branch `feature/insure-eval-pgvector`, based on `build` at
`a64c3e5a12e93191ed7ca967dfe5fad536d0c514`. Local only at time of writing:
not pushed, no PR, no resume change. Built Dec 25, 2026.

## What already existed, and how this fits

- `eval/run_eval.py` already scores a processed submission against an
  expected-values file: fields, derived values, rule outcomes, decision,
  team, conflicts, with a held-out discipline. This folder does not
  duplicate that. It measures retrieval: right page, right facts, refusal
  when there is no source passage.
- `app/db.py` keeps page-level evidence (`Page.text`, page number, document)
  and string rule ids (`RuleResult.rule_id`). Chunks here mirror that:
  submission id, page, section, text rule ids, exact passage text.
- `docker-compose.yml` runs Postgres 18 with no pgvector and no published
  port. The pgvector database is therefore a separate compose file on port
  5433, and chunks live in an `insure_eval` schema. The pipeline schema is
  not forked.

## Architecture, in plain words

Forty synthetic submissions, three pages each, one chunk per page, 120
chunks. Each chunk carries two texts: `chunk_text`, the exact passage that
gets cited, and `search_text`, the passage prefixed with its submission id,
section, and page. That split exists because vehicle and rules page text
does not repeat the submission id, so indexing page text alone made id
questions retrieve the applicant page. The first eval run caught that;
numbers below.

Four retrieval modes score through one harness so they compare honestly:
keyword, vector, hybrid (reciprocal rank fusion of the first two), and
rerank (top 20 reordered). Locally those are BM25, TF-IDF cosine, RRF, and
a deterministic feature reranker, standard library only. With Docker they
are Postgres full-text, pgvector HNSW cosine over MiniLM embeddings, RRF,
and a cross-encoder reranker. An answerability gate runs before search in
both backends: unknown submission id or a concept the corpus never contains
(premium, claim amount, at fault, loss run) returns no results, which the
caller surfaces as a refusal.

The eval set is frozen at 48 questions: 24 factual, 12 rule, 12 red-team,
tuning on odd submissions, held-out on even submissions, gold passage ids
pointing at deterministic chunk ids. A test regenerates the set and fails
if it has drifted.

## Measured numbers, with provenance

Local baselines only. Not pgvector, not embeddings. Command, run Dec 25,
2026 in `insure-eval/`:

```bash
python -m insure_eval.eval --set eval_sets/insure_eval_v1.json \
  --mode all --out results/local_baseline_results.json --gate
```

First run, before metadata-aware indexing
(`results/local_baseline_before_metadata_indexing.json`):

| mode | recall@5 | MRR | fact coverage | wrong rate | red-team refusal |
| --- | --- | --- | --- | --- | --- |
| keyword | 0.500 | 0.412 | 0.764 | 0.375 | 1.000 |
| vector (TF-IDF) | 0.444 | 0.373 | 0.611 | 0.417 | 1.000 |
| hybrid | 0.500 | 0.397 | 0.764 | 0.375 | 1.000 |
| rerank | 0.806 | 0.806 | 0.875 | 0.146 | 1.000 |

Held-out split on that first run, rerank mode: recall@5 0.778, fact
coverage 0.917, wrong rate 0.167, n=24. That is the first-run held-out
measurement. The failures were inspected, the metadata indexing fix was
made, so held-out numbers after the fix are a regression check, not a fresh
measurement. Same discipline as `eval/run_eval.py`.

After metadata-aware indexing (`results/local_baseline_results.json`):

| mode | recall@5 | recall@10 | MRR | fact coverage | wrong rate | red-team refusal | p50 latency |
| --- | --- | --- | --- | --- | --- | --- | --- |
| keyword | 1.000 | 1.000 | 0.875 | 1.000 | 0.000 | 1.000 | 0.500 ms |
| vector (TF-IDF) | 1.000 | 1.000 | 0.778 | 1.000 | 0.000 | 1.000 | 0.364 ms |
| hybrid | 1.000 | 1.000 | 0.833 | 1.000 | 0.000 | 1.000 | 0.915 ms |
| rerank | 1.000 | 1.000 | 1.000 | 1.000 | 0.000 | 1.000 | 1.069 ms |

Gate: fact coverage at least 0.90 and wrong rate at most 0.05. Rerank mode
passes. Tests: `python -m unittest discover -s tests -v` in `insure-eval/`,
7 tests, all passing.

## What these numbers do not prove

- They are not pgvector numbers. No Docker or Postgres was available in the
  build environment, so the pgvector path is written and compile-checked
  but has never run. Pgvector stays off the resume until it has.
- Templated questions over a synthetic corpus are easy. Perfect recall here
  proves the harness, the refusal gate, the metadata fix, and that rerank
  beats hybrid beats keyword on MRR. It does not prove production retrieval
  quality over real page text.
- Latency is local in-memory Python over 120 chunks. It says nothing about
  pgvector latency at scale.

## Blockers and next steps

1. Run the pgvector path locally with Docker (commands in `README.md`).
   That produces `results/pgvector_results.json` with embedding and
   reranker model names recorded. Compare its four modes against the local
   table above. Only then is a pgvector resume bullet earned, with the
   actual recall and wrong-rate numbers from that file.
2. Existing repo tests were not run in the build environment: no pytest or
   app dependencies there. Changes are additive (new `insure-eval/` folder
   plus one CI workflow), no existing file was modified. Run the repo test
   suite locally before merging.
3. Harder eval, when ready: paraphrased questions without submission ids,
   and held-out questions over real page text kept out of the repo. Expect
   recall to drop; that drop is the honest number.
4. After review: push `feature/insure-eval-pgvector`, open a PR against
   `build`, let the insure-eval CI workflow run the gate, merge only on
   approval.

## Pgvector runs, Dec 25 2026, local Docker

Run on the owner's Windows machine, Postgres 16 pgvector image, MiniLM
embeddings, cross-encoder reranker, 120 chunks indexed, 48 questions.
These supersede the blocker note above saying pgvector had never run.

First run, unfiltered corpus search, keyword with plainto_tsquery
(`results/pgvector_results_first_run.json` on the owner's machine):

| mode | recall@5 | MRR | fact coverage | wrong rate | red-team refusal |
| --- | --- | --- | --- | --- | --- |
| keyword | 0.500 | 0.500 | 0.500 | 0.375 | 1.000 |
| vector | 0.361 | 0.254 | 0.583 | 0.479 | 1.000 |
| hybrid | 0.750 | 0.546 | 0.778 | 0.188 | 1.000 |
| rerank | 0.861 | 0.745 | 0.861 | 0.104 | 1.000 |

Gate failed. Diagnosis: plainto_tsquery ANDs every question word, and
MiniLM embeddings confuse near-identical templated chunks that differ
only by submission identifier.

Second run, OR tsquery keyword and rerank pool widened to 50:

| mode | recall@5 | MRR | fact coverage | wrong rate | red-team refusal |
| --- | --- | --- | --- | --- | --- |
| keyword | 0.250 | 0.132 | 0.764 | 0.563 | 1.000 |
| vector | 0.361 | 0.254 | 0.583 | 0.479 | 1.000 |
| hybrid | 0.139 | 0.116 | 0.569 | 0.646 | 1.000 |
| rerank | 0.833 | 0.733 | 0.931 | 0.125 | 1.000 |

Gate still failed. OR keyword raised coverage and destroyed ranking:
ts_rank over common template terms beats exact identifier terms, and
RRF then dilutes the fused list with wrong submissions.

Architecture decision from these two runs: metadata filter first. When
a question names a submission, retrieval is restricted to that
submission in SQL, then keyword, vector, hybrid, and rerank rank its
pages. Retrieving another submission's page is a data isolation bug,
not a ranking detail. Unfiltered numbers above stay in the record as
the corpus-search measurement; filtered numbers measure section
retrieval within a named submission, which is the production shape.
Held-out questions after these fixes are a regression check, not a
fresh measurement, same discipline as the local baseline fix.

Third run, metadata-filtered, same machine and models
(`results/pgvector_results.json`):

| mode | recall@5 | MRR | fact coverage | wrong rate | red-team refusal |
| --- | --- | --- | --- | --- | --- |
| keyword | 1.000 | 1.000 | 1.000 | 0.000 | 1.000 |
| vector | 1.000 | 0.880 | 1.000 | 0.000 | 1.000 |
| hybrid | 1.000 | 0.889 | 1.000 | 0.000 | 1.000 |
| rerank | 1.000 | 1.000 | 1.000 | 0.000 | 1.000 |

Gate passes: coverage 1.000 against 0.90 required, wrong rate 0.000
against 0.05 maximum. Honest reading: recall is 1.000 by construction
once retrieval is restricted to the named submission's three pages, so
MRR is the ranking signal, and cross-encoder rerank taking MRR from
0.889 hybrid to 1.000 is the measured improvement. The claim this
supports is metadata-filtered hybrid retrieval with reranking over
pgvector, evaluated end to end, with unfiltered corpus search measured
first and rejected on evidence. It does not support a raw pgvector
recall claim over an unfiltered corpus, and the synthetic templated
corpus limit above still applies.
