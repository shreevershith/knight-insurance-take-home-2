-- The open-conflict count of the index page, as SQLAlchemy's Oracle dialect renders it (literal_binds, no renames needed):
--   SELECT conflict.submission_id, count(*) AS count_1 FROM conflict
--   WHERE conflict.submission_id IN (<ids of the page>) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id
-- Scratch conflict rows go on submissions inside page 1 and page 2 of the 50,000-submission data, are checked, then rolled back.
SET ECHO OFF FEEDBACK OFF SERVEROUTPUT ON
DECLARE
  v_ids   VARCHAR2(4000);
  v_p1    SYS.ODCINUMBERLIST := SYS.ODCINUMBERLIST();
  v_p2    SYS.ODCINUMBERLIST := SYS.ODCINUMBERLIST();
  v_fail  PLS_INTEGER := 0;
  v_c     SYS_REFCURSOR;
  v_sid   NUMBER; v_n NUMBER;
  TYPE t_map IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
  v_got   t_map;
  PROCEDURE conflict (p_sub NUMBER, p_status VARCHAR2) IS
  BEGIN
    INSERT INTO conflict (submission_id, kind, entity_key, field_name, status) VALUES (p_sub, 'CONFLICT', 'applicant', 'phone', p_status);
  END;
  PROCEDURE run_page (p_label VARCHAR2, p_off PLS_INTEGER, p_expect t_map) IS
    v_list VARCHAR2(4000); v_rows PLS_INTEGER := 0;
  BEGIN
    SELECT LISTAGG(id, ',') WITHIN GROUP (ORDER BY id DESC) INTO v_list
      FROM (SELECT id FROM submission ORDER BY id DESC OFFSET p_off ROWS FETCH FIRST 50 ROWS ONLY);
    v_got.DELETE;
    OPEN v_c FOR 'SELECT conflict.submission_id, count(*) AS count_1 FROM conflict WHERE conflict.submission_id IN (' || v_list
      || q'[) AND conflict.status = 'OPEN' GROUP BY conflict.submission_id]';
    LOOP FETCH v_c INTO v_sid, v_n; EXIT WHEN v_c%NOTFOUND; v_got(v_sid) := v_n; v_rows := v_rows + 1; END LOOP;
    CLOSE v_c;
    DBMS_OUTPUT.PUT_LINE(p_label || ': ' || v_rows || ' rows returned, expected ' || p_expect.COUNT);
    DECLARE k PLS_INTEGER := p_expect.FIRST; BEGIN
      WHILE k IS NOT NULL LOOP
        IF NOT v_got.EXISTS(k) OR v_got(k) != p_expect(k) THEN v_fail := v_fail + 1; DBMS_OUTPUT.PUT_LINE('  FAIL submission ' || k || ' expected ' || p_expect(k)); END IF;
        DBMS_OUTPUT.PUT_LINE('  submission ' || k || ' -> ' || CASE WHEN v_got.EXISTS(k) THEN TO_CHAR(v_got(k)) ELSE 'absent' END || ' (expected ' || p_expect(k) || ')');
        k := p_expect.NEXT(k);
      END LOOP; END;
    IF v_got.COUNT != p_expect.COUNT THEN v_fail := v_fail + 1; DBMS_OUTPUT.PUT_LINE('  FAIL: unexpected extra rows'); END IF;
  END;
  PROCEDURE ids (p_off PLS_INTEGER, p_out OUT SYS.ODCINUMBERLIST) IS
  BEGIN
    SELECT id BULK COLLECT INTO p_out FROM (SELECT id FROM submission ORDER BY id DESC OFFSET p_off ROWS FETCH FIRST 50 ROWS ONLY) ORDER BY id DESC;
  END;
  PROCEDURE ex1 (p_exp IN OUT t_map, p_sub NUMBER, p_n NUMBER) IS BEGIN p_exp(p_sub) := p_n; END;
  PROCEDURE check_pages IS
    e1 t_map; e2 t_map;
  BEGIN
    ex1(e1, v_p1(1), 2); ex1(e1, v_p1(6), 1);      -- page 1: 2 open on the newest, 1 open on the 6th; the 11th has only a resolved one
    ex1(e2, v_p2(1), 3);                           -- page 2: 3 open on its newest
    run_page('page 1', 0, e1);
    run_page('page 2', 50, e2);
  END;
BEGIN
  ids(0, v_p1); ids(50, v_p2);
  conflict(v_p1(1), 'OPEN'); conflict(v_p1(1), 'OPEN'); conflict(v_p1(1), 'RESOLVED');
  conflict(v_p1(6), 'OPEN');
  conflict(v_p1(11), 'RESOLVED');
  conflict(v_p2(1), 'OPEN'); conflict(v_p2(1), 'OPEN'); conflict(v_p2(1), 'OPEN');
  DBMS_OUTPUT.PUT_LINE('scratch conflict rows inserted: 8 (page 1: ids ' || v_p1(1) || ', ' || v_p1(6) || ', ' || v_p1(11) || '; page 2: id ' || v_p2(1) || ')');
  check_pages;
  DBMS_OUTPUT.PUT_LINE(CASE WHEN v_fail = 0 THEN 'PASS' ELSE 'FAIL (' || v_fail || ')' END);
  ROLLBACK;
END;
/
SELECT 'conflict rows left after rollback: ' || COUNT(*) FROM conflict;
