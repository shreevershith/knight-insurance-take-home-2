# Oracle port, foreign-key index, paginated index page

## What changed

Adds an `oracle/` folder: a 19c+-style port of the 9-table schema with the job-queue and review logic as a PL/SQL
package, including two new procedures, `save_rule_results` (one `FORALL` insert) and `supersede_fields`
(`BULK COLLECT ... LIMIT`, then `FORALL ... SAVE EXCEPTIONS`). Adds an index on `field.overrides_field_id`
(`ix_field_overrides_field_id`) to the Oracle schema and to the PostgreSQL/SQLite model in `app/db.py`. Changes the index
page (`app/web/main.py`, `index.html`) to show 50 submissions per page, ordered by submission id descending
(`/?page=N`), looking up company names and open-conflict counts only for the submissions on the page. Adds
`tests/test_index_page.py`.

**For the deployer:** `init_db()` is `create_all`, which does not add indexes to existing tables and the app has no
migration tool. Existing PostgreSQL databases need, run by hand outside a transaction:

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_field_overrides_field_id ON field (overrides_field_id);
```

## Verified (run, with numbers)

Oracle checks ran on Oracle Free 23ai in Docker (`FREEPDB1`). Details, plans and raw outputs: `oracle/05_tuning.md` and the
`oracle/*_output.txt` files.

- **Oracle smoke test** (`oracle/03_smoke_test.sql`): 53 passed, 0 failed, re-run after every commit.
- **Python tests** (SQLite): 125 passed.
- **Slow delete.** Deleting a 50,000-row sample of `field` with the self-referencing foreign key enabled: **247.5 s and
  235.9 s without** the index (about 69.9M logical reads, 50,000 table scans) against **1.12 s and 1.36 s with** it
  (about 211k reads, 0 scans). `05_load.sql` as written, with the constraint enabled, then deleted 1,000,000 `field` rows
  in 136.8 s and reloaded the data.
- **Paginated page query on the Oracle container** (generated SQL, run by hand in sqlplus): 50,023 rows, count query
  50,023, 1,001 pages; page 1 returned 50 rows, page 501 returned 50, page 1001 (last) returned 23.
- **Oracle walk of all 1,001 pages:** 50,023 rows returned, 50,023 distinct ids, 0 duplicates, 0 missing, 0 out of order.
- **SQLite walk of every page through the real route**, with identical sort-relevant values: no duplicates, none missing. The test fails if the order is
  changed to a non-unique column (checked). The order is `id DESC`, the primary key, so it was already unique.
- **PostgreSQL index statement** on a real PostgreSQL 18.6 container, tables created by the pre-index code: ran
  twice, `CREATE INDEX` then `already exists, skipping`; all three indexes on `field` valid afterwards. The tables
  were empty.
- **Open-conflict counts:** on Oracle (8 scratch conflict rows, rolled back) page 1 returned `(newest, 2)` and `(6th, 1)`,
  page 2 returned `(newest on that page, 3)`, as expected; on SQLite through the route the counts and singular/plural
  wording are right, and a second test checks that the conflict statement carries exactly the page's 50 ids (it fails
  when the `IN` filter is removed or the ids are wrong; checked, code restored).
- **Server-side time for the index page** (Oracle, warm cache, 50,000 submissions): about 381-499 ms before (all
  submissions plus company names for all) against about 1.3-1.9 ms for a page now; page 500 (offset 24,950) 16 ms.
  Storing the company name on `submission` instead measured 82 ms and was not chosen.

## Not verified

- A real **19c** instance. Everything Oracle ran on Oracle Free 23ai.
- The **page query through SQLAlchemy** on a live PostgreSQL or Oracle. On Oracle the generated SQL was run by hand with
  `field.name`/`field.value` renamed `field_name`/`field_value` (reserved words), so the ORM cannot run unchanged against
  the Oracle schema. On PostgreSQL the statements were only compiled; the route ran on SQLite.
- **HTML rendering and network time**: the Oracle measurements stop at the database.
- `CREATE INDEX CONCURRENTLY` duration on a large PostgreSQL table (the test tables were empty).
- Concurrency (`oracle/04_concurrency_test.md`): the two-session test showing `SKIP LOCKED` skipping a locked job ran;
  the plain "two sessions claim" test is weak evidence.
- Behaviour with other data shapes than the 20 field and 10 rule rows per submission used in the tuning data.
