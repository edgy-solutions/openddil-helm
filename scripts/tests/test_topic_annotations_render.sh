#!/usr/bin/env bash
# ===========================================================================
# test_topic_annotations_render.sh -- the topic annotations on workloads, read
# from renders that never touch disk.
#
# Two annotations sit beside openddil.io/consumer-groups and
# openddil.io/produces-topics on a workload's own metadata.annotations:
#   openddil.io/consumer-topics  the topics a workload reads, per workload
#   openddil.io/forwards-topics  what a bridge writes to its parent broker
#                                without originating it
# A value is a space-separated list of <broker-id>/<name> tokens.
#
# Cases (over every shape unless noted; one PASS/FAIL line per case, shape):
#   T0  nothing rolls: with BASE_CHART set, a render of this chart with the
#       two new keys deleted from every workload equals BASE_CHART's render
#       of the same values, document for document. Without it, NOT RUN.
#   T1  grammar of all four keys: one "/" per token, broker id and name
#       patterns, no token repeated within one annotation.
#   T2  placement: none of the four keys is in any pod template.
#   T3  every token's broker id is a broker the render has. The one excused
#       case (a bridge whose own output address dials a broker the render
#       lacks) is held to the T3_DANGLING table: the shape, the bridge, the
#       broker and the token count. Anything outside the table fails.
#   T4  every workload with consumer-groups has consumer-topics, on the same
#       broker ids as its groups. Exceptions are named with a count. A shape
#       with no consumer fails.
#   T5  each bridge's topics equal the topics of the connect.yaml it mounts;
#       forwards-topics sit on the parent broker. A shape with no bridge fails.
#   T6  no workload other than a bridge carries forwards-topics.
#   T7  config-backed consumers equal what the render gives the process. A
#       family that renders no workload fails, unless the ABSENT table names
#       it for that shape; a family the table names that renders fails too.
#       T7c: the regional app's typed topic names against the app's own
#       source file when REGIONAL_SOURCE_APP is set. Without it, NOT RUN.
#   T8  the projectors: the expected topic set; T8c against the projector
#       repository's config when PROJECTOR_CONFIG is set.
#
# Env: CHART (default ../../openddil-demo), BASE_CHART, PROJECTOR_CONFIG,
# REGIONAL_SOURCE_APP (openddil-tactical-agents regional/source_app.py).
# Exit: 0 all pass, 1 a failure, 2 not run (no helm or no PyYAML).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
export CHART
export BASE_CHART="${BASE_CHART:-}"
export PROJECTOR_CONFIG="${PROJECTOR_CONFIG:-}"
export REGIONAL_SOURCE_APP="${REGIONAL_SOURCE_APP:-}"
export FIXTURE="$HERE/../produces-fixture-values.yaml"
export KUBECONFIG=/dev/null

command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

# The 19 group=topic pairs the projector map carries, typed here, not read
# from the chart.
export EXPECTED_PAIRS="projector-asset-correlation=asset-declarations
projector-asset-declaration=asset-declarations
projector-asset-element-inventory=asset-element-inventory
projector-asset-element-telemetry=asset-element-telemetry
projector-asset-fielding=asset-fielding
projector-capability-state=asset-capability-snapshot
projector-cm-state=asset-cm-state
projector-effector-launch=effector-events
projector-failure-episodes=failure-episodes
projector-failure-episodes-withheld=failure-episodes-withheld
projector-logistics-status=asset-logistics-status
projector-munition-track=munition-tracks
projector-parts-availability=parts-availability
projector-region-fleet-summary=region-fleet-summary
projector-region-top-factors=region-top-factors
projector-region-wear-trends=region-wear-trends
projector-tactical-events=tactical-events
projector-telemetry-latest=telemetry-latest-state
projector-telemetry-windows=asset-telemetry-windows"

READER='
import ast, collections, copy, json, os, re, subprocess, sys, tempfile, yaml

CHART = os.environ["CHART"]
BASE = os.environ.get("BASE_CHART", "")
PCONF = os.environ.get("PROJECTOR_CONFIG", "")
RSRC = os.environ.get("REGIONAL_SOURCE_APP", "")
FIXTURE = os.environ["FIXTURE"]
REL = "t"
NEW_KEYS = ["openddil.io/forwards-topics", "openddil.io/consumer-topics"]
ALL_KEYS = ["openddil.io/consumer-groups", "openddil.io/produces-topics"] + NEW_KEYS
WORKLOAD_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob")
BROKER_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")

fails = 0
counts = {}


def out(status, case, shape, msg=""):
    global fails
    counts[(shape, status)] = counts.get((shape, status), 0) + 1
    if status == "FAIL":
        fails += 1
    print(f"{status} {case} [{shape}]" + (f": {msg}" if msg else ""))


def render(chart, args):
    r = subprocess.run(["helm", "template", REL, chart] + args, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip().splitlines()[-1] if r.stderr.strip() else "helm failed")
    return [d for d in yaml.safe_load_all(r.stdout) if d]


tmp = tempfile.mkdtemp()
extra = os.path.join(tmp, "egress-extra.yaml")
with open(extra, "w") as f:
    f.write("""egress:
  routes:
    - {name: g13-a, source_topic: g13-src, destination: "system:g13-a", sink_topic: g13-sink-a}
    - {name: g13-b, source_topic: g13-src, destination: "system:g13-b", sink_topic: g13-sink-b}
    - {name: ta-c, source_topic: ta-src-c, destination: "system:ta-c", sink_topic: ta-sink-c}
  assembler:
    enabled: true
    config:
      - {name: ta-a1, trigger_topic: ta-trigger, parts_topic: ta-parts, posture_topic: ta-posture, output_topic: ta-out}
  forwarder:
    enabled: true
    config:
      - {name: ta-f1, sink_topic: ta-fwd-sink, url: "https://example.invalid/ta"}
""")

SHAPES = [
    ("defaults", []),
    ("tier-node", ["--set", "tierNode.enabled=true"]),
    ("fixture", ["-f", FIXTURE]),
    ("link-control", ["-f", FIXTURE, "--set", "linkControl.enabled=true"]),
    ("egress-config", ["-f", FIXTURE, "-f", extra, "--set", "egress.tak.enabled=true"]),
]
FIXTURE_SHAPE = "fixture"

# The families of case T7 that a shape renders no workload of, by the shape. A family that renders nothing
# and is not named here fails; a family named here that renders fails too, so a stale row cannot stay.
ABSENT = {
    "defaults": {"tier-projector", "egress-gate-c2", "egress-cot-adapter-c2"},
    "tier-node": {"egress-gate-c2", "egress-cot-adapter-c2"},
    "fixture": {"egress-cot-adapter-c2"},
    "link-control": {"egress-cot-adapter-c2"},
    "egress-config": set(),
}

# The one excused case of T3: forwards-topics tokens on a bridge whose own output address dials a broker
# the render lacks. Held to the shape, the bridge, the broker it dials and the token count. This is the
# default tier list, whose two region tiers name a parent with no broker. When a chart change stops
# rendering those two relays, this case fails until the table is emptied: take the rows out then.
T3_DANGLING = {
    "tier-node": {("tier-uplink-region-east", "root"): 14, ("tier-uplink-region-west", "root"): 14},
}


def regional_literals(path):
    """The topic names the regional app types in its source file, by the function that builds each app."""
    tree = ast.parse(open(path, encoding="utf-8").read())
    found = {}
    for fn in tree.body:
        if not isinstance(fn, ast.FunctionDef):
            continue
        for node in ast.walk(fn):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "topic" and node.args:
                a = node.args[0]
                if isinstance(a, ast.Constant) and isinstance(a.value, str):
                    found.setdefault(fn.name, set()).add(a.value)
    return found


# The topic names a regional aggregator makes for itself: its sweep timer and one changelog for each of
# its tables. Case T7c leaves these out of its comparison with the app source and counts them. The count
# is worked out below from AGGREGATOR_TABLES, so a table is added, dropped or renamed in that one place.
# The tables of the aggregator, by the end of their names. Typed here from the aggregator source
# (openddil-tactical-agents regional/aggregator_app.py, one name for each of its app.Table calls), which names each table
# region_<region id, hyphens as underscores>_<one of these>. That file is not an input of this test, so
# a table renamed there shows here only when the chart follows it; a table renamed or added in the chart
# alone fails case T7c.
AGGREGATOR_TABLES = ("assets_latest", "emitted_partials")
SELF_MADE_PER_AGGREGATOR = 1 + len(AGGREGATOR_TABLES)
# What a T7c failure about these names tells its reader to do.
AGGREGATOR_HINT = ("the aggregator tables this test knows are AGGREGATOR_TABLES in " + "scripts/tests/test_topic_annotations_render.sh"
                   + ": when the app adds, drops or renames a table, read it in the app source and change the name there")

REGIONAL = None
if RSRC:
    try:
        REGIONAL = regional_literals(RSRC)
    except Exception as e:
        REGIONAL = {"error": str(e)}

# ---- the projector map, as typed here ----
exp_pairs = os.environ["EXPECTED_PAIRS"].split()
exp_topics = []
for p in exp_pairs:
    t = p.split("=", 1)[1]
    if t not in exp_topics:
        exp_topics.append(t)


def ann(d):
    return (d["metadata"].get("annotations") or {})


def tokens(v):
    return v.split() if v else []


def split_tok(t):
    b, n = t.split("/", 1)
    return b, n


def pod_templates(d):
    k = d["kind"]
    if k in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        return [d["spec"].get("template") or {}]
    if k == "CronJob":
        return [(((d["spec"].get("jobTemplate") or {}).get("spec") or {}).get("template")) or {}]
    return []


def pod_spec(d):
    return (pod_templates(d)[0].get("spec") or {})


def mounted_cms(d, cms):
    res = []
    for v in pod_spec(d).get("volumes") or []:
        n = (v.get("configMap") or {}).get("name")
        if n in cms:
            res.append(cms[n])
    return res


def env_of(d, name):
    for c in pod_spec(d).get("containers") or []:
        for e in c.get("env") or []:
            if e.get("name") == name:
                return e.get("value")
    return None


def short(d):
    n = d["metadata"]["name"]
    return n[len(REL) + 1:] if n.startswith(REL + "-") else n


def toks_by_broker(v):
    res = {}
    for t in tokens(v):
        b, n = split_tok(t)
        res.setdefault(b, set()).add(n)
    return res


def check_shape(shape, docs, fixture_bridges):
    workloads = [d for d in docs if d["kind"] in WORKLOAD_KINDS]
    cms = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ConfigMap"}
    by_short = {short(d): d for d in workloads}

    # T1 grammar
    bad = []
    for d in workloads:
        for k in ALL_KEYS:
            v = ann(d).get(k)
            if v is None:
                continue
            ts = tokens(v)
            if not ts or len(set(ts)) != len(ts):
                bad.append(f"{short(d)} {k}: empty or repeated token")
            for t in ts:
                if t.count("/") != 1:
                    bad.append(f"{short(d)} {k}: token {t!r} has {t.count(chr(47))} slashes")
                    continue
                b, n = split_tok(t)
                if not BROKER_RE.match(b) or not NAME_RE.match(n):
                    bad.append(f"{short(d)} {k}: token {t!r} fails the pattern")
    nvals = sum(1 for d in workloads for k in ALL_KEYS if k in ann(d))
    out("FAIL" if bad else "PASS", "T1 grammar", shape, "; ".join(bad[:4]) if bad else f"{nvals} annotation values")

    # T2 placement
    bad = []
    for d in workloads:
        for tpl in pod_templates(d):
            for k in ALL_KEYS:
                if k in ((tpl.get("metadata") or {}).get("annotations") or {}):
                    bad.append(f"{short(d)} carries {k} in its pod template")
    out("FAIL" if bad else "PASS", "T2 placement", shape, "; ".join(bad[:4]) if bad else f"{len(workloads)} workloads")

    # T3 brokers
    brokers = set()
    for d in workloads:
        n = d["metadata"]["name"]
        if d["kind"] == "StatefulSet" and n.startswith(REL + "-redpanda-"):
            brokers.add(n[len(REL + "-redpanda-"):])
    # A bridge whose own generated config dials a broker the render lacks
    # (a tier whose parent is a name with no broker) is a declared exception:
    # the annotation matches the config; the config is what dangles.
    dangling = {}
    for d in workloads:
        if d["kind"] == "Deployment" and ("-edge-hq-bridge-" in d["metadata"]["name"] or "-tier-uplink-" in d["metadata"]["name"]):
            for cm in mounted_cms(d, cms):
                if "connect.yaml" in (cm.get("data") or {}):
                    addr = yaml.safe_load(cm["data"]["connect.yaml"])["output"]["kafka"]["addresses"][0]
                    mm = re.match(r"^" + re.escape(REL) + r"-redpanda-([a-z0-9-]+?)[.:]", addr)
                    if mm and mm.group(1) not in brokers:
                        dangling[short(d)] = mm.group(1)
    bad, exc = [], []
    for d in workloads:
        for k in ALL_KEYS:
            for t in tokens(ann(d).get(k)):
                if "/" in t and split_tok(t)[0] not in brokers:
                    if k == "openddil.io/forwards-topics" and dangling.get(short(d)) == split_tok(t)[0]:
                        exc.append((short(d), split_tok(t)[0]))
                    else:
                        bad.append(f"{short(d)} {k}: {t}")
    out("FAIL" if bad else "PASS", "T3 brokers", shape, "; ".join(bad[:4]) if bad else f"{len(brokers)} brokers")
    got_exc = dict(collections.Counter(exc))
    want_exc = T3_DANGLING.get(shape, {})
    if got_exc != want_exc:
        out("FAIL", "T3 excused tokens", shape, f"the table holds {sorted(want_exc.items())}, the render gives {sorted(got_exc.items())}")
    elif got_exc:
        out("PASS", "T3 excused tokens", shape, f"{len(exc)} tokens on {len(got_exc)} bridges, as the table holds")
        print(f"EXCEPTION T3 [{shape}]: {len(exc)} forwards-topics token(s) on {len(got_exc)} bridge(s) name a parent broker the render lacks, the same one the output address of the bridge itself dials: {sorted(got_exc)}")

    # T4 every consumer is bound
    bad, exc = [], []
    nconsumers = 0
    for d in workloads:
        a = ann(d)
        if "openddil.io/consumer-groups" not in a:
            continue
        nconsumers += 1
        name = short(d)
        if "openddil.io/consumer-topics" not in a:
            empty_ok = False
            if name in ("egress-assembler", "egress-forwarder"):
                fields = ("trigger_topic", "parts_topic", "posture_topic") if name == "egress-assembler" else ("sink_topic",)
                entries = []
                for cm in mounted_cms(d, cms):
                    if "config.json" in (cm.get("data") or {}):
                        entries = json.loads(cm["data"]["config.json"]) or []
                empty_ok = not any(e.get(f) for e in entries for f in fields)
            if empty_ok:
                exc.append(name)
            else:
                bad.append(f"{name}: no consumer-topics")
            continue
        gb = {split_tok(t)[0] for t in tokens(a["openddil.io/consumer-groups"])}
        tb = {split_tok(t)[0] for t in tokens(a["openddil.io/consumer-topics"])}
        if gb != tb:
            bad.append(f"{name}: group brokers {sorted(gb)} vs topic brokers {sorted(tb)}")
    msg = f"{nconsumers} consumers"
    if bad:
        out("FAIL", "T4 consumers bound", shape, "; ".join(bad[:4]))
    elif not nconsumers:
        out("FAIL", "T4 consumers bound", shape, "0 consumers rendered")
    else:
        out("PASS", "T4 consumers bound", shape, msg)
    if exc:
        print(f"EXCEPTION T4 [{shape}]: {len(exc)} consumer(s) with an empty config carry no consumer-topics: {sorted(exc)}")

    # T5 bridges
    bridges = [d for d in workloads if d["kind"] == "Deployment" and ("-edge-hq-bridge-" in d["metadata"]["name"] or "-tier-uplink-" in d["metadata"]["name"])]
    bad = []
    seen = {}
    for d in bridges:
        name = short(d)
        a = ann(d)
        cfgs = [yaml.safe_load(cm["data"]["connect.yaml"]) for cm in mounted_cms(d, cms) if "connect.yaml" in (cm.get("data") or {})]
        if len(cfgs) != 1:
            bad.append(f"{name}: {len(cfgs)} mounted connect.yaml")
            continue
        cfg = cfgs[0]
        topics = cfg["input"]["kafka"]["topics"]
        own = split_tok(tokens(a.get("openddil.io/consumer-groups"))[0])[0]
        want_c = {f"{own}/{t}" for t in topics}
        got_c = set(tokens(a.get("openddil.io/consumer-topics")))
        if got_c != want_c:
            bad.append(f"{name}: consumer-topics differ from connect.yaml ({sorted(got_c ^ want_c)[:3]})")
        got_f = set(tokens(a.get("openddil.io/forwards-topics")))
        seen[name] = a.get("openddil.io/forwards-topics")
        if shape == "link-control":
            if name not in fixture_bridges:
                bad.append(f"{name}: no counterpart in the fixture shape")
            elif a.get("openddil.io/forwards-topics") != fixture_bridges[name]:
                bad.append(f"{name}: forwards-topics differ from the fixture shape")
        else:
            addr = cfg["output"]["kafka"]["addresses"][0]
            m = re.match(r"^" + re.escape(REL) + r"-redpanda-([a-z0-9-]+?)[.:]", addr)
            if not m:
                bad.append(f"{name}: cannot read a parent from {addr}")
                continue
            want_f = {f"{m.group(1)}/{t}" for t in topics}
            if got_f != want_f:
                bad.append(f"{name}: forwards-topics differ from connect.yaml ({sorted(got_f ^ want_f)[:3]})")
    if not bridges:
        out("FAIL", "T5 bridges", shape, "0 bridges rendered")
    else:
        out("FAIL" if bad else "PASS", "T5 bridges", shape, "; ".join(bad[:4]) if bad else f"{len(bridges)} bridges")

    # T6 only bridges carry forwards-topics
    bridge_names = {short(d) for d in bridges}
    bad = [short(d) for d in workloads if "openddil.io/forwards-topics" in ann(d) and short(d) not in bridge_names]
    out("FAIL" if bad else "PASS", "T6 forwards only on bridges", shape, ", ".join(bad) if bad else f"{len([d for d in workloads if NEW_KEYS[0] in ann(d)])} carry it")

    # T7 config-backed consumers
    def t7(label, bad, n):
        absent = label in ABSENT[shape]
        if not n and absent:
            print(f"EXCEPTION T7 {label} [{shape}]: 0 rendered, as the ABSENT table holds for this shape")
        elif not n:
            out("FAIL", f"T7 {label}", shape, "0 rendered, and the ABSENT table does not name it for this shape")
        elif absent:
            out("FAIL", f"T7 {label}", shape, f"{n} rendered, but the ABSENT table names it for this shape")
        else:
            out("FAIL" if bad else "PASS", f"T7 {label}", shape, "; ".join(bad[:4]) if bad else f"{n} workload(s)")

    def consumed(d):
        return toks_by_broker(ann(d).get("openddil.io/consumer-topics"))

    bad, n = [], 0
    for d in workloads:
        if "-tier-projector-" in d["metadata"]["name"] and d["kind"] == "Deployment":
            n += 1
            want = set()
            for cm in mounted_cms(d, cms):
                for v in (cm.get("data") or {}).values():
                    c = yaml.safe_load(v)
                    if isinstance(c, dict) and "mappings" in c:
                        want |= {m["topic"] for m in c["mappings"]}
            got = consumed(d)
            if not want or set().union(*got.values()) != want or len(got) != 1:
                bad.append(f"{short(d)}: {sorted(set().union(*got.values()) ^ want)[:3]}")
    t7("tier-projector", bad, n)

    for label, wname, envn in (("logistics-sim", "logistics-sim", "LOGISTICS_SIM_INPUT_TOPIC"), ("asset-registry-service", "asset-registry-service", "ASSET_REGISTRY_INPUT_TOPIC")):
        d = by_short.get(wname)
        if not d:
            t7(label, [], 0)
            continue
        v = env_of(d, envn)
        gb = {split_tok(t)[0] for t in tokens(ann(d).get("openddil.io/consumer-groups"))}
        want = {f"{b}/{v}" for b in gb}
        got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
        t7(label, [] if v and got == want else [f"{wname}: {sorted(got ^ want)[:3]}"], 1)

    bad, badc, n, selfmade_n, hintc = [], [], 0, 0, False
    for d in workloads:
        if d["kind"] == "Deployment" and "-faust-regional-" in d["metadata"]["name"]:
            n += 1
            got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
            gotn = {split_tok(t)[1] for t in got}
            for envn in ("REGIONAL_FAN_IN_TOPIC", "REGIONAL_ASSET_REGISTRY_TOPIC"):
                if env_of(d, envn) not in gotn:
                    bad.append(f"{short(d)}: {envn} value {env_of(d, envn)} not among the tokens")
            if REGIONAL is None:
                continue
            # T7c: per broker, the names the annotation carries against the names the app reads there: the
            # literals of the app that reads that broker, the two names the render hands it by variable, and
            # nothing else but the topics the aggregator app makes for itself.
            #
            # Those self-made topics are left out of the comparison because the app source does not type
            # them: the stream library builds each from the group id of the app, as <group>-sweep-tick for its
            # timer and <group>-<table>-changelog for each table. Exactly these names are left out, and
            # only on the broker the aggregator group is on: the timer, and the changelog of each table in
            # AGGREGATOR_TABLES (three names while that list holds two), with the region id read out of the
            # group id. Any other name that starts with the group id (say <group>-input, or the changelog
            # of a table that is not in that list) is compared like any other and fails. The count left out
            # is printed.
            if set(REGIONAL) != {"make_source_app", "make_hq_source_app"}:
                badc.append(f"{short(d)}: the source file gives topic literals in {sorted(REGIONAL)}, not in the two app builders")
                continue
            want = {}
            agg = agg_broker = None
            for g in tokens(ann(d).get("openddil.io/consumer-groups")):
                b, gid = split_tok(g)
                want.setdefault(b, set())
                if gid.endswith("-aggregator"):
                    agg, agg_broker = gid, b
                    want[b].add(env_of(d, "REGIONAL_FAN_IN_TOPIC"))
                elif gid.endswith("-hq-source"):
                    want[b] |= REGIONAL["make_hq_source_app"] | {env_of(d, "REGIONAL_ASSET_REGISTRY_TOPIC")}
                else:
                    want[b] |= REGIONAL["make_source_app"]
            gotb = {}
            selfmade = 0
            own = set()
            if agg and agg.startswith("region-"):
                rid = agg[len("region-"):-len("-aggregator")].replace("-", "_")
                own = {f"{agg}-sweep-tick"} | {f"{agg}-region_{rid}_{tb}-changelog" for tb in AGGREGATOR_TABLES}
            for t in got:
                b, name = split_tok(t)
                if b == agg_broker and name in own:
                    selfmade += 1
                    continue
                gotb.setdefault(b, set()).add(name)
            selfmade_n += selfmade
            if selfmade != SELF_MADE_PER_AGGREGATOR:
                badc.append(f"{short(d)}: {selfmade} topic names the aggregator makes for itself, not {SELF_MADE_PER_AGGREGATOR}")
                hintc = True
            if gotb != want:
                diff = sorted(f"{b}/{x}" for b in set(gotb) | set(want) for x in gotb.get(b, set()) ^ want.get(b, set()))
                badc.append(f"{short(d)}: {diff[:4]}")
                if agg and any(x.startswith(f"{agg_broker}/{agg}-") for x in diff):
                    hintc = True
    t7("faust-regional", bad, n)
    if n and REGIONAL is not None:
        out("FAIL" if badc else "PASS", "T7c faust-regional names", shape, "; ".join(badc[:4] + ([AGGREGATOR_HINT] if hintc else [])) if badc else f"{n} workload(s) against the app source")
        print(f"EXCEPTION T7c faust-regional [{shape}]: {selfmade_n} topic name(s) the aggregator makes for itself, in {n} workload(s), not held to the app source")

    d = by_short.get("egress-gate-c2")
    if d:
        want = {env_of(d, "OPENDDIL_EGRESS_SOURCE_TOPIC")}
        for cm in mounted_cms(d, cms):
            if "routes.json" in (cm.get("data") or {}):
                want |= {r["source_topic"] for r in json.loads(cm["data"]["routes.json"]) if r.get("source_topic")}
        got = {split_tok(t)[1] for t in tokens(ann(d).get("openddil.io/consumer-topics"))}
        t7("egress-gate-c2", [] if got == want and None not in want else [f"{sorted(got ^ want, key=str)[:3]}"], 1)
    else:
        t7("egress-gate-c2", [], 0)

    d = by_short.get("egress-cot-adapter-c2")
    if d:
        want = {"hq/" + str(env_of(d, "OPENDDIL_COT_SOURCE_TOPIC"))}
        got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
        t7("egress-cot-adapter-c2", [] if got == want else [f"{sorted(got ^ want)[:3]}"], 1)
    else:
        t7("egress-cot-adapter-c2", [], 0)

    if shape == "egress-config":
        for label, wname, fields in (("egress-assembler", "egress-assembler", ("trigger_topic", "parts_topic", "posture_topic")), ("egress-forwarder", "egress-forwarder", ("sink_topic",))):
            d = by_short.get(wname)
            if not d:
                out("FAIL", f"T7 {label}", shape, "not rendered")
                continue
            want = set()
            for cm in mounted_cms(d, cms):
                if "config.json" in (cm.get("data") or {}):
                    for e in json.loads(cm["data"]["config.json"]) or []:
                        want |= {"hq/" + e[f] for f in fields if e.get(f)}
            got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
            t7(label, [] if want and got == want else [f"{sorted(got ^ want)[:3]}"], 1)

    bad, n = [], 0
    for d in workloads:
        if d["kind"] == "Deployment" and "-redpanda-connect-" in d["metadata"]["name"]:
            n += 1
            edge = short(d)[len("redpanda-connect-"):]
            si = by_short.get(f"sensor-ingest-{edge}")
            v = env_of(si, "KAFKA_TOPIC") if si else None
            want = {f"{edge}/{v}"}
            got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
            if v is None or got != want:
                bad.append(f"{short(d)}: {sorted(got ^ want)[:3]}")
    t7("redpanda-connect", bad, n)

    bad, n = [], 0
    for d in workloads:
        if d["kind"] == "Deployment" and "-faust-edge-" in d["metadata"]["name"]:
            n += 1
            edge = short(d)[len("faust-edge-"):]
            units = (env_of(d, "ALGORITHMS_ENABLED") or "").split(",")
            want = set()
            for u in units:
                ud = yaml.safe_load(open(os.path.join(CHART, "files", "algorithms", u, "unit.yaml")))
                want.add(edge + "/" + ud["inputs"]["topic"])
            want |= {t for t in tokens(ann(d).get("openddil.io/produces-topics")) if t.endswith("-changelog")}
            got = set(tokens(ann(d).get("openddil.io/consumer-topics")))
            if got != want or not units:
                bad.append(f"{short(d)}: {sorted(got ^ want)[:3]}")
    t7("faust-edge", bad, n)

    # T8 projectors
    bad, n = [], 0
    for d in workloads:
        nm = d["metadata"]["name"]
        if d["kind"] == "Deployment" and "-projector-" in nm and "-tier-projector-" not in nm:
            if "openddil.io/consumer-groups" not in ann(d):
                continue
            n += 1
            got = toks_by_broker(ann(d).get("openddil.io/consumer-topics"))
            if len(got) != 1 or list(got.values())[0] != set(exp_topics):
                bad.append(f"{short(d)}: {sorted((set(exp_topics) ^ set().union(*got.values())) if got else exp_topics)[:3]}")
            elif len(tokens(ann(d)["openddil.io/consumer-topics"])) != len(exp_topics):
                bad.append(f"{short(d)}: topics not deduplicated")
    out("FAIL" if bad or not n else "PASS", "T8 projector topics", shape, "; ".join(bad[:4]) if bad else f"{n} projectors x {len(exp_topics)} topics")
    return seen


def delete_new_keys(docs):
    docs = copy.deepcopy(docs)
    for d in docs:
        a = (d.get("metadata") or {}).get("annotations")
        if a:
            for k in NEW_KEYS:
                a.pop(k, None)
    return docs


# ---- T8a/T8c: the map in the chart against the typed list and the projector config ----
helpers = open(os.path.join(CHART, "templates", "_helpers.tpl"), encoding="utf-8").read()
m = re.search(r"define \"openddil.projectorGroupTopics\" -\}\}\n(.*?)\n\{\{- end", helpers, re.S)
chart_pairs = m.group(1).split() if m else []
ok = chart_pairs == exp_pairs
out("PASS" if ok else "FAIL", "T8a map", "all", f"{len(chart_pairs)} pairs in the chart" + ("" if ok else f"; differ: {sorted(set(chart_pairs) ^ set(exp_pairs))[:4]}"))
if PCONF:
    cfg = yaml.safe_load(open(PCONF, encoding="utf-8"))
    found = set()

    def walk(x):
        if isinstance(x, dict):
            if "consumer_group" in x and "topic" in x:
                found.add(x["consumer_group"] + "=" + x["topic"])
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)

    walk(cfg)
    want = found | {"projector-asset-element-telemetry=asset-element-telemetry"}
    ok = want == set(exp_pairs)
    out("PASS" if ok else "FAIL", "T8c map equals projector config", "all", f"{len(found)} pairs in the file + 1" + ("" if ok else f"; differ: {sorted(want ^ set(exp_pairs))[:4]}"))
else:
    print("NOT RUN T8c: set PROJECTOR_CONFIG to the openddil-projector src/config/projector_config.yaml")

if not RSRC:
    print("NOT RUN T7c: set REGIONAL_SOURCE_APP to the openddil-tactical-agents regional/source_app.py")
elif "error" in REGIONAL:
    out("FAIL", "T7c source file", "all", "cannot read " + RSRC + ": " + REGIONAL["error"])
    REGIONAL = None

if not BASE:
    print("NOT RUN T0: set BASE_CHART to a checkout of the base chart")

renders = {}
fixture_bridges = {}
for shape, args in SHAPES:
    try:
        docs = render(CHART, args)
    except Exception as e:
        out("FAIL", "render", shape, str(e))
        continue
    renders[shape] = docs
    if BASE:
        try:
            base = render(BASE, args)
            ok = delete_new_keys(docs) == base
            out("PASS" if ok else "FAIL", "T0 nothing rolls", shape, f"{len(base)} documents" + ("" if ok else "; the lists differ"))
        except Exception as e:
            out("FAIL", "T0 nothing rolls", shape, "base render failed: " + str(e))
    seen = check_shape(shape, docs, fixture_bridges)
    if shape == FIXTURE_SHAPE:
        fixture_bridges = seen

print()
for shape, _ in SHAPES:
    print(f"{shape}: " + ", ".join(f"{s} {counts.get((shape, s), 0)}" for s in ("PASS", "FAIL")))
print("test_topic_annotations_render.sh: " + ("SOME FAILED" if fails else "ALL PASS"))
sys.exit(1 if fails else 0)
'

"$PY" -c "$READER"
exit $?
