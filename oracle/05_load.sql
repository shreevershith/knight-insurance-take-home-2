-- Called by 05_tuning.sql when the tuning data is not already loaded: remove old tuning rows, load fresh ones.
-- field.overrides_field_id is a self-referencing FK with no index: deleting a million field rows with it
-- enabled took over an hour without finishing (each deleted row has to look for child rows), so lift it
-- for the reset and re-enable it after (re-enabling validates the remaining rows in one pass).
ALTER TABLE field DISABLE CONSTRAINT field_overrides_fk;
DELETE FROM rule_result WHERE submission_id IN (SELECT id FROM submission WHERE sender LIKE '%@tuning.test');
DELETE FROM field WHERE submission_id IN (SELECT id FROM submission WHERE sender LIKE '%@tuning.test');
DELETE FROM submission WHERE sender LIKE '%@tuning.test';
COMMIT;
ALTER TABLE field ENABLE CONSTRAINT field_overrides_fk;

PROMPT == load: 50,000 submissions, 20 field rows and 10 rule_result rows each
INSERT INTO submission (sender, subject, status, decision, team, rules_version)
SELECT 'broker' || n || '@tuning.test', 'Submission ' || n, 'DONE',
       CASE MOD(n, 3) WHEN 0 THEN 'REFER' WHEN 1 THEN 'ACCEPT' ELSE 'DECLINE' END,
       'team' || MOD(n, 5), 'v1'
  FROM (SELECT LEVEL n FROM dual CONNECT BY LEVEL <= 50000);
COMMIT;

-- Insert order is submission order, as the app writes rows (an unordered load came out k-major, which makes
-- every per-fact query look better clustered than it would be in real use).
-- k = 1..5 applicant facts, 6..14 three drivers x three facts, 15..20 two vehicles x three facts
INSERT INTO field (submission_id, doc_type, entity_type, entity_key, field_name, field_value,
                   evidence_verified, method, confidence, status)
SELECT s.id,
       CASE WHEN g.k <= 5 THEN 'acord' WHEN g.k <= 14 THEN 'driver_list' ELSE 'vehicle_schedule' END,
       CASE WHEN g.k <= 5 THEN 'applicant' WHEN g.k <= 14 THEN 'driver' ELSE 'vehicle' END,
       CASE WHEN g.k <= 5 THEN 'applicant'
            WHEN g.k <= 14 THEN 'driver:DL' || (s.id * 10 + TRUNC((g.k - 6) / 3))
            ELSE 'vehicle:VIN' || (s.id * 10 + TRUNC((g.k - 15) / 3)) END,
       CASE WHEN g.k <= 5 THEN CASE g.k WHEN 1 THEN 'business_name' WHEN 2 THEN 'phone' WHEN 3 THEN 'address'
                                        WHEN 4 THEN 'dot_number' ELSE 'mc_number' END
            WHEN g.k <= 14 THEN CASE MOD(g.k - 6, 3) WHEN 0 THEN 'full_name' WHEN 1 THEN 'date_of_birth' ELSE 'license_state' END
            ELSE CASE MOD(g.k - 15, 3) WHEN 0 THEN 'vin' WHEN 1 THEN 'year' ELSE 'make' END END,
       CASE WHEN g.k = 1 THEN 'Company ' || s.id ELSE 'value-' || s.id || '-' || g.k END,
       1,
       CASE WHEN g.k = 1 AND MOD(s.id, 50) = 7 THEN 'human' WHEN g.k = 2 THEN 'xlsx' ELSE 'llm_text' END,
       0.5 + MOD(s.id + g.k, 50) / 100,
       CASE WHEN g.k = 1 THEN CASE WHEN MOD(s.id, 20) = 0 THEN 'SUPERSEDED' ELSE 'OK' END
            WHEN MOD(s.id + g.k, 25) = 0 THEN 'SUPERSEDED'
            WHEN MOD(s.id + g.k, 17) = 0 THEN 'LOW_CONFIDENCE'
            ELSE 'OK' END
  FROM submission s
 CROSS JOIN (SELECT LEVEL k FROM dual CONNECT BY LEVEL <= 20) g
 WHERE s.sender LIKE '%@tuning.test'
 ORDER BY s.id, g.k;
COMMIT;

-- two rules runs per submission, 5 rules each; run 2 is the latest (higher ids), rows in submission order
INSERT INTO rule_result (submission_id, run_id, rule_id, rules_version, title, outcome, message)
SELECT s.id, 'run-' || s.id || '-' || g.run_no, 'R' || g.rule_no, 'v1', 'Rule ' || g.rule_no,
       CASE MOD(s.id + g.rule_no + g.run_no, 4) WHEN 0 THEN 'REFER' WHEN 1 THEN 'FLAG' ELSE 'PASS' END,
       'message ' || g.rule_no
  FROM submission s CROSS JOIN (SELECT TRUNC((LEVEL - 1) / 5) + 1 run_no, MOD(LEVEL - 1, 5) + 1 rule_no
                                  FROM dual CONNECT BY LEVEL <= 10) g
 WHERE s.sender LIKE '%@tuning.test'
 ORDER BY s.id, g.run_no, g.rule_no;
COMMIT;

