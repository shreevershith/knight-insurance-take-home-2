-- Actual plans (ALLSTATS LAST) of the paginated index page, with the original ix_field_submission_id (the final state).
SET ECHO OFF FEEDBACK OFF VERIFY OFF SERVEROUTPUT OFF LINESIZE 200 PAGESIZE 200 LONG 2000
COLUMN ids NEW_VALUE ids NOPRINT
COLUMN tag NEW_VALUE tag NOPRINT
SELECT TO_CHAR(SYSTIMESTAMP, 'HH24MISSFF3') AS tag FROM dual;
SELECT LISTAGG(id, ',') WITHIN GROUP (ORDER BY id) AS ids FROM (SELECT id FROM submission ORDER BY id DESC FETCH FIRST 50 ROWS ONLY);

PROMPT == A1: one page of submissions (the page query, newest first)
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A1 &tag */ * FROM submission ORDER BY id DESC OFFSET 0 ROWS FETCH FIRST 50 ROWS ONLY;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A1 &tag */ * FROM submission ORDER BY id DESC OFFSET 0 ROWS FETCH FIRST 50 ROWS ONLY;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT == A2: company names for the 50 ids on the page
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A2 &tag */ submission_id, field_value FROM field WHERE submission_id IN (&ids) AND entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK';
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A2 &tag */ submission_id, field_value FROM field WHERE submission_id IN (&ids) AND entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK';
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));

PROMPT == A3: COUNT for the header
SET TERMOUT OFF
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A3 &tag */ COUNT(*) FROM submission;
SELECT /*+ GATHER_PLAN_STATISTICS */ /* A3 &tag */ COUNT(*) FROM submission;
SET TERMOUT ON
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'));
