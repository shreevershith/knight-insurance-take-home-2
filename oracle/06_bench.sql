-- &1 = index state label. Times the baseline page and option A. Reads = "session logical reads" (buffer gets).
DECLARE
  v_ids   SYS.ODCINUMBERLIST;
  v_list  VARCHAR2(4000);
  v_cnt   NUMBER;
  v_n     PLS_INTEGER;
  v_clob  CLOB;
  v_sid   NUMBER;
  v_c     SYS_REFCURSOR;
  v_t0    TIMESTAMP;
  v_r0    NUMBER;
  v_deep  PLS_INTEGER;
  FUNCTION reads RETURN NUMBER IS v NUMBER;
  BEGIN
    SELECT m.value INTO v FROM v$mystat m JOIN v$statname s ON s.statistic# = m.statistic# WHERE s.name = 'session logical reads';
    RETURN v;
  END;
  FUNCTION ms (p_t0 TIMESTAMP) RETURN NUMBER IS d INTERVAL DAY TO SECOND := SYSTIMESTAMP - p_t0;
  BEGIN
    RETURN EXTRACT(SECOND FROM d) * 1000 + EXTRACT(MINUTE FROM d) * 60000;
  END;
  PROCEDURE out (p_label VARCHAR2, p_reps PLS_INTEGER, p_rows NUMBER) IS
  BEGIN
    DBMS_OUTPUT.PUT_LINE(RPAD(p_label, 52) || ' reps=' || LPAD(p_reps, 3) || '  rows/call=' || LPAD(p_rows, 6)
      || '  ms/call=' || LPAD(TO_CHAR(ROUND(ms(v_t0) / p_reps, 3), 'FM9990.000'), 9)
      || '  buffers/call=' || ROUND((reads - v_r0) / p_reps));
  END;
  -- one page of 50 submissions at the given offset: ids into v_ids
  PROCEDURE page (p_off PLS_INTEGER) IS
  BEGIN
    v_ids := SYS.ODCINUMBERLIST();
    FOR r IN (SELECT * FROM submission ORDER BY id DESC OFFSET p_off ROWS FETCH FIRST 50 ROWS ONLY) LOOP
      v_ids.EXTEND; v_ids(v_ids.COUNT) := r.id;
    END LOOP;
  END;
  PROCEDURE names IS
  BEGIN
    OPEN v_c FOR 'SELECT submission_id, field_value FROM field WHERE submission_id IN (' || v_list
      || q'[) AND entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK']';
    LOOP FETCH v_c INTO v_sid, v_clob; EXIT WHEN v_c%NOTFOUND; END LOOP;
    CLOSE v_c;
  END;
BEGIN
  DBMS_OUTPUT.PUT_LINE('--- field index state: &1');
  -- BASELINE: what the page runs today
  v_t0 := SYSTIMESTAMP; v_r0 := reads; v_n := 0;
  FOR i IN 1 .. 3 LOOP
    FOR r IN (SELECT * FROM submission ORDER BY id DESC) LOOP v_n := v_n + 1; END LOOP;
  END LOOP;
  out('BASELINE all submissions (SELECT * ... ORDER BY id DESC)', 3, v_n / 3);
  v_t0 := SYSTIMESTAMP; v_r0 := reads; v_n := 0;
  FOR i IN 1 .. 3 LOOP
    OPEN v_c FOR q'[SELECT submission_id, field_value FROM field WHERE entity_key = 'applicant' AND field_name = 'business_name' AND status = 'OK']';
    LOOP FETCH v_c INTO v_sid, v_clob; EXIT WHEN v_c%NOTFOUND; v_n := v_n + 1; END LOOP;
    CLOSE v_c;
  END LOOP;
  out('BASELINE Q3 company names for all', 3, v_n / 3);
  -- OPTION A, newest page (what the index page shows)
  page(0);
  SELECT LISTAGG(column_value, ',') WITHIN GROUP (ORDER BY column_value) INTO v_list FROM TABLE(v_ids);
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 200 LOOP page(0); END LOOP;
  out('A1 page of 50 submissions (offset 0)', 200, 50);
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 200 LOOP names; END LOOP;
  out('A2 company names for those 50 (IN list)', 200, 50);
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 200 LOOP SELECT COUNT(*) INTO v_cnt FROM submission; END LOOP;
  out('A3 COUNT(*) FROM submission (for "N received")', 200, 1);
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 200 LOOP page(0); names; SELECT COUNT(*) INTO v_cnt FROM submission; END LOOP;
  out('A  whole page: A1 + A2 + A3', 200, 50);
  -- OPTION A, a page deep in the list (OFFSET grows with the page number)
  v_deep := 24950;
  page(v_deep);
  SELECT LISTAGG(column_value, ',') WITHIN GROUP (ORDER BY column_value) INTO v_list FROM TABLE(v_ids);
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 200 LOOP page(v_deep); names; SELECT COUNT(*) INTO v_cnt FROM submission; END LOOP;
  out('A  whole page at offset 24,950 (page 500)', 200, 50);
END;
/
