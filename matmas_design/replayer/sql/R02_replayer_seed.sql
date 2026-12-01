/* =====================================================================
   etl file replayer - R02: replay settings per config (optional)
   Without a row a config is replayed with defaults: no re-collect, 3 attempts a day.
   Fill runtime_environment / source_directory when the share / SFTP locations are
   known, then set collect_enabled = 1: a missing file is then re-collected from the
   source by fi_P2O_100 before the replayer gives up.
   Re-runnable (MERGE on config_id).
   ===================================================================== */
SET NOCOUNT ON;

MERGE dbo.etl_file_replay_config AS t
USING (VALUES
--   config_id, replay, collect, runtime_environment, source_directory,                       file pattern (NULL = from file_name), onelake dir (NULL = lh_p2o_intg_dev/ + source_folder), attempts/day, shared target, notes
    (1,          1,      0,       N'US.US02.01',       N'D:\Interfaces\JDE\MATMAS\outbound',     NULL,                                 NULL,                                             3,            0,             N'JDE: set collect_enabled = 1 once the JDE share / SFTP folder is confirmed'),
    (2,          1,      0,       N'US.AMCOR.01',      N'D:\Interfaces\VISION\MATMAS\outbound',  NULL,                                 NULL,                                             3,            0,             N'Vision: confirm the source folder, then collect_enabled = 1'),
    (3,          0,      0,       NULL,                NULL,                                     NULL,                                 NULL,                                             3,            0,             N'SAP: config is incomplete (folder only, no file, Vision table). Replay disabled until fixed'),
    (4,          1,      0,       N'US.AMCOR.01',      N'D:\Interfaces\VISION\MATMAS\outbound',  NULL,                                 NULL,                                             3,            0,             N'Vision wildcard: same table as config 2')
) AS s (config_id, replay_enabled, collect_enabled, runtime_environment, source_directory, source_file_pattern,
        onelake_target_dir, max_attempts_per_day, allow_shared_target, notes)
ON t.config_id = s.config_id
WHEN MATCHED THEN
    UPDATE SET replay_enabled       = s.replay_enabled,
               collect_enabled      = s.collect_enabled,
               runtime_environment  = s.runtime_environment,
               source_directory     = s.source_directory,
               source_file_pattern  = s.source_file_pattern,
               onelake_target_dir   = s.onelake_target_dir,
               max_attempts_per_day = s.max_attempts_per_day,
               allow_shared_target  = s.allow_shared_target,
               notes                = s.notes,
               updated_ts           = SYSUTCDATETIME()
WHEN NOT MATCHED THEN
    INSERT (config_id, replay_enabled, collect_enabled, runtime_environment, source_directory, source_file_pattern,
            onelake_target_dir, max_attempts_per_day, allow_shared_target, notes)
    VALUES (s.config_id, s.replay_enabled, s.collect_enabled, s.runtime_environment, s.source_directory, s.source_file_pattern,
            s.onelake_target_dir, s.max_attempts_per_day, s.allow_shared_target, s.notes);

SELECT * FROM dbo.etl_file_replay_config ORDER BY config_id;
GO
