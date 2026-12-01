"""Structural checks of the replayer import package (run after build_replayer.py).
Usage: python3 check_replayer.py ../import/MATMAS_Replayer_Import.zip"""
import hashlib, io, json, re, sys, zipfile
import xml.etree.ElementTree as ET

z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
bad = []

# 1 checksums
for line in z.read("exportPackage.chksum").decode().splitlines():
    if line.startswith("#") or "=" not in line:
        continue
    p, h = line.rsplit("=", 1)
    p = p.replace("\\ ", " ")
    if p in names and hashlib.sha256(z.read(p)).hexdigest().upper() != h:
        bad.append(f"checksum {p}")

man = json.loads(z.read("exportMetadata.v2.json"))["exportedObjects"]
by_guid = {e["objectGuid"]: e for e in man}
for e in man:
    for r in e["metadata"]["objectRefs"]:
        if r not in by_guid:
            bad.append(f"{e['objectName']}: reference {r} not in package")

# 2 mappings
maps = {}
for n in names:
    if n.endswith(".DTEMPLATE.zip"):
        inner = zipfile.ZipFile(io.BytesIO(z.read(n)))
        d = json.loads(inner.read("bin/@3.bin"))
        c, ci = d["content"], d["metadata"]["$$classInfo"]
        ids, refs = set(), []

        def walk(o):
            if isinstance(o, dict):
                if "$$ID" in o: ids.add(o["$$ID"])
                if "##ID" in o: refs.append(o["##ID"])
                if "$$class" in o and str(o["$$class"]) not in ci: bad.append(f"{c['name']}: unknown class {o['$$class']}")
                for v in o.values(): walk(v)
            elif isinstance(o, list):
                for v in o: walk(v)
        walk(c)
        dangling = [r for r in refs if r not in ids]
        if dangling: bad.append(f"{c['name']}: dangling {dangling[:5]}")
        mt = json.loads(inner.read("mappingTemplate.json"))[0]
        maps[mt["assetFrsGuid"]] = c
        txs = {t["name"]: t for t in c["transformations"]}
        flows = [(next(t["name"] for t in c["transformations"] if t["$$ID"] == l["fromTransformation"]["##ID"]),
                  next(t["name"] for t in c["transformations"] if t["$$ID"] == l["toTransformation"]["##ID"])) for l in c["links"]]
        pre = ""
        for t in c["transformations"]:
            for a in ((t.get("dataAdapter") or {}).get("runtimeAttributes") or {}).get("attributes", []):
                if a["name"] in ("Pre-SQL", "Allow Wildcard Characters", "Incremental File Load", "Truncate Target") and a["value"]:
                    pre += f"\n      {t['name']}.{a['name']} = {a['value'][:160]!r}"
            if t.get("advancedFilterCondition"): pre += f"\n      {t['name']} filter = {t['advancedFilterCondition']}"
            q = ((t.get("dataAdapter") or {}).get("object") or {}).get("customQuery")
            if q: pre += f"\n      {t['name']} query = {q[:140]!r}"
            for f in t.get("fields", []):
                if f.get("expression"): pre += f"\n      {t['name']}.{f['name']} = {f['expression']}"
        # every $$p_ in SQL / expressions must be a mapping variable
        text = json.dumps(c)
        used = set(re.findall(r"\$\$(p_[a-z_]+)", text))
        declared = {v["name"] for v in c.get("variables", [])}
        if used - declared: bad.append(f"{c['name']}: undeclared parameters {used - declared}")
        print(f"{c['name']}: {len(ids)} objects, flow {flows}, params {sorted(declared)}{pre}")

# 3 mapping tasks
for n in names:
    if n.endswith(".MTT.zip"):
        t = json.loads(zipfile.ZipFile(io.BytesIO(z.read(n))).read("mtTask.json"))[0]
        m = maps.get(t["mappingId"][1:])
        if not m:
            bad.append(f"{t['name']}: mapping {t['mappingId']} not in package"); continue
        tx_names = {x["name"] for x in m["transformations"]}
        for p in t["parameters"]:
            nm = p["name"].strip("$")
            if p["type"] in ("SOURCE", "TARGET", "EXTENDED_SOURCE") and nm not in tx_names:
                bad.append(f"{t['name']}: parameter {p['name']} has no transformation {nm} in {m['name']}")
        mvars = {v["name"] for v in m.get("variables", [])}
        tvars = {p["name"] for p in t["inOutParameters"]}
        if mvars != tvars: bad.append(f"{t['name']}: in-out {sorted(tvars)} != mapping {sorted(mvars)}")
        print(f"{t['name']}: mapping {m['name']}, params {[p['name'] for p in t['parameters']]}, in-out {len(tvars)}")

# 4 taskflow
tfx = next(n for n in names if n.endswith(".TASKFLOW.xml"))
x = z.read(tfx).decode()
root = ET.fromstring(x)
ns = "{http://schemas.active-endpoints.com/appmodules/screenflow/2010/10/avosScreenflow.xsd}"
allids = set(re.findall(r'\sid="([^"]+)"', x))
miss = [tid for tid in re.findall(r'targetId="([^"]+)"', x) if tid not in allids]
if miss: bad.append(f"taskflow links to missing ids {miss}")
pos = set(re.findall(r'processObject[^>]*name="([^"]+)"', x))
refs = set(re.findall(r'\$po:([^<]+)<', x))
if refs - pos: bad.append(f"taskflow references without processObject {refs - pos}")
for po in refs:
    g = po.rsplit("-", 1)[1]
    if g not in by_guid: bad.append(f"taskflow task {po} not in package")
temps = set(re.findall(r'<field description="" name="([^"]+)"', x))
used = set(re.findall(r"\$temp\.([A-Za-z_0-9]+)", x)) | set(re.findall(r'to="temp\.([A-Za-z_0-9]+)', x))
if used - temps: bad.append(f"taskflow temp fields used but not declared: {used - temps}")
for c in root.iter(ns + "container"):
    title = c.find(ns + "title").text
    for l in c.findall(ns + "link"):
        if l.get("type") != "containerLink": continue
        fn = l.find(f"{ns}condition/{ns}function")
        cond = f"{fn.get('name')} {fn[0].text} {fn[1].text}" if fn is not None else "otherwise"
        flow = next(f for f in c.findall(ns + "flow") if f.get("id") == l.get("targetId"))
        steps = [(e.find(ns + "title").text if e.find(ns + "title") is not None else
                  e.find(f".//{ns}service/{ns}title").text if e.find(f".//{ns}service/{ns}title") is not None else e.tag.split('}')[1])
                 for e in flow if e.tag != ns + "link"]
        print(f"  {title:24} {cond:45} -> {steps}")
print("RESULT:", "OK" if not bad else "\n  ".join(["PROBLEMS"] + bad))
