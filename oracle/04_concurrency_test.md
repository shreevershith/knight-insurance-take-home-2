# 04 Concurrency test: two sessions, `claim_next_job`

Run against Oracle Free (`container-registry.oracle.com/database/free`), service `FREEPDB1`, user `insurance`,
after `01_schema.sql`, `02_insurance_pkg.sql` and `03_smoke_test.sql`. Each `sqlplus` below is a separate
database session (a separate `docker exec`).

## Commands

Saved as `conc.sh` and run with `bash conc.sh` (Git Bash on Windows; `MSYS_NO_PATHCONV=1` set so `/tmp` paths are not rewritten).
`claim` runs one `claim_next_job` call in its own session; `setup` inserts a submission and two QUEUED jobs.

```bash
CONN=insurance/Insurance_Pw1@//localhost:1521/FREEPDB1
sq() { docker exec -i oracle-free sqlplus -s $CONN; }
claim() { sq <<EOF
SET SERVEROUTPUT ON
DECLARE j NUMBER; s NUMBER; k VARCHAR2(20); a NUMBER;
BEGIN
  insurance_pkg.claim_next_job('$1', j, s, k, a);
  DBMS_OUTPUT.PUT_LINE('$1 claim -> job ' || NVL(TO_CHAR(j), 'none') || ' attempt ' || NVL(TO_CHAR(a), '-'));
END;
/
EOF
}
setup() { sq <<'EOF'
SET SERVEROUTPUT ON
DECLARE v_sub NUMBER; v_a NUMBER; v_b NUMBER;
BEGIN
  INSERT INTO submission (sender, subject, status) VALUES ('conc@test', 'concurrency test', 'PROCESSING') RETURNING id INTO v_sub;
  v_a := insurance_pkg.enqueue_job(v_sub);
  v_b := insurance_pkg.enqueue_job(v_sub);
  DBMS_OUTPUT.PUT_LINE('submission=' || v_sub || ' job_a=' || v_a || ' job_b=' || v_b);
END;
/
EOF
}
echo "### Test A: two sessions claim at the same moment, two queued jobs"
setup
( claim sessionA > /tmp/a.out 2>&1 & ); claim sessionB > /tmp/b.out 2>&1; sleep 3; cat /tmp/a.out /tmp/b.out | grep claim

echo; echo "### Test B: session 1 holds an uncommitted lock on job A; session 2 must skip it"
setup
( sq <<'EOF' > /tmp/s1.out 2>&1 &
SET SERVEROUTPUT ON
DECLARE v_id NUMBER;
BEGIN
  SELECT id INTO v_id FROM job WHERE status = 'QUEUED' AND id = (SELECT MIN(id) FROM job WHERE status = 'QUEUED') FOR UPDATE;
  DBMS_OUTPUT.PUT_LINE('session 1 locked job ' || v_id || ' (no commit)');
  DBMS_SESSION.SLEEP(20);
  ROLLBACK;
  DBMS_OUTPUT.PUT_LINE('session 1 rolled back, lock released');
END;
/
EOF
)
sleep 6
claim session2; claim session2
sleep 18; cat /tmp/s1.out | grep session
claim session2
sq <<'EOF'
SET LINESIZE 120
COL worker FORMAT A10
SELECT id, status, worker, attempts FROM job WHERE submission_id = (SELECT MAX(id) FROM submission) ORDER BY id;
EOF
```

## Output (real, as printed)

```text
### Test A: two sessions claim at the same moment, two queued jobs
submission=3 job_a=6 job_b=7

PL/SQL procedure successfully completed.

sessionA claim -> job 6 attempt 1
sessionB claim -> job 7 attempt 1

### Test B: session 1 holds an uncommitted lock on job A; session 2 must skip it
submission=4 job_a=8 job_b=9

PL/SQL procedure successfully completed.

session2 claim -> job 9 attempt 1

PL/SQL procedure successfully completed.

session2 claim -> job none attempt -

PL/SQL procedure successfully completed.

session 1 locked job 8 (no commit)
session 1 rolled back, lock released
session2 claim -> job 8 attempt 1

PL/SQL procedure successfully completed.


	ID STATUS		WORKER	     ATTEMPTS
---------- -------------------- ---------- ----------
	 8 RUNNING		session2	    1
	 9 RUNNING		session2	    1
```

## What it shows

- **Test B is the one that proves `SKIP LOCKED`.** Session 1 holds an uncommitted row lock on job 8 (the older job).
  Session 2 claims job 9 instead of waiting, then finds nothing (job 8 is locked, job 9 is already RUNNING) and
  does not block. After session 1 rolls back, session 2 claims job 8. Both jobs end RUNNING, one attempt each.
- **Test A is weak evidence.** Both sessions got different jobs (6 and 7), but `claim_next_job` commits as soon as
  it claims, and starting two `docker exec sqlplus` processes takes long enough that the two calls probably did not
  overlap. Treat A as "sequential claims from two sessions do not collide", not as a race test.
- Not tested: a true race with many workers claiming in a tight loop.
- Job ids start at 6 because an earlier, aborted run of this script (a bad file path in session 1) left jobs 4 and 5;
  they were deleted afterwards and are not part of the output above.
- Design note found while writing the package: Oracle's `FOR UPDATE` locks every row the cursor selects at `OPEN`,
  not row by row as the first `FETCH` in PostgreSQL does under `LIMIT 1`. A single cursor over all ready jobs would
  let one worker lock the whole queue. `claim_next_job` therefore scans ready ids without a lock, then opens a
  per-id `FOR UPDATE SKIP LOCKED` cursor. This was reasoned from Oracle's documented behaviour; I did not run the
  single-cursor version to see it fail.
