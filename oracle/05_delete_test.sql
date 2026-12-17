-- Isolates the slow delete: a self-referencing FK on field.overrides_field_id, with and without an index on it.
-- Sample = N rows copied from the real field table (default 50,000), loaded into a scratch table with the same
-- primary key and the same self-referencing FK. Run as the insurance user. Usage: @05_delete_test.sql 50000
SET ECHO OFF FEEDBACK OFF VERIFY OFF SERVEROUTPUT ON SIZE UNLIMITED LINESIZE 200
DEFINE n = &1

BEGIN
  FOR t IN (SELECT table_name FROM user_tables WHERE table_name IN ('FIELD_SAMPLE_SRC', 'FIELD_DEL_TEST')) LOOP
    EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' PURGE';
  END LOOP;
END;
/
-- the sample: first N rows of the real table by id; the same rows are reloaded for each run
CREATE TABLE field_sample_src AS SELECT * FROM (SELECT * FROM field ORDER BY id) WHERE ROWNUM <= &n;

CREATE OR REPLACE PROCEDURE del_test_run (p_label VARCHAR2, p_with_index BOOLEAN) AUTHID CURRENT_USER AS
  v_t0   PLS_INTEGER;
  v_n    PLS_INTEGER;
  v_a    SYS.ODCINUMBERLIST;
  v_b    SYS.ODCINUMBERLIST;
  FUNCTION stat (p_name VARCHAR2) RETURN NUMBER IS v NUMBER;
  BEGIN
    EXECUTE IMMEDIATE 'SELECT m.value FROM v$mystat m JOIN v$statname s ON s.statistic# = m.statistic# WHERE s.name = :n'
      INTO v USING p_name;
    RETURN v;
  END;
  PROCEDURE snap (p_out OUT SYS.ODCINUMBERLIST) IS
  BEGIN
    p_out := SYS.ODCINUMBERLIST(stat('session logical reads'), stat('table scans (long tables)'),
                                stat('table scans (short tables)'), stat('db block changes'));
  END;
BEGIN
  BEGIN EXECUTE IMMEDIATE 'DROP TABLE field_del_test PURGE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  EXECUTE IMMEDIATE 'CREATE TABLE field_del_test AS SELECT * FROM field_sample_src';
  EXECUTE IMMEDIATE 'ALTER TABLE field_del_test ADD CONSTRAINT field_del_test_pk PRIMARY KEY (id)';
  EXECUTE IMMEDIATE 'ALTER TABLE field_del_test ADD CONSTRAINT field_del_test_fk FOREIGN KEY (overrides_field_id) REFERENCES field_del_test (id)';
  IF p_with_index THEN
    EXECUTE IMMEDIATE 'CREATE INDEX ix_field_del_test_ovr ON field_del_test (overrides_field_id)';
  END IF;
  DBMS_STATS.GATHER_TABLE_STATS(USER, 'FIELD_DEL_TEST', cascade => TRUE);
  snap(v_a);
  v_t0 := DBMS_UTILITY.GET_TIME;
  EXECUTE IMMEDIATE 'DELETE FROM field_del_test';
  v_n := SQL%ROWCOUNT;
  snap(v_b);
  DBMS_OUTPUT.PUT_LINE(RPAD(p_label, 34) || ' rows=' || v_n
    || '  elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - v_t0) / 100, 'FM999990.00')
    || '  logical_reads=' || (v_b(1) - v_a(1))
    || '  long_scans=' || (v_b(2) - v_a(2))
    || '  short_scans=' || (v_b(3) - v_a(3))
    || '  block_changes=' || (v_b(4) - v_a(4)));
  ROLLBACK;
END;
/
SHOW ERRORS
SET TIMING OFF
PROMPT == FK enabled, NO index on overrides_field_id
EXEC del_test_run('A: no index', FALSE)
PROMPT == same sample reloaded, index on overrides_field_id created first
EXEC del_test_run('B: index on overrides_field_id', TRUE)
PROMPT == repeat A and B once more to see run-to-run spread
EXEC del_test_run('A again: no index', FALSE)
EXEC del_test_run('B again: index', TRUE)

DROP PROCEDURE del_test_run;
DROP TABLE field_del_test PURGE;
DROP TABLE field_sample_src PURGE;
