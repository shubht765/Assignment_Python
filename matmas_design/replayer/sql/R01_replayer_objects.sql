/* =====================================================================
   etl file replayer - R01: tables, views and procedures
   Re-runs every config of dbo.etl_file_load_config_20_11 whose last load
   FAILED, through the same load logic as tf_metadata_driven_20_11, with:
     - config validation before anything runs (bad configs fail fast, with the reason)
     - a file check in OneLake (probe) and, when the file is missing, a re-collect
       from the source (Secure Agent folder / share / SFTP) through fi_P2O_100
     - protection against truncating a target with an empty file or with another
       config's data
     - one audit row per replayed config in dbo.etl_file_load_audit (via the existing
       dbo.usp_log_file_load) and the config status updated, exactly as the main flow does

   Main process objects are NOT changed. New objects only:
     dbo.etl_file_replay_config   per-config replay / re-collect settings (optional rows)
     dbo.etl_file_replay_batch    one row per replayer run
     dbo.etl_file_replay_queue    one row per config replayed in a run (the replay audit)
     dbo.v_etl_replay_current     the current batch, read row by row by the taskflow
     dbo.usp_etl_replay_prepare / _log_result / _finish

   Platform: SQL database in Fabric (T-SQL). Run after the main objects exist.
   ===================================================================== */
SET NOCOUNT ON;
GO

/* ---------------------------------------------------------------------
   1. dbo.etl_file_replay_config - optional, one row per config_id.
      No row = replay enabled, no re-collect, defaults below.
   --------------------------------------------------------------------- */
IF OBJECT_ID('dbo.etl_file_replay_config') IS NULL
CREATE TABLE dbo.etl_file_replay_config (
    config_id                   INT             NOT NULL,
    replay_enabled              BIT             NOT NULL  DEFAULT 1,
    collect_enabled             BIT             NOT NULL  DEFAULT 0,      -- 1 = file missing in OneLake -> re-collect from the source
    runtime_environment         NVARCHAR(100)   NULL,                     -- agent group that can reach the source (e.g. US.US02.01)
    source_directory            NVARCHAR(500)   NULL,                     -- folder on the agent / share path / SFTP folder
    source_file_pattern         NVARCHAR(200)   NULL,                     -- NULL = file part of file_name (e.g. src_jde_test.csv)
    onelake_target_dir          NVARCHAR(500)   NULL,                     -- NULL = lh_p2o_intg_dev/ + source_folder
    max_attempts_per_day        INT             NOT NULL  DEFAULT 3,
    allow_shared_target         BIT             NOT NULL  DEFAULT 0,      -- 1 = may truncate a table another config also loads
    notes                       NVARCHAR(500)   NULL,
    created_ts                  DATETIME2(3)    NOT NULL  DEFAULT SYSUTCDATETIME(),
    updated_ts                  DATETIME2(3)    NULL,
    CONSTRAINT pk_etl_file_replay_config PRIMARY KEY (config_id)
);
GO

/* ---------------------------------------------------------------------
   2. dbo.etl_file_replay_batch - one row per replayer run
   --------------------------------------------------------------------- */
IF OBJECT_ID('dbo.etl_file_replay_batch') IS NULL
CREATE TABLE dbo.etl_file_replay_batch (
    batch_id                    VARCHAR(30)     NOT NULL,
    status                      VARCHAR(20)     NOT NULL,                 -- RUNNING / DONE / BLOCKED / ABANDONED
    message                     NVARCHAR(1000)  NULL,
    items_total                 INT             NOT NULL  DEFAULT 0,
    items_success               INT             NULL,
    items_failed                INT             NULL,
    include_never_run           BIT             NOT NULL  DEFAULT 0,
    only_config_id              INT             NULL,
    started_at                  DATETIME2(3)    NOT NULL  DEFAULT SYSUTCDATETIME(),
    ended_at                    DATETIME2(3)    NULL,
    CONSTRAINT pk_etl_file_replay_batch PRIMARY KEY (batch_id)
);
GO

/* ---------------------------------------------------------------------
   3. dbo.etl_file_replay_queue - one row per config in a run; the
      snapshot of the config at queue time plus what the replay did.
   --------------------------------------------------------------------- */
IF OBJECT_ID('dbo.etl_file_replay_queue') IS NULL
CREATE TABLE dbo.etl_file_replay_queue (
    replay_id                   BIGINT          IDENTITY(1,1) NOT NULL,
    batch_id                    VARCHAR(30)     NOT NULL,
    seq                         INT             NOT NULL,
    config_id                   INT             NOT NULL,
    file_name                   NVARCHAR(500)   NULL,
    source_folder               NVARCHAR(500)   NULL,
    source_connection           NVARCHAR(200)   NULL,
    format_task                 NVARCHAR(100)   NULL,
    target_connection           NVARCHAR(200)   NULL,
    target_table                NVARCHAR(300)   NULL,
    load_type                   NVARCHAR(50)    NULL,
    prior_status                NVARCHAR(50)    NULL,
    prior_error                 NVARCHAR(1000)  NULL,
    config_issue                NVARCHAR(1000)  NULL,                     -- NULL = config is valid
    collect_enabled             BIT             NOT NULL  DEFAULT 0,
    runtime_environment         NVARCHAR(100)   NULL,
    source_directory            NVARCHAR(500)   NULL,
    source_file_pattern         NVARCHAR(200)   NULL,
    onelake_target_dir          NVARCHAR(500)   NULL,
    outcome                     VARCHAR(20)     NOT NULL  DEFAULT 'QUEUED', -- QUEUED / SUCCESS / FAILED / SKIPPED
    step                        VARCHAR(30)     NULL,                     -- CONFIG / PROBE / COLLECT / EMPTY_FILE / LOAD / FORMAT
    message                     NVARCHAR(2000)  NULL,
    probe_rows                  INT             NULL,
    collected_files             INT             NULL,
    rows_read                   INT             NULL,
    rows_loaded                 INT             NULL,
    rows_failed                 INT             NULL,
    run_id                      VARCHAR(30)     NULL,
    queued_at                   DATETIME2(3)    NOT NULL  DEFAULT SYSUTCDATETIME(),
    started_at                  DATETIME2(3)    NULL,
    ended_at                    DATETIME2(3)    NULL,
    CONSTRAINT pk_etl_file_replay_queue PRIMARY KEY (replay_id),
    CONSTRAINT uq_etl_file_replay_queue UNIQUE (batch_id, seq)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'ix_etl_file_replay_queue_config' AND object_id = OBJECT_ID('dbo.etl_file_replay_queue'))
CREATE INDEX ix_etl_file_replay_queue_config ON dbo.etl_file_replay_queue (config_id, queued_at);
GO

/* ---------------------------------------------------------------------
   4. dbo.v_etl_replay_current - the latest RUNNING batch, one row per item,
      with every value the taskflow needs (read by mt_RPL_02_Read_Item).
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.v_etl_replay_current AS
SELECT q.seq,
       CAST(COUNT(*) OVER () AS INT)                                              AS items_total,
       q.replay_id,
       q.batch_id,
       q.config_id,
       ISNULL(q.file_name, N'')                                                   AS file_name,
       ISNULL(q.source_folder, N'')                                               AS source_folder,
       ISNULL(q.source_connection, N'')                                           AS source_connection,
       ISNULL(q.format_task, N'')                                                 AS format_task,
       ISNULL(q.target_connection, N'')                                           AS target_connection,
       ISNULL(q.target_table, N'')                                                AS target_table,
       ISNULL(q.load_type, N'')                                                   AS load_type,
       CAST(CASE WHEN q.config_issue IS NULL THEN 1 ELSE 0 END AS INT)            AS cfg_ok,
       ISNULL(q.config_issue, N'')                                                AS config_issue,
       CAST(CASE WHEN q.format_task LIKE N'%caret%' THEN 1
                 WHEN q.format_task LIKE N'%pipe%'  THEN 2 ELSE 0 END AS INT)     AS fmt,
       CAST(CASE WHEN q.load_type = N'truncate_load' THEN 1 ELSE 0 END AS INT)    AS protect_empty,
       CAST(q.collect_enabled AS INT)                                             AS collect_enabled,
       ISNULL(q.runtime_environment, N'')                                         AS runtime_environment,
       ISNULL(q.source_directory, N'')                                            AS source_directory,
       ISNULL(q.source_file_pattern, N'')                                         AS source_file_pattern,
       ISNULL(q.onelake_target_dir, N'')                                          AS onelake_target_dir,
       ISNULL(q.prior_error, N'')                                                 AS prior_error
FROM   dbo.etl_file_replay_queue q
WHERE  q.batch_id = (SELECT TOP 1 b.batch_id FROM dbo.etl_file_replay_batch b
                     WHERE b.status = 'RUNNING' ORDER BY b.started_at DESC);
GO

/* ---------------------------------------------------------------------
   5. dbo.usp_etl_replay_prepare - snapshot the configs to replay.
      Candidates: active configs with status FAILED (+ NULL = never finished,
      when @include_never_run = 1), replay enabled, fewer attempts today than
      max_attempts_per_day; ordered by load_order. Each one is validated here,
      so a broken config fails fast with a clear reason instead of a load error.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_etl_replay_prepare
    @include_never_run  NVARCHAR(10) = N'0',     -- passed as text by the mapping task
    @only_config_id     NVARCHAR(10) = N''       -- '' = all failed configs
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @batch_id   VARCHAR(30) = 'RPL' + FORMAT(SYSUTCDATETIME(), 'yyyyMMddHHmmss'),
            @never      BIT = CASE WHEN @include_never_run IN (N'1', N'Y', N'y', N'true') THEN 1 ELSE 0 END,
            @only       INT = TRY_CONVERT(INT, NULLIF(LTRIM(RTRIM(@only_config_id)), N'')),
            @today      DATE = CAST(SYSUTCDATETIME() AS DATE),
            @n          INT;

    -- a run that died mid-way leaves a RUNNING batch: close it so its rows are not read again
    UPDATE dbo.etl_file_replay_queue SET outcome = 'SKIPPED', message = N'batch abandoned (replayer stopped before this item)'
    WHERE  outcome = 'QUEUED'
      AND  batch_id IN (SELECT batch_id FROM dbo.etl_file_replay_batch WHERE status = 'RUNNING');
    UPDATE dbo.etl_file_replay_batch SET status = 'ABANDONED', ended_at = SYSUTCDATETIME()
    WHERE  status = 'RUNNING';

    -- the main flow resets every status to NULL when it starts (mt_log_status_intial): a NULL
    -- status on an active config means tf_metadata_driven_20_11 is running, or died mid-way.
    -- Do not compete with it. Run with @include_never_run = 1 once you know it is not running:
    -- then the NULL configs are replayed too.
    IF @never = 0 AND EXISTS (SELECT 1 FROM dbo.etl_file_load_config_20_11 WHERE active_flag = 1 AND status IS NULL)
    BEGIN
        INSERT INTO dbo.etl_file_replay_batch (batch_id, status, message, include_never_run, only_config_id, ended_at)
        VALUES (@batch_id, 'BLOCKED',
                N'an active config has status NULL: the main flow is running or stopped mid-way. '
              + N'Re-run the replayer with p_include_never_run = 1 when it is not running.', @never, @only, SYSUTCDATETIME());
        RETURN;
    END

    ;WITH last_audit AS (
        SELECT config_id, error_message,
               ROW_NUMBER() OVER (PARTITION BY config_id ORDER BY audit_id DESC) AS rn
        FROM   dbo.etl_file_load_audit
    ),
    attempts AS (
        SELECT config_id, COUNT(*) AS n
        FROM   dbo.etl_file_replay_queue
        WHERE  CAST(queued_at AS DATE) = @today AND outcome IN ('SUCCESS', 'FAILED')
        GROUP  BY config_id
    ),
    cand AS (
        SELECT c.config_id, c.file_name, c.source_folder, c.source_connection, c.format_task,
               c.target_connection, c.target_table, c.load_type, c.load_order, c.status,
               la.error_message,
               ISNULL(r.collect_enabled, 0)          AS collect_enabled,
               r.runtime_environment, r.source_directory,
               COALESCE(NULLIF(r.source_file_pattern, N''),
                        RIGHT(c.file_name, CHARINDEX(N'/', REVERSE(c.file_name) + N'/') - 1)) AS source_file_pattern,
               COALESCE(NULLIF(r.onelake_target_dir, N''),
                        N'lh_p2o_intg_dev/' + LEFT(c.source_folder, LEN(c.source_folder)
                             - CASE WHEN RIGHT(c.source_folder, 1) = N'/' THEN 1 ELSE 0 END)) AS onelake_target_dir,
               ISNULL(r.allow_shared_target, 0)      AS allow_shared_target,
               erp.folder                            AS erp_folder
        FROM   dbo.etl_file_load_config_20_11 c
        -- ERP folder = the path segment after landing/ (JDE, Vision, SAP ...)
        CROSS  APPLY (SELECT SUBSTRING(ISNULL(c.file_name, N''), CHARINDEX(N'/landing/', ISNULL(c.file_name, N'')) + 9, 500) AS rest) lr
        CROSS  APPLY (SELECT CASE WHEN CHARINDEX(N'/landing/', ISNULL(c.file_name, N'')) = 0 THEN N''
                                  ELSE LEFT(lr.rest, CHARINDEX(N'/', lr.rest + N'/') - 1) END AS folder) erp
        LEFT   JOIN dbo.etl_file_replay_config r ON r.config_id = c.config_id
        LEFT   JOIN last_audit la ON la.config_id = c.config_id AND la.rn = 1
        LEFT   JOIN attempts a ON a.config_id = c.config_id
        WHERE  c.active_flag = 1
          AND  (c.status = 'FAILED' OR (@never = 1 AND c.status IS NULL))
          AND  ISNULL(r.replay_enabled, 1) = 1
          AND  ISNULL(a.n, 0) < ISNULL(r.max_attempts_per_day, 3)
          AND  (@only IS NULL OR c.config_id = @only)
    ),
    ranked AS (
        -- two failed configs that truncate-load the same table would wipe each other in one replay
        SELECT cand.*,
               ROW_NUMBER() OVER (PARTITION BY target_table, load_type ORDER BY load_order, config_id) AS target_rank,
               FIRST_VALUE(config_id) OVER (PARTITION BY target_table, load_type ORDER BY load_order, config_id) AS target_first
        FROM   cand
    ),
    checked AS (
        SELECT ranked.*,
               NULLIF(CONCAT_WS(N'; ',
                   CASE WHEN NULLIF(LTRIM(RTRIM(file_name)), N'') IS NULL THEN N'file_name is empty' END,
                   CASE WHEN NULLIF(LTRIM(RTRIM(file_name)), N'') IS NOT NULL
                         AND CHARINDEX(N'.', source_file_pattern) = 0 AND CHARINDEX(N'*', source_file_pattern) = 0
                        THEN N'file_name has no file part (' + file_name + N' looks like a folder)' END,
                   CASE WHEN NULLIF(LTRIM(RTRIM(source_folder)), N'') IS NULL THEN N'source_folder is empty' END,
                   CASE WHEN NULLIF(LTRIM(RTRIM(source_folder)), N'') IS NOT NULL AND file_name NOT LIKE source_folder + N'%'
                        THEN N'file_name is not under source_folder' END,
                   CASE WHEN ISNULL(format_task, N'') NOT LIKE N'%caret%' AND ISNULL(format_task, N'') NOT LIKE N'%pipe%'
                        THEN N'unknown format_task ' + ISNULL(format_task, N'(empty)') END,
                   CASE WHEN NULLIF(source_connection, N'') IS NULL THEN N'source_connection is empty' END,
                   CASE WHEN NULLIF(target_connection, N'') IS NULL THEN N'target_connection is empty' END,
                   CASE WHEN erp_folder <> N'' AND NULLIF(target_table, N'') IS NOT NULL
                         AND LOWER(target_table) NOT LIKE N'%' + LOWER(erp_folder) + N'%'
                        THEN N'target table ' + target_table + N' does not match the ERP folder ' + erp_folder END,
                   CASE WHEN NULLIF(target_table, N'') IS NULL THEN N'target_table is empty'
                        WHEN OBJECT_ID(REPLACE(REPLACE(target_table, N'/TABLE/', N'.'), N'/VIEW/', N'.')) IS NULL
                        THEN N'target table ' + target_table + N' does not exist' END,
                   CASE WHEN load_type = N'truncate_load' AND allow_shared_target = 0 AND EXISTS (
                            SELECT 1 FROM dbo.etl_file_load_config_20_11 o
                            WHERE  o.config_id <> ranked.config_id AND o.active_flag = 1
                              AND  o.target_table = ranked.target_table AND o.status = 'SUCCESS')
                        THEN N'target ' + target_table + N' is also truncate-loaded by config '
                             + (SELECT STRING_AGG(CAST(o.config_id AS NVARCHAR(10)), N',') FROM dbo.etl_file_load_config_20_11 o
                                WHERE o.config_id <> ranked.config_id AND o.active_flag = 1
                                  AND o.target_table = ranked.target_table AND o.status = 'SUCCESS')
                             + N' (SUCCESS): replaying would wipe its rows (set allow_shared_target = 1 to allow)' END,
                   CASE WHEN load_type = N'truncate_load' AND allow_shared_target = 0 AND target_rank > 1
                        THEN N'target ' + target_table + N' is also truncate-loaded by config '
                             + CAST(target_first AS NVARCHAR(10)) + N' in this replay (set allow_shared_target = 1 to allow)' END,
                   CASE WHEN collect_enabled = 1 AND (NULLIF(runtime_environment, N'') IS NULL OR NULLIF(source_directory, N'') IS NULL)
                        THEN N'collect_enabled but runtime_environment / source_directory missing in dbo.etl_file_replay_config' END
               ), N'') AS config_issue
        FROM   ranked
    )
    INSERT INTO dbo.etl_file_replay_queue (batch_id, seq, config_id, file_name, source_folder, source_connection, format_task,
                target_connection, target_table, load_type, prior_status, prior_error, config_issue, collect_enabled,
                runtime_environment, source_directory, source_file_pattern, onelake_target_dir)
    SELECT @batch_id, ROW_NUMBER() OVER (ORDER BY load_order, config_id), config_id, file_name, source_folder, source_connection,
           format_task, target_connection, target_table, load_type, ISNULL(status, N'(never finished)'), LEFT(error_message, 1000),
           config_issue, collect_enabled, runtime_environment, source_directory, source_file_pattern, onelake_target_dir
    FROM   checked;
    SET @n = @@ROWCOUNT;

    INSERT INTO dbo.etl_file_replay_batch (batch_id, status, message, items_total, include_never_run, only_config_id, ended_at)
    VALUES (@batch_id, CASE WHEN @n = 0 THEN 'DONE' ELSE 'RUNNING' END,
            CASE WHEN @n = 0 THEN N'nothing to replay' ELSE CONCAT(@n, N' config(s) queued') END,
            @n, @never, @only, CASE WHEN @n = 0 THEN SYSUTCDATETIME() END);
END
GO

/* ---------------------------------------------------------------------
   6. dbo.usp_etl_replay_log_result - called once per item by mt_RPL_06.
      Updates the queue row, the config status/dates (same columns the main
      flow's mt_log_status_final updates) and writes the audit row through the
      main flow's own dbo.usp_log_file_load. All inputs arrive as text.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_etl_replay_log_result
    @replay_id        NVARCHAR(20),
    @status           NVARCHAR(20),        -- SUCCESS / FAILED
    @step             NVARCHAR(30),
    @message          NVARCHAR(2000) = N'',
    @rows_read        NVARCHAR(20)   = N'',
    @rows_loaded      NVARCHAR(20)   = N'',
    @rows_failed      NVARCHAR(20)   = N'',
    @run_id           NVARCHAR(30)   = N'',
    @start_time       NVARCHAR(50)   = N'',
    @end_time         NVARCHAR(50)   = N'',
    @probe_rows       NVARCHAR(20)   = N'',
    @collected_files  NVARCHAR(20)   = N''
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @id BIGINT = TRY_CONVERT(BIGINT, @replay_id), @config_id INT, @file NVARCHAR(500), @batch VARCHAR(30),
            @st DATETIME2(3), @et DATETIME2(3), @ok NVARCHAR(20), @msg NVARCHAR(2000), @audit_msg NVARCHAR(500),
            @rr INT = ISNULL(TRY_CONVERT(INT, NULLIF(@rows_read, N'')), 0),
            @rl INT = ISNULL(TRY_CONVERT(INT, NULLIF(@rows_loaded, N'')), 0),
            @rf INT = ISNULL(TRY_CONVERT(INT, NULLIF(@rows_failed, N'')), 0);

    SELECT @config_id = config_id, @file = file_name, @batch = batch_id FROM dbo.etl_file_replay_queue WHERE replay_id = @id;
    IF @config_id IS NULL RETURN;                                       -- nothing queued under this id

    SET @ok  = CASE WHEN @status = N'SUCCESS' THEN N'SUCCESS' ELSE N'FAILED' END;
    SET @st  = COALESCE(TRY_CONVERT(DATETIME2(3), NULLIF(@start_time, N''), 127), TRY_CONVERT(DATETIME2(3), NULLIF(@start_time, N'')), SYSUTCDATETIME());
    SET @et  = COALESCE(TRY_CONVERT(DATETIME2(3), NULLIF(@end_time, N''), 127),   TRY_CONVERT(DATETIME2(3), NULLIF(@end_time, N'')),   SYSUTCDATETIME());
    SET @msg = NULLIF(LTRIM(RTRIM(@message)), N'');

    UPDATE dbo.etl_file_replay_queue
    SET    outcome = @ok, step = LEFT(@step, 30), message = @msg,
           rows_read = @rr, rows_loaded = @rl, rows_failed = @rf,
           run_id = NULLIF(@run_id, N''), started_at = @st, ended_at = @et,
           probe_rows = TRY_CONVERT(INT, NULLIF(@probe_rows, N'')),
           collected_files = TRY_CONVERT(INT, NULLIF(@collected_files, N''))
    WHERE  replay_id = @id;

    -- same columns as the main flow's mt_log_status_final
    UPDATE dbo.etl_file_load_config_20_11
    SET    status = @ok, start_date = @st, end_date = @et
    WHERE  config_id = @config_id;

    -- same audit procedure as the main flow's mt_log_status_21_11; the message says it was a replay
    SET @audit_msg = LEFT(CASE WHEN @ok = N'SUCCESS' THEN CONCAT(N'NA (replay ', @batch, N')')
                               ELSE CONCAT(N'REPLAY ', @batch, N' ', @step, N': ', ISNULL(@msg, N'failed')) END, 500);
    DECLARE @s_run NVARCHAR(30) = COALESCE(NULLIF(@run_id, N''), CONCAT(N'R', @id)),
            @s_cfg NVARCHAR(10) = CAST(@config_id AS NVARCHAR(10)),
            @s_rr NVARCHAR(20) = CAST(@rr AS NVARCHAR(20)), @s_rl NVARCHAR(20) = CAST(@rl AS NVARCHAR(20)),
            @s_rf NVARCHAR(20) = CAST(@rf AS NVARCHAR(20)),
            @s_st NVARCHAR(50) = CONVERT(NVARCHAR(50), @st, 120), @s_et NVARCHAR(50) = CONVERT(NVARCHAR(50), @et, 120);
    EXEC dbo.usp_log_file_load
          @run_id        = @s_run
        , @config_id     = @s_cfg
        , @file_name     = @file
        , @status        = @ok
        , @rows_read     = @s_rr
        , @rows_loaded   = @s_rl
        , @rows_failed   = @s_rf
        , @error_message = @audit_msg
        , @start_time    = @s_st
        , @end_time      = @s_et;
END
GO

/* ---------------------------------------------------------------------
   7. dbo.usp_etl_replay_finish - closes the current batch with totals
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_etl_replay_finish
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @batch VARCHAR(30) = (SELECT TOP 1 batch_id FROM dbo.etl_file_replay_batch WHERE status = 'RUNNING' ORDER BY started_at DESC);
    IF @batch IS NULL RETURN;

    UPDATE dbo.etl_file_replay_queue SET outcome = 'SKIPPED', message = N'not reached by the replayer'
    WHERE  batch_id = @batch AND outcome = 'QUEUED';

    UPDATE b
    SET    status = 'DONE', ended_at = SYSUTCDATETIME(),
           items_success = x.ok, items_failed = x.bad,
           message = CONCAT(x.ok, N' succeeded, ', x.bad, N' failed, ', x.skipped, N' skipped')
    FROM   dbo.etl_file_replay_batch b
    CROSS  APPLY (SELECT SUM(CASE WHEN outcome = 'SUCCESS' THEN 1 ELSE 0 END) AS ok,
                         SUM(CASE WHEN outcome = 'FAILED'  THEN 1 ELSE 0 END) AS bad,
                         SUM(CASE WHEN outcome = 'SKIPPED' THEN 1 ELSE 0 END) AS skipped
                  FROM dbo.etl_file_replay_queue WHERE batch_id = @batch) x
    WHERE  b.batch_id = @batch;
END
GO

/* ---------------------------------------------------------------------
   8. Monitoring
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.v_etl_replay_history AS
SELECT b.batch_id, b.status AS batch_status, b.started_at AS batch_started, b.message AS batch_message,
       q.seq, q.config_id, q.file_name, q.target_table, q.prior_status, q.prior_error,
       q.outcome, q.step, q.message, q.probe_rows, q.collected_files, q.rows_read, q.rows_loaded, q.rows_failed,
       q.run_id, q.started_at, q.ended_at
FROM   dbo.etl_file_replay_batch b
LEFT   JOIN dbo.etl_file_replay_queue q ON q.batch_id = b.batch_id;
GO
