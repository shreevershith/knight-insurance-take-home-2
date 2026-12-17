-- insurance_pkg: PL/SQL port of app/jobs.py (queue) and app/review.py (override_field), plus
-- db.audit and db.latest_rule_results.
--
-- Transactions: the queue procedures (enqueue_job, claim_next_job, renew_lease, finish_job) commit, as the
-- Python functions each open and commit their own session. add_audit_event, override_field and
-- latest_rule_results never commit: the caller owns the transaction, as with the Session in review.py.
--
-- Not ported: evaluate() (the rules engine) and _analysis_out_of_date() (labels come from app/web/labels.py).
-- They stay in Python.

WHENEVER SQLERROR EXIT FAILURE ROLLBACK

CREATE OR REPLACE PACKAGE insurance_pkg AS
    -- app/config.py defaults
    c_lease_seconds   CONSTANT PLS_INTEGER := 120;   -- JOB_LEASE_SECONDS
    c_max_attempts    CONSTANT PLS_INTEGER := 3;     -- JOB_MAX_ATTEMPTS
    c_backoff_seconds CONSTANT PLS_INTEGER := 30;    -- JOB_RETRY_BACKOFF_SECONDS (x attempt number)

    e_bad_kind        EXCEPTION; PRAGMA EXCEPTION_INIT(e_bad_kind, -20010);
    e_reason_required EXCEPTION; PRAGMA EXCEPTION_INIT(e_reason_required, -20020);
    e_field_not_found EXCEPTION; PRAGMA EXCEPTION_INIT(e_field_not_found, -20021);
    e_processing      EXCEPTION; PRAGMA EXCEPTION_INIT(e_processing, -20022);

    FUNCTION enqueue_job(p_submission_id IN NUMBER,
                         p_kind          IN VARCHAR2 DEFAULT 'run',
                         p_max_attempts  IN PLS_INTEGER DEFAULT c_max_attempts) RETURN NUMBER;

    -- o_job_id is NULL when no job is ready.
    PROCEDURE claim_next_job(p_worker        IN  VARCHAR2,
                             o_job_id        OUT NUMBER,
                             o_submission_id OUT NUMBER,
                             o_kind          OUT VARCHAR2,
                             o_attempt       OUT NUMBER);

    -- 1 if this worker still holds the job and the lease was extended, else 0.
    FUNCTION renew_lease(p_job_id IN NUMBER, p_worker IN VARCHAR2) RETURN NUMBER;

    -- Returns the job's new status: DONE, QUEUED (retry after backoff) or FAILED.
    FUNCTION finish_job(p_job_id IN NUMBER, p_worker IN VARCHAR2) RETURN VARCHAR2;

    FUNCTION add_audit_event(p_submission_id IN NUMBER,
                             p_actor         IN VARCHAR2,
                             p_action        IN VARCHAR2,
                             p_target        IN VARCHAR2 DEFAULT NULL,
                             p_before        IN CLOB DEFAULT NULL,
                             p_after         IN CLOB DEFAULT NULL,
                             p_reason        IN VARCHAR2 DEFAULT NULL) RETURN NUMBER;

    -- One rules run: the rows of rules.engine.evaluate, saved in one round trip.
    TYPE rule_result_rec IS RECORD (
        rule_id         rule_result.rule_id%TYPE,
        title           rule_result.title%TYPE,
        source_clause   rule_result.source_clause%TYPE,
        outcome         rule_result.outcome%TYPE,
        message         rule_result.message%TYPE,
        input_field_ids rule_result.input_field_ids%TYPE,   -- JSON array text; NULL means []
        waived          rule_result.waived%TYPE);            -- 0 or 1
    TYPE rule_result_tab IS TABLE OF rule_result_rec INDEX BY PLS_INTEGER;

    -- Inserts all rows with FORALL under one run_id. Returns the number inserted. Does not commit.
    FUNCTION save_rule_results(p_submission_id IN NUMBER,
                               p_run_id        IN VARCHAR2,
                               p_rules_version IN VARCHAR2,
                               p_rows          IN rule_result_tab) RETURN PLS_INTEGER;

    -- review._supersede_extracted: extracted (non-human) OK/LOW_CONFIDENCE values of one fact, plus any
    -- p_extra_ids, become SUPERSEDED and flagged superseded_by_human. Rows are read with BULK COLLECT ... LIMIT
    -- p_batch_size and updated with FORALL ... SAVE EXCEPTIONS: a row that fails is skipped and counted in
    -- o_failed, the others are still updated. o_ids lists the rows actually superseded. Does not commit.
    PROCEDURE supersede_fields(p_submission_id IN  NUMBER,
                               p_entity_key    IN  VARCHAR2,
                               p_field_name    IN  VARCHAR2,
                               p_extra_ids     IN  SYS.ODCINUMBERLIST DEFAULT NULL,
                               p_batch_size    IN  PLS_INTEGER DEFAULT 1000,
                               o_ids           OUT SYS.ODCINUMBERLIST,
                               o_failed        OUT PLS_INTEGER);

    -- Returns the id of the new method='human' field row.
    FUNCTION override_field(p_field_id IN NUMBER,
                            p_value    IN VARCHAR2,
                            p_reason   IN VARCHAR2,
                            p_actor    IN VARCHAR2) RETURN NUMBER;

    -- Rows of the latest rules run (empty before the first run), unordered.
    FUNCTION latest_rule_results(p_submission_id IN NUMBER) RETURN SYS_REFCURSOR;
END insurance_pkg;
/

CREATE OR REPLACE PACKAGE BODY insurance_pkg AS



    PROCEDURE note(p_submission_id IN NUMBER, p_message IN VARCHAR2, p_level IN VARCHAR2) IS
    BEGIN
        INSERT INTO job_log (submission_id, log_level, message) VALUES (p_submission_id, p_level, p_message);
    END note;

    -- jobs._give_up: job and submission end FAILED
    PROCEDURE give_up(p_job IN job%ROWTYPE, p_why IN VARCHAR2) IS
        v_step VARCHAR2(100 CHAR);
    BEGIN
        UPDATE job SET status = 'FAILED', finished_at = (SYSTIMESTAMP AT TIME ZONE 'UTC'), lease_until = NULL, error_text = p_why
         WHERE id = p_job.id;
        v_step := SUBSTR('Failed after ' || p_job.attempts || ' attempt(s): ' || p_why, 1, 100);
        UPDATE submission SET status = 'FAILED', step = v_step WHERE id = p_job.submission_id;
        note(p_job.submission_id, v_step, 'ERROR');
    END give_up;

    FUNCTION enqueue_job(p_submission_id IN NUMBER,
                         p_kind          IN VARCHAR2 DEFAULT 'run',
                         p_max_attempts  IN PLS_INTEGER DEFAULT c_max_attempts) RETURN NUMBER IS
        v_id NUMBER;
    BEGIN
        IF p_kind IS NULL OR p_kind NOT IN ('run', 'analysis') THEN
            RAISE_APPLICATION_ERROR(-20010, 'unknown job kind ''' || p_kind || '''');
        END IF;
        INSERT INTO job (submission_id, kind, max_attempts)
        VALUES (p_submission_id, p_kind, p_max_attempts)
        RETURNING id INTO v_id;
        COMMIT;
        RETURN v_id;
    END enqueue_job;

    PROCEDURE claim_next_job(p_worker        IN  VARCHAR2,
                             o_job_id        OUT NUMBER,
                             o_submission_id OUT NUMBER,
                             o_kind          OUT VARCHAR2,
                             o_attempt       OUT NUMBER) IS
        v_now      TIMESTAMP WITH TIME ZONE;
        v_job      job%ROWTYPE;
        v_gave_up  BOOLEAN;
        v_claimed  BOOLEAN;

        -- Ready: QUEUED and past its backoff, or RUNNING with a lease that has run out (its worker died).
        -- Unlocked scan, oldest first.
        CURSOR c_ready(p_now TIMESTAMP WITH TIME ZONE) IS
            SELECT id FROM job
             WHERE (status = 'QUEUED'  AND available_at <= p_now)
                OR (status = 'RUNNING' AND lease_until < p_now)
             ORDER BY id;

        -- Lock one candidate, skipping it if another session holds the lock. The readiness test is repeated
        -- here: the row may have been claimed between the scan and the lock. FOR UPDATE locks every row the
        -- cursor selects when it is OPENED (unlike PostgreSQL's per-row lock under LIMIT 1), so the lock
        -- cursor is restricted to a single id; locking the whole ready list at once would make one worker
        -- hold every job.
        CURSOR c_lock(p_id NUMBER, p_now TIMESTAMP WITH TIME ZONE) IS
            SELECT * FROM job
             WHERE id = p_id
               AND ((status = 'QUEUED'  AND available_at <= p_now)
                 OR (status = 'RUNNING' AND lease_until < p_now))
               FOR UPDATE SKIP LOCKED;
    BEGIN
        o_job_id := NULL; o_submission_id := NULL; o_kind := NULL; o_attempt := NULL;
        LOOP
            v_now := (SYSTIMESTAMP AT TIME ZONE 'UTC');
            v_gave_up := FALSE;
            v_claimed := FALSE;
            FOR cand IN c_ready(v_now) LOOP
                OPEN c_lock(cand.id, v_now);
                FETCH c_lock INTO v_job;
                IF c_lock%FOUND THEN
                    IF v_job.status = 'RUNNING' THEN
                        note(v_job.submission_id, 'Worker ' || v_job.worker
                             || ' stopped renewing its lease; job taken over by ' || p_worker, 'WARN');
                        IF v_job.attempts >= v_job.max_attempts THEN
                            give_up(v_job, 'lease expired on the last attempt (' || v_job.attempts || ' of '
                                    || v_job.max_attempts || ')');
                            COMMIT;
                            v_gave_up := TRUE;
                        END IF;
                    END IF;
                    IF NOT v_gave_up THEN
                        UPDATE job
                           SET status = 'RUNNING', worker = p_worker, attempts = attempts + 1,
                               lease_until = v_now + NUMTODSINTERVAL(c_lease_seconds, 'SECOND')
                         WHERE CURRENT OF c_lock;
                        COMMIT;
                        o_job_id := v_job.id;
                        o_submission_id := v_job.submission_id;
                        o_kind := v_job.kind;
                        o_attempt := v_job.attempts + 1;
                        v_claimed := TRUE;
                    END IF;
                END IF;
                IF c_lock%ISOPEN THEN CLOSE c_lock; END IF;
                EXIT WHEN v_claimed OR v_gave_up;
            END LOOP;
            EXIT WHEN v_claimed OR NOT v_gave_up;   -- nothing ready, or claimed; after a give-up, look again
        END LOOP;
    END claim_next_job;

    FUNCTION renew_lease(p_job_id IN NUMBER, p_worker IN VARCHAR2) RETURN NUMBER IS
        v_n PLS_INTEGER;
    BEGIN
        UPDATE job SET lease_until = (SYSTIMESTAMP AT TIME ZONE 'UTC') + NUMTODSINTERVAL(c_lease_seconds, 'SECOND')
         WHERE id = p_job_id AND worker = p_worker AND status = 'RUNNING';
        v_n := SQL%ROWCOUNT;
        COMMIT;
        RETURN CASE WHEN v_n = 1 THEN 1 ELSE 0 END;
    END renew_lease;

    FUNCTION finish_job(p_job_id IN NUMBER, p_worker IN VARCHAR2) RETURN VARCHAR2 IS
        v_job   job%ROWTYPE;
        v_sub   submission%ROWTYPE;
        v_delay PLS_INTEGER;
        v_step  VARCHAR2(100 CHAR);
        v_error VARCHAR2(100 CHAR);
    BEGIN
        SELECT * INTO v_job FROM job WHERE id = p_job_id FOR UPDATE;
        IF v_job.worker IS NULL OR v_job.worker <> p_worker OR v_job.status <> 'RUNNING' THEN
            ROLLBACK;
            RETURN v_job.status;   -- taken over by another worker after our lease ran out: theirs now
        END IF;
        SELECT * INTO v_sub FROM submission WHERE id = v_job.submission_id;
        IF v_sub.status = 'DONE' THEN
            UPDATE job SET status = 'DONE', finished_at = (SYSTIMESTAMP AT TIME ZONE 'UTC'), lease_until = NULL WHERE id = p_job_id;
            v_job.status := 'DONE';
        ELSIF v_job.attempts < v_job.max_attempts THEN
            v_delay := c_backoff_seconds * v_job.attempts;
            v_error := v_sub.step;
            v_step := 'Queued: retry ' || (v_job.attempts + 1) || ' of ' || v_job.max_attempts
                      || ' in ' || v_delay || 's';
            UPDATE job SET status = 'QUEUED', lease_until = NULL, available_at = (SYSTIMESTAMP AT TIME ZONE 'UTC') + NUMTODSINTERVAL(v_delay, 'SECOND'),
                           error_text = v_error
             WHERE id = p_job_id;
            UPDATE submission SET status = 'PROCESSING', step = v_step WHERE id = v_job.submission_id;
            note(v_job.submission_id, 'Attempt ' || v_job.attempts || ' failed (' || v_error || '); ' || v_step, 'WARN');
            v_job.status := 'QUEUED';
        ELSE
            give_up(v_job, v_sub.step);
            v_job.status := 'FAILED';
        END IF;
        COMMIT;
        RETURN v_job.status;
    END finish_job;

    FUNCTION add_audit_event(p_submission_id IN NUMBER,
                             p_actor         IN VARCHAR2,
                             p_action        IN VARCHAR2,
                             p_target        IN VARCHAR2 DEFAULT NULL,
                             p_before        IN CLOB DEFAULT NULL,
                             p_after         IN CLOB DEFAULT NULL,
                             p_reason        IN VARCHAR2 DEFAULT NULL) RETURN NUMBER IS
        v_id NUMBER;
    BEGIN
        INSERT INTO audit_event (submission_id, actor, action, target, before_json, after_json, reason)
        VALUES (p_submission_id, p_actor, p_action, p_target,
                NVL(p_before, '{}'), NVL(p_after, '{}'), p_reason)
        RETURNING id INTO v_id;
        RETURN v_id;
    END add_audit_event;

    FUNCTION save_rule_results(p_submission_id IN NUMBER,
                               p_run_id        IN VARCHAR2,
                               p_rules_version IN VARCHAR2,
                               p_rows          IN rule_result_tab) RETURN PLS_INTEGER IS
    BEGIN
        IF p_rows.COUNT = 0 THEN
            RETURN 0;
        END IF;
        FORALL i IN INDICES OF p_rows
            INSERT INTO rule_result (submission_id, run_id, rule_id, rules_version, title, source_clause,
                                     outcome, message, input_field_ids, waived)
            VALUES (p_submission_id, p_run_id, p_rows(i).rule_id, p_rules_version, p_rows(i).title,
                    p_rows(i).source_clause, p_rows(i).outcome, p_rows(i).message,
                    NVL(p_rows(i).input_field_ids, '[]'), NVL(p_rows(i).waived, 0));
        RETURN SQL%ROWCOUNT;
    END save_rule_results;

    PROCEDURE supersede_fields(p_submission_id IN  NUMBER,
                               p_entity_key    IN  VARCHAR2,
                               p_field_name    IN  VARCHAR2,
                               p_extra_ids     IN  SYS.ODCINUMBERLIST DEFAULT NULL,
                               p_batch_size    IN  PLS_INTEGER DEFAULT 1000,
                               o_ids           OUT SYS.ODCINUMBERLIST,
                               o_failed        OUT PLS_INTEGER) IS
        TYPE t_ids IS TABLE OF field.id%TYPE INDEX BY PLS_INTEGER;
        v_batch     t_ids;
        v_failed_at DBMS_SQL.NUMBER_TABLE;
        v_extra     SYS.ODCINUMBERLIST := NVL(p_extra_ids, SYS.ODCINUMBERLIST());
        c           SYS_REFCURSOR;
        dml_errors  EXCEPTION;
        PRAGMA EXCEPTION_INIT(dml_errors, -24381);
    BEGIN
        o_ids := SYS.ODCINUMBERLIST();
        o_failed := 0;
        OPEN c FOR
            SELECT id FROM field
             WHERE submission_id = p_submission_id AND method <> 'human'
               AND status IN ('OK', 'LOW_CONFIDENCE')
               AND ((entity_key = p_entity_key AND field_name = p_field_name)
                    OR id IN (SELECT column_value FROM TABLE(v_extra)))
             ORDER BY id;
        LOOP
            FETCH c BULK COLLECT INTO v_batch LIMIT p_batch_size;
            EXIT WHEN v_batch.COUNT = 0;
            v_failed_at.DELETE;
            BEGIN
                FORALL i IN 1 .. v_batch.COUNT SAVE EXCEPTIONS
                    UPDATE field
                       SET status = 'SUPERSEDED',
                           validation = JSON_MERGEPATCH(validation, '{"superseded_by_human": true}' RETURNING CLOB)
                     WHERE id = v_batch(i);
            EXCEPTION WHEN dml_errors THEN
                FOR j IN 1 .. SQL%BULK_EXCEPTIONS.COUNT LOOP
                    v_failed_at(SQL%BULK_EXCEPTIONS(j).ERROR_INDEX) := SQL%BULK_EXCEPTIONS(j).ERROR_CODE;
                END LOOP;
                o_failed := o_failed + SQL%BULK_EXCEPTIONS.COUNT;
            END;
            FOR i IN 1 .. v_batch.COUNT LOOP
                IF NOT v_failed_at.EXISTS(i) THEN
                    o_ids.EXTEND;
                    o_ids(o_ids.COUNT) := v_batch(i);
                END IF;
            END LOOP;
        END LOOP;
        CLOSE c;
    END supersede_fields;

    FUNCTION override_field(p_field_id IN NUMBER,
                            p_value    IN VARCHAR2,
                            p_reason   IN VARCHAR2,
                            p_actor    IN VARCHAR2) RETURN NUMBER IS
        v_old        field%ROWTYPE;
        v_status     submission.status%TYPE;
        v_new_id     NUMBER;
        v_new_value  VARCHAR2(4000 CHAR) := TRIM(p_value);
        v_reason     VARCHAR2(4000 CHAR) := TRIM(p_reason);
        v_ids        SYS.ODCINUMBERLIST;
        v_failed     PLS_INTEGER;
        v_ids_json   VARCHAR2(4000 CHAR) := '[';
        v_before     CLOB;
        v_after      CLOB;
        v_ignored    NUMBER;
    BEGIN
        IF v_reason IS NULL THEN
            RAISE_APPLICATION_ERROR(-20020, 'a reason is required');
        END IF;
        BEGIN
            SELECT * INTO v_old FROM field WHERE id = p_field_id;
        EXCEPTION WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(-20021, 'field not found');
        END;
        -- review._not_processing: human edits wait for a running job
        SELECT status INTO v_status FROM submission WHERE id = v_old.submission_id;
        IF v_status = 'PROCESSING' THEN
            RAISE_APPLICATION_ERROR(-20022, 'the submission is being processed; try again when it is done');
        END IF;

        -- review.human_field: the new human decision (the old row is kept, never overwritten)
        INSERT INTO field (submission_id, page_id, doc_type, entity_type, entity_key, field_name, field_value,
                           excerpt, method, confidence, evidence_verified, validation, status, overrides_field_id)
        VALUES (v_old.submission_id, v_old.page_id, v_old.doc_type,
                CASE WHEN INSTR(v_old.entity_key, ':') > 0
                     THEN SUBSTR(v_old.entity_key, 1, INSTR(v_old.entity_key, ':') - 1)
                     ELSE v_old.entity_key END,
                v_old.entity_key, v_old.field_name, v_new_value,
                p_actor || ': ' || v_reason, 'human', 1, 1, '{"human_decision": true}', 'OK', v_old.id)
        RETURNING id INTO v_new_id;
        -- any earlier human decision on the same fact is replaced (kept, not deleted)
        UPDATE field SET status = 'SUPERSEDED'
         WHERE submission_id = v_old.submission_id AND entity_key = v_old.entity_key
           AND field_name = v_old.field_name AND method = 'human' AND status = 'OK' AND id <> v_new_id;

        -- review._supersede_extracted
        supersede_fields(v_old.submission_id, v_old.entity_key, v_old.field_name, NULL, 1000, v_ids, v_failed);
        FOR i IN 1 .. v_ids.COUNT LOOP
            v_ids_json := v_ids_json || CASE WHEN i > 1 THEN ', ' END || v_ids(i);
        END LOOP;
        v_ids_json := v_ids_json || ']';

        SELECT JSON_OBJECT('value' VALUE v_old.field_value, 'field_id' VALUE v_old.id RETURNING CLOB),
               JSON_OBJECT('value' VALUE v_new_value, 'field_id' VALUE v_new_id,
                           'superseded_field_ids' VALUE v_ids_json FORMAT JSON RETURNING CLOB)
          INTO v_before, v_after
          FROM dual;
        v_ignored := add_audit_event(v_old.submission_id, p_actor, 'field.override',
                                     'field:' || v_old.id || ' ' || v_old.entity_key || '.' || v_old.field_name,
                                     v_before, v_after, v_reason);

        -- a disagreement about this fact is settled by the edit: close it
        UPDATE conflict
           SET status = 'RESOLVED',
               resolution = p_actor || ' corrected the value to ''' || v_new_value || ''': ' || v_reason
         WHERE submission_id = v_old.submission_id AND status = 'OPEN'
           AND entity_key = v_old.entity_key AND field_name = v_old.field_name;
        RETURN v_new_id;
    END override_field;

    FUNCTION latest_rule_results(p_submission_id IN NUMBER) RETURN SYS_REFCURSOR IS
        v_rc SYS_REFCURSOR;
    BEGIN
        OPEN v_rc FOR
            SELECT r.*
              FROM rule_result r
             WHERE r.submission_id = p_submission_id
               AND r.run_id = (SELECT l.run_id FROM rule_result l
                                WHERE l.id = (SELECT MAX(m.id) FROM rule_result m
                                               WHERE m.submission_id = p_submission_id));
        RETURN v_rc;
    END latest_rule_results;

END insurance_pkg;
/

SHOW ERRORS

-- fail the script if the package did not compile
DECLARE
    v_n PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_n FROM user_errors WHERE name = 'INSURANCE_PKG';
    IF v_n > 0 THEN
        RAISE_APPLICATION_ERROR(-20000, 'insurance_pkg has ' || v_n || ' compile error(s)');
    END IF;
END;
/

PROMPT 02_insurance_pkg.sql done
