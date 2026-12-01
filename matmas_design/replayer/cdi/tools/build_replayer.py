"""Builds the IDMC import package of the file replayer for tf_metadata_driven_20_11.

Every mapping and task is cloned from the org's own export (ref/*.zip, objects of
tf_metadata_driven_20_11) and changed only where the replayer needs it, so connector
shapes, attribute names and parameter bindings are exactly what this org produces.

  m/mt_RPL_01_Prepare      dummy source + Pre-SQL  EXEC dbo.usp_etl_replay_prepare        (clone of m_log_status_21_11)
  m/mt_RPL_02_Read_Item    query on dbo.v_etl_replay_current, SETVARIABLE per column    (source/filter/target of m_log_status_21_11,
                                                                                         expression of m_get_config_20_11)
  m/mt_RPL_03_File_Probe   OneLake source (wildcards on, incremental off), writes nothing (source of m_dynamic_mapping_test)
  m/mt_RPL_04_Load_Caret   clone of m_dynamic_mapping_test / mt_file_caret_header, wildcards on, incremental off
  m/mt_RPL_05_Load_Pipe    clone of m_new / mt_new (the pipe reader), wildcards on, incremental off
  m/mt_RPL_06_Log_Result   dummy source + Pre-SQL  EXEC dbo.usp_etl_replay_log_result
  m/mt_RPL_07_Finish       dummy source + Pre-SQL  EXEC dbo.usp_etl_replay_finish
  fi_P2O_100_MATMAS_Agent_to_OneLake   existing collect task (re-collect a missing file from the source)
  tf_RPL_100_MATMAS_File_Replayer      the taskflow

Usage: python3 build_replayer.py [--out ../import/MATMAS_Replayer_Import.zip]
"""
import argparse, copy, datetime as dt, hashlib, json, os, random, string, sys, zipfile
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
REF = os.path.join(HERE, "ref")
sys.path.insert(0, os.path.join(HERE, "..", "..", "..", "cdi", "tools"))
import build_matmas_import as B          # TF builder, zip helpers, mi_task, ids of the org  # noqa: E402

PROJECT, PROJECT_GUID = B.PROJECT, B.PROJECT_GUID            # zPF_TCS_Shubham
PATH = f"/Explore/{PROJECT}"
JDBC = ("jdbcv2.MSSQL.sqldb-p2o-intg.matmas", "0qu6lYJm6yidM1W7pmm3A6", "018Z0P0B0000000000ED")   # connection of the main flow
ONELAKE = ("FABRIC.AMCOR.ONELAKE.P2O", "aHJH3tHOCgJj59wmDtIsKs", "018Z0P0B0000000000D0")
AGENT = ("US.US02.01", "9Nsrpw4jLaMha1GCSorpO0", "018Z0P2500000000000A")
FI_COLLECT = ("fi_P2O_100_MATMAS_Agent_to_OneLake", "OpGSW9uQewOd7xVrNcn42g", "9810011")       # imported with the MATMAS package
RNG = random.Random(20261201)                                  # fixed seed: rebuilt packages keep their GUIDs


def guid():
    return "".join(RNG.choice(string.ascii_letters + string.digits) for _ in range(22))


def now_ms():
    return int(dt.datetime.now(dt.timezone.utc).timestamp() * 1000)


# ============================================================ template algebra on the org's mapping JSON
def load(name):
    d = json.loads(zipfile.ZipFile(os.path.join(REF, name + ".DTEMPLATE.zip")).read("bin/@3.bin"))
    ci = d["metadata"]["$$classInfo"]
    tag = name

    def walk(o):                                   # class numbers -> class names, ids -> doc-scoped tags
        if isinstance(o, dict):
            if "$$class" in o and isinstance(o["$$class"], int):
                o["$$class"] = ci[str(o["$$class"])]
            if "$$ID" in o:
                o["$$ID"] = f"{tag}:{o['$$ID']}"
            if "##ID" in o:
                o["##ID"] = f"{tag}:{o['##ID']}"
            for v in o.values():
                walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)
    walk(d["content"])
    return d["content"]


_N = [0]


def fresh(obj):
    """Deep copy with new ids; references inside the copy follow, references outside stay."""
    o = copy.deepcopy(obj)
    ids = {}

    def collect(x):
        if isinstance(x, dict):
            if "$$ID" in x:
                _N[0] += 1; ids[x["$$ID"]] = f"new:{_N[0]}"
            for v in x.values():
                collect(v)
        elif isinstance(x, list):
            for v in x:
                collect(v)

    def remap(x):
        if isinstance(x, dict):
            if "$$ID" in x:
                x["$$ID"] = ids[x["$$ID"]]
            if "##ID" in x and x["##ID"] in ids:
                x["##ID"] = ids[x["##ID"]]
            for v in x.values():
                remap(v)
        elif isinstance(x, list):
            for v in x:
                remap(v)
    collect(o); remap(o)
    return o


def finalize(content):
    """Sequential integer ids and a class table, as in an export."""
    idmap, classes = {}, {}

    def ids(x):
        if isinstance(x, dict):
            if "$$ID" in x:
                idmap[x["$$ID"]] = len(idmap) + 1
            for v in x.values():
                ids(v)
        elif isinstance(x, list):
            for v in x:
                ids(v)

    def fix(x):
        if isinstance(x, dict):
            if "$$ID" in x:
                x["$$ID"] = idmap[x["$$ID"]]
            if "##ID" in x:
                if x["##ID"] not in idmap:
                    raise ValueError(f"dangling reference {x['##ID']} in {content['name']}")
                x["##ID"] = idmap[x["##ID"]]
            if "$$class" in x:
                x["$$class"] = classes.setdefault(x["$$class"], len(classes) + 1)
            for v in x.values():
                fix(v)
        elif isinstance(x, list):
            for v in x:
                fix(v)
    ids(content); fix(content)
    return {"content": content, "metadata": {"$$classInfo": {str(v): k for k, v in classes.items()}}}


def tx(content, name):
    return next(t for t in content["transformations"] if t["name"] == name)


def set_attr(holder, name, value):
    for a in holder.get("attributes", []):
        if a["name"] == name:
            a["value"] = value
            return
    raise KeyError(name)


def variables(template_var, params):
    out = []
    for name, prec in params:
        v = fresh(template_var)
        v.update(name=name, precision=prec, defaultValue="", description="", aggregationType="MAX")
        v["platformType"]["##SID"] = B.STRING
        out.append(v)
    return out


def link(template, a, b):
    lk = fresh(template)
    ga = next(g for g in a["groups"] if g["output"] == "true")
    gb = next(g for g in b["groups"] if g["input"] == "true")
    lk["name"] = f"{a['name']}.Edge"
    lk["fromGroup"]["##ID"], lk["fromTransformation"]["##ID"] = ga["$$ID"], a["$$ID"]
    lk["toGroup"]["##ID"], lk["toTransformation"]["##ID"] = gb["$$ID"], b["$$ID"]
    return lk


def describe(content, text):
    for a in content.get("annotations", []):
        if a.get("$$class", "").endswith("Description"):
            a["body"] = text


def drop_unused_parameters(content):
    used = set()

    def walk(x):
        if isinstance(x, dict):
            if "##ID" in x:
                used.add(x["##ID"])
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)
    walk({k: v for k, v in content.items() if k != "parameters"})
    if isinstance(content.get("parameters"), list):
        content["parameters"] = [p for p in content["parameters"] if p["$$ID"] in used]


def onelake_reader_settings(src):
    """Wildcards on (src_vision_*.csv), incremental file load off (a replay must re-read the file)."""
    da = src["dataAdapter"]
    set_attr(da["runtimeAttributes"], "Allow Wildcard Characters", "YES")
    set_attr(da["runtimeAttributes"], "Incremental File Load", "NO")
    set_attr(da["oprRuntimeAttributes"], "enableWildChar", "YES")
    set_attr(da["oprRuntimeAttributes"], "enableIncrementalLoad", "NO")


# ------------------------------------------------------------ mapping builders
def clear_presql(target):
    """The dummy target comes from m_log_status_21_11: drop its Pre-SQL (it would write an audit row)."""
    da = target["dataAdapter"]
    set_attr(da["oprRuntimeAttributes"], "presql", "")
    set_attr(da["runtimeAttributes"], "Pre-SQL", "")


def exec_mapping(name, desc, params, presql):
    c = load("m_log_status_21_11")
    c["name"] = name
    c["variables"] = variables(c["variables"][0], params)
    da = tx(c, "Target")["dataAdapter"]
    set_attr(da["oprRuntimeAttributes"], "presql", presql)
    set_attr(da["runtimeAttributes"], "Pre-SQL", presql)
    describe(c, desc)
    return finalize(c)


def reader_mapping(name, desc, query, cols, inputs):
    """cols: [(column, precision)], every column becomes in-out parameter p_<column>."""
    c = load("m_log_status_21_11")                      # src (query) -> Filter -> Target dummy_table
    g = load("m_get_config_20_11")                      # expression field templates, string adapter field
    src, flt, tgt = tx(c, "src"), tx(c, "Filter"), tx(c, "Target")
    gsrc, gexp = tx(g, "Source"), tx(g, "Expression")
    af_t, tf_t = gsrc["dataAdapter"]["object"]["fields"][1], gsrc["fields"][1]           # file_name (string)
    var_t = next(f for f in gexp["fields"] if f["expFieldType"] == "VARIABLE")
    obj = src["dataAdapter"]["object"]
    obj["customQuery"] = query
    for col, prec in cols:
        af = fresh(af_t)
        af.update(name=col, label=col, nativeName=col, precision=prec, nativeType="nvarchar")
        tf = fresh(tf_t)
        tf.update(name=col, precision=prec)
        tf["adapterField"]["##ID"] = af["$$ID"]
        obj["fields"].append(af); src["fields"].append(tf)
    ex = fresh(gexp)
    ex["name"] = "exp_SetParams"
    ex["fields"] = []
    for col, prec in cols:
        f = fresh(var_t)
        f.update(name=f"v_{col}", precision=prec, expression=f"SETVARIABLE($$p_{col}, {col})")
        ex["fields"].append(f)
    flt["advancedFilterCondition"] = "FALSE"                                                # read only, write nothing
    clear_presql(tgt)
    c["transformations"] = [src, ex, flt, tgt]
    lt = c["links"][0]
    c["links"] = [link(lt, src, ex), link(lt, ex, flt), link(lt, flt, tgt)]
    c["variables"] = variables(c["variables"][0], inputs + [(f"p_{col}", prec) for col, prec in cols])
    c["name"] = name
    describe(c, desc)
    return finalize(c)


def probe_mapping(name, desc):
    d = load("m_dynamic_mapping_test")                  # OneLake source bound to src_connection
    c = load("m_log_status_21_11")                      # Filter, Target dummy_table
    g = load("m_get_config_20_11")
    src = d["transformations"][0] if d["transformations"][0]["name"] == "Source" else tx(d, "Source")
    onelake_reader_settings(src)
    for f in src["fields"] + src["dataAdapter"]["object"]["fields"]:
        f["precision"] = 4000                          # a whole line of any delimiter fits in the first field
    out_t = next(f for f in tx(g, "Expression")["fields"] if f["expFieldType"] == "OUTPUT")
    ex = fresh(tx(g, "Expression"))
    ex["name"] = "exp_Dummy"
    o = fresh(out_t)
    o.update(name="dummy", precision=10, expression="1", defaultValue="")
    o["platformType"]["##SID"] = B.INTEGER
    ex["fields"] = [o]
    flt, tgt = tx(c, "Filter"), tx(c, "Target")
    flt["advancedFilterCondition"] = "FALSE"
    clear_presql(tgt)
    c["transformations"] = [src, ex, flt, tgt]
    lt = c["links"][0]
    c["links"] = [link(lt, src, ex), link(lt, ex, flt), link(lt, flt, tgt)]
    c["parameters"] = d["parameters"]
    c["variables"] = d["variables"]                    # p_file_pattern
    drop_unused_parameters(c)
    c["name"] = name
    describe(c, desc)
    return finalize(c)


def load_mapping(name, desc, template):
    c = load(template)
    onelake_reader_settings(tx(c, "Source"))
    c["name"] = name
    describe(c, desc)
    return finalize(c)


# ------------------------------------------------------------ mapping task builders (clones of the org's MTT files)
def mtt_load(name):
    return json.loads(zipfile.ZipFile(os.path.join(REF, name + ".MTT.zip")).read("mtTask.json"))


def inout_params(template, params):
    out = []
    for n, prec in params:
        p = copy.deepcopy(template)
        p.update(name=n, precision=str(prec), datatype="STRING", initialValue="", currentValue="", description="")
        out.append(p)
    return out


def mtt_common(t, name, tguid, mguid, params):
    t.update(name=name, frsGuid=tguid, mappingId="@" + mguid)
    t.pop("lastRunTime", None)
    tmpl = t["inOutParameters"][0] if t.get("inOutParameters") else mtt_load("mt_log_status_21_11")[0]["inOutParameters"][0]
    t["inOutParameters"] = inout_params(tmpl, params)
    for p in t["parameters"]:
        p["id"] = RNG.randint(3 * 10**8, 4 * 10**8)
    return t


def mtt_exec(name, tguid, mguid, params, query="select 1 as dummy"):
    t = mtt_load("mt_log_status_21_11")[0]
    mtt_common(t, name, tguid, mguid, params)
    src = next(p for p in t["parameters"] if p["name"] == "$src$")
    src["customQuery"] = query
    return t


def mtt_probe(name, tguid, mguid):
    t = mtt_load("mt_file_caret_header")[0]
    dummy_target = next(p for p in mtt_load("mt_log_status_21_11")[0]["parameters"] if p["name"] == "$Target$")
    t["parameters"] = [p for p in t["parameters"] if p["name"] == "$Source$"] + [copy.deepcopy(dummy_target)]
    mtt_common(t, name, tguid, mguid, [("p_file_pattern", 200)])   # same precision as the mapping
    src = t["parameters"][0]
    src["oprRuntimeAttrs"] = {"enableIncrementalLoad": "NO", "enableWildChar": "YES"}
    return t


def mtt_loadtask(name, tguid, mguid, template, params):
    t = mtt_load(template)[0]
    mtt_common(t, name, tguid, mguid, params)
    src = next(p for p in t["parameters"] if p["name"] == "$Source$")
    src["oprRuntimeAttrs"] = {"enableIncrementalLoad": "NO", "enableWildChar": "YES"}
    return t


def dtemplate_zip(doc, mguid, conns):
    body = json.dumps(doc, separators=(",", ":")).encode()
    name, t = doc["content"]["name"], now_ms()
    jpg = zipfile.ZipFile(os.path.join(REF, "m_log_status_21_11.DTEMPLATE.zip")).read("bin/@2.bin")
    mt = [{"@type": "mappingTemplate", "id": "@1", "name": name, "description": "", "autoExpireObject": False,
           "bundleVersion": "0", "assetFrsGuid": mguid, "templateId": "@3", "deployTime": t, "hasParameters": False,
           "valid": True, "fixedConnection": True, "hasParametersDeployed": False, "fixedConnectionDeployed": True,
           "isSchemaValidationEnabled": False, "tasks": 1, "mappingPreviewFileRecordId": "@2", "documentType": "MAPPING",
           "allowMaxFieldLength": False, "specialCharacterSupport": False,
           "references": [{"@type": "reference", "refObjectId": "@" + c, "refType": "connection"} for c in conns]}]
    fr = [{"@type": "fileRecord", "id": "@2", "name": f"{name}_preview.jpeg", "type": "IMAGE", "size": len(jpg), "attachTime": t},
          {"@type": "fileRecord", "id": "@3", "name": name, "type": "IMFOBJECT", "size": len(body), "attachTime": t,
           "additionalInfo": "com.informatica.metadata.template.common.Template"}]
    return B.zbytes([("mappingTemplate.json", B.dumps(mt)), ("fileRecord.json", B.dumps(fr)), ("bin/@2.bin", jpg),
                     ("bin/@3.bin", body), ("metadata.meta", B.dumps([{"@type": "objectRef", "id": "@1", "type": "mappingTemplate"}]))])


def mtt_zip(t):
    return B.zbytes([("mtTask.json", B.dumps([t])), ("metadata.meta", B.dumps([{"@type": "objectRef", "id": "@1", "type": "mtTask"}]))])


# ============================================================ taskflow
class TF(B.TF):
    def data_task_ex(self, own, nxt, step, task, guid, inout_in, inout_out, src_conn=None, tgt_conn=None, tgt_obj=None):
        """Data Task with the connection / object overrides the main flow uses (Input Fields of the step)."""
        po = f"{task.replace('_', '-')}-{guid}"
        self.po[po] = "mtin"
        self.temp.append(f'<field description="" name="{step}" type="reference"><options><option name="referenceTo">$po:{po}</option>'
                         f'<option name="failOnNotRun">false</option><option name="failOnFault">false</option></options></field>')
        over = []
        if src_conn:
            over += [("Source[1]", "input[1]/source[1]/Source[1]/connection", src_conn), ("Source[1]", "input[1]/source[1]/Source[1]/connectionGUID", None)]
        if tgt_conn:
            over += [("Target[1]", "input[1]/target[1]/Target[1]/connection", tgt_conn), ("Target[1]", "input[1]/target[1]/Target[1]/connectionGUID", None)]
        if tgt_obj:
            over += [(None, "input[1]/target[1]/Target[1]/object", tgt_obj)]

        def ops(prefix):
            s = ""
            for obj, path, expr in over:
                on = f' objName="{obj}"' if obj else ""
                if expr is None:
                    s += f'<operation{on} source="constant" to="{prefix}/{path}"/>'
                else:
                    s += (f'<operation{on} source="formula" to="{prefix}/{path}"><expression language="XQuery">{self.x(expr)}</expression>'
                          f'</operation>')
            return s
        ins = "".join(f'<operation source="formula" to="{po}/inout[1]/{k}"><expression language="XQuery">{self.x(v)}</expression></operation>'
                      for k, v in inout_in)
        std = [("Object_Name", "Object Name"), ("Run_Id", "Run Id"), ("Log_Id", "Log Id"), ("Task_Id", "Task Id"),
               ("Task_Status", "Task Status"), ("Success_Source_Rows", "Success Source Rows"),
               ("Failed_Source_Rows", "Failed Source Rows"), ("Success_Target_Rows", "Success Target Rows"),
               ("Failed_Target_Rows", "Failed Target Rows"), ("Start_Time", "Start Time"), ("End_Time", "End Time"),
               ("Error_Message", "Error Message")]
        outs = "".join(f'<operation source="field" to="temp.{step}/output/{a}">{b}</operation>' for a, b in std)
        outs += "".join(f'<operation source="field" to="temp.{step}/inout/{k}">{k}</operation>' for k in inout_out)
        return (f'<eventContainer id="{own}"><service id="{self.id()}"><title>{step}</title><serviceName>ICSExecuteDataTask</serviceName>'
                f'<serviceGUID/><serviceInput>'
                f'<parameter name="Wait for Task to Complete" source="constant" updatable="true">true</parameter>'
                f'<parameter name="Max Wait" source="constant" updatable="true">604800</parameter>'
                f'<parameter name="Task Name" source="constant" updatable="true">{task}</parameter>'
                f'<parameter name="GUID" source="constant" updatable="true">{guid}</parameter>'
                f'<parameter name="Task Type" source="constant" updatable="true">MCT</parameter>'
                f'<parameter name="Has Inout Parameters" source="constant" updatable="true">true</parameter>'
                f'<parameter name="taskField" source="nested"><operation source="field" to="{po}">temp.{step}</operation>'
                f'{ops(po)}{ins}{ops(f"temp.{step}[1]")}</parameter>'
                f'</serviceInput><serviceOutput>{outs}</serviceOutput></service>'
                f'{self.lnk(nxt)}{self.catch(step, True)}</eventContainer>')


READ_COLS = [("items_total", 10), ("replay_id", 20), ("config_id", 10), ("file_name", 500), ("source_connection", 200),
             ("target_connection", 200), ("target_table", 300), ("load_type", 50), ("fmt", 2), ("cfg_ok", 2),
             ("config_issue", 1000), ("protect_empty", 2), ("collect_enabled", 2), ("runtime_environment", 100),
             ("source_directory", 500), ("source_file_pattern", 200), ("onelake_target_dir", 500)]
READ_QUERY = ("SELECT 1 AS dummy, " + ", ".join(f"CAST({c} AS NVARCHAR({p})) AS {c}" for c, p in READ_COLS)
              + "\nFROM dbo.v_etl_replay_current\nWHERE seq = TRY_CONVERT(INT, TRY_CONVERT(DECIMAL(18, 2), '$$p_seq'))")   # '1' or '1.0' 
LOG_PARAMS = [("p_replay_id", 20), ("p_status", 20), ("p_step", 30), ("p_message", 1600), ("p_rows_read", 20),
              ("p_rows_loaded", 20), ("p_rows_failed", 20), ("p_run_id", 30), ("p_start_time", 50), ("p_end_time", 50),
              ("p_probe_rows", 20), ("p_collected_files", 20)]
LOG_SQL = ("EXEC dbo.usp_etl_replay_log_result\n" + "\n".join(
    f"    {',' if i else ' '} @{p[2:]:<16}= '$${p}'" for i, (p, _) in enumerate(LOG_PARAMS)) + ";")


def build_taskflow(name, tf_guid, T):
    """T: step key -> (task name, guid). Returns TASKFLOW xml bytes."""
    t = TF()
    A = lambda title, ops: (lambda o, n: t.assignment(o, n, title, ops))
    D = lambda step, key, i, out=(), **kw: (lambda o, n: t.data_task_ex(o, n, step, T[key][0], T[key][1], i, list(out), **kw))
    I = lambda step, key, st, tt, ov: (lambda o, n: t.ingestion(o, n, step, T[key][0], T[key][1], st, tt, ov))
    DEC = lambda title, l, r, br, ot=(), op="equals": (lambda o, n: t.decision(o, n, title, l, r, br, ot, op))
    J = lambda target: (lambda o, n: t.jump(o, n, target))
    num = lambda x: f"(if (string({x}) = '') then 0 else number({x}))"
    clean = lambda x: f"fn:substring(fn:replace(string({x}), \"'\", \"''\"), 1, 1500)"      # quotes break the Pre-SQL otherwise

    rd = "$temp.DT_ReadItem[1]/inout[1]/"
    read_in = [("p_seq", "string(xs:integer($temp.SEQ))")] + [(f"p_{c}", "''") for c, _ in READ_COLS]
    take_item = [
        ("temp.TOTAL", num(f"{rd}p_items_total")),
        ("temp.HAS_ITEM", f"if (string({rd}p_replay_id) = '') then 0 else 1"),
        ("temp.REPLAY_ID", f"string({rd}p_replay_id)"), ("temp.CONFIG_ID", f"string({rd}p_config_id)"),
        ("temp.FILE_NAME", f"string({rd}p_file_name)"), ("temp.SRC_CONN", f"string({rd}p_source_connection)"),
        ("temp.TGT_CONN", f"string({rd}p_target_connection)"), ("temp.TGT_TBL", f"string({rd}p_target_table)"),
        ("temp.FMT", num(f"{rd}p_fmt")), ("temp.CFG_OK", num(f"{rd}p_cfg_ok")),
        ("temp.CONFIG_ISSUE", f"string({rd}p_config_issue)"), ("temp.PROTECT_EMPTY", num(f"{rd}p_protect_empty")),
        ("temp.COLLECT", num(f"{rd}p_collect_enabled")), ("temp.RUNTIME_ENV", f"string({rd}p_runtime_environment)"),
        ("temp.SRC_DIR", f"string({rd}p_source_directory)"), ("temp.SRC_PATTERN", f"string({rd}p_source_file_pattern)"),
        ("temp.ONELAKE_DIR", f"string({rd}p_onelake_target_dir)"),
        # reset everything a previous item could leave behind (the main flow does not, see README)
        ("temp.STATUS", "'FAILED'"), ("temp.STEP", "''"), ("temp.MSG", "''"), ("temp.ROWS_READ", "'0'"),
        ("temp.ROWS_LOADED", "'0'"), ("temp.ROWS_FAILED", "'0'"), ("temp.RUN_ID", "''"), ("temp.START_TIME", "''"),
        ("temp.END_TIME", "''"), ("temp.PROBE_OK", "0"), ("temp.PROBE_ROWS", "''"), ("temp.PROBE_MSG", "''"),
        ("temp.NEED_COLLECT", "0"), ("temp.COLLECTED", "''"), ("temp.GO", "0")]

    def probe_take(step):
        o, f = f"$temp.{step}[1]/output[1]", f"$temp.{step}[1]/fault[1]/detail[1]/errOutputDetail[1]"
        ok = f"(string({o}/Run_Id) != '' and string({f}/Error_Message) = '')"
        ops = [("temp.PROBE_OK", f"if {ok} then 1 else 0"),
               ("temp.PROBE_ROWS", f"if {ok} then string({o}/Success_Source_Rows) else ''"),
               ("temp.PROBE_MSG", f"if {ok} then '' else if (string({f}/Error_Message) = '') then 'file check task did not complete' "
                                  f"else string({f}/Error_Message)")]
        if step == "DT_Probe":
            ops.append(("temp.NEED_COLLECT", f"if ({ok} or $temp.COLLECT != 1) then 0 else 1"))
        return ops

    def load_take(step):
        o, f = f"$temp.{step}[1]/output[1]", f"$temp.{step}[1]/fault[1]/detail[1]/errOutputDetail[1]"
        ok = f"(string({o}/Run_Id) != '' and string({f}/Error_Message) = '')"
        pick = lambda fld: f"if {ok} then string({o}/{fld}) else string({f}/{fld})"
        return [("temp.STATUS", f"if ({ok} and {num(o + '/Failed_Target_Rows')} = 0) then 'SUCCESS' else 'FAILED'"),
                ("temp.STEP", "'LOAD'"),
                ("temp.MSG", f"if (not{ok}) then (if (string({f}/Error_Message) = '') then 'load task did not complete' "
                             f"else string({f}/Error_Message)) else if ({num(o + '/Failed_Target_Rows')} > 0) then "
                             f"concat(string({o}/Failed_Target_Rows), ' row(s) rejected by the target, see the task log') else ''"),
                ("temp.ROWS_READ", pick("Success_Source_Rows")), ("temp.ROWS_LOADED", pick("Success_Target_Rows")),
                ("temp.ROWS_FAILED", pick("Failed_Target_Rows")), ("temp.RUN_ID", pick("Run_Id")),
                ("temp.START_TIME", pick("Start_Time")), ("temp.END_TIME", pick("End_Time"))]

    found = "contains(lower-case($temp.PROBE_MSG), 'not found')"
    gate = [
        ("temp.GO", "if ($temp.PROBE_OK = 0) then 0 else if ($temp.PROTECT_EMPTY = 1 and "
                    "(if ($temp.PROBE_ROWS = '') then 0 else number($temp.PROBE_ROWS)) = 0) then 0 else $temp.FMT"),
        ("temp.STEP", "if ($temp.PROBE_OK = 0) then 'PROBE' else if ($temp.PROTECT_EMPTY = 1 and "
                      "(if ($temp.PROBE_ROWS = '') then 0 else number($temp.PROBE_ROWS)) = 0) then 'EMPTY_FILE' "
                      "else if ($temp.FMT = 0) then 'FORMAT' else 'LOAD'"),
        ("temp.MSG", f"if ($temp.PROBE_OK = 0) then concat(if ({found}) then 'file not found' else 'file check failed', "
                     f"if ($temp.COLLECT = 1) then concat(' after re-collect (', $temp.COLLECTED, ' file(s) copied from ', "
                     f"$temp.SRC_DIR, ' on ', $temp.RUNTIME_ENV, ')') else ' (re-collect not enabled for this config)', "
                     f"': ', $temp.PROBE_MSG) else if ($temp.PROTECT_EMPTY = 1 and "
                     f"(if ($temp.PROBE_ROWS = '') then 0 else number($temp.PROBE_ROWS)) = 0) then "
                     f"'file has no data rows: load skipped so the truncate_load does not empty the target' "
                     f"else if ($temp.FMT = 0) then 'unknown format_task' else ''")]

    probe_ov = dict(src_conn="$temp.SRC_CONN")
    load_ov = dict(src_conn="$temp.SRC_CONN", tgt_conn="$temp.TGT_CONN", tgt_obj="$temp.TGT_TBL")
    collect_branch = [
        I("IT_Collect", "collect", "local", "Fabric OneLake",
          [("CATEGORYGeneral[1]/runtimeEnvironment", "$temp.RUNTIME_ENV"),
           ("CATEGORYSource[1]/sourceDirectory", "$temp.SRC_DIR"),
           ("CATEGORYSource[1]/filePattern", "$temp.SRC_PATTERN"),
           ("CATEGORYTarget[1]/oneLakeTargetLocation", "$temp.ONELAKE_DIR")]),
        A("TakeCollect", [("temp.COLLECTED", "if (string($temp.IT_Collect[1]/output[1]/successFiles) = '') then '0' "
                                             "else string($temp.IT_Collect[1]/output[1]/successFiles)")]),
        D("DT_Probe2", "probe", [("p_file_pattern", "$temp.FILE_NAME")], ["p_file_pattern"], **probe_ov),
        A("TakeProbe2", probe_take("DT_Probe2")),
    ]
    valid_branch = [
        D("DT_Probe", "probe", [("p_file_pattern", "$temp.FILE_NAME")], ["p_file_pattern"], **probe_ov),
        A("TakeProbe", probe_take("DT_Probe")),
        DEC("Re-collect from source?", "$temp.NEED_COLLECT", "1", collect_branch),
        A("Gate", gate),
        DEC("Caret file?", "$temp.GO", "1",
            [D("DT_LoadCaret", "load_caret", [("p_file_pattern", "$temp.FILE_NAME")], ["p_file_pattern"], **load_ov),
             A("TakeLoadCaret", load_take("DT_LoadCaret"))],
            [DEC("Pipe file?", "$temp.GO", "2",
                 [D("DT_LoadPipe", "load_pipe", [("p_file_pattern", "$temp.FILE_NAME")], ["p_file_pattern"], **load_ov),
                  A("TakeLoadPipe", load_take("DT_LoadPipe"))])]),
    ]
    item_branch = [
        DEC("Config valid?", "$temp.CFG_OK", "1", valid_branch,
            [A("ConfigInvalid", [("temp.STEP", "'CONFIG'"), ("temp.MSG", "concat('invalid config: ', $temp.CONFIG_ISSUE)")])]),
        D("DT_LogResult", "log", [("p_replay_id", "$temp.REPLAY_ID"), ("p_status", "$temp.STATUS"), ("p_step", "$temp.STEP"),
                                  ("p_message", clean("$temp.MSG")), ("p_rows_read", "$temp.ROWS_READ"),
                                  ("p_rows_loaded", "$temp.ROWS_LOADED"), ("p_rows_failed", "$temp.ROWS_FAILED"),
                                  ("p_run_id", "$temp.RUN_ID"), ("p_start_time", "$temp.START_TIME"),
                                  ("p_end_time", "$temp.END_TIME"), ("p_probe_rows", "$temp.PROBE_ROWS"),
                                  ("p_collected_files", "$temp.COLLECTED")]),
    ]
    init_id, prep_id, loop_id, fin_id = t.id(), t.id(), t.id(), t.id()
    loop_branch = [D("DT_ReadItem", "read", read_in, [f"p_{c}" for c, _ in READ_COLS]),
                   A("TakeItem", take_item),
                   DEC("Item found?", "$temp.HAS_ITEM", "1", item_branch),
                   A("NextItem", [("temp.SEQ", "$temp.SEQ + 1")]), J(loop_id)]
    init = t.assignment(init_id, prep_id, "Init", [("temp.SEQ", "1"), ("temp.TOTAL", "1")])
    prep = t.data_task_ex(prep_id, loop_id, "DT_Prepare", T["prepare"][0], T["prepare"][1],
                          [("p_include_never_run", "if (string($input.p_include_never_run) = '') then '0' else $input.p_include_never_run"),
                           ("p_only_config_id", "string($input.p_only_config_id)")], [])
    loop = t.decision(loop_id, fin_id, "More items?", "$temp.SEQ", "$temp.TOTAL", loop_branch, (), "less-or-equals")
    fin = t.data_task_ex(fin_id, "c", "DT_Finish", T["finish"][0], T["finish"][1], [("p_note", "'done'")], [])

    temp_types = [("SEQ", "double"), ("TOTAL", "double"), ("HAS_ITEM", "double"), ("FMT", "double"), ("CFG_OK", "double"),
                  ("PROTECT_EMPTY", "double"), ("COLLECT", "double"), ("PROBE_OK", "double"), ("NEED_COLLECT", "double"),
                  ("GO", "double")] + [(n, "string") for n in (
                  "REPLAY_ID", "CONFIG_ID", "FILE_NAME", "SRC_CONN", "TGT_CONN", "TGT_TBL", "CONFIG_ISSUE", "RUNTIME_ENV",
                  "SRC_DIR", "SRC_PATTERN", "ONELAKE_DIR", "STATUS", "STEP", "MSG", "ROWS_READ", "ROWS_LOADED", "ROWS_FAILED",
                  "RUN_ID", "START_TIME", "END_TIME", "PROBE_ROWS", "PROBE_MSG", "COLLECTED")]
    temps = "".join(f'<field description="" name="{n}" type="{ty}"><options><option name="required">false</option></options></field>'
                    for n, ty in temp_types)
    fields_by_kind = {
        "mt": [("InOut Parameters", "inout", "reference"), ("TaskProperties Parameters", "taskProperties", "reference"),
               ("Output Parameters", "output", "reference"), ("Fault", "fault", "reference"), ("Max Wait (Seconds)", "Max_Wait", "int")],
        "mtin": [("Input Parameters", "input", "reference"), ("InOut Parameters", "inout", "reference"),
                 ("TaskProperties Parameters", "taskProperties", "reference"), ("Output Parameters", "output", "reference"),
                 ("Fault", "fault", "reference"), ("Max Wait (Seconds)", "Max_Wait", "int")],
        "mi": [("Fault", "fault", "reference"), ("Input Parameters", "input", "reference"), ("Output Parameters", "output", "reference")]}
    pos = ""
    for po, kind in t.po.items():
        f = "".join(f'<field label="{a}" name="{b}" nullable="true" required="false" type="{c}"/>' for a, b, c in fields_by_kind[kind])
        pos += (f'<processObject xmlns="http://schemas.active-endpoints.com/appmodules/screenflow/2011/06/avosHostEnvironment.xsd" '
                f'displayName="{po}" isByCopy="true" name="{po}"><description/><tags/><detail>{f}</detail></processObject>')
    ts = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    inputs = "".join(f'<parameter description="" name="{n}" type="string"><options><option name="required">false</option></options></parameter>'
                     for n in ("p_include_never_run", "p_only_config_id"))
    desc = ("Replays every config of dbo.etl_file_load_config_20_11 whose last load FAILED: validate config, check the file in "
            "OneLake (re-collect it from the source when missing), load with the same mapping logic as tf_metadata_driven_20_11, "
            "log to dbo.etl_file_load_audit and dbo.etl_file_replay_queue.")
    xml = f"""<aetgt:getResponse xmlns:aetgt="http://schemas.active-endpoints.com/appmodules/repository/2010/10/avrepository.xsd"
                   xmlns:types1="http://schemas.active-endpoints.com/appmodules/repository/2010/10/avrepository.xsd">
   <types1:Item>
      <types1:EntryId>{tf_guid}::tf.xml</types1:EntryId>
      <types1:Name>{name}</types1:Name>
      <types1:MimeType>application/xml+taskflow</types1:MimeType>
      <types1:Description/>
      <types1:AppliesTo/>
      <types1:Tags/>
      <types1:VersionLabel>1.0</types1:VersionLabel>
      <types1:State>CURRENT</types1:State>
      <types1:ProcessGroup/>
      <types1:CreationDate>{ts}</types1:CreationDate>
      <types1:ModificationDate>{ts}</types1:ModificationDate>
      <types1:PublicationStatus>unpublished</types1:PublicationStatus>
      <types1:Entry>
         <taskflow xmlns="http://schemas.active-endpoints.com/appmodules/screenflow/2010/10/avosScreenflow.xsd"
                   xmlns:tfm="http://schemas.active-endpoints.com/appmodules/screenflow/2021/04/taskflowModel.xsd"
                   xmlns:list="urn:activevos:spi:list:functions"
                   displayName="{name}"
                   name="{name}"
                   overrideAPIName="false">
            <parameterSet xmlns="http://schemas.active-endpoints.com/appmodules/screenflow/2021/04/taskflowModel.xsd"/>
            <appliesTo/>
            <description>{escape(desc)}</description>
            <tags/>
            <generator>Informatica Process Designer 11</generator>
            <input>{inputs}</input>
            <tempFields>{temps}{"".join(t.temp)}</tempFields>
            <notes/>
            <deployment skipIfRunning="true" suspendOnFault="false" tracingLevel="verbose"><rest/></deployment>
            <extData><nvpair name="treatEmptyStringAsNotNull">false</nvpair><nvpair name="treatEmptyObjectListAsArray">false</nvpair></extData>
            <flow id="a">
               <start id="b"><link id="{t.id()}" targetId="{init_id}"/></start>
               {init}
               {prep}
               {loop}
               {fin}
               <end id="c"/>
            </flow>
            <dependencies>{pos}</dependencies>
         </taskflow>
      </types1:Entry>
      <types1:GUID>{tf_guid}</types1:GUID>
      <types1:DisplayName>{name}</types1:DisplayName>
   </types1:Item>
</aetgt:getResponse>
"""
    return xml.encode()


# ============================================================ package
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(HERE, "..", "import", "MATMAS_Replayer_Import.zip"))
    a = ap.parse_args()

    keys = ["prepare", "read", "probe", "load_caret", "load_pipe", "log", "finish"]
    G = {k: (guid(), guid()) for k in keys}            # (mapping guid, task guid)
    tf_guid = guid()
    N = {"prepare": "RPL_01_Prepare", "read": "RPL_02_Read_Item", "probe": "RPL_03_File_Probe",
         "load_caret": "RPL_04_Load_Caret", "load_pipe": "RPL_05_Load_Pipe", "log": "RPL_06_Log_Result", "finish": "RPL_07_Finish"}

    maps = {
        "prepare": (exec_mapping("m_" + N["prepare"], "Replayer: queue the FAILED configs of dbo.etl_file_load_config_20_11 and validate them.",
                                 [("p_include_never_run", 10), ("p_only_config_id", 10)],
                                 "EXEC dbo.usp_etl_replay_prepare\n      @include_never_run = '$$p_include_never_run'\n"
                                 "    , @only_config_id    = '$$p_only_config_id';"), [JDBC[1]]),
        "read": (reader_mapping("m_" + N["read"], "Replayer: read item $$p_seq of the current replay batch into in-out parameters.",
                                READ_QUERY, READ_COLS, [("p_seq", 10)]), [JDBC[1]]),
        "probe": (probe_mapping("m_" + N["probe"], "Replayer: check that the config's file exists in OneLake and count its data rows. Writes nothing."),
                  [JDBC[1]]),
        "load_caret": (load_mapping("m_" + N["load_caret"], "Replayer load, ^ delimited (same logic as m_dynamic_mapping_test): "
                                    "wildcards allowed, incremental file load off.", "m_dynamic_mapping_test"), []),
        "load_pipe": (load_mapping("m_" + N["load_pipe"], "Replayer load, | delimited (same logic as m_new): wildcards allowed, "
                                   "incremental file load off.", "m_new"), []),
        "log": (exec_mapping("m_" + N["log"], "Replayer: write the item result (config status, dbo.etl_file_load_audit, replay queue).",
                             LOG_PARAMS, LOG_SQL), [JDBC[1]]),
        "finish": (exec_mapping("m_" + N["finish"], "Replayer: close the replay batch with totals.", [("p_note", 20)],
                                "EXEC dbo.usp_etl_replay_finish;"), [JDBC[1]]),
    }
    tasks = {
        "prepare": mtt_exec("mt_" + N["prepare"], G["prepare"][1], G["prepare"][0], [("p_include_never_run", 10), ("p_only_config_id", 10)]),
        "read": mtt_exec("mt_" + N["read"], G["read"][1], G["read"][0], [("p_seq", 10)] + [(f"p_{c}", p) for c, p in READ_COLS], READ_QUERY),
        "probe": mtt_probe("mt_" + N["probe"], G["probe"][1], G["probe"][0]),
        "load_caret": mtt_loadtask("mt_" + N["load_caret"], G["load_caret"][1], G["load_caret"][0], "mt_file_caret_header", [("p_file_pattern", 200)]),
        "load_pipe": mtt_loadtask("mt_" + N["load_pipe"], G["load_pipe"][1], G["load_pipe"][0], "mt_new",
                                  [("p_file_pattern", 100), ("p_file_dir", 200), ("p_lakehouse", 200), ("p_workspace", 200)]),
        "log": mtt_exec("mt_" + N["log"], G["log"][1], G["log"][0], LOG_PARAMS),
        "finish": mtt_exec("mt_" + N["finish"], G["finish"][1], G["finish"][0], [("p_note", 20)]),
    }

    files, manifest, csv = {}, [], ["objectPath,objectName,objectType,id"]

    def entry(g, name, otype, path, refs, ctype="JSON", state="VALID", major=0, ctx=True, desc="", repo=None):
        manifest.append({"objectGuid": g, "objectName": name, "objectType": otype, "path": path, "providerName": None,
                         "metadata": {"modelVersion": {"major": major, "minor": 0}, "repoInfo": ({"repoHandle": repo} if repo else None),
                                      "objectRefs": refs, "contextAttributes": [{"name": "id", "value": "@1"}] if ctx else [],
                                      "additionalInfo": {"description": desc, "contentType": ctype, "documentState": state}}})
        csv.append(f"{path},{name},{otype},{g}")

    def conn_zip(fname):
        return B.zbytes([("connection.json", open(os.path.join(REF, fname), "rb").read()),
                         ("metadata.meta", B.dumps([{"@type": "objectRef", "id": "@1", "type": "connection"}]))])
    files[f"SYS/{JDBC[0]}.Connection.zip"] = conn_zip(f"{JDBC[0]}.connection.json")
    entry(JDBC[1], JDBC[0], "Connection", "/SYS", [AGENT[1]], state="COMPLETE", desc=None, repo=JDBC[2])
    files[f"SYS/{ONELAKE[0]}.Connection.zip"] = conn_zip(f"{ONELAKE[0]}.connection.json")
    entry(ONELAKE[1], ONELAKE[0], "Connection", "/SYS", [AGENT[1]], state="COMPLETE", desc="", repo=ONELAKE[2])
    files[f"SYS/{AGENT[0]}.AgentGroup.zip"] = B.zbytes([
        ("runtimeEnvironment.json", open(os.path.join(REF, f"{AGENT[0]}.runtimeEnvironment.json"), "rb").read()),
        ("metadata.meta", B.dumps([{"@type": "objectRef", "id": "@1", "type": "runtimeEnvironment"}]))])
    entry(AGENT[1], AGENT[0], "AgentGroup", "/SYS", [], desc=None, repo=AGENT[2])
    with open(os.path.join(B.HERE, "ref", f"{PROJECT}.Project.json"), "rb") as f:
        files[f"Explore/{PROJECT}.Project.json"] = f.read()
    entry(PROJECT_GUID, PROJECT, "Project", "/Explore", [], ctype="Binary", state="COMPLETE", ctx=False, desc="TCS Consultant")

    for k in keys:
        doc, conns = maps[k]
        mg, tg = G[k]
        mname, tname = doc["content"]["name"], tasks[k]["name"]
        files[f"Explore/{PROJECT}/{mname}.DTEMPLATE.zip"] = dtemplate_zip(doc, mg, conns)
        entry(mg, mname, "DTEMPLATE", PATH, conns)
        task_conns = sorted({JDBC[1]} | ({ONELAKE[1]} if k in ("probe", "load_caret", "load_pipe") else set()))
        files[f"Explore/{PROJECT}/{tname}.MTT.zip"] = mtt_zip(tasks[k])
        entry(tg, tname, "MTT", PATH, [mg] + task_conns + [AGENT[1]])

    files[f"Explore/{PROJECT}/{FI_COLLECT[0]}.MI_TASK.dat"] = B.mi_task(
        FI_COLLECT[0], FI_COLLECT[1], AGENT[0], "local", "onelake", r"D:\Interfaces\JDE\MATMAS\outbound", "JDE_MATMAS*.txt",
        B.ONELAKE_ROOT + "/landing/JDE", "DELETE", (ONELAKE[1], ONELAKE[2]), FI_COLLECT[2])
    entry(FI_COLLECT[1], FI_COLLECT[0], "MI_TASK", PATH, [ONELAKE[1], AGENT[1]], ctype=None, major=1, ctx=False, repo=FI_COLLECT[2])

    T = {k: (tasks[k]["name"], G[k][1]) for k in keys}
    T["collect"] = (FI_COLLECT[0], FI_COLLECT[1])
    tf_name = "tf_RPL_100_MATMAS_File_Replayer"
    files[f"Explore/{PROJECT}/{tf_name}.TASKFLOW.xml"] = build_taskflow(tf_name, tf_guid, T)
    entry(tf_guid, tf_name, "TASKFLOW", PATH, [G[k][1] for k in keys] + [FI_COLLECT[1]],
          ctype="application/json; charset=utf-8", major=1, ctx=False)

    pkg = f"MATMAS_Replayer_Import-{now_ms()}"
    files["exportMetadata.v2.json"] = json.dumps({"name": pkg, "sourceOrgId": B.ORG_ID, "sourceOrgName": B.ORG_NAME,
                                                  "exportedObjects": manifest}, indent=2).encode()
    files[f"ContentsofExportPackage_{pkg}.csv"] = ("\n".join(csv) + "\n").encode()
    lines = ["#", "#" + dt.datetime.now(dt.timezone.utc).strftime("%a %b %d %H:%M:%S UTC %Y"),
             "9BYDzwvqg1vfnGsPQcCRQb=B8F9765B666B7E9BC8E37292CD7EFB887580C48417A640AAA0BBFCBF76CD4CA4",
             "5E2jEuhTW3jf1X2CWDEAMR=14806E1FA52980963C9431D25E3C9E2FFC233CA0A2CDE30123A88788F8E863E5"]
    lines += [p.replace(" ", "\\ ") + "=" + hashlib.sha256(d).hexdigest().upper() for p, d in files.items()
              if not p.startswith("ContentsofExportPackage_")]
    files["exportPackage.chksum"] = ("\n".join(lines) + "\n").encode()
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    with open(a.out, "wb") as f:
        f.write(B.zbytes(list(files.items())))
    print("written", os.path.abspath(a.out))
    for e in manifest:
        print(f"  {e['objectType']:10} {e['objectName']:40} {e['objectGuid']}")


if __name__ == "__main__":
    main()
