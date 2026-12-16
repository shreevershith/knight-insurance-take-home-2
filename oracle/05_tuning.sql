-- Index tuning experiment on the Oracle port. Run after 01_schema.sql and 02_insurance_pkg.sql, as the schema
-- owner, which needs SELECT_CATALOG_ROLE (DBMS_XPLAN.DISPLAY_CURSOR reads V$SQL):
--     GRANT SELECT_CATALOG_ROLE TO insurance;      (as SYS)
-- Usage (from the oracle/ folder):  sqlplus insurance/<pw>@//localhost:1521/FREEPDB1 @05_tuning.sql
-- Output goes to the console; redirect it to a file. Takes several minutes (loads ~1.5 million rows).
--
-- Stages, each measured with 05_measure.sql:
--   BEFORE                     as loaded: the indexes the models define, no optimizer statistics
--   STATS_ONLY                 DBMS_STATS only, no index change
--   FIELD_COMPOSITE            field(submission_id, entity_key, field_name) replaces ix_field_submission_id
--   FIELD_FACT_INDEX           + field(entity_key, field_name, status)
--   RULE_RESULT_COMPOSITE      rule_result(submission_id, id) replaces ix_rule_result_submission_id
-- then Q3 is forced onto ix_field_fact to see whether the optimizer passed up a faster plan, and the index is dropped
-- It loads its own data (submissions whose sender ends in @tuning.test) through 05_load.sql, unless exactly the
-- expected rows are already there, and puts the indexes back to the 01_schema.sql state first, so it can be re-run.
SET DEFINE OFF
SET ECHO OFF
SET FEEDBACK ON
SET SERVEROUTPUT OFF
SET TIMING ON
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

PROMPT == reset: restore the 01_schema.sql indexes, delete statistics (and reload the data if it is not all there)
BEGIN
    FOR ix IN (SELECT index_name FROM user_indexes
                WHERE index_name IN ('IX_FIELD_SUB_ENTITY_NAME', 'IX_FIELD_FACT', 'IX_RULE_RESULT_SUB_ID')) LOOP
        EXECUTE IMMEDIATE 'DROP INDEX ' || ix.index_name;
    END LOOP;
END;
/
DECLARE
    v_n PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_n FROM user_indexes WHERE index_name = 'IX_FIELD_SUBMISSION_ID';
    IF v_n = 0 THEN EXECUTE IMMEDIATE 'CREATE INDEX ix_field_submission_id ON field (submission_id)'; END IF;
    SELECT COUNT(*) INTO v_n FROM user_indexes WHERE index_name = 'IX_RULE_RESULT_SUBMISSION_ID';
    IF v_n = 0 THEN EXECUTE IMMEDIATE 'CREATE INDEX ix_rule_result_submission_id ON rule_result (submission_id)'; END IF;
END;
/
-- reload only if the tuning data is not already complete
COLUMN load_script NEW_VALUE load_script NOPRINT
SELECT CASE WHEN (SELECT COUNT(*) FROM submission WHERE sender LIKE '%@tuning.test') = 50000
             AND (SELECT COUNT(*) FROM field) = 1000000
             AND (SELECT COUNT(*) FROM rule_result) = 500000
            THEN '05_load_skipped.sql' ELSE '05_load.sql' END AS load_script FROM dual;
SET DEFINE ON
@@&load_script
SET DEFINE OFF

PROMPT == loaded
SELECT (SELECT COUNT(*) FROM submission WHERE sender LIKE '%@tuning.test') AS submissions,
       (SELECT COUNT(*) FROM field) AS field_rows,
       (SELECT COUNT(*) FROM rule_result) AS rule_result_rows
  FROM dual;
COL index_name FORMAT A32
COL table_name FORMAT A12
COL cols FORMAT A48
COL last_analyzed FORMAT A20
SELECT i.table_name, i.index_name, LISTAGG(c.column_name, ', ') WITHIN GROUP (ORDER BY c.column_position) AS cols
  FROM user_indexes i JOIN user_ind_columns c ON c.index_name = i.index_name
 WHERE i.table_name IN ('FIELD', 'RULE_RESULT') GROUP BY i.table_name, i.index_name ORDER BY 1, 2;

-- no statistics yet: the true "as loaded" state. Make sure of it.
BEGIN
    DBMS_STATS.DELETE_TABLE_STATS(USER, 'FIELD');
    DBMS_STATS.DELETE_TABLE_STATS(USER, 'RULE_RESULT');
    DBMS_STATS.DELETE_TABLE_STATS(USER, 'SUBMISSION');
END;
/
SELECT table_name, num_rows, last_analyzed FROM user_tables WHERE table_name IN ('FIELD', 'RULE_RESULT', 'SUBMISSION') ORDER BY 1;

@@05_measure.sql BEFORE

PROMPT == gather statistics (no index change)
BEGIN
    FOR t IN (SELECT column_value tn FROM TABLE(SYS.ODCIVARCHAR2LIST('SUBMISSION', 'FIELD', 'RULE_RESULT'))) LOOP
        DBMS_STATS.GATHER_TABLE_STATS(USER, t.tn, cascade => TRUE);
    END LOOP;
END;
/
SELECT table_name, num_rows, blocks, last_analyzed FROM user_tables WHERE table_name IN ('FIELD', 'RULE_RESULT', 'SUBMISSION') ORDER BY 1;
@@05_measure.sql STATS_ONLY

PROMPT == change 1: field(submission_id, entity_key, field_name) replaces ix_field_submission_id
CREATE INDEX ix_field_sub_entity_name ON field (submission_id, entity_key, field_name);
DROP INDEX ix_field_submission_id;
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'FIELD', cascade => TRUE)
@@05_measure.sql FIELD_COMPOSITE

PROMPT == change 2: field(entity_key, field_name, status) for the index-page query
CREATE INDEX ix_field_fact ON field (entity_key, field_name, status);
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'FIELD', cascade => TRUE)
@@05_measure.sql FIELD_FACT_INDEX

PROMPT == change 3: rule_result(submission_id, id) replaces ix_rule_result_submission_id
CREATE INDEX ix_rule_result_sub_id ON rule_result (submission_id, id);
DROP INDEX ix_rule_result_submission_id;
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'RULE_RESULT', cascade => TRUE)
@@05_measure.sql RULE_RESULT_COMPOSITE

PROMPT == Q3 forced onto ix_field_fact: did the optimizer pass up a faster plan?
SET SERVEROUTPUT OFF
SET FEEDBACK OFF
SET LINESIZE 220
SET LONG 100
SET ARRAYSIZE 500
EXPLAIN PLAN SET STATEMENT_ID = 'Q3F' FOR SELECT /*+ INDEX(field ix_field_fact) */ submission_id, field_value FROM field WHERE entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK';
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'Q3F', 'TYPICAL -BYTES'));
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS INDEX(field ix_field_fact) */ submission_id, field_value FROM field WHERE entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK';
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
    c SYS_REFCURSOR;
    TYPE t_num  IS TABLE OF NUMBER;
    TYPE t_clob IS TABLE OF CLOB;
    v_nums t_num; v_clobs t_clob; v_rows PLS_INTEGER; v_start TIMESTAMP; v_ms NUMBER;
    v_sql CONSTANT VARCHAR2(400) := 'SELECT /*+ INDEX(field ix_field_fact) */ submission_id, field_value FROM field '
        || 'WHERE entity_key = ''applicant'' AND field_name = ''business_name'' AND status = ''OK''';
BEGIN
    FOR i IN 0 .. 3 LOOP
        IF i = 1 THEN v_start := SYSTIMESTAMP; END IF;
        OPEN c FOR v_sql;
        LOOP FETCH c BULK COLLECT INTO v_nums, v_clobs LIMIT 5000; EXIT WHEN v_nums.COUNT = 0; v_rows := v_nums.COUNT; END LOOP;
        CLOSE c;
    END LOOP;
    v_ms := EXTRACT(SECOND FROM (SYSTIMESTAMP - v_start)) * 1000 + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_start)) * 60000;
    DBMS_OUTPUT.PUT_LINE('Q3 forced to ix_field_fact: 3 calls total ' || ROUND(v_ms) || ' ms   avg ' || ROUND(v_ms / 3, 1) || ' ms/call');
END;
/
SET SERVEROUTPUT OFF

PROMPT == the optimizer does not choose ix_field_fact on its own (see the plans above): drop it, an unused index only costs writes
DROP INDEX ix_field_fact;

PROMPT == final index list and segment sizes
SELECT i.table_name, i.index_name, LISTAGG(c.column_name, ', ') WITHIN GROUP (ORDER BY c.column_position) AS cols
  FROM user_indexes i JOIN user_ind_columns c ON c.index_name = i.index_name
 WHERE i.table_name IN ('FIELD', 'RULE_RESULT') GROUP BY i.table_name, i.index_name ORDER BY 1, 2;
SELECT segment_name, ROUND(bytes / 1048576, 1) AS mb FROM user_segments
 WHERE segment_name IN ('FIELD', 'RULE_RESULT', 'IX_FIELD_SUB_ENTITY_NAME', 'IX_RULE_RESULT_SUB_ID',
                        'IX_RULE_RESULT_RUN_ID') ORDER BY 1;
