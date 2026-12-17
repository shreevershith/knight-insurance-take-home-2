-- Q3 at the query level: the index page needs the company name of every submission (47,500 rows today).
-- Compares, on the same 50,000-submission data from 05_load.sql (run that first; run as the insurance user):
--   BASELINE  what the page does now: all submissions + Q3 (company names for all)
--   A         paginate: 50 submissions per page, company names only for those 50, plus a COUNT for the header
--   B         store the company name on the submission row (scratch column, dropped at the end): the page still
--             reads all 50,000 submission rows, the company name just comes with them
-- each under two index states for field: the composite (submission_id, entity_key, field_name) from 05_tuning.sql,
-- and the original ix_field_submission_id. Needs: GRANT SELECT_CATALOG_ROLE TO insurance (v$mystat).
SET ECHO OFF FEEDBACK OFF VERIFY OFF SERVEROUTPUT ON SIZE UNLIMITED LINESIZE 200 TIMING OFF

BEGIN
  FOR i IN (SELECT index_name FROM user_indexes WHERE index_name IN ('IX_FIELD_SUB_ENTITY_NAME', 'IX_FIELD_SUBMISSION_ID', 'IX_FIELD_FACT')) LOOP
    EXECUTE IMMEDIATE 'DROP INDEX ' || i.index_name;
  END LOOP;
  FOR c IN (SELECT column_name FROM user_tab_columns WHERE table_name = 'SUBMISSION' AND column_name = 'COMPANY_NAME') LOOP
    EXECUTE IMMEDIATE 'ALTER TABLE submission DROP COLUMN company_name';
  END LOOP;
END;
/
PROMPT
PROMPT ############ index state 1: composite ix_field_sub_entity_name (submission_id, entity_key, field_name)
CREATE INDEX ix_field_sub_entity_name ON field (submission_id, entity_key, field_name);
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'SUBMISSION', cascade => TRUE);
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'FIELD', cascade => TRUE);
@@06_bench.sql composite

PROMPT
PROMPT ############ index state 2: the original ix_field_submission_id (submission_id); composite dropped
CREATE INDEX ix_field_submission_id ON field (submission_id);
DROP INDEX ix_field_sub_entity_name;
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'FIELD', cascade => TRUE);
@@06_bench.sql original

PROMPT
PROMPT ############ option B: company_name stored on submission (scratch column, loaded with one UPDATE, dropped at the end)
ALTER TABLE submission ADD company_name VARCHAR2(255 CHAR);
SET TIMING ON
UPDATE submission s SET company_name = (SELECT TO_CHAR(f.field_value) FROM field f
        WHERE f.submission_id = s.id AND f.entity_key = 'applicant' AND f.field_name = 'business_name' AND f.status = 'OK')
 WHERE s.sender LIKE '%@tuning.test';
SET TIMING OFF
COMMIT;
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'SUBMISSION', cascade => TRUE);
@@06_bench_b.sql
ALTER TABLE submission DROP COLUMN company_name;
EXEC DBMS_STATS.GATHER_TABLE_STATS(USER, 'SUBMISSION', cascade => TRUE);
