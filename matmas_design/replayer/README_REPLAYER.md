# MATMAS file replayer – `tf_RPL_100_MATMAS_File_Replayer`

Re-runs every config of `dbo.etl_file_load_config_20_11` whose last load **FAILED**, through the same load logic as
`tf_metadata_driven_20_11`. Before it loads anything it checks the config, checks that the file is in OneLake and,
when the file is missing, re-collects it from the source (Secure Agent folder, share or SFTP). It updates the same
status columns and writes the same audit rows as the main flow.

**The main flow is not changed.** All replayer objects are new and live in `zPF_TCS_Shubham`.

| Path | What it is |
|---|---|
| `sql/R01_replayer_objects.sql` | Replay tables, views and procedures (run once, re-runnable) |
| `sql/R02_replayer_seed.sql` | Replay settings per config (re-collect source, attempts per day) |
| `sql/R03_replayer_preview.sql` | **Safe preview** in the real database: what would be replayed and why a config is rejected (rolls back) |
| `cdi/import/MATMAS_Replayer_Import.zip` | IDMC import: 7 mappings, 7 mapping tasks, the taskflow |
| `cdi/tools/build_replayer.py`, `check_replayer.py` | Generator (clones the org's own exported objects) and structural checks |
| `sql/test/` | Test-only stand-ins of the main objects and the replayer test run |

---

## 1. What the main pipeline does

`tf_metadata_driven_20_11` (project `zPF_TCS_Abhishek`):

1. `mt_log_status_intial` sets `status`, `start_date` and `end_date` of **every** config to NULL (Pre-SQL).
2. Loop `count = 1 .. MAX(config_id)`:
   1. `mt_get_config_20_11` reads config `count` into in-out parameters.
   2. **Decision 1** on `format_task`. Both branches first run **`mt_new`** (a test task in `zPF_TCS_Ashwini`), then the real load:
      - contains `mt_file_caret_header` → `mt_file_caret_header`
      - contains `mt_file_pipe_header` → `mt_file_pipe_header`
   3. The status, rows, times and error go into temporary fields.
   4. `mt_log_status_final` updates the config row, and `mt_log_status_21_11` calls `dbo.usp_log_file_load`, which writes `dbo.etl_file_load_audit`.
   5. **Decision 2**: `count > MAX(config_id)` → end, otherwise jump back to step 2.1.

## 2. Issues found in the main pipeline

Evidence comes from the export (taskflow, mappings, tasks), the audit rows and the config rows you sent. The replayer works around each issue. The main flow still has all of them.

### Critical

| # | Issue | Evidence | Effect | Replayer |
|---|---|---|---|---|
| C1 | **`mt_file_pipe_header` uses the caret mapping.** Its mapping is `m_dynamic_mapping_test` (delimiter `^`, fields `ERPItemNumber`…), but its field map uses the names `ERP_Item_Number`…, which don't exist in that mapping. | `mt_file_pipe_header.mappingId` = `m_dynamic_mapping_test`. The task's `dataFormat` delimiter is `^`. | Pipe files are parsed as one column. Audit rows 31/32: "No fields were available for the target". Vision only looked successful because `mt_new` loaded it first. | Pipe files load with `mt_RPL_05_Load_Pipe`, a clone of the working pipe reader `m_new`/`mt_new` (delimiter `\|`). |
| C2 | **The test task `mt_new` runs before every real load,** with Truncate Target = YES and errors ignored. | `Data Task 1` / `Data Task 1 1` in both branches. Their catch has no handler. | Each config is truncated and loaded twice, and a failure of the first load is invisible. | Not called. |
| C3 | **Incremental File Load = YES combined with Truncate Target = YES.** | `m_dynamic_mapping_test` source: `Incremental File Load = YES`. Task: `enableIncrementalLoad YES`. | If the file is unchanged since the last successful read, the source returns 0 rows. The target is then **truncated to empty and the run is logged SUCCESS**. A replay of the same file also reads nothing. | Incremental load is off in the replayer's load and probe tasks. Empty files are also blocked (rule E1). |
| C4 | **Two configs write to another config's table.** Config 3 (SAP) targets `vision_material_master_bkp` with `truncate_load`. Config 4 (`src_vision_*.csv`) targets the same table as config 2. Config 3's `file_name` is a folder and its `source_folder` is NULL. | Config rows. | Whichever config runs last wipes the others' rows. | The config check rejects it (rules V2, V8, V9). |
| C5 | **The latest taskflow version doesn't capture results.** Both load steps have an empty *Output Fields* mapping. | `<serviceOutput></serviceOutput>` on `dt_first_flow` and `dt_second_flow 1`. The export is *out-of-date*: edited at 14:29, published at 13:51. | The audit shows a blank `file_name` and 0 rows. Rows 35–41 match this. | Every output and fault field is mapped and logged. |

### High

| # | Issue | Effect | Replayer |
|---|---|---|---|
| H1 | The loop runs 1..`MAX(config_id)`. `active_flag` and `load_order` are read but never used. | Inactive configs run. A gap in the IDs passes an empty config to the loads. | Only active, FAILED configs are queued, in `load_order`. |
| H2 | Status, rows and error message are not reset per config. The pipe success branch reads `rows_failed` from the *fault* path. | A config whose `format_task` matches neither branch is logged with the **previous** config's status and rows. | Every value is reset when each item is read. |
| H3 | Allow Wildcard Characters = NO. | Config 4 can never succeed: "Object(s) [src_vision_*.csv] not found". | Wildcards are on in the replayer's probe and load tasks. |
| H4 | The error message is inserted into the Pre-SQL between quotes. | A message containing `'` breaks the `EXEC`. The logging step ignores errors, so **the audit row is lost silently.** `p_run_id` has precision 10 and `p_error_msg` 500. | Quotes are doubled and the message length is capped before logging. |
| H5 | `mt_log_status_intial` sets every status to NULL at the start. | History is lost. A run that crashes leaves NULLs, which are neither failed nor done. | The replayer refuses to start while a status is NULL (rule B1), unless `p_include_never_run = 1`. |
| H6 | `load_type` is read but never used. Truncate Target is fixed to YES in the mapping. | `append` or `upsert` configs still truncate the table. | Same mapping, so the same behaviour. It only protects truncate loads (E1, V9). |

### Medium

| # | Issue | Replayer |
|---|---|---|
| M1 | No file check. A missing file surfaces as a connector error, and an empty file still truncates the target. | A probe task checks the file and counts its rows before loading. |
| M2 | Six mapping tasks per config, three of them only for logging. The audit shows about 2.5 minutes per config. | One logging task per item. |
| M3 | The *warning* catch has no handler, so rows rejected by the target are not reported. | Rejected rows mark the item FAILED, with the count in the message. |
| M4 | Assignment 4 writes the literal text `{$temp…}` into `input.i_1`. It is dead code. | – |
| M5 | `m_get_config_20_11` inserts every config row into `dbo.dummy_test` on each loop. | Reader tasks write nothing (Filter `FALSE`). |

## 3. The replayer

```
tf_RPL_100_MATMAS_File_Replayer   (inputs: p_include_never_run = 0|1, p_only_config_id = '' | id)
  DT_Prepare      mt_RPL_01  EXEC dbo.usp_etl_replay_prepare: queue the FAILED configs and check each one
  loop item 1..N
    DT_ReadItem   mt_RPL_02  read item N of dbo.v_etl_replay_current into in-out parameters
    Config valid? no  -> FAILED, step CONFIG, the reasons from the checks
                  yes -> DT_Probe  mt_RPL_03  read the file in OneLake (wildcards on), count data rows, write nothing
                         missing and collect_enabled -> IT_Collect  fi_P2O_100 on the config's agent group:
                                                        source folder/pattern -> OneLake folder, then DT_Probe2
                         still missing -> FAILED, step PROBE   ("file not found after re-collect ...")
                         0 rows + truncate_load -> FAILED, step EMPTY_FILE (target left untouched)
                         ^ file -> DT_LoadCaret mt_RPL_04  |  | file -> DT_LoadPipe mt_RPL_05
                                   (connection, target table and file from the config, as the main flow passes them)
                         SUCCESS when the task completed and 0 rows were rejected, otherwise FAILED, step LOAD
    DT_LogResult  mt_RPL_06  EXEC dbo.usp_etl_replay_log_result:
                             config status/start/end (as mt_log_status_final)
                             + dbo.usp_log_file_load (as mt_log_status_21_11; message "NA (replay RPL...)" or "REPLAY RPL... <step>: <reason>")
                             + dbo.etl_file_replay_queue
  DT_Finish       mt_RPL_07  EXEC dbo.usp_etl_replay_finish: batch totals
```

### Rules

| Rule | Check | Result |
|---|---|---|
| B1 | An active config has status NULL, so the main flow is running or stopped mid-way | Batch `BLOCKED`, nothing runs. Use `p_include_never_run = 1` once you know it isn't running; NULL configs are then replayed too. |
| Q1 | Status FAILED, `active_flag = 1`, `replay_enabled = 1`, fewer attempts today than `max_attempts_per_day` (default 3) | Queued, in `load_order` |
| V1–V7 | `file_name` empty or a folder, `source_folder` empty, file not under `source_folder`, unknown `format_task`, connection empty, target table missing | FAILED, step CONFIG. No task runs. |
| V8 | The target table doesn't contain the ERP folder name (e.g. SAP folder → `vision_…` table) | FAILED, step CONFIG |
| V9 | `truncate_load` into a table that another config loaded successfully, or that another item of the same replay also loads | FAILED, step CONFIG. Set `allow_shared_target = 1` to allow it. |
| P1 | File not in OneLake | Re-collect from the source when `collect_enabled = 1`, then check again. Otherwise FAILED, step PROBE. |
| E1 | File has no data rows and `load_type = truncate_load` | FAILED, step EMPTY_FILE. The target is **not** truncated. |
| L1 | Load task failed, or rows were rejected | FAILED, step LOAD, with the task's error or the rejected-row count |

What the result for config 3 looks like today:
`file_name has no file part (Files/erp_to_matmas/landing/SAP looks like a folder); source_folder is empty; target table matmas/TABLE/vision_material_master_bkp does not match the ERP folder SAP; target ... is also truncate-loaded by config 2 in this replay`

## 4. Set-up

1. **SQL**: run `sql/R01_replayer_objects.sql` and `sql/R02_replayer_seed.sql` on `sqldb-p2o-intg-dev`. Then run `sql/R03_replayer_preview.sql`. It only reads (it rolls back) and shows what would be replayed.
2. **IDMC**:
   - Go to Data Integration → Explore → Import → `cdi/import/MATMAS_Replayer_Import.zip` → project `zPF_TCS_Shubham`.
   - The connections, agent group and `fi_P2O_100_MATMAS_Agent_to_OneLake` already exist; keep the existing ones.
   - After import, open the 7 `m_RPL_*` mappings, check they validate, then publish `tf_RPL_100_MATMAS_File_Replayer`.
3. **Run on demand**, or schedule it after the main flow (for example 30 minutes later).
   - `p_only_config_id = 2` replays one config.
   - `p_include_never_run = 1` also replays configs left NULL by a crashed main run.

## 5. Test

| Step | Do | Expect |
|---|---|---|
| 1 | Run `R03_replayer_preview.sql` | Configs 1, 2 and 4 listed. Config 4 rejected (same table as config 2). Config 3 not listed (replay disabled in R02). |
| 2 | Put `src_jde_test.csv` in `Files/erp_to_matmas/landing/JDE/` and run the replayer with `p_only_config_id = 1` | Config 1 SUCCESS, rows in `matmas.jde_material_master_bkp`, an audit row with `NA (replay RPL…)` |
| 3 | Delete the Vision file from OneLake and run with `p_only_config_id = 2` | FAILED, step PROBE, "file not found (re-collect not enabled …)". The Vision table is untouched. |
| 4 | Put a file that has only the header row in `landing/JDE/` and set config 1 back to FAILED | FAILED, step EMPTY_FILE. The table keeps its rows. |
| 5 | Set `collect_enabled = 1` for config 1, put the file in the agent folder, remove it from OneLake, run | `IT_Collect` copies it, then the probe and load run. `collected_files = 1`. |

```sql
SELECT * FROM dbo.v_etl_replay_history ORDER BY batch_started DESC, seq;       -- every replay item
SELECT * FROM dbo.etl_file_load_audit ORDER BY audit_id DESC;                     -- same audit as the main flow
SELECT config_id, status, start_date, end_date FROM dbo.etl_file_load_config_20_11;
```

## 6. When you send the share / SFTP locations

| Source | Change |
|---|---|
| Share path (UNC) | Per config in `dbo.etl_file_replay_config`: set `source_directory` = UNC path, `runtime_environment` = an agent group whose service account can read and delete there, `collect_enabled = 1`. No IDMC change. |
| SFTP | 1. A new SFTP connection and a file ingestion task with an SFTP source (a copy of `fi_P2O_100` with the source changed). 2. A `source_type` column, and one decision in the taskflow before `IT_Collect` to pick the task. 3. The same config columns. |

## 7. Data and transformation notes from the sample file (`sampleMaterialMaster_Aurora.xlsx`)

These are suggestions only. The replayer loads exactly as the main flow does until you confirm them.

- **The real JDE extract has 12 columns**, while the test file `src_jde_test.csv` has 6:
  `SUPPLIER_NUMBER, XREF_TYPE, JDE_ITEM_NUMBER, ITEM_DESCRIPTION_1, ITEM_DESCRIPTION_2, SUPPLIER_ITEM_NUMBER, BRANCH_PLANT, STOCKING_TYPE, GL_CLASS, GL_CLASS_DESC, LINE_TYPE, LINE_TYPE_DESC`.
  The caret mapping's source fields (`ERPItemNumber…`) won't match this file, so the field map must change. Proposed mapping, to confirm against `jde_material_master_bkp`:

  | Target | From |
  |---|---|
  | `erp_item_number` | `JDE_ITEM_NUMBER` |
  | `material_description` | `ITEM_DESCRIPTION_1` |
  | `plant_code` | `BRANCH_PLANT` |
  | `supplier_number` | `SUPPLIER_NUMBER` (numeric in the file; load as text) |
  | `supplier_part_number` | `SUPPLIER_ITEM_NUMBER` |
  | `manufacturing_part_number` | `ITEM_DESCRIPTION_2`, which looks like the manufacturer part (e.g. `5VX800`). It equals the supplier item in 1,170 of 2,395 rows. |

- **Row counts:** 2,395 rows, one plant (`AUR`), 24 suppliers, 1,935 items. 14 keys appear twice on (item, plant, supplier, supplier item), so 15 rows are extra. Decide whether to de-duplicate.
- **Commas and quotes:** 2,420 values contain commas, so never use a comma delimiter. 349 values contain `"` (inch marks); 120 end with it and none start with it, so the current qualifier mode (MINIMAL) is safe.
- **XREF_TYPE:** `VN` (vendor) in 2,389 rows and `M` (manufacturer) in 6. If manufacturer rows should fill `manufacturing_part_number`, the mapping needs a lookup or filter on this column.

## 8. Verification status

- **SQL:** `R01`, `R02`, `R03` and the test run `sql/test/T01` ran on **SQL Server 2022**, against stand-ins of the main tables built from the data you sent. The stand-in for `usp_log_file_load` uses the real parameter list; its body is a guess. Every scenario gave its expected result:
  - the block while the main flow runs
  - the config checks
  - the shared-table and empty-file guards
  - attempts per day
  - an apostrophe in an error message
  - audit and config updates
  - batch totals
- **IDMC package:** every mapping and task is a clone of your org's own exported objects. A diff confirms the load clones change only the wildcard and incremental settings. `check_replayer.py` verifies checksums, references, parameter names, task-to-mapping links, taskflow links and decisions. **It has not been imported or run in IDMC yet.** The taskflow expressions (XQuery) and the probe's line counting on a pipe file can only be confirmed by a first run.
