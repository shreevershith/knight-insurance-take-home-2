DECLARE
  v_n PLS_INTEGER := 0; v_t0 TIMESTAMP; v_r0 NUMBER;
  FUNCTION reads RETURN NUMBER IS v NUMBER;
  BEGIN
    SELECT m.value INTO v FROM v$mystat m JOIN v$statname s ON s.statistic# = m.statistic# WHERE s.name = 'session logical reads';
    RETURN v;
  END;
BEGIN
  v_t0 := SYSTIMESTAMP; v_r0 := reads;
  FOR i IN 1 .. 3 LOOP
    FOR r IN (SELECT * FROM submission ORDER BY id DESC) LOOP v_n := v_n + 1; END LOOP;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('B all submissions incl. company_name (replaces baseline + Q3)  reps=  3  rows/call=' || v_n / 3
    || '  ms/call=' || TO_CHAR(ROUND((EXTRACT(SECOND FROM (SYSTIMESTAMP - v_t0)) * 1000 + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_t0)) * 60000) / 3, 1), 'FM99990.0')
    || '  buffers/call=' || ROUND((reads - v_r0) / 3));
END;
/
