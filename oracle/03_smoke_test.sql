-- Smoke test for insurance_pkg. Prints PASS or FAIL per check, then cleans up its own rows.
-- Run after 01_schema.sql and 02_insurance_pkg.sql, as the same user.
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
SET TRIMSPOOL ON
SET DEFINE OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

DECLARE
    v_fail  PLS_INTEGER := 0;
    v_pass  PLS_INTEGER := 0;
    v_sub   NUMBER;
    v_job   NUMBER;
    v_job2  NUMBER;
    v_job3  NUMBER;
    v_jid   NUMBER;
    v_sid   NUMBER;
    v_kind  VARCHAR2(20);
    v_att   NUMBER;
    v_status VARCHAR2(20);
    v_lease_before TIMESTAMP WITH TIME ZONE;
    v_lease_after  TIMESTAMP WITH TIME ZONE;
    v_n     NUMBER;
    v_s     VARCHAR2(4000);
    v_f1    NUMBER;
    v_f2    NUMBER;
    v_h1    NUMBER;
    v_h2    NUMBER;
    v_rc    SYS_REFCURSOR;
    v_rr    rule_result%ROWTYPE;
    v_rows  NUMBER;
    v_before_vals VARCHAR2(4000);
    v_dummy NUMBER;
    v_ids   SYS.ODCINUMBERLIST;
    v_failed PLS_INTEGER;
    v_rows_in insurance_pkg.rule_result_tab;
    v_extra NUMBER;
    v_keep  NUMBER;

    PROCEDURE check_(p_name IN VARCHAR2, p_ok IN BOOLEAN) IS
    BEGIN
        IF p_ok THEN
            v_pass := v_pass + 1;
            DBMS_OUTPUT.PUT_LINE('PASS  ' || p_name);
        ELSE
            v_fail := v_fail + 1;
            DBMS_OUTPUT.PUT_LINE('FAIL  ' || p_name);
        END IF;
    END check_;

    PROCEDURE expect_error(p_name IN VARCHAR2, p_code IN NUMBER, p_sql IN VARCHAR2) IS
        v_code NUMBER := 0;
    BEGIN
        BEGIN
            EXECUTE IMMEDIATE p_sql;
        EXCEPTION WHEN OTHERS THEN
            v_code := SQLCODE;
        END;
        check_(p_name || ' (got ORA' || v_code || ')', v_code = p_code);
    END expect_error;

    PROCEDURE cleanup IS
    BEGIN
        BEGIN
            EXECUTE IMMEDIATE 'ALTER TABLE field DROP CONSTRAINT smoke_no_negative_superseded';
        EXCEPTION WHEN OTHERS THEN NULL;   -- not there
        END;
        -- audit_event is append-only; the owner lifts the trigger only to remove the test's own rows
        EXECUTE IMMEDIATE 'ALTER TRIGGER audit_event_append_only DISABLE';
        DELETE FROM audit_event WHERE submission_id = v_sub;
        EXECUTE IMMEDIATE 'ALTER TRIGGER audit_event_append_only ENABLE';
        DELETE FROM job_log WHERE submission_id = v_sub;
        DELETE FROM job WHERE submission_id = v_sub;
        DELETE FROM rule_result WHERE submission_id = v_sub;
        DELETE FROM conflict WHERE submission_id = v_sub;
        DELETE FROM field WHERE submission_id = v_sub;
        DELETE FROM submission WHERE id = v_sub;   -- document/page would cascade
        COMMIT;
    END cleanup;
BEGIN
    INSERT INTO submission (sender, subject, status) VALUES ('smoke@test', 'smoke test', 'PROCESSING')
    RETURNING id INTO v_sub;
    COMMIT;

    ------------------------------------------------------------------ enqueue
    v_job := insurance_pkg.enqueue_job(v_sub);
    SELECT status, attempts, max_attempts INTO v_status, v_att, v_n FROM job WHERE id = v_job;
    check_('enqueue_job: QUEUED, 0 attempts, max_attempts 3', v_status = 'QUEUED' AND v_att = 0 AND v_n = 3);
    expect_error('enqueue_job rejects an unknown kind', -20010,
                 'DECLARE n NUMBER; BEGIN n := insurance_pkg.enqueue_job(' || v_sub || ', ''bogus''); END;');
    ------------------------------------------------------------------ claim
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    SELECT status, worker, lease_until INTO v_status, v_s, v_lease_before FROM job WHERE id = v_job;
    check_('claim_next_job returns the queued job (attempt 1, kind run)',
           v_jid = v_job AND v_sid = v_sub AND v_kind = 'run' AND v_att = 1);
    check_('claim_next_job marks it RUNNING under worker w1 with a lease in the future',
           v_status = 'RUNNING' AND v_s = 'w1' AND v_lease_before > SYSTIMESTAMP);
    insurance_pkg.claim_next_job('w2', v_jid, v_sid, v_kind, v_att);
    check_('no double-claim: a second worker gets nothing while the lease is live', v_jid IS NULL);

    ------------------------------------------------------------------ renew
    check_('renew_lease by the holder returns 1', insurance_pkg.renew_lease(v_job, 'w1') = 1);
    SELECT lease_until INTO v_lease_after FROM job WHERE id = v_job;
    check_('renew_lease extends lease_until', v_lease_after > v_lease_before);
    check_('renew_lease by another worker returns 0', insurance_pkg.renew_lease(v_job, 'w2') = 0);

    ------------------------------------------------------------------ finish: DONE
    UPDATE submission SET status = 'DONE' WHERE id = v_sub;
    check_('finish_job returns DONE when the submission is DONE', insurance_pkg.finish_job(v_job, 'w1') = 'DONE');
    SELECT status, lease_until, finished_at INTO v_status, v_lease_after, v_lease_before FROM job WHERE id = v_job;
    check_('finished job: DONE, lease cleared, finished_at set',
           v_status = 'DONE' AND v_lease_after IS NULL AND v_lease_before IS NOT NULL);
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    check_('a DONE job is never claimed again', v_jid IS NULL);

    ------------------------------------------------------------------ retry then FAILED (max_attempts 2)
    v_job2 := insurance_pkg.enqueue_job(v_sub, 'analysis', 2);
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    check_('attempt 1 claimed, kind analysis', v_jid = v_job2 AND v_att = 1 AND v_kind = 'analysis');
    UPDATE submission SET status = 'FAILED', step = 'extract failed' WHERE id = v_sub;
    check_('finish_job after a failed attempt 1 requeues', insurance_pkg.finish_job(v_job2, 'w1') = 'QUEUED');
    SELECT status, error_text, available_at, lease_until INTO v_status, v_s, v_lease_after, v_lease_before
      FROM job WHERE id = v_job2;
    check_('retry: QUEUED, error kept, lease cleared, backoff 30 s ahead',
           v_status = 'QUEUED' AND v_s = 'extract failed' AND v_lease_before IS NULL
           AND v_lease_after > SYSTIMESTAMP + NUMTODSINTERVAL(20, 'SECOND'));
    SELECT status, step INTO v_status, v_s FROM submission WHERE id = v_sub;
    check_('retry: submission back to PROCESSING with the retry step',
           v_status = 'PROCESSING' AND v_s = 'Queued: retry 2 of 2 in 30s');
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    check_('a job inside its backoff is not claimed', v_jid IS NULL);
    UPDATE job SET available_at = SYSTIMESTAMP - INTERVAL '1' SECOND WHERE id = v_job2;
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    check_('after the backoff the job is claimed again (attempt 2)', v_jid = v_job2 AND v_att = 2);
    UPDATE submission SET status = 'FAILED', step = 'extract failed again' WHERE id = v_sub;
    check_('finish_job on the last attempt returns FAILED', insurance_pkg.finish_job(v_job2, 'w1') = 'FAILED');
    SELECT status, error_text, finished_at INTO v_status, v_s, v_lease_after FROM job WHERE id = v_job2;
    check_('give-up: job FAILED with error and finished_at',
           v_status = 'FAILED' AND v_s = 'extract failed again' AND v_lease_after IS NOT NULL);
    SELECT status, step INTO v_status, v_s FROM submission WHERE id = v_sub;
    check_('give-up: submission FAILED, "Failed after 2 attempt(s): ..."',
           v_status = 'FAILED' AND v_s = 'Failed after 2 attempt(s): extract failed again');
    SELECT COUNT(*) INTO v_n FROM job_log WHERE submission_id = v_sub AND log_level = 'WARN';
    SELECT COUNT(*) INTO v_rows FROM job_log WHERE submission_id = v_sub AND log_level = 'ERROR';
    check_('job_log has the retry WARN and the give-up ERROR', v_n = 1 AND v_rows = 1);

    ------------------------------------------------------------------ expired lease: takeover, then give-up
    UPDATE submission SET status = 'PROCESSING', step = '' WHERE id = v_sub;
    v_job3 := insurance_pkg.enqueue_job(v_sub, 'run', 2);
    insurance_pkg.claim_next_job('w1', v_jid, v_sid, v_kind, v_att);
    UPDATE job SET lease_until = SYSTIMESTAMP - INTERVAL '5' SECOND WHERE id = v_job3;
    COMMIT;
    insurance_pkg.claim_next_job('w2', v_jid, v_sid, v_kind, v_att);
    SELECT worker INTO v_s FROM job WHERE id = v_job3;
    check_('expired lease: w2 takes the job over (attempt 2)', v_jid = v_job3 AND v_att = 2 AND v_s = 'w2');
    check_('the dead worker w1 can no longer renew', insurance_pkg.renew_lease(v_job3, 'w1') = 0);
    check_('the dead worker w1 finishing gets the job''s current status, RUNNING',
           insurance_pkg.finish_job(v_job3, 'w1') = 'RUNNING');
    UPDATE job SET lease_until = SYSTIMESTAMP - INTERVAL '5' SECOND WHERE id = v_job3;
    COMMIT;
    insurance_pkg.claim_next_job('w3', v_jid, v_sid, v_kind, v_att);
    SELECT status INTO v_status FROM job WHERE id = v_job3;
    check_('lease expired on the last attempt: gives up instead of claiming',
           v_jid IS NULL AND v_status = 'FAILED');

    ------------------------------------------------------------------ override_field keeps history
    UPDATE submission SET status = 'DONE' WHERE id = v_sub;
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, confidence, status)
    VALUES (v_sub, 'applicant', 'applicant', 'business_name', 'Acme Trukking', 'llm_text', 0.8, 'OK')
    RETURNING id INTO v_f1;
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, confidence, status)
    VALUES (v_sub, 'applicant', 'applicant', 'business_name', 'ACME TRUCKING', 'xlsx', 0.9, 'LOW_CONFIDENCE')
    RETURNING id INTO v_f2;
    INSERT INTO conflict (submission_id, kind, entity_key, field_name, conflict_values)
    VALUES (v_sub, 'CONFLICT', 'applicant', 'business_name',
            '[{"value":"Acme Trukking","field_id":' || v_f1 || ',"source":"a.pdf"},'
            || '{"value":"ACME TRUCKING","field_id":' || v_f2 || ',"source":"b.xlsx"}]');
    -- a conflict on another fact must stay open
    INSERT INTO conflict (submission_id, kind, entity_key, field_name) VALUES (v_sub, 'CONFLICT', 'applicant', 'phone');
    COMMIT;

    expect_error('override_field without a reason raises ORA-20020', -20020,
                 'DECLARE n NUMBER; BEGIN n := insurance_pkg.override_field(' || v_f1 || ', ''x'', ''   '', ''alice''); END;');
    v_h1 := insurance_pkg.override_field(v_f1, '  Acme Trucking  ', 'typo in the ACORD', 'alice');
    COMMIT;
    SELECT COUNT(*) INTO v_n FROM field WHERE id = v_h1 AND method = 'human' AND status = 'OK'
       AND TO_CHAR(field_value) = 'Acme Trucking' AND overrides_field_id = v_f1 AND entity_type = 'applicant'
       AND confidence = 1 AND evidence_verified = 1 AND TO_CHAR(excerpt) = 'alice: typo in the ACORD';
    check_('override_field adds a new method=human row (value trimmed, links to the old row)', v_n = 1);
    SELECT COUNT(*) INTO v_n FROM field WHERE id IN (v_f1, v_f2) AND status = 'SUPERSEDED'
       AND JSON_VALUE(validation, '$.superseded_by_human') = 'true';
    check_('both extracted rows of the fact are SUPERSEDED and flagged', v_n = 2);
    SELECT field_value INTO v_s FROM field WHERE id = v_f1;
    check_('history kept: the original value is still there, unchanged', v_s = 'Acme Trukking');
    SELECT COUNT(*) INTO v_n FROM field WHERE submission_id = v_sub AND field_name = 'business_name';
    check_('history kept: 3 rows for the fact (2 extracted + 1 human), none deleted', v_n = 3);
    SELECT COUNT(*) INTO v_n FROM conflict WHERE submission_id = v_sub AND field_name = 'business_name'
       AND status = 'RESOLVED' AND TO_CHAR(resolution) = 'alice corrected the value to ''Acme Trucking'': typo in the ACORD';
    SELECT COUNT(*) INTO v_rows FROM conflict WHERE submission_id = v_sub AND field_name = 'phone' AND status = 'OPEN';
    check_('the open conflict on that fact is RESOLVED; the one on another fact stays OPEN', v_n = 1 AND v_rows = 1);
    SELECT COUNT(*), MAX(JSON_VALUE(before_json, '$.field_id' RETURNING NUMBER)),
           MAX(JSON_VALUE(after_json, '$.field_id' RETURNING NUMBER)),
           MAX(JSON_QUERY(after_json, '$.superseded_field_ids'))
      INTO v_n, v_dummy, v_rows, v_s
      FROM audit_event WHERE submission_id = v_sub AND action = 'field.override' AND actor = 'alice'
       AND TO_CHAR(reason) = 'typo in the ACORD' AND target = 'field:' || v_f1 || ' applicant.business_name';
    check_('audit_event written: before.field_id = old, after.field_id = new, superseded ids listed',
           v_n = 1 AND v_dummy = v_f1 AND v_rows = v_h1
           AND REPLACE(v_s, ' ') = '[' || v_f1 || ',' || v_f2 || ']');
    -- a second override replaces the first human decision, which is kept
    v_h2 := insurance_pkg.override_field(v_h1, 'Acme Trucking LLC', 'full legal name', 'bob');
    COMMIT;
    SELECT COUNT(*) INTO v_n FROM field WHERE id = v_h1 AND status = 'SUPERSEDED' AND method = 'human';
    SELECT COUNT(*) INTO v_rows FROM field WHERE id = v_h2 AND status = 'OK' AND method = 'human';
    check_('a second override supersedes the first human row and keeps it', v_n = 1 AND v_rows = 1);
    SELECT COUNT(*) INTO v_n FROM audit_event WHERE submission_id = v_sub AND action = 'field.override';
    check_('two overrides, two audit events', v_n = 2);
    UPDATE submission SET status = 'PROCESSING' WHERE id = v_sub;
    COMMIT;
    BEGIN
        v_dummy := insurance_pkg.override_field(v_h2, 'x', 'while processing', 'carol');
        check_('override_field refuses while the submission is PROCESSING', FALSE);
    EXCEPTION WHEN insurance_pkg.e_processing THEN
        check_('override_field refuses while the submission is PROCESSING (ORA-20022)', TRUE);
    END;
    UPDATE submission SET status = 'DONE' WHERE id = v_sub;
    COMMIT;

    ------------------------------------------------------------------ latest_rule_results
    FOR r IN 1 .. 2 LOOP
        INSERT INTO rule_result (submission_id, run_id, rule_id, rules_version, outcome)
        VALUES (v_sub, 'run-old', 'R' || r, 'v1', 'PASS');
    END LOOP;
    FOR r IN 1 .. 3 LOOP
        INSERT INTO rule_result (submission_id, run_id, rule_id, rules_version, outcome)
        VALUES (v_sub, 'run-new', 'R' || r, 'v2', 'REFER');
    END LOOP;
    v_rc := insurance_pkg.latest_rule_results(v_sub);
    v_n := 0; v_s := NULL;
    LOOP
        FETCH v_rc INTO v_rr;
        EXIT WHEN v_rc%NOTFOUND;
        v_n := v_n + 1;
        IF v_rr.run_id <> 'run-new' THEN v_s := 'wrong run ' || v_rr.run_id; END IF;
    END LOOP;
    CLOSE v_rc;
    check_('latest_rule_results returns only the latest run (3 rows of run-new)', v_n = 3 AND v_s IS NULL);
    v_rc := insurance_pkg.latest_rule_results(-1);
    FETCH v_rc INTO v_rr;
    check_('latest_rule_results is empty before the first run', v_rc%NOTFOUND);
    CLOSE v_rc;
    COMMIT;

    ------------------------------------------------------------------ save_rule_results (FORALL)
    v_rows_in(1).rule_id := 'B1'; v_rows_in(1).title := 'Bulk rule one'; v_rows_in(1).outcome := 'PASS';
    v_rows_in(1).message := 'all good'; v_rows_in(1).input_field_ids := '[1, 2]'; v_rows_in(1).waived := 0;
    v_rows_in(2).rule_id := 'B2'; v_rows_in(2).outcome := 'REFER';      -- title, message, ids, waived all NULL
    v_rows_in(3).rule_id := 'B3'; v_rows_in(3).outcome := 'FLAG'; v_rows_in(3).waived := 1;
    v_rows_in(3).source_clause := 'clause 4.2';
    v_n := insurance_pkg.save_rule_results(v_sub, 'run-bulk', 'v3', v_rows_in);
    check_('save_rule_results returns the number of rows inserted (3)', v_n = 3);
    SELECT COUNT(*) INTO v_n FROM rule_result WHERE submission_id = v_sub AND run_id = 'run-bulk'
       AND rules_version = 'v3';
    check_('save_rule_results: 3 rows stored under the run id and rules version', v_n = 3);
    SELECT COUNT(*) INTO v_n FROM rule_result WHERE run_id = 'run-bulk' AND submission_id = v_sub
       AND ((rule_id = 'B1' AND TO_CHAR(input_field_ids) = '[1, 2]' AND waived = 0 AND TO_CHAR(message) = 'all good')
         OR (rule_id = 'B2' AND TO_CHAR(input_field_ids) = '[]' AND waived = 0 AND title IS NULL)
         OR (rule_id = 'B3' AND waived = 1 AND TO_CHAR(source_clause) = 'clause 4.2'));
    check_('save_rule_results: values, NULL ids -> [], NULL waived -> 0, waived 1 kept', v_n = 3);
    v_rows_in.DELETE;
    check_('save_rule_results with no rows returns 0', insurance_pkg.save_rule_results(v_sub, 'run-none', 'v3', v_rows_in) = 0);
    v_rc := insurance_pkg.latest_rule_results(v_sub);
    v_n := 0;
    LOOP FETCH v_rc INTO v_rr; EXIT WHEN v_rc%NOTFOUND; IF v_rr.run_id = 'run-bulk' THEN v_n := v_n + 1; END IF; END LOOP;
    CLOSE v_rc;
    check_('latest_rule_results now returns the bulk-saved run (3 rows of run-bulk)', v_n = 3);
    COMMIT;

    ------------------------------------------------------------------ supersede_fields (BULK COLLECT LIMIT, FORALL)
    FOR i IN 1 .. 20 LOOP
        INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, status)
        VALUES (v_sub, 'vehicle', 'vehicle:VIN1', 'year', '20' || i, 'llm_text',
                CASE WHEN MOD(i, 2) = 0 THEN 'OK' ELSE 'LOW_CONFIDENCE' END);
    END LOOP;
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, status)
    VALUES (v_sub, 'vehicle', 'vehicle:VIN1', 'year', '2020', 'human', 'OK');                -- human: untouched
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, status)
    VALUES (v_sub, 'vehicle', 'vehicle:VIN1', 'year', '1999', 'llm_text', 'SUPERSEDED');   -- already superseded
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, status)
    VALUES (v_sub, 'vehicle', 'vehicle:VIN1', 'make', 'Volvo', 'llm_text', 'OK')
    RETURNING id INTO v_keep;                                                                  -- other fact: untouched
    INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, status)
    VALUES (v_sub, 'vehicle', 'vehicle:VIN1', 'make', 'Scania', 'llm_text', 'OK')
    RETURNING id INTO v_extra;                                                                 -- named in p_extra_ids
    COMMIT;
    insurance_pkg.supersede_fields(v_sub, 'vehicle:VIN1', 'year', SYS.ODCINUMBERLIST(v_extra), 7, v_ids, v_failed);
    COMMIT;
    check_('supersede_fields (batches of 7): 20 matching rows + 1 extra id superseded, 0 failed',
           v_ids.COUNT = 21 AND v_failed = 0);
    SELECT COUNT(*) INTO v_n FROM field WHERE submission_id = v_sub AND entity_key = 'vehicle:VIN1'
       AND status = 'SUPERSEDED' AND method <> 'human' AND JSON_VALUE(validation, '$.superseded_by_human') = 'true';
    check_('supersede_fields: 21 rows SUPERSEDED and flagged', v_n = 21);
    SELECT COUNT(*) INTO v_n FROM field WHERE (id = v_keep AND status = 'OK')
        OR (submission_id = v_sub AND method = 'human' AND field_name = 'year' AND entity_key = 'vehicle:VIN1' AND status = 'OK');
    check_('supersede_fields leaves the human row and the other fact alone', v_n = 2);
    SELECT COUNT(*) INTO v_n FROM field WHERE submission_id = v_sub AND entity_key = 'vehicle:VIN1' AND field_name = 'year';
    check_('supersede_fields keeps history: 22 rows for the fact (20 + human + old), none deleted', v_n = 22);
    insurance_pkg.supersede_fields(v_sub, 'vehicle:VIN1', 'year', NULL, 1000, v_ids, v_failed);
    check_('supersede_fields again: nothing left to supersede', v_ids.COUNT = 0 AND v_failed = 0);

    -- SAVE EXCEPTIONS: a CHECK that rejects the update of one row; the other rows must still be updated
    FOR i IN 1 .. 5 LOOP
        INSERT INTO field (submission_id, entity_type, entity_key, field_name, field_value, method, confidence, status)
        VALUES (v_sub, 'vehicle', 'vehicle:VIN2', 'year', '30' || i, 'llm_text', CASE WHEN i = 3 THEN -1 ELSE 0.5 END, 'OK');
    END LOOP;
    COMMIT;
    EXECUTE IMMEDIATE 'ALTER TABLE field ADD CONSTRAINT smoke_no_negative_superseded '
                   || 'CHECK (status <> ''SUPERSEDED'' OR confidence >= 0)';
    insurance_pkg.supersede_fields(v_sub, 'vehicle:VIN2', 'year', NULL, 2, v_ids, v_failed);
    COMMIT;
    EXECUTE IMMEDIATE 'ALTER TABLE field DROP CONSTRAINT smoke_no_negative_superseded';
    check_('SAVE EXCEPTIONS: 1 failed row counted, 4 reported superseded (batch size 2)', v_failed = 1 AND v_ids.COUNT = 4);
    SELECT COUNT(*) INTO v_n FROM field WHERE submission_id = v_sub AND entity_key = 'vehicle:VIN2' AND status = 'SUPERSEDED';
    SELECT COUNT(*) INTO v_rows FROM field WHERE submission_id = v_sub AND entity_key = 'vehicle:VIN2' AND status = 'OK' AND confidence = -1;
    check_('SAVE EXCEPTIONS: the 4 good rows are SUPERSEDED, the rejected row is still OK', v_n = 4 AND v_rows = 1);

    ------------------------------------------------------------------ audit_event is append-only
    expect_error('audit_event UPDATE is rejected', -20001,
                 'UPDATE audit_event SET actor = ''mallory'' WHERE submission_id = ' || v_sub);
    expect_error('audit_event DELETE is rejected', -20001,
                 'DELETE FROM audit_event WHERE submission_id = ' || v_sub);
    SELECT COUNT(*) INTO v_n FROM audit_event WHERE submission_id = v_sub AND actor = 'mallory';
    check_('audit_event rows are unchanged', v_n = 0);

    cleanup;
    SELECT COUNT(*) INTO v_n FROM submission WHERE id = v_sub;
    check_('cleanup removed the test rows', v_n = 0);
    DBMS_OUTPUT.PUT_LINE('----');
    DBMS_OUTPUT.PUT_LINE(v_pass || ' passed, ' || v_fail || ' failed');
    IF v_fail > 0 THEN
        RAISE_APPLICATION_ERROR(-20099, v_fail || ' check(s) failed');
    END IF;
EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('ERROR ' || SQLERRM);
    DBMS_OUTPUT.PUT_LINE(DBMS_UTILITY.FORMAT_ERROR_BACKTRACE);
    BEGIN ROLLBACK; cleanup; EXCEPTION WHEN OTHERS THEN DBMS_OUTPUT.PUT_LINE('cleanup failed: ' || SQLERRM); END;
    RAISE;
END;
/
