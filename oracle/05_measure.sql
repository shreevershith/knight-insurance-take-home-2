-- Helper for 05_tuning.sql: measure the app's hot queries in the current state of the database.
-- Usage: @05_measure.sql <stage label>
-- For each query: EXPLAIN PLAN, then a real run with GATHER_PLAN_STATISTICS and DBMS_XPLAN.DISPLAY_CURSOR
-- (ALLSTATS LAST: actual rows, buffers, time) of the SECOND execution (DISPLAY_CURSOR failed with ORA-01403 on
-- the first execution of some freshly parsed statements), then an elapsed-time loop of repeated calls.
SET DEFINE ON
SET VERIFY OFF
SET FEEDBACK OFF
SET PAGESIZE 200
SET LINESIZE 220
SET LONG 100
SET ARRAYSIZE 500
-- serveroutput stays OFF while plans are captured: with it on, SQL*Plus calls DBMS_OUTPUT.GET_LINES after every
-- statement and DISPLAY_CURSOR(NULL, NULL, ...) would show that call instead of the query
SET SERVEROUTPUT OFF

PROMPT
PROMPT ################################################################################
PROMPT # STAGE: &1
PROMPT ################################################################################

-- (SQL*Plus does not substitute a line that starts with &, so each define holds the text after SELECT /*+ ... */)
-- A comment with the stage and the time makes every stage's statements new cursors, so DISPLAY_CURSOR reads
-- one child per statement (it failed with ORA-01403 when several children of the same text existed).
COLUMN tag NEW_VALUE tag NOPRINT
SELECT TO_CHAR(SYSTIMESTAMP, 'HH24MISSFF3') AS tag FROM dual;

-- The statements, as the app issues them (app/web/main.py, app/review.py, app/db.py), with bind variables.
DEFINE q1  = "* FROM field WHERE submission_id = :s AND status <> 'REPLACED'"
DEFINE q2  = "* FROM field WHERE submission_id = :s AND entity_key = :k AND field_name = :n AND method = 'human' AND status = 'OK'"
DEFINE q3  = "submission_id, field_value FROM field WHERE entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK'"
DEFINE q4a = "* FROM rule_result WHERE submission_id = :s ORDER BY id DESC FETCH FIRST 1 ROW ONLY"
DEFINE q4b = "* FROM rule_result WHERE submission_id = :s AND run_id = :r"
DEFINE q4c = "r.* FROM rule_result r WHERE r.submission_id = :s AND r.run_id = (SELECT l.run_id FROM rule_result l WHERE l.id = (SELECT MAX(m.id) FROM rule_result m WHERE m.submission_id = :s))"

VARIABLE s NUMBER
VARIABLE k VARCHAR2(200)
VARIABLE n VARCHAR2(100)
VARIABLE r VARCHAR2(40)
BEGIN
    -- a submission in the middle of the loaded range; its latest rules run is 'run-<id>-2'
    SELECT TRUNC((MIN(id) + MAX(id)) / 2) INTO :s FROM submission WHERE sender LIKE '%@tuning.test';
    :k := 'applicant';
    :n := 'business_name';
    :r := 'run-' || :s || '-2';
END;
/

PROMPT
PROMPT ===== Q1  fields of one submission (review page, app/web/main.py:298)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q1
EXPLAIN PLAN SET STATEMENT_ID = 'Q1' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q1;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q1', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q1;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q1;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Q2  one fact of one submission (human_field / _supersede_extracted, app/review.py:29)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q2
EXPLAIN PLAN SET STATEMENT_ID = 'Q2' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q2;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q2', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q2;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q2;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Q3  company name of every submission (index page, app/web/main.py:186)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q3
EXPLAIN PLAN SET STATEMENT_ID = 'Q3' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q3;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q3', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q3;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q3;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Q4a  latest rule result row (db.latest_rule_results, app/db.py:195)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4a
EXPLAIN PLAN SET STATEMENT_ID = 'Q4A' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4a;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q4A', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4a;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4a;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Q4b  rows of that run (db.latest_rule_results, app/db.py:199)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4b
EXPLAIN PLAN SET STATEMENT_ID = 'Q4B' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4b;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q4B', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4b;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4b;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Q4c  the same in one statement (insurance_pkg.latest_rule_results)
PROMPT SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4c
EXPLAIN PLAN SET STATEMENT_ID = 'Q4C' FOR SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4c;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q4C', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4c;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4c;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT
PROMPT ===== Elapsed time (warm cache, random submission per call, all rows fetched)
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
    v_min NUMBER;
    v_max NUMBER;
    v_s   NUMBER;
    v_r   VARCHAR2(40);

    TYPE t_field IS TABLE OF field%ROWTYPE;
    TYPE t_rule  IS TABLE OF rule_result%ROWTYPE;
    TYPE t_num   IS TABLE OF NUMBER;
    TYPE t_clob  IS TABLE OF CLOB;
    v_fields t_field;
    v_rules  t_rule;
    v_nums   t_num;
    v_clobs  t_clob;

    PROCEDURE bench(p_label IN VARCHAR2, p_sql IN VARCHAR2, p_iters IN PLS_INTEGER) IS
        c       SYS_REFCURSOR;
        v_start TIMESTAMP;
        v_ms    NUMBER;
        v_rows  PLS_INTEGER := 0;
        v_total PLS_INTEGER;
        v_sql   VARCHAR2(4000) := REPLACE(p_sql, '/*+ GATHER_PLAN_STATISTICS */ ');
    BEGIN
        FOR i IN 0 .. p_iters LOOP          -- iteration 0 is a warm-up and is not timed
            IF i = 1 THEN v_start := SYSTIMESTAMP; v_rows := 0; END IF;
            v_s := TRUNC(DBMS_RANDOM.VALUE(v_min, v_max + 1));
            v_r := 'run-' || v_s || '-2';
            CASE p_label
                WHEN 'Q1'  THEN OPEN c FOR v_sql USING v_s;
                WHEN 'Q2'  THEN OPEN c FOR v_sql USING v_s, 'applicant', 'business_name';
                WHEN 'Q3'  THEN OPEN c FOR v_sql;
                WHEN 'Q4a' THEN OPEN c FOR v_sql USING v_s;
                WHEN 'Q4b' THEN OPEN c FOR v_sql USING v_s, v_r;
                WHEN 'Q4c' THEN OPEN c FOR v_sql USING v_s, v_s;
            END CASE;
            LOOP
                IF p_label IN ('Q1', 'Q2') THEN
                    FETCH c BULK COLLECT INTO v_fields LIMIT 5000; v_total := v_fields.COUNT;
                ELSIF p_label = 'Q3' THEN
                    FETCH c BULK COLLECT INTO v_nums, v_clobs LIMIT 5000; v_total := v_nums.COUNT;
                ELSE
                    FETCH c BULK COLLECT INTO v_rules LIMIT 5000; v_total := v_rules.COUNT;
                END IF;
                v_rows := v_rows + v_total;
                EXIT WHEN v_total = 0;
            END LOOP;
            CLOSE c;
        END LOOP;
        v_ms := EXTRACT(SECOND FROM (SYSTIMESTAMP - v_start)) * 1000
              + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_start)) * 60000;
        DBMS_OUTPUT.PUT_LINE(RPAD(p_label, 5) || LPAD(p_iters, 5) || ' calls  total ' || LPAD(ROUND(v_ms), 7)
                             || ' ms   avg ' || LPAD(TO_CHAR(ROUND(v_ms / p_iters, 3), 'FM9990.000'), 9)
                             || ' ms/call   rows/call ' || ROUND(v_rows / p_iters, 1));
    END bench;
BEGIN
    SELECT MIN(id), MAX(id) INTO v_min, v_max FROM submission WHERE sender LIKE '%@tuning.test';
    bench('Q1',  q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q1]',  300);
    bench('Q2',  q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q2]',  300);
    bench('Q3',  q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q3]',  3);
    bench('Q4a', q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4a]', 300);
    bench('Q4b', q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4b]', 300);
    bench('Q4c', q'[SELECT /*+ GATHER_PLAN_STATISTICS */ /* &1 &tag */ &q4c]', 300);
END;
/
SET SERVEROUTPUT OFF
SET FEEDBACK ON
