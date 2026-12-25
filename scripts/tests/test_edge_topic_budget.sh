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
#      edgeTopicBudget.volumeSize does the same and leaves every volume claim
#      as it was; set to the claim's own size, it changes nothing at all. A
#      stated size far above the claim's (78Gi and 2Ti over a 10Gi claim, the
#      direction that can fill a disk) is taken as stated, a quoted byte count
#      reads as the same size in Gi, and no region or hub script changes.
#   E. the render refuses: percents over 100; a topic with cleanup.policy
#      delete and no share; an unknown topic; a compacted topic; an unknown
#      class; a volume with nothing above minFreeBytes; an unreadable size; a
#      share too thin for its partitions. A refusal names the size key that
#      was read: volumeSize when it is set, persistence.redpandaSize otherwise.
#      A volumeSize that is not a string (0, false, a number, a byte count
#      without quotes in a values file) is refused by name, never read as
#      unset; lower-case units and a quoted number too small are refused too.
#   F. a topic name with a dot, added to a COPY of the chart's shared list
#      (no value can add an edge topic): refused with no share, capped with
#      one; and a share's name is matched literally, never as a pattern.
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

def helm(*sets, chart=None, values=None):
    cmd = ["helm", "template", "t", chart or CHART, "--set", "tierNode.enabled=true"]
    for s in sets:
        cmd += ["--set", s]
    if values is None:
        return subprocess.run(cmd, capture_output=True, text=True)
    # A values file, for what --set cannot say: a number YAML reads as a float, a quoted number.
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "values.yaml")
        with open(path, "w", newline="\n") as fh:
            fh.write(values)
        return subprocess.run(cmd + ["-f", path], capture_output=True, text=True)

def scripts(*sets, chart=None, values=None):
    r = helm(*sets, chart=chart, values=values)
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

def claims(text):
    return sorted(l.strip() for l in text.splitlines() if l.strip().startswith("storage: "))

plain, stated, same = helm(), helm("edgeTopicBudget.volumeSize=20Gi"), helm("edgeTopicBudget.volumeSize=10Gi")
by_claim = scripts("persistence.redpandaSize=20Gi")
by_value = scripts("edgeTopicBudget.volumeSize=20Gi")
bad, _ = judge(run(by_value[edges[0]]), budget_of(20))
report(not bad and all(by_value[e] == by_claim[e] for e in edges),
       "D volumeSize 20Gi: every edge's shares are those of a 20Gi claim", bad)
report(len(claims(plain.stdout)) > 0 and claims(stated.stdout) == claims(plain.stdout),
       "D volumeSize 20Gi: every volume claim is as it was (%d claims)" % len(claims(plain.stdout)))
report(plain.returncode == 0 and same.stdout == plain.stdout,
       "D volumeSize equal to the claim's 10Gi: the render is byte-identical to unset")

# The direction that can fill a disk: a stated size far above the claim's. The chart takes it as stated.
for gib, text in ((78, "78Gi"), (2048, "2Ti")):
    big = scripts("edgeTopicBudget.volumeSize=" + text)
    r = helm("edgeTopicBudget.volumeSize=" + text)
    bad = [b for e in edges for b in judge(run(big[e]), budget_of(gib))[0]]
    report(not bad and claims(r.stdout) == claims(plain.stdout),
           "D volumeSize %s over a 10Gi claim: every edge's shares are those of %s, every claim as it was"
           % (text, text), bad)
    moved = [n for n in others if big[n] != base[n]]
    report(len(others) >= 2 and not moved,
           "D volumeSize %s: no region or hub script changes (%d scripts)" % (text, len(others)), moved)
quoted = scripts(values='edgeTopicBudget:\n  volumeSize: "%d"\n' % (78 * GI))
by_gi = scripts("edgeTopicBudget.volumeSize=78Gi")
report(all(quoted[e] == by_gi[e] for e in edges) and quoted[edges[0]] != base[edges[0]],
       "D volumeSize as a quoted byte count: the shares are those of the same size in Gi")

T = "edgeTopicBudget.topics."
for text, want, sets in (
        ("percents over 100", "the most is 100", ["edgeTopicBudget.compactedPercent=30"]),
        ("a topic with no share", "edge topic munition-tracks has cleanup.policy delete and no share", [T + "munition-tracks=null"]),
        ("an unknown topic", "creates no such topic", [T + "no-such-topic.class=P2", T + "no-such-topic.percent=1", "edgeTopicBudget.compactedPercent=1"]),
        ("a compacted topic", "compacted only", [T + "cm-items.class=P1", T + "cm-items.percent=1", "edgeTopicBudget.compactedPercent=1"]),
        ("an unknown class", "class must be P0, P1 or P2", [T + "link-heartbeat.class=P3"]),
        ("a volume too small", "leaves nothing above minFreeBytes", ["persistence.redpandaSize=5Gi"]),
        ("an unreadable size", "cannot read persistence.redpandaSize", ["persistence.redpandaSize=1.5Gi"]),
        ("a share too thin", "raise percent or persistence.redpandaSize", ["persistence.redpandaSize=6Gi"]),
        ("an unreadable stated size", "cannot read edgeTopicBudget.volumeSize \"1.5Gi\"", ["edgeTopicBudget.volumeSize=1.5Gi"]),
        ("a stated size too small", "edgeTopicBudget.volumeSize 5Gi leaves nothing above minFreeBytes", ["edgeTopicBudget.volumeSize=5Gi"]),
        ("a share too thin at the stated size", "raise percent or edgeTopicBudget.volumeSize", ["edgeTopicBudget.volumeSize=6Gi"]),
        ("lower-case units at the stated size", "cannot read edgeTopicBudget.volumeSize \"20gi\"", ["edgeTopicBudget.volumeSize=20gi"]),
        # --set reads 0, 20 and false as a number, a number and a boolean, as an unquoted values line would be.
        ("a stated size of 0", "edgeTopicBudget.volumeSize must be a quoted string", ["edgeTopicBudget.volumeSize=0"]),
        ("a stated size of false", "edgeTopicBudget.volumeSize must be a quoted string", ["edgeTopicBudget.volumeSize=false"]),
        ("a stated size that is a number", "edgeTopicBudget.volumeSize must be a quoted string", ["edgeTopicBudget.volumeSize=20"])):
    r = helm(*sets)
    said = r.stderr.strip() or "rendered"
    report(r.returncode != 0 and want in said, "E refuses " + text, [said[-300:]])

for text, want, body in (
        ("a byte count without quotes in a values file", "edgeTopicBudget.volumeSize must be a quoted string", "%d" % (78 * GI)),
        ("a quoted number too small to be a size", "edgeTopicBudget.volumeSize 20 leaves nothing above minFreeBytes", '"20"')):
    r = helm(values="edgeTopicBudget:\n  volumeSize: %s\n" % body)
    said = r.stderr.strip() or "rendered"
    report(r.returncode != 0 and want in said, "E refuses " + text, [said[-300:]])
r = helm("edgeTopicBudget.volumeSize=null")
report(r.returncode == 0 and r.stdout == plain.stdout, "E volumeSize null: unset, the render is byte-identical")

# F. No value adds a topic to an edge's list, so the dotted name goes into a copy of the chart: one more
# spec line after link-heartbeat's, in the shared list every broker reads.
import shutil
with tempfile.TemporaryDirectory() as tmp:
    copy = os.path.join(tmp, "chart")
    shutil.copytree(CHART, copy)
    tpl = os.path.join(copy, "templates", "_helpers.tpl")
    with open(tpl, encoding="utf-8") as fh:
        text = fh.read()
    anchor = '  "link-heartbeat|-p 1 -r 1 -c retention.ms=3600000 -c cleanup.policy=delete" \\\n'
    if text.count(anchor) != 1:
        report(False, "F the shared list's link-heartbeat line was found once", ["found %d" % text.count(anchor)])
    else:
        with open(tpl, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text.replace(anchor, anchor + '  "audit.trail_V2|-p 2 -r 1 -c retention.ms=86400000" \\\n'))
        r = helm(chart=copy)
        said = r.stderr.strip() or "rendered"
        report(r.returncode != 0 and "edge topic audit.trail_V2 has cleanup.policy delete and no share" in said,
               "F refuses a dotted topic name with no share", [said[-300:]])
        share = [T + "audit\\.trail_V2.class=P2", T + "audit\\.trail_V2.percent=1", "edgeTopicBudget.compactedPercent=28"]
        r = helm(*share, chart=copy)
        if r.returncode:
            report(False, "F a dotted topic name with a share renders", [r.stderr.strip()[-300:]])
        else:
            got = run(scripts(*share, chart=copy)[edges[0]])["audit.trail_V2"]
            have, want = ceiling(got), budget // 100
            report(have is not None and want * 99 // 100 <= have <= want,
                   "F a dotted topic name with a share is capped within it", ["holds %s, share %d" % (have, want)])
    # A share named a.b must not be taken for the topic "axb": the name is not a pattern.
    r = helm(T + "link\\.heartbeat.class=P2", T + "link\\.heartbeat.percent=1", "edgeTopicBudget.compactedPercent=28")
    said = r.stderr.strip() or "rendered"
    report(r.returncode != 0 and "edgeTopicBudget.topics.link.heartbeat: topic-init creates no such topic" in said,
           "F a share's name is matched literally: link.heartbeat is not link-heartbeat", [said[-300:]])
sys.exit(1 if fails else 0)
PYEOF
