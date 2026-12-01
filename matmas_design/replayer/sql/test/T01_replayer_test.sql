/* =====================================================================
   TEST ONLY - walks the replayer SQL exactly as tf_RPL_100 calls it
   (on a database prepared with T00 + R01 + R02). Expected results in comments.
   ===================================================================== */
SET NOCOUNT ON;

PRINT '--- 1. main flow running (a NULL status) -> BLOCKED, nothing queued';
UPDATE dbo.etl_file_load_config_20_11 SET status = NULL WHERE config_id = 2;
EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'';
SELECT TOP 1 status, message, items_total FROM dbo.etl_file_replay_batch ORDER BY started_at DESC;
UPDATE dbo.etl_file_load_config_20_11 SET status = N'FAILED' WHERE config_id = 2;
WAITFOR DELAY '00:00:01';   -- batch ids are per second

PRINT '--- 2. prepare: config 3 is replay-disabled (R02); configs 1, 2, 4 queued; 4 rejected (same table as 2 in this replay)';
EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'';
SELECT TOP 1 status, message, items_total FROM dbo.etl_file_replay_batch ORDER BY started_at DESC;

PRINT '--- 3. what mt_RPL_02_Read_Item reads (same query as the mapping), item by item';
SELECT 1 AS dummy, CAST(items_total AS NVARCHAR(10)) AS items_total, CAST(replay_id AS NVARCHAR(20)) AS replay_id,
       CAST(config_id AS NVARCHAR(10)) AS config_id, CAST(file_name AS NVARCHAR(500)) AS file_name,
       CAST(fmt AS NVARCHAR(2)) AS fmt, CAST(cfg_ok AS NVARCHAR(2)) AS cfg_ok, CAST(config_issue AS NVARCHAR(1000)) AS config_issue,
       CAST(source_file_pattern AS NVARCHAR(200)) AS source_file_pattern, CAST(onelake_target_dir AS NVARCHAR(500)) AS onelake_target_dir
FROM   dbo.v_etl_replay_current WHERE seq IN (TRY_CONVERT(INT, TRY_CONVERT(DECIMAL(18, 2), '1')), TRY_CONVERT(INT, TRY_CONVERT(DECIMAL(18, 2), '2.0')), 3);
SELECT COUNT(*) AS rows_for_seq_4 FROM dbo.v_etl_replay_current WHERE seq = TRY_CONVERT(INT, '4');   -- expected 0: loop ends

PRINT '--- 4. log results as mt_RPL_06 would (text parameters, a quote in the message)';
DECLARE @r1 NVARCHAR(20) = (SELECT CAST(replay_id AS NVARCHAR(20)) FROM dbo.v_etl_replay_current WHERE seq = 1),
        @r2 NVARCHAR(20) = (SELECT CAST(replay_id AS NVARCHAR(20)) FROM dbo.v_etl_replay_current WHERE seq = 2),
        @r3 NVARCHAR(20) = (SELECT CAST(replay_id AS NVARCHAR(20)) FROM dbo.v_etl_replay_current WHERE seq = 3);
-- config 1: loaded
EXEC dbo.usp_etl_replay_log_result @replay_id = @r1, @status = 'SUCCESS', @step = 'LOAD', @message = '', @rows_read = '2395',
     @rows_loaded = '2395', @rows_failed = '0', @run_id = '301', @start_time = '2026-12-01T15:10:02.000Z',
     @end_time = '2026-12-01T15:10:40.000Z', @probe_rows = '2395', @collected_files = '';
-- config 2: file missing, re-collect disabled (the taskflow doubles quotes before the Pre-SQL)
EXEC dbo.usp_etl_replay_log_result @replay_id = @r2, @status = 'FAILED', @step = 'PROBE',
     @message = 'file not found (re-collect not enabled for this config): Operation failed: Object(s) [src_vision_test.csv] not found, can''t read',
     @rows_read = '0', @rows_loaded = '0', @rows_failed = '0', @run_id = '', @start_time = '', @end_time = '',
     @probe_rows = '', @collected_files = '';
-- config 4: invalid config, logged without running anything
EXEC dbo.usp_etl_replay_log_result @replay_id = @r3, @status = 'FAILED', @step = 'CONFIG',
     @message = 'invalid config: see config_issue', @rows_read = '0', @rows_loaded = '0', @rows_failed = '0', @run_id = '',
     @start_time = '', @end_time = '', @probe_rows = '', @collected_files = '';
EXEC dbo.usp_etl_replay_finish;

PRINT '--- 5. results: config status, new audit rows, replay history';
SELECT config_id, status, start_date, end_date FROM dbo.etl_file_load_config_20_11 ORDER BY config_id;
-- expected: 1 SUCCESS, 2 FAILED, 3 FAILED (not touched, replay disabled), 4 FAILED
SELECT audit_id, run_id, config_id, file_name, status, rows_read, rows_loaded, error_message FROM dbo.etl_file_load_audit WHERE audit_id > 4 ORDER BY audit_id;
SELECT batch_id, batch_status, batch_message, seq, config_id, outcome, step, LEFT(message, 90) AS message, rows_loaded
FROM   dbo.v_etl_replay_history ORDER BY batch_started, seq;

PRINT '--- 6. run again: config 1 is SUCCESS now -> not picked; config 2 and 4 again (attempt 2 of 3)';
WAITFOR DELAY '00:00:01';
EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'';
SELECT seq, config_id, cfg_ok, config_issue FROM dbo.v_etl_replay_current ORDER BY seq;
EXEC dbo.usp_etl_replay_finish;

PRINT '--- 7. one config only, with the shared-target guard: config 4 alone now conflicts with nothing in the batch';
WAITFOR DELAY '00:00:01';
EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'4';
SELECT seq, config_id, cfg_ok, config_issue, source_file_pattern FROM dbo.v_etl_replay_current;
EXEC dbo.usp_etl_replay_finish;

PRINT '--- 8. attempts per day: after 3 replays of config 2 today it is no longer picked';
UPDATE dbo.etl_file_replay_config SET max_attempts_per_day = 1 WHERE config_id = 2;
WAITFOR DELAY '00:00:01';
EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'2';
SELECT TOP 1 status, message, items_total FROM dbo.etl_file_replay_batch ORDER BY started_at DESC;   -- expected: nothing to replay
GO
