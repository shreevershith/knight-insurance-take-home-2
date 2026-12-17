# 05 Tuning the app's hot queries on Oracle

Everything below was run on Oracle Free 23ai (Docker, `FREEPDB1`, user `insurance`) with the `05_*` and `06_*` scripts in
this folder. **Nothing was run on a real 19c instance.** The index-stage output (every plan and timing) is in
`05_tuning_output.txt`; each later section names its own script and output file. It is a small throttled container, so
absolute times mean little; the plans and buffer counts are the more reliable part.

## Data

50,000 submissions, 1,000,000 `field` rows (20 per submission: 5 applicant facts, 3 drivers x 3 facts, 2 vehicles x 3
facts), 500,000 `rule_result` rows (2 runs x 5 rules per submission). Loaded by `05_load.sql` in submission order, as
the app writes rows. Statuses and methods are mixed: about 5% of `business_name` rows are SUPERSEDED, 2% are human.

An earlier load of mine inserted the field rows `k`-major (all `business_name` rows first). That made every
per-fact query look better clustered than it would be in real use, so I threw those results away and reloaded in
submission order. The numbers below are from the reloaded data only.

## The queries

| | Query (as the app issues it) | Where |
|---|---|---|
| Q1 | `field WHERE submission_id = :s AND status <> 'REPLACED'` | review page, `app/web/main.py:298` |
| Q2 | `field WHERE submission_id = :s AND entity_key = :k AND field_name = :n AND method = 'human' AND status = 'OK'` | `app/review.py:29` (human_field, override) |
| Q3 | `SELECT submission_id, field_value FROM field WHERE entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK'` | index page, `app/web/main.py:186` (no submission filter: one row per submission, 47,500 rows); no longer issued, see "Q3 at the query level" |
| Q4a | `rule_result WHERE submission_id = :s ORDER BY id DESC FETCH FIRST 1 ROW ONLY` | `app/db.py:195` |
| Q4b | `rule_result WHERE submission_id = :s AND run_id = :r` | `app/db.py:199` |
| Q4c | the same in one statement | `insurance_pkg.latest_rule_results` |

## Stages

Each stage ran EXPLAIN PLAN, then the statement twice with `GATHER_PLAN_STATISTICS` and
`DBMS_XPLAN.DISPLAY_CURSOR(... 'ALLSTATS LAST')` on the second run, then a timing loop (300 calls on random
submissions for Q1, Q2, Q4; 3 calls for Q3; client-side, all rows fetched, warm cache).

1. **BEFORE**: as loaded. Indexes the models define (`ix_field_submission_id`, `ix_rule_result_submission_id`,
   `ix_rule_result_run_id`, primary keys), no optimizer statistics (the optimizer samples at parse time).
2. **STATS_ONLY**: `DBMS_STATS.GATHER_TABLE_STATS`, nothing else changed.
3. **FIELD_COMPOSITE**: `field(submission_id, entity_key, field_name)` replaces `ix_field_submission_id`.
4. **FIELD_FACT_INDEX**: adds `field(entity_key, field_name, status)` for Q3.
5. **RULE_RESULT_COMPOSITE**: `rule_result(submission_id, id)` replaces `ix_rule_result_submission_id`.

## Timings (ms per call; from `05_tuning_output.txt`)

| Query | BEFORE | STATS_ONLY | FIELD_COMPOSITE | FIELD_FACT_INDEX | RULE_RESULT_COMPOSITE |
|---|---|---|---|---|---|
| Q1 fields of a submission | 0.119 | 0.091 | 0.092 | 0.097 | 0.128 |
| Q2 one fact | 0.065 | 0.045 | 0.038 | 0.041 | 0.041 |
| Q3 company names (47,500 rows) | 320 | 282 | 166 | 132 | 133 |
| Q4a latest row | 0.063 | 0.047 | 0.061 | 0.050 | 0.039 |
| Q4b rows of the run | 0.072 | 0.049 | 0.054 | 0.049 | 0.054 |
| Q4c one-statement form | 0.074 | 0.062 | 0.077 | 0.064 | 0.068 |

Run-to-run noise on the sub-millisecond rows is about +-30%: I saw Q1 read 0.110 and 0.119 for the same BEFORE state
in two runs, and 0.128 vs 0.092 for the same index state in different stages. Differences smaller than that are not
results.

## What each change did

**Statistics alone: no plan changed.** Every plan in BEFORE and STATS_ONLY is the same. Statistics fixed the row
estimates (Q1 421 -> 20 rows, Q3 110K -> 47,500 on the plan line) but the optimizer already picked the right plans
with dynamic sampling. Q3 stayed a full scan.

**Q1, Q2, Q4b, Q4c: nothing to fix.** Each submission has 20 field rows and 10 rule rows, so the existing
single-column index already gives a 3-4 buffer lookup (Q2 BEFORE: `INDEX RANGE SCAN IX_FIELD_SUBMISSION_ID`, 4
buffers). The composite index changes Q2's index scan from 20 rows to 1 (E-Rows 312 -> 1, A-Rows 20 -> 1) but the
buffer count stays 4 and the call goes from 0.065 to 0.038 ms: real but tiny, at this data size. Q1 does not get
faster (it only filters on submission and status; both indexes serve it equally). I would not have added the index
for Q2 alone; it is justified by Q3 below. It replaces the old index, so the index count does not grow (the new one is 46 MB).

**Q3 is the only query that was slow, and the composite index helped it, but not the way I intended.**
BEFORE: `TABLE ACCESS FULL FIELD`, 28,192 buffers, 0.34-0.46 s server time. With the composite index in place the
optimizer chose `INDEX SKIP SCAN IX_FIELD_SUB_ENTITY_NAME` (33,892 buffers, 0.17-0.21 s server time, 320 -> 166 ms
per call as fetched by the client). A skip scan walks the index once per distinct leading value (here 50,000
submissions), so it is a poor plan that happens to beat a full scan of this wide table; it would degrade as
submissions grow. The dedicated index `ix_field_fact(entity_key, field_name, status)` did **not** help on its own:
with it present the optimizer still chose the skip scan (see the plan for stage FIELD_FACT_INDEX), and the per-call
time moved from 166 to 132 ms, which I cannot separate from noise. Forced with a hint it is the best plan I saw:

```
SELECT /*+ INDEX(field ix_field_fact) */ ...      (forced, from 05_tuning_output.txt)
| 1 | TABLE ACCESS BY INDEX ROWID BATCHED | FIELD         | 11510 | 47500 | 00:00:00.11 | 27900 |
|*2 |  INDEX RANGE SCAN                   | IX_FIELD_FACT | 11510 | 47500 | 00:00:00.01 |   350 |
Q3 forced to ix_field_fact: 3 calls total 267 ms   avg 89.1 ms/call
```

That is 320 -> 89 ms (3.6x), against 133 ms for the plan the optimizer picks on its own. The optimizer does not
choose it because its estimate is 11,510 rows against 47,500 actual (no histogram on `field_name`/`entity_key`,
and `status` is correlated with them), which makes the index look 2,781 cost units against the skip scan's. I did not
try histograms or extended statistics, and I did not try a hint in the app (the app's queries are SQLAlchemy on
PostgreSQL; a hint would be Oracle-only). The script therefore drops `ix_field_fact` at the end: unused by the
optimizer, it would only cost writes and 20 MB.

**A caveat for Q3:** it returns 47,500 rows including a CLOB column, so part of every call is moving rows to the
client (I did not measure that split). The fix turned out to be in the app, not the database: see "Q3 at the query level" below.

**Q4a (latest rule row): the change that did what the theory says.** `rule_result(submission_id, id)` turns
`SORT ORDER BY STOPKEY` over 10 rows into `INDEX RANGE SCAN DESCENDING` with a stop key (Q4a plan: 6 operations ->
4; buffers 4 -> 4; E-Rows 10 -> 2). Time 0.047-0.063 -> 0.039 ms, within noise. For Q4c the same index lets
`SELECT MAX(id)` use `INDEX RANGE SCAN (MIN/MAX)` (visible in the final plan, `FIRST ROW`, 3 buffers instead of a 10-row
scan). At 10 rows per submission none of this matters in practice; I did not test larger per-submission row counts.

## Net result (of the index-level stage; Q3 and the composite index are superseded, see the next section)

- Worth having: `field(submission_id, entity_key, field_name)` (Q2 and Q3, replaces the single-column index) and
  `rule_result(submission_id, id)` (Q4a, Q4c, replaces the single-column index).
- Not worth having: `field(entity_key, field_name, status)`, unless Q3 is hinted or its row estimate is fixed. It
  is dropped by the script.
- Statistics: no plan change here, but without them the optimizer sampled every parse. Gather them after bulk loads.
- Unverified: how any of this behaves on a real 19c instance, or with other submission sizes. The app's own SQLAlchemy
  queries were not what ran here (see the verified / not verified lists at the end of the page-query sections).

## Q3 at the query level (`06_q3_options.sql`, `06_bench.sql`, `06_bench_b.sql`, `06_plans.sql`)

The index page needed one company name per submission and loaded all 50,000 submissions plus Q3 (47,500 rows) to draw
them. Two ways to remove that, measured on the same 50,000-submission data (output: `06_q3_options_output.txt`,
`06_plans_output.txt`):

- **A, paginate.** 50 submissions per page (`ORDER BY id DESC OFFSET .. FETCH FIRST 50 ROWS ONLY`; SQLAlchemy
  `.offset().limit()` renders `LIMIT/OFFSET` on PostgreSQL and `OFFSET .. FETCH FIRST` on Oracle). Company names come from
  one `IN (<the 50 ids>)` query, and one `COUNT(*)` gives the "N received" header.
- **B, store the company name on `submission`.** A scratch `company_name` column filled by one `UPDATE` (0.9 s for 50,000
  rows), dropped again at the end of the script. The page would still read all 50,000 submission rows, so B only removes Q3.

Server-side time and buffer gets per page, measured in a PL/SQL loop (warm cache, all rows fetched; A: 200 calls,
baseline and B: 3 calls). "composite" = `ix_field_sub_entity_name` on `field`, "original" = `ix_field_submission_id`:

| | field index | ms per page | buffers per page | rows read |
|---|---|---|---|---|
| Baseline: all submissions + Q3 | composite | 65.6 + 315.9 = 381 | 3,607 + 196,920 | 50,000 + 47,500 |
| Baseline: all submissions + Q3 | original | 71.4 + 428.0 = 499 | 3,607 + 75,597 | 50,000 + 47,500 |
| B: company name on the row | original | 82.3 | 3,607 | 50,000 |
| A: page 1 (A1 + A2 + A3) | composite | 1.32 | 329 | 50 |
| A: page 1 (A1 + A2 + A3) | original | 1.92 | 321 | 50 |
| A: page 500 (offset 24,950) | original | 16.2 | 1,642 | 50 |

A's parts on the original index: A1 (the page) 0.149 ms / 6 buffers, A2 (names for 50 ids) 0.609 ms / 206 buffers,
A3 (`COUNT(*)`) 0.870 ms / 109 buffers. Actual plans (`06_plans_output.txt`): A1 `INDEX FULL SCAN DESCENDING` on the
primary key with a stop key, 12 buffers; A2 `INLIST ITERATOR` over `INDEX RANGE SCAN IX_FIELD_SUBMISSION_ID`, 77 buffers;
A3 `INDEX FAST FULL SCAN` of the primary key, 109 buffers.

What these numbers say:

- A is faster than B and than the baseline: about 1.3-1.9 ms against 82 ms (B) and 381-499 ms (baseline) per page. That is
  roughly 43x faster than B and 200-290x faster than the baseline, server side only.
- B removes Q3's cost but not the cost of reading 50,000 submission rows, and it adds a column that every place that writes,
  supersedes or overrides a `business_name` has to keep in sync, plus a migration on PostgreSQL (both reasoned from the
  code, not measured). A needs neither.
- A's cost grows with the page number because of `OFFSET` (page 500 is 16 ms, 1,642 buffers, mostly walking the primary key).
  Still far below the baseline. Keyset paging (`WHERE id < :last_id`) would avoid the offset walk; I did not try it.
- The buffer counts for baseline Q3 here are larger than the 28,192-33,892 in the stages above because this loop fetches the
  CLOB into a PL/SQL variable and counts LOB reads. Use them for the comparison within this table, not against the earlier
  ones. The plan for the baseline Q3 with the original index was not captured in this run.

Implemented: option A, in `app/web/main.py` (`index`, `INDEX_PAGE_SIZE = 50`) and `app/web/templates/index.html`. The company
names and the open-conflict counts are looked up only for the ids on the page. `tests/test_index_page.py` covers the page
size, the header count, a superseded name staying hidden, older submissions on later pages, and out-of-range page numbers.

**Dropped:** the composite `(submission_id, entity_key, field_name)`. Q3 (the only reason for it) is no longer issued, and
no other query needs it: Q1 and Q2 use `INDEX RANGE SCAN IX_FIELD_SUBMISSION_ID` at 3-4 buffers
(`06_final_measure_output.txt`); their per-call times there (Q1 0.105 ms, Q2 0.054 ms) against the composite stage (0.092
and 0.038 ms) differ by at most 0.016 ms, which is inside the noise of this container. A2 is 0.26 ms slower per page
without it (0.609 against 0.349 ms). `field` now has the primary key, `ix_field_submission_id` and
`ix_field_overrides_field_id`; `01_schema.sql` never contained the composite. `05_tuning.sql` still creates it for its
FIELD_COMPOSITE stage (that is the record of the earlier measurement), so run `06_q3_options.sql` after it to get back to
the final state.

### The paginated page query run on Oracle (`06_page_check.sql`, output in `06_page_check_output.txt`)

The statements are the ones SQLAlchemy's Oracle dialect renders for `index` (`literal_binds`), run in `sqlplus` against the
50,000 tuning submissions plus 23 scratch ones (deleted afterwards) so the last page is a short one: 50,023 rows, 1,001 pages.
Two columns are renamed from the ORM text because the Oracle schema had to avoid reserved words: `field.name` is
`field_name` and `field.value` is `field_value`. So the app's ORM cannot run unchanged against this schema; the
statements here are the generated SQL with those two names substituted. The IN list holds the ids of the page being drawn.

| Page | Page query rows | Company-name rows | Open-conflict rows | Elapsed as reported by sqlplus (page / names) |
|---|---|---|---|---|
| 1 (offset 0) | 50 | 25 | 0 | 0.01 s / 0.01 s |
| 501 (offset 25,000) | 50 | 47 | 0 | 0.07 s / 0.01 s |
| 1001 (offset 50,000), last | 23 | 22 | 0 | 0.08 s / 0.00 s |

- The header count query returned 50,023, an independent `COUNT(*)` returned 50,023, so "page X of 1001" is right
  (`CEIL(50023 / 50)`), and the last page holds 23 = 50,023 - 1,000 x 50, as returned.
- Page 1 has only 25 names because the 23 newest rows are the scratch submissions, which have no fields; the other
  rows are 27 tuning submissions, and the 2 missing names are consistent with superseded `business_name` rows (about 5% are). I did not recount them.
- The timings are sqlplus's own elapsed time including printing the rows, not buffer-level measurements.
- There were no `conflict` rows in this data at that point, so that statement returned nothing in this table; the next section checks its result.

### Open-conflict count

Eight scratch `conflict` rows were inserted on the 50,000-submission data (all rolled back; 0 left afterwards), then the
page's statement was run as SQLAlchemy's Oracle dialect renders it (`SELECT conflict.submission_id, count(*) ... WHERE
conflict.submission_id IN (<ids of the page>) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id`; no column
renames were needed). `06_conflict_check.sql`, `06_conflict_check_output.txt`:

| Page | Submissions with conflict rows | Expected | Returned |
|---|---|---|---|
| 1 | newest: 2 OPEN + 1 RESOLVED; 6th: 1 OPEN; 11th: 1 RESOLVED only | 2 rows: (newest, 2), (6th, 1) | the same 2 rows, PASS |
| 2 | newest on that page: 3 OPEN | 1 row: (id, 3) | the same row, PASS |

The page-2 conflicts do not appear in the page-1 result, and RESOLVED rows are not counted.

On SQLite, through the real route, `tests/test_index_page.py` seeds the same kind of case (a submission with 2 OPEN + 1 RESOLVED,
one with 1 OPEN, one with only RESOLVED, and one on page 2 with 3 OPEN) and checks the "N open conflicts" text per submission on
pages 1 and 2, including the singular and plural wording. That test checks the counts shown, which cannot tell a query
that ignores the page's ids from one that uses them. A second test
(`test_conflict_query_is_limited_to_the_ids_on_the_page`) records the statement the route sends: it must contain
`IN (...)` with exactly the 50 ids on the page, while conflicts exist on a submission off the page (5 open, against 2 on a
submission on the page). I proved it can fail: with the `submission_id IN` filter removed it failed ("the conflict query is
not filtered by submission ids"); with the ids cut to every second one, both conflict tests failed; code restored after each.

Not covered here: the Oracle result went through sqlplus, not through the app's template.

### Page ordering is deterministic

The page query orders by `submission.id DESC` only. `id` is the primary key, so it is already unique and is its own
tie-breaker; I changed no code. Checks that ran:

- `tests/test_index_page.py::test_walking_every_page_shows_each_submission_exactly_once` (SQLite): 167 submissions with the same
  `received_at`, sender, subject and status, every page fetched through the real route, no id twice, none missing, newest
  first. To check the test can fail, I temporarily ordered by `received_at` (not unique) instead: it failed, and I restored
  the code.
- `06_page_walk.sql` (Oracle, `06_page_walk_output.txt`): all 1,001 pages of the OFFSET/FETCH statement over 50,023
  submissions (23 scratch ones identical in sender, subject, status and `received_at`): 50,023 rows returned, 50,023
  distinct ids, 0 duplicates, 0 missing, 0 out of order. 5.5 s for the walk including the 1,001 statements.
  This is an Oracle script, not the pytest test: the test cannot run against this Oracle schema because the ORM's
  `field.name`/`field.value` columns are `field_name`/`field_value` there, and there is no Oracle driver in the app's environment.

**Verified (run):**
- the delete test with and without the foreign-key index (`05_delete_test.sql`, and `05_load.sql` with the constraint enabled);
- the paginated page queries on the Oracle container: pages 1, 501 and 1001, header count 50,023 (`06_page_check.sql`);
- an Oracle walk of all 1,001 pages: 0 duplicates, 0 missing, 0 out of order (`06_page_walk.sql`);
- the SQLite page-walk test, through the real route;
- `oracle/03_smoke_test.sql`: 53 passed, 0 failed (re-run after each commit);
- the open-conflict count: on SQLite through the real route (`test_open_conflict_counts_are_per_submission_and_only_for_the_page`) and on the Oracle container (`06_conflict_check.sql`), see below;
- the Python tests: 125 passed (SQLite);
- `CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_field_overrides_field_id ...` on a real PostgreSQL 18.6 server, run twice, on an old-schema database (empty tables);
- the page's SQLAlchemy statements compile, with no hints, to `LIMIT/OFFSET` on the PostgreSQL dialect and `OFFSET .. FETCH FIRST` on the Oracle dialect;
- all timings and buffer counts in the tables above, on Oracle Free 23ai in Docker.

**Not verified:**
- a real 19c instance;
- the page query through SQLAlchemy on a live PostgreSQL or Oracle (the Oracle statements were the generated SQL run by hand in sqlplus, with `field.name`/`field.value` renamed to `field_name`/`field_value`);
- HTML rendering and network time (the Oracle measurements stop at the database);
- behaviour with other data shapes.

**PostgreSQL foreign-key index.** `app/db.py` now declares `ix_field_overrides_field_id` on `field.overrides_field_id`, so new
databases get it from `create_all`. The app has no migration mechanism (`init_db` is `Base.metadata.create_all`, which
does not add indexes to existing tables), so for an existing database run by hand:

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_field_overrides_field_id ON field (overrides_field_id);
```

(`CONCURRENTLY` cannot run inside a transaction block.) Run on a throwaway PostgreSQL 18.6 container (since removed):
the tables were created with `init_db()` from the code at commit 1d493f5, before the index existed (`field` then had only
`field_pkey` and `ix_field_submission_id`); the statement was then sent as its own `psql -c` (no transaction block)
twice. First run: `CREATE INDEX`. Second run: `NOTICE: relation "ix_field_overrides_field_id" already exists, skipping`.
Afterwards `pg_index.indisvalid` was true for all three indexes on `field`, including the new one. The tables were empty,
so this shows the statement is valid and repeatable, not how long it takes on a large table.

## Deleting `field` rows: the unindexed self-referencing FK (isolated)

`field.overrides_field_id` is a self-referencing foreign key. Earlier the 1,000,000-row reset delete with the
constraint enabled ran over an hour without finishing; I suspected the missing index but had not tested it.
`05_delete_test.sql` now isolates it: a 50,000-row sample of the real `field` table is copied to a scratch table with
the same primary key and the same self-referencing FK, and `DELETE FROM` the whole sample is timed with the
constraint enabled, with and without an index on `overrides_field_id`. The same 50,000 rows are reloaded for each run.
Each pair was run twice (full output: `05_delete_test_output.txt`).

| Run | Rows deleted | Elapsed | Logical reads | Table scans during the delete |
|---|---|---|---|---|
| A: FK, no index | 50,000 | 247.5 s | 69,911,447 | 50,000 (short scans) |
| B: FK, index on `overrides_field_id` | 50,000 | 1.12 s | 211,449 | 0 |
| A again | 50,000 | 235.9 s | 69,911,220 | 50,000 |
| B again | 50,000 | 1.36 s | 211,214 | 0 |

Yes, the index explains it. Without it, every deleted row triggers one scan of the table to look for child rows
(50,000 rows deleted = 50,000 scans, about 1,400 buffers each). With it, that lookup is an index probe, and block
changes (undo/redo) are identical in both runs (about 208,000), so the difference is all lookup cost. The cost grows
with rows deleted times table size, which is why the 1M-row delete over a 1M-row table never finished. I did not
re-run that original, unindexed 1M-row delete to the end, so the "hours" figure for it is not extrapolated here.

Change made: `ix_field_overrides_field_id` is in `01_schema.sql`, and `05_load.sql` no longer disables the
constraint. Verified by running `05_load.sql` as written with the constraint enabled on the full data: the reset
delete of 500,000 `rule_result`, 1,000,000 `field` and 50,000 `submission` rows took 54.5 s, 136.8 s (2 min 17 s) and
23.2 s, and the reload then ran to completion (`05_load_output.txt`).

Scope of the test: the scratch table has the same columns and constraints as `field` but not its other indexes, and a
50,000-row table is much smaller than the real one, so the absolute seconds belong to this sample.
