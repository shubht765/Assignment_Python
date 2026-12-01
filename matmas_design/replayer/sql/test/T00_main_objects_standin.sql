/* =====================================================================
   TEST ONLY - stand-ins for the main flow's objects, so the replayer SQL can
   be tested on an empty database. Columns and data copied from the tables
   shared on 01-Dec-2026. Do NOT run this in the real database (the real
   objects already exist there).
   ===================================================================== */
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'matmas') EXEC ('CREATE SCHEMA matmas');
GO
CREATE TABLE dbo.etl_file_load_config_20_11 (
    config_id          INT            NOT NULL PRIMARY KEY,
    file_name          NVARCHAR(500)  NULL,
    source_folder      NVARCHAR(500)  NULL,
    source_connection  NVARCHAR(200)  NULL,
    format_task        NVARCHAR(100)  NULL,
    target_connection  NVARCHAR(200)  NULL,
    target_schema      NVARCHAR(100)  NULL,
    target_table       NVARCHAR(300)  NULL,
    load_type          NVARCHAR(50)   NULL,
    load_order         INT            NULL,
    active_flag        INT            NULL,
    status             NVARCHAR(50)   NULL,
    start_date         DATE           NULL,
    end_date           DATE           NULL
);
CREATE TABLE dbo.etl_file_load_audit (
    audit_id       INT IDENTITY(1,1) PRIMARY KEY,
    run_id         NVARCHAR(30)   NULL,
    config_id      INT            NULL,
    source_folder  NVARCHAR(500)  NULL,
    file_name      NVARCHAR(500)  NULL,
    target_table   NVARCHAR(300)  NULL,
    load_type      NVARCHAR(50)   NULL,
    status         NVARCHAR(50)   NULL,
    rows_read      INT            NULL,
    rows_loaded    INT            NULL,
    rows_failed    INT            NULL,
    error_message  NVARCHAR(4000) NULL,
    start_time     DATETIME2      NULL,
    end_time       DATETIME2      NULL,
    created_at     DATETIME2      NOT NULL DEFAULT SYSDATETIME()
);
CREATE TABLE matmas.jde_material_master_bkp (
    erp_item_number NVARCHAR(50), material_description NVARCHAR(240), plant_code NVARCHAR(20),
    supplier_part_number NVARCHAR(80), supplier_number NVARCHAR(30), manufacturing_part_number NVARCHAR(80));
CREATE TABLE matmas.vision_material_master_bkp (
    erp_item_number NVARCHAR(50), material_description NVARCHAR(240), plant_code NVARCHAR(20),
    supplier_part_number NVARCHAR(80), supplier_number NVARCHAR(30), manufacturing_part_number NVARCHAR(80));
GO
-- same parameter list as the call in m_log_status_21_11; the body is a guess of the real one
CREATE PROCEDURE dbo.usp_log_file_load
    @run_id NVARCHAR(30), @config_id NVARCHAR(10), @file_name NVARCHAR(500), @status NVARCHAR(50),
    @rows_read NVARCHAR(20), @rows_loaded NVARCHAR(20), @rows_failed NVARCHAR(20), @error_message NVARCHAR(4000),
    @start_time NVARCHAR(50), @end_time NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO dbo.etl_file_load_audit (run_id, config_id, source_folder, file_name, target_table, load_type, status,
                rows_read, rows_loaded, rows_failed, error_message, start_time, end_time)
    SELECT @run_id, c.config_id, c.source_folder, @file_name, c.target_table, c.load_type, @status,
           TRY_CONVERT(INT, @rows_read), TRY_CONVERT(INT, @rows_loaded), TRY_CONVERT(INT, @rows_failed), @error_message,
           TRY_CONVERT(DATETIME2, @start_time), TRY_CONVERT(DATETIME2, @end_time)
    FROM   dbo.etl_file_load_config_20_11 c WHERE c.config_id = TRY_CONVERT(INT, @config_id);
END
GO
INSERT INTO dbo.etl_file_load_config_20_11 VALUES
 (1, N'Files/erp_to_matmas/landing/JDE/src_jde_test.csv', N'Files/erp_to_matmas/landing/JDE/', N'FABRIC.AMCOR.ONELAKE.P2O', N'mt_file_caret_header', N'jdbcv2.MSSQL.sqldb-p2o-intg.matmas', N'matmas', N'matmas/TABLE/jde_material_master_bkp', N'truncate_load', 1, 1, N'FAILED', NULL, NULL),
 (2, N'Files/erp_to_matmas/landing/Vision/src_vision_test.csv', N'Files/erp_to_matmas/landing/Vision/', N'FABRIC.AMCOR.ONELAKE.P2O', N'mt_file_pipe_header', N'jdbcv2.MSSQL.sqldb-p2o-intg.matmas', N'matmas', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', 2, 1, N'FAILED', '2026-12-01', '2026-12-01'),
 (3, N'Files/erp_to_matmas/landing/SAP', NULL, N'FABRIC.AMCOR.ONELAKE.P2O', N'mt_file_pipe_header', N'jdbcv2.MSSQL.sqldb-p2o-intg.matmas', N'matmas', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', 3, 1, N'FAILED', '2026-12-01', '2026-12-01'),
 (4, N'Files/erp_to_matmas/landing/Vision/src_vision_*.csv', N'Files/erp_to_matmas/landing/Vision/', N'FABRIC.AMCOR.ONELAKE.P2O', N'mt_file_pipe_header', N'jdbcv2.MSSQL.sqldb-p2o-intg.matmas', N'matmas', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', 4, 1, N'FAILED', '2026-12-01', '2026-12-01');
INSERT INTO dbo.etl_file_load_audit (run_id, config_id, source_folder, file_name, target_table, load_type, status, rows_read, rows_loaded, rows_failed, error_message, start_time, end_time) VALUES
 (N'217', 1, N'Files/erp_to_matmas/landing/JDE/', N'', N'matmas/TABLE/jde_material_master_bkp', N'truncate_load', N'FAILED', 0, 0, 0, N'Operation failed: error [null].', '2026-12-01 13:59:24', '2026-12-01 13:59:25'),
 (N'158', 2, N'Files/erp_to_matmas/landing/Vision/', N'', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', N'FAILED', 0, 0, 0, N'Operation failed: error [null].', '2026-12-01 14:00:59', '2026-12-01 14:01:01'),
 (N'159', 3, NULL, N'', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', N'FAILED', 0, 0, 0, N'Operation failed: error [null].', '2026-12-01 14:02:56', '2026-12-01 14:02:58'),
 (N'160', 4, N'Files/erp_to_matmas/landing/Vision/', N'', N'matmas/TABLE/vision_material_master_bkp', N'truncate_load', N'FAILED', 0, 0, 0, N'Operation failed: error [null].', '2026-12-01 14:04:52', '2026-12-01 14:04:53');
GO
