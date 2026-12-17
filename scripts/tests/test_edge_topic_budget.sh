#!/usr/bin/env bash
# ===========================================================================
# test_edge_topic_budget.sh -- offline proof that edgeTopicBudget bounds the
# topics on every edge broker, and no topic on any other broker.
#
# The bound is read from what the script DOES, not from the render's text: the
# topic-init scripts run under `sh -e` with a stub rpk that records its calls.
# The renders stay in memory, never saved.
#
# Cases:
#   A. each edge: every enforced topic's `topic alter-config` (the call that
#      reaches a topic that already exists) sets retention.bytes and
#      segment.bytes, and (retention + one open segment) x partitions is
#      within the topic's share and at least 99 percent of it.
#   B. each edge: no P0 topic is given retention.bytes, and the shares that
#      are enforced, all at once, leave the P0 and compacted room free.
#   C. the region and hub brokers: no topic but the region fan-in is capped.
#   D. a larger volume raises every share, with no other value changed.
#   E. the render refuses: percents over 100; a topic with cleanup.policy
#      delete and no share; an unknown topic; a compacted topic; an unknown
#      class; a volume with nothing above minFreeBytes; an unreadable size; a
#      share too thin for its partitions.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python3 python "py -3"; do
  if $c -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

$PY - <<'PYEOF'
import os, subprocess, sys, tempfile, yaml

CHART = os.environ["CHART"]
GI = 1 << 30
fails = 0

def report(ok, text, detail=()):
    global fails
    fails += not ok
    print(("PASS " if ok else "FAIL ") + text)
    if not ok:
        for d in list(detail)[:4]:
            print("    " + str(d))

def helm(*sets):
    cmd = ["helm", "template", "t", CHART, "--set", "tierNode.enabled=true"]
    for s in sets:
        cmd += ["--set", s]
    return subprocess.run(cmd, capture_output=True, text=True)

def scripts(*sets):
    r = helm(*sets)
    if r.returncode:
        sys.exit("FAIL render: " + r.stderr.strip().splitlines()[-1])
    out = {}
    for d in yaml.safe_load_all(r.stdout):
        if d and d.get("kind") == "Job" and d["metadata"]["name"].startswith("t-topic-init"):
            c = d["spec"]["template"]["spec"]["containers"][0]
            out[d["metadata"]["name"][len("t-topic-init"):].lstrip("-") or "hub"] = c["command"][2]
    return out

def run(script):
    """Run one topic-init script. Returns {topic: (partitions, {config: value})}."""
    with tempfile.TemporaryDirectory() as tmp:
        rpk = os.path.join(tmp, "rpk")
        with open(rpk, "w", newline="\n") as fh:
            fh.write('#!/bin/sh\necho "$*" >> "$STUB_CALLS"\n')
        os.chmod(rpk, 0o755)
        calls = os.path.join(tmp, "calls")
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], STUB_CALLS=calls)
        r = subprocess.run(["sh", "-e", "-c", script], env=env, capture_output=True, text=True)
        if r.returncode:
            sys.exit("FAIL script exited %d: %s" % (r.returncode, r.stderr[-300:]))
        with open(calls) as fh:
            lines = [l.split() for l in fh]
    parts, conf = {}, {}
    for w in lines:
        if "create" in w:
            parts[w[w.index("create") + 1]] = int(w[w.index("-p") + 1])
        elif "alter-config" in w:
            i = w.index("alter-config")
            conf[w[i + 1]] = dict(w[j + 1].split("=", 1) for j in range(i, len(w)) if w[j] == "--set")
    return {t: (n, conf.get(t, {})) for t, n in parts.items()}

with open(CHART + "/values.yaml", encoding="utf-8") as fh:
    values = yaml.safe_load(fh)
cfg = values["edgeTopicBudget"]
edges = [e["id"] for e in values["edges"]]
assert values["persistence"]["redpandaSize"] == "10Gi"

def budget_of(gib):
    return gib * GI // 100 * (100 - cfg["fsOverheadPercent"]) - cfg["minFreeBytes"]

budget = budget_of(10)

def ceiling(topic):
    """The most a topic can hold, or None when it has no size bound."""
    n, c = topic
    if "retention.bytes" not in c:
        return None
    return n * (int(c["retention.bytes"]) + int(c.get("segment.bytes", 128 << 20)))

def judge(topics, budget):
    bad, total = [], 0
    for t, s in cfg["topics"].items():
        have, share = ceiling(topics[t]), budget * s["percent"] // 100
        if s["class"] == "P0":
            continue
        if have is None or not share * 99 // 100 <= have <= share:
            bad.append("%s holds %s, share %d" % (t, have, share))
        total += have or 0
    return bad, total

base = scripts()
ran = {name: run(s) for name, s in base.items()}
kept = cfg["compactedPercent"] + sum(s["percent"] for s in cfg["topics"].values() if s["class"] == "P0")
for e in edges:
    bad, total = judge(ran[e], budget)
    n = sum(s["class"] != "P0" for s in cfg["topics"].values())
    report(not bad and n > 0, "A %s: %d enforced topics within their shares" % (e, n), bad)
    capped = [t for t, s in cfg["topics"].items() if s["class"] == "P0" and "retention.bytes" in ran[e][t][1]]
    report(not capped and total <= budget * (100 - kept) // 100,
           "B %s: no P0 topic capped; all enforced shares full hold %d MiB of %d, %d percent kept free"
           % (e, total >> 20, budget >> 20, kept), capped)

others = [n for n in ran if n not in edges]
wrong = ["%s %s" % (n, t) for n in others for t, v in ran[n].items()
         if "retention.bytes" in v[1] and not t.endswith("-fan-in")]
report(len(others) >= 2 and not wrong, "C %s: only the region fan-in is capped" % " ".join(sorted(others)), wrong)

bad, _ = judge(run(scripts("persistence.redpandaSize=20Gi")[edges[0]]), budget_of(20))
report(not bad and budget_of(20) > 2 * budget, "D 20Gi volume: every share grows with the budget", bad)

T = "edgeTopicBudget.topics."
for text, want, sets in (
        ("percents over 100", "the most is 100", ["edgeTopicBudget.compactedPercent=30"]),
        ("a topic with no share", "edge topic munition-tracks has cleanup.policy delete and no share", [T + "munition-tracks=null"]),
        ("an unknown topic", "creates no such topic", [T + "no-such-topic.class=P2", T + "no-such-topic.percent=1", "edgeTopicBudget.compactedPercent=1"]),
        ("a compacted topic", "compacted only", [T + "cm-items.class=P1", T + "cm-items.percent=1", "edgeTopicBudget.compactedPercent=1"]),
        ("an unknown class", "class must be P0, P1 or P2", [T + "link-heartbeat.class=P3"]),
        ("a volume too small", "leaves nothing above minFreeBytes", ["persistence.redpandaSize=5Gi"]),
        ("an unreadable size", "cannot read persistence.redpandaSize", ["persistence.redpandaSize=1.5Gi"]),
        ("a share too thin", "the broker's minimum", ["persistence.redpandaSize=6Gi"])):
    r = helm(*sets)
    said = r.stderr.strip() or "rendered"
    report(r.returncode != 0 and want in said, "E refuses " + text, [said[-300:]])
sys.exit(1 if fails else 0)
PYEOF
