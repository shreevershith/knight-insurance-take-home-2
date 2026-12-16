# Oracle port of the schema and job/review logic

A port of the 9-table schema in `app/db.py` and of the queue and review code in `app/jobs.py` and `app/review.py`
to Oracle Database 19c or later. **The application is unchanged and stays on PostgreSQL.** Nothing here is imported
by the app.

| File | What |
|---|---|
| `01_schema.sql` | 9 tables, indexes, foreign keys, and the append-only trigger on `audit_event` |
| `02_insurance_pkg.sql` | PL/SQL package `insurance_pkg` |
| `03_smoke_test.sql` | End-to-end check of the package; prints PASS/FAIL per check, removes its own rows |
| `04_concurrency_test.md` | Two-session claim test: exact commands and the output seen |
| `smoke_output.txt` | Output of the smoke test (53 checks) |
| `05_tuning.sql`, `05_load.sql`, `05_measure.sql`, `05_load_skipped.sql` | Index tuning experiment: loads 50,000 submissions (1M `field`, 500K `rule_result` rows), measures plans and timings in 5 stages |
| `05_tuning.md` | The results and what changed, with the real plans and timings |
| `05_tuning_output.txt` | Full console output of the tuning run |

## How to run

```bash
# 1. Oracle Free (the image is about 2 GB; first start takes a few minutes until the container is "healthy")
docker run -d --name oracle-free -p 1521:1521 -e ORACLE_PWD=<password> container-registry.oracle.com/database/free
docker inspect -f '{{.State.Health.Status}}' oracle-free      # wait for: healthy

# 2. A schema owner in the pluggable database (the scripts must not run as SYS)
docker exec -i oracle-free sqlplus -s sys/<password>@//localhost:1521/FREEPDB1 as sysdba <<'EOF'
CREATE USER insurance IDENTIFIED BY "<app-password>" QUOTA UNLIMITED ON USERS;
GRANT CREATE SESSION, CREATE TABLE, CREATE TRIGGER, CREATE PROCEDURE, CREATE SEQUENCE TO insurance;
EOF

# 3. The three scripts, in order (copied into the container; sqlplus is inside it)
docker cp oracle oracle-free:/tmp/oracle_sql
for f in 01_schema 02_insurance_pkg 03_smoke_test; do
  docker exec -w /tmp/oracle_sql oracle-free sqlplus -s insurance/<app-password>@//localhost:1521/FREEPDB1 @$f.sql
done
```

With a local SQLcl or SQL*Plus, run the same three files with `@01_schema.sql` etc. from the `oracle/` folder.
`01_schema.sql` is not re-runnable: drop the user (`DROP USER insurance CASCADE`) or the tables first.
On Windows Git Bash, set `MSYS_NO_PATHCONV=1` so `-w /tmp/...` is not rewritten.

## What I ran, and the result

Run on Windows 11, Docker Desktop (engine 29.7.2), image `container-registry.oracle.com/database/free:latest`,
database `FREEPDB1`, user `insurance`.

- `01_schema.sql`: ran clean on the first try.
- `02_insurance_pkg.sql`: first run failed to compile (package-private functions `utc_now` and `secs` are not
  allowed inside SQL statements). I inlined them; the second run compiled with no errors.
- `03_smoke_test.sql` (first version): first run failed to compile (CLOB columns compared with `=`; ORA-22848). I wrapped them in
  `TO_CHAR`. Second run: 41 passed. After `save_rule_results` and `supersede_fields` were added: **53 passed, 0 failed** (output in `smoke_output.txt`). It covers enqueue, claim, no
  double-claim, renew, DONE, retry with backoff then FAILED, lease takeover, give-up on an expired last-attempt
  lease, `override_field` (new human row, old rows SUPERSEDED and kept, conflict resolved, audit event, second
  override, refusal while PROCESSING, missing reason), `latest_rule_results`, and the append-only trigger
  (UPDATE and DELETE both rejected).
- `04_concurrency_test.md`: two separate sqlplus sessions. With one session holding an uncommitted lock on the
  older job, the other session claimed the next job without waiting, and claimed the first one after the lock was
  released. See that file for the output and its limits (the simultaneous-start case is weak evidence).

- `05_tuning.sql`: needs `GRANT SELECT_CATALOG_ROLE TO insurance` (as SYS). Several runs were needed: a first query-text bug hid the plans, an unordered load made the data unrealistically clustered, and a 1M-row delete with the self-FK enabled never finished (see `05_tuning.md`). The results in `05_tuning.md` come from the last, clean run.

Not done: the app was not pointed at Oracle, and nothing was tested on Oracle 19c itself, only on the Oracle Free
release that the `free` image currently serves. No load test.

## Package API

| Python | PL/SQL | Notes |
|---|---|---|
| `jobs.enqueue(sub, kind)` | `insurance_pkg.enqueue_job(sub, kind, max_attempts)` returns job id | commits; kind must be `run` or `analysis` (ORA-20010) |
| `jobs.claim_next(worker)` | `claim_next_job(worker, o_job_id, o_submission_id, o_kind, o_attempt)` | commits; `o_job_id` is NULL when nothing is ready |
| `jobs.renew(job, worker)` | `renew_lease(job, worker)` returns 1 or 0 | NUMBER, not BOOLEAN, so SQL and drivers can read it |
| `jobs.finish(job, worker)` | `finish_job(job, worker)` returns the new status | commits |
| `db.audit(...)` | `add_audit_event(...)` returns event id | no commit |
| `review.override_field(...)` | `override_field(field_id, value, reason, actor)` returns the new field id | no commit; ORA-20020 no reason, -20021 not found, -20022 PROCESSING |
| `db.latest_rule_results(...)` | `latest_rule_results(sub)` returns `SYS_REFCURSOR` | unordered, as in Python |
| `rules.engine` saving a run | `save_rule_results(sub, run_id, rules_version, rows)` returns rows inserted | `FORALL` insert of a `rule_result_tab`; no commit |
| `review._supersede_extracted(...)` | `supersede_fields(sub, entity_key, field_name, extra_ids, batch_size, o_ids, o_failed)` | `BULK COLLECT ... LIMIT` loop, then `FORALL ... SAVE EXCEPTIONS`; a failing row is counted in `o_failed`, the others still update; `override_field` calls it. `o_ids` is a `SYS.ODCINUMBERLIST` (at most 32,767 ids) |

Not ported from `override_field`: the call to `evaluate()` (the rules engine) and `_analysis_out_of_date()` (it
builds its text from `app/web/labels.py`). Both stay in Python.

## PostgreSQL to Oracle differences

| Topic | PostgreSQL (SQLAlchemy) | Oracle here |
|---|---|---|
| Integer ids | `SERIAL` / identity | `NUMBER GENERATED BY DEFAULT AS IDENTITY` |
| Strings | `VARCHAR(n)` (characters) | `VARCHAR2(n CHAR)` (the default would be bytes) |
| Unbounded text | `TEXT` | `CLOB` (no `=`/`LIKE` against a literal in SQL without `TO_CHAR` or `DBMS_LOB`; not usable in `ORDER BY`/`GROUP BY`) |
| Empty string | `''` is a value | `''` is NULL, so the columns the models default to `''` are nullable; `NOT NULL` on them would reject `''` |
| Booleans | `BOOLEAN` | `NUMBER(1)` with `CHECK (x IN (0, 1))` |
| Floats | `DOUBLE PRECISION` | `BINARY_DOUBLE` |
| Datetimes | `TIMESTAMPTZ` | `TIMESTAMP WITH TIME ZONE`, default `SYSTIMESTAMP AT TIME ZONE 'UTC'` |
| JSON | `JSON` | `CLOB` with `CHECK (col IS JSON)`; `JSON_MERGEPATCH`, `JSON_OBJECT`, `JSON_VALUE` replace the Python-side dict edits |
| Reserved words | `size`, `level`, `values`, `at`, `before`, `after`, `name`, `value`, `error` usable as column names | `document.size`->`size_bytes`, `job_log.level`->`log_level`, `conflict.values`->`conflict_values`, `field.name`->`field_name`, `field.value`->`field_value`, `error`->`error_text`, `audit_event.at`->`event_at`, `before`/`after`->`before_json`/`after_json`, `job_log.at`->`logged_at` |
| Cascade | ORM `cascade="all, delete-orphan"` | `ON DELETE CASCADE` on `document.submission_id` and `page.document_id` only (the two relationships that have it) |
| FK indexes | none automatic | none automatic either; only the `index=True` columns from the models are indexed |
| Queue claim | `SELECT ... ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED` | `FOR UPDATE` locks all selected rows when the cursor opens, so: unlocked scan of ready ids, then a one-row `FOR UPDATE SKIP LOCKED` cursor per candidate, with the readiness test repeated |
| Append-only audit | convention in the app | `BEFORE UPDATE OR DELETE` trigger raises ORA-20001 (for the test cleanup the owner disables it briefly) |
| Transactions | caller's Session commits | the queue procedures commit themselves (like the Python functions that open their own session); the review procedures leave the commit to the caller |
| Time arithmetic | `now + timedelta(...)` | `ts + NUMTODSINTERVAL(n, 'SECOND')` |
| `str.strip()` | strips all whitespace | `TRIM` strips spaces only; a value that trims to empty becomes NULL |
| Errors | Python exceptions (`ReviewError`) | `RAISE_APPLICATION_ERROR` codes -20010, -20020, -20021, -20022 |
