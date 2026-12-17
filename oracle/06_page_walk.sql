-- Walks every page of the index query on Oracle (the statement as SQLAlchemy renders it: ORDER BY id DESC, OFFSET n ROWS
-- FETCH FIRST 50 ROWS ONLY) and checks each submission is returned exactly once. 23 scratch submissions with identical
-- sender, subject, status and received_at are added first (and deleted after) so the total is not a multiple of 50.
SET ECHO OFF FEEDBACK OFF SERVEROUTPUT ON TIMING ON
INSERT INTO submission (sender, subject, status, received_at)
SELECT 'pagetest@scratch.test', 'same', 'DONE', TIMESTAMP '2026-01-01 00:00:00 +00:00' FROM dual CONNECT BY LEVEL <= 23;
COMMIT;
DECLARE
  v_total NUMBER; v_pages PLS_INTEGER; v_rows PLS_INTEGER := 0; v_dups PLS_INTEGER := 0; v_prev NUMBER := NULL; v_unordered PLS_INTEGER := 0;
  v_missing PLS_INTEGER; v_distinct PLS_INTEGER;
  TYPE t_seen IS TABLE OF PLS_INTEGER INDEX BY PLS_INTEGER;
  v_seen t_seen; v_c SYS_REFCURSOR; v_id NUMBER;
BEGIN
  SELECT COUNT(id) INTO v_total FROM submission;
  v_pages := CEIL(v_total / 50);
  FOR p IN 1 .. v_pages LOOP
    OPEN v_c FOR 'SELECT id FROM submission ORDER BY id DESC OFFSET ' || ((p - 1) * 50) || ' ROWS FETCH FIRST 50 ROWS ONLY';
    LOOP
      FETCH v_c INTO v_id; EXIT WHEN v_c%NOTFOUND;
      v_rows := v_rows + 1;
      IF v_seen.EXISTS(v_id) THEN v_dups := v_dups + 1; END IF;
      v_seen(v_id) := 1;
      IF v_prev IS NOT NULL AND v_id >= v_prev THEN v_unordered := v_unordered + 1; END IF;
      v_prev := v_id;
    END LOOP;
    CLOSE v_c;
  END LOOP;
  v_distinct := v_seen.COUNT;
  v_missing := v_total - v_distinct;
  DBMS_OUTPUT.PUT_LINE('total=' || v_total || ' pages=' || v_pages || ' rows returned over all pages=' || v_rows
    || ' distinct ids=' || v_distinct || ' duplicates=' || v_dups || ' missing=' || v_missing || ' out-of-order=' || v_unordered);
  DBMS_OUTPUT.PUT_LINE(CASE WHEN v_dups = 0 AND v_missing = 0 AND v_rows = v_total AND v_unordered = 0 THEN 'PASS' ELSE 'FAIL' END);
END;
/
DELETE FROM submission WHERE sender = 'pagetest@scratch.test';
COMMIT;
