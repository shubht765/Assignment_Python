/* =====================================================================
   etl file replayer - R03: PREVIEW (safe in the real database)
   Shows what the replayer would pick up and which configs it would reject,
   without changing anything: everything runs inside a transaction that is
   rolled back at the end.
   ===================================================================== */
SET NOCOUNT ON;
BEGIN TRAN;

EXEC dbo.usp_etl_replay_prepare @include_never_run = N'0', @only_config_id = N'';

SELECT TOP 1 batch_id, status, message, items_total FROM dbo.etl_file_replay_batch ORDER BY started_at DESC;

-- what the taskflow would read, row by row (the exact query of mt_RPL_02_Read_Item)
SELECT seq, config_id, file_name, target_table, load_type, cfg_ok, config_issue,
       CASE fmt WHEN 1 THEN 'caret (mt_RPL_04)' WHEN 2 THEN 'pipe (mt_RPL_05)' ELSE 'unknown' END AS load_task,
       collect_enabled, runtime_environment, source_directory, source_file_pattern, onelake_target_dir, prior_error
FROM   dbo.v_etl_replay_current
ORDER  BY seq;

ROLLBACK;
GO
