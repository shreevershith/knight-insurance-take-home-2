-- Runs the paginated index-page statements as SQLAlchemy's Oracle dialect renders them (app/web/main.py `index`,
-- literal_binds), against the 50,000-submission data, plus 23 scratch submissions so the last page is a short one.
-- Two things differ from the ORM text, both forced by the Oracle schema in 01_schema.sql: field.name and field.value are
-- field_name and field_value there (reserved words). Everything else is the generated SQL verbatim.
-- The IN list is the ids of the page being drawn (built with LISTAGG from the same OFFSET/FETCH window).
SET ECHO OFF VERIFY OFF LINESIZE 120 PAGESIZE 0 TIMING ON FEEDBACK ON SERVEROUTPUT ON TRIMSPOOL ON
COLUMN ids NEW_VALUE ids NOPRINT
COLUMN total NEW_VALUE total NOPRINT
COLUMN pages NEW_VALUE pages NOPRINT

INSERT INTO submission (sender, subject, status) SELECT 'pagetest@scratch.test', 'scratch ' || LEVEL, 'DONE' FROM dual CONNECT BY LEVEL <= 23;
COMMIT;

PROMPT ===== header: the count the page uses
SELECT count(submission.id) AS count_1
FROM submission;
SELECT count(submission.id) AS total, CEIL(count(submission.id) / 50) AS pages FROM submission;
PROMPT total rows (independent count) and pages = CEIL(total / 50):
SELECT 'independent COUNT(*)=' || COUNT(*) || '  total=&total  pages=&pages  last page should hold ' || (COUNT(*) - (CEIL(COUNT(*) / 50) - 1) * 50) FROM submission WHERE id > 0;

PROMPT ===== PAGE 1: page query

SELECT submission.id, submission.received_at, submission.sender, submission.subject, submission.email_sha256, submission.status, submission.step, submission.decision, submission.team, submission.rules_version, submission.summary
FROM submission ORDER BY submission.id DESC
 OFFSET 0 ROWS
 FETCH FIRST 50 ROWS ONLY;
SELECT LISTAGG(id, ',') WITHIN GROUP (ORDER BY id) AS ids FROM (SELECT id FROM submission ORDER BY id DESC OFFSET 0 ROWS FETCH FIRST 50 ROWS ONLY);
PROMPT ===== PAGE 1: company names for the ids on that page
SELECT field.submission_id, field.field_value
FROM field
WHERE field.submission_id IN (&ids) AND field.entity_key = 'applicant' AND field.field_name = 'business_name' AND field.status = 'OK';
PROMPT ===== PAGE 1: open conflicts for those ids
SELECT conflict.submission_id, count(*) AS count_1
FROM conflict
WHERE conflict.submission_id IN (&ids) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id;

PROMPT ===== A MIDDLE PAGE (501): page query

SELECT submission.id, submission.received_at, submission.sender, submission.subject, submission.email_sha256, submission.status, submission.step, submission.decision, submission.team, submission.rules_version, submission.summary
FROM submission ORDER BY submission.id DESC
 OFFSET 25000 ROWS
 FETCH FIRST 50 ROWS ONLY;
SELECT LISTAGG(id, ',') WITHIN GROUP (ORDER BY id) AS ids FROM (SELECT id FROM submission ORDER BY id DESC OFFSET 25000 ROWS FETCH FIRST 50 ROWS ONLY);
PROMPT ===== A MIDDLE PAGE (501): company names for the ids on that page
SELECT field.submission_id, field.field_value
FROM field
WHERE field.submission_id IN (&ids) AND field.entity_key = 'applicant' AND field.field_name = 'business_name' AND field.status = 'OK';
PROMPT ===== A MIDDLE PAGE (501): open conflicts for those ids
SELECT conflict.submission_id, count(*) AS count_1
FROM conflict
WHERE conflict.submission_id IN (&ids) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id;

COLUMN lastoff NEW_VALUE lastoff NOPRINT
SELECT (&pages - 1) * 50 AS lastoff FROM dual;

PROMPT ===== THE LAST PAGE (&pages): page query

SELECT submission.id, submission.received_at, submission.sender, submission.subject, submission.email_sha256, submission.status, submission.step, submission.decision, submission.team, submission.rules_version, submission.summary
FROM submission ORDER BY submission.id DESC
 OFFSET &lastoff ROWS
 FETCH FIRST 50 ROWS ONLY;
SELECT LISTAGG(id, ',') WITHIN GROUP (ORDER BY id) AS ids FROM (SELECT id FROM submission ORDER BY id DESC OFFSET &lastoff ROWS FETCH FIRST 50 ROWS ONLY);
PROMPT ===== THE LAST PAGE (&pages): company names for the ids on that page
SELECT field.submission_id, field.field_value
FROM field
WHERE field.submission_id IN (&ids) AND field.entity_key = 'applicant' AND field.field_name = 'business_name' AND field.status = 'OK';
PROMPT ===== THE LAST PAGE (&pages): open conflicts for those ids
SELECT conflict.submission_id, count(*) AS count_1
FROM conflict
WHERE conflict.submission_id IN (&ids) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id;

PROMPT ===== cleanup of the 23 scratch submissions
DELETE FROM submission WHERE sender = 'pagetest@scratch.test';
COMMIT;
