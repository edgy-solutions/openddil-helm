#!/usr/bin/env bash
# ===========================================================================
# test_region_withheld_tally_render.sh -- offline render proof that the topic
# region-withheld-tally is created on every broker with the rollup topics'
# settings, and that no bridge, uplink or relay carries it.
#
# The topic holds, for each region and rollup, how many contributors the
# rollup withheld. It is read at the tier that computes the rollups. The three
# rollup topics travel up an uplink; this one does not.
#
# Topology: region-a is a tier node (has children) with edge-a1 under it;
# edge-a2 is on the region but NOT in tierNode.tiers (unmanaged); edge-d is
# attached directly to HQ (unmanaged). The same fixture as
# test_element_band_events_render.sh.
#
# Cases:
#   A. every topic-init script that creates region-top-factors also creates
#      region-withheld-tally, once, with the same settings.
#   B. no bridge / uplink / relay topic list or config carries it (the checked
#      kinds are printed). Control: the same sweep finds region-top-factors in
#      a tier uplink config, so it can see a rollup topic where one rides.
#      B looks for the topic's literal name. A rule that carried topics by
#      prefix or by pattern (region-.* for one) would pass it; the chart has
#      no such rule today, and one that arrives needs its own case here.
#      B sweeps two kinds of place and no other: every env variable of a
#      Deployment's containers and init containers whose name holds TOPICS,
#      UPLINK, BRIDGE, RELAY or MIRROR, each container's own (two containers
#      with one variable name are two checks), and the data of every
#      ConfigMap whose name holds bridge, connect, relay, uplink or mirror.
#      Only a value written in the env entry is read. Left out, and counted
#      on a line of their own ("B left out, not read"), never among the
#      checked:
#        - an env entry with one of those words whose value is taken from a
#          ConfigMap or Secret key by reference;
#        - every envFrom source of a Deployment's containers;
#        - an env entry with one of those words in any other kind that
#          carries a pod: StatefulSet, DaemonSet, Job, CronJob, ReplicaSet
#          or a bare Pod.
#      The first and the third are 0 on this test's values, and the test
#      fails when either is not: a place the sweep cannot read has arrived,
#      and the change that brings it widens the sweep or says here why not.
#      The envFrom count is printed and not held to a number. A topic list
#      in a ConfigMap named otherwise is not swept and not counted.
#      The sweep is first run on documents made in the checker, each with
#      the topic's name in it ("B self-check"): an init container's env, a
#      container's env, a value by reference, an envFrom, one document of
#      each other kind that carries a pod (StatefulSet, DaemonSet, Job,
#      CronJob, ReplicaSet, a bare Pod) and two ConfigMaps. The render has
#      no init container with a swept env today, so only the made one shows
#      that the sweep reads them. The number of entries read on the render
#      is held to a floor (12 written env entries and 5 config entries when
#      it was set).
#   C. nothing declares a writer or a reader for it: no produces-topics or
#      consumer-groups annotation names it and no tier projector config maps
#      it. A writer or reader is declared with the image that carries it, not
#      before; the change that brings one replaces this case.
#
# The render goes from helm to the checker through a pipe. The render is
# never written to a file, on any exit path. Three other things are: the
# values, the checker and helm's error output go to a temp folder that the
# trap removes on exit (a kill that cannot be caught leaves it).
#
# Without a render there is one FAIL line and nothing else. When helm ends
# non-zero: "FAIL render failed", then helm's first error lines. When helm
# ends 0 and gives no document: "FAIL the render is empty". The checker's
# lines are held until helm's exit is known, so the cause comes first.
#
# Exit 0 all ok, 1 a FAIL line, 2 not run (no python with PyYAML).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/values.yaml" <<'YAML'
tierNode:
  enabled: true
  tiers: [region-a, edge-a1]
linkStatus:
  enabled: true
releasability:
  enabled: true
regions:
  - id: region-a
edges:
  - id: edge-a1
    region: region-a
    udpPort: 62040
  - id: edge-a2
    region: region-a
    udpPort: 62041
  - id: edge-d
    udpPort: 62042
tiers:
  - {id: region-a, kind: region, parent: root, hasChildren: true, label: region-a, publicOrigin: "", directIngest: false, region: region-a}
  - {id: edge-a1, kind: edge, parent: region-a, hasChildren: false, label: edge-a1, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-a2, kind: edge, parent: region-a, hasChildren: false, label: edge-a2, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-d, kind: edge, parent: "", hasChildren: false, label: edge-d, publicOrigin: "", directIngest: true, region: ""}
YAML

# The checker is a file because its input, the render, has to be the pipe.
cat > "$TMP/check.py" <<'PYEOF'
import sys, re, yaml
T = "region-withheld-tally"
SIB = "region-top-factors"
docs = [d for d in yaml.safe_load_all(sys.stdin.buffer.read()) if d]
if not docs:
    # Said by the shell below, which knows whether helm failed or gave nothing.
    sys.exit(3)
fail = 0
def ok(cond, msg):
    global fail
    print(("ok   " if cond else "FAIL ") + msg)
    if not cond: fail = 1

SWEPT = r"TOPICS|UPLINK|BRIDGE|RELAY|MIRROR"
CONFIGS = r"bridge|connect|relay|uplink|mirror"
# What the sweep read on this test's own values when the floors were set.
# More is fine. Fewer means the sweep lost sight of a place it read: say why
# here, with the new number.
ENV_FLOOR, CONFIG_FLOOR = 12, 5

def podspec(d):
    """The pod spec a document carries, or None when it carries none."""
    spec = d.get("spec") or {}
    if d.get("kind") == "Pod":
        return spec
    if d.get("kind") == "CronJob":
        spec = (spec.get("jobTemplate") or {}).get("spec") or {}
    tpl = spec.get("template")
    return tpl.get("spec") if isinstance(tpl, dict) else None

def sweep(docs):
    """What case B reads in a list of documents, and what it leaves out.
    Nothing is judged here.
    read:    (label, place, text, owner) for every written value it read:
             each env entry of a Deployment whose name holds a swept word,
             init containers first (a list, so one name in two containers
             is two entries), and each key of a ConfigMap whose name holds
             a config word.
    byref:   the env entries of a Deployment with a swept word and no
             written value. The value comes from a key elsewhere: not read.
    envfrom: how many envFrom sources the Deployments' containers have.
             Not read.
    other:   {kind: n}, the env entries with a swept word in a kind that
             carries a pod and is not a Deployment. Not read."""
    read, byref, envfrom, other = [], [], 0, {}
    for d in docs:
        kind, n = d.get("kind"), d["metadata"]["name"]
        ps = podspec(d)
        if ps is not None:
            # The workflow's sweep red-check plants on the next line, and on
            # the by-reference line below: change either and change it there.
            for c in (ps.get("initContainers") or []) + (ps.get("containers") or []):
                if kind == "Deployment":
                    envfrom += len(c.get("envFrom") or [])
                for e in c.get("env") or []:
                    k = e["name"]
                    if not re.search(SWEPT, k):
                        continue
                    if kind != "Deployment":
                        other[kind] = other.get(kind, 0) + 1
                        continue
                    if "value" not in e: byref.append("%s of %s" % (k, n)); continue
                    read.append(("env " + k, "%s of %s" % (k, n), str(e.get("value")), n))
        if kind == "ConfigMap" and re.search(CONFIGS, n):
            for k, v in (d.get("data") or {}).items():
                read.append(("configmap " + re.sub(r"(edge|region)-[a-z0-9-]+", "*", n),
                             "configmap %s/%s" % (n, k), str(v), n))
    return read, byref, envfrom, other

def made_pod(init=None, main=None, envfrom=None):
    c = {"name": "main", "env": main or []}
    if envfrom:
        c["envFrom"] = envfrom
    return {"initContainers": [{"name": "init", "env": init or []}], "containers": [c]}

def spec_args(text, topic):
    """Every "topic|args" spec string for this topic in a script's text."""
    return re.findall(r'"' + re.escape(topic) + r'\|([^"]*)"', text)

# A. the topic-init scripts
scripts = []
for d in docs:
    if d["kind"] not in ("Job", "ConfigMap"):
        continue
    text = str(d)
    if spec_args(text, SIB):
        scripts.append((d["kind"] + " " + d["metadata"]["name"], text))
ok(len(scripts) > 0, "A %d topic-init script(s) create %s" % (len(scripts), SIB))
for name, text in scripts:
    mine, sib = spec_args(text, T), spec_args(text, SIB)
    # A script may be carried twice in one document; every copy must agree.
    ok(len(mine) == len(sib) and len(mine) > 0,
       "A %s creates %s as often as %s (%d and %d)" % (name, T, SIB, len(mine), len(sib)))
    ok(len(set(mine)) == 1 and set(mine) == set(sib),
       "A %s gives %s the settings of %s" % (name, T, SIB))
    ok(all("cleanup.policy=compact" in a and "-p 1 " in a for a in mine) and len(mine) > 0,
       "A %s: one partition, compacted" % name)

# B. no bridge, uplink or relay carries it
#
# First the sweep on documents made here, each holding the topic's name: the
# render has no init container with a swept env today, so only a made one
# shows that the sweep reads them.
MADE = [
    {"kind": "Deployment", "metadata": {"name": "made-init"}, "spec": {"template": {"spec": made_pod(
        init=[{"name": "MADE_BRIDGE_TOPICS", "value": "a," + T}],
        main=[{"name": "MADE_RELAY_TOPICS", "valueFrom": {"configMapKeyRef": {"name": "x", "key": T}}},
              {"name": "MADE_OTHER", "value": T}],
        envfrom=[{"configMapRef": {"name": T}}])}}},
    {"kind": "Deployment", "metadata": {"name": "made-main"}, "spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_UPLINK_TOPICS", "value": T}])}}},
    {"kind": "StatefulSet", "metadata": {"name": "made-set"}, "spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_BRIDGE_TOPICS", "value": T}])}}},
    {"kind": "CronJob", "metadata": {"name": "made-cron"}, "spec": {"jobTemplate": {"spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_MIRROR_TOPICS", "value": T}])}}}}},
    {"kind": "DaemonSet", "metadata": {"name": "made-daemon"}, "spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_RELAY_TOPICS", "value": T}])}}},
    {"kind": "Job", "metadata": {"name": "made-job"}, "spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_UPLINK_TOPICS", "value": T}])}}},
    {"kind": "ReplicaSet", "metadata": {"name": "made-replica"}, "spec": {"template": {"spec": made_pod(
        main=[{"name": "MADE_BRIDGE_TOPICS", "value": T}])}}},
    {"kind": "Pod", "metadata": {"name": "made-bare"}, "spec": made_pod(
        main=[{"name": "MADE_MIRROR_TOPICS", "value": T}])},
    {"kind": "ConfigMap", "metadata": {"name": "made-uplink-config"}, "data": {"a": T, "b": "none"}},
    {"kind": "ConfigMap", "metadata": {"name": "made-other"}, "data": {"a": T}},
]
m_read, m_byref, m_envfrom, m_other = sweep(MADE)
m_named = [place for _, place, text, _ in m_read if T in text]
INIT = "MADE_BRIDGE_TOPICS of made-init"
ok(INIT in m_named, "B self-check: the sweep names the topic in a made init container's env")
ok([p for p in m_named if p != INIT] == ["MADE_UPLINK_TOPICS of made-main", "configmap made-uplink-config/a"],
   "B self-check: it names the made container's entry and the made config, and nothing outside the swept names")
ok(m_byref == ["MADE_RELAY_TOPICS of made-init"] and m_envfrom == 1
   and not any("MADE_RELAY_TOPICS" in place for _, place, _, _ in m_read),
   "B self-check: a value by reference and an envFrom source are counted as left out, not as read (%d and %d)"
   % (len(m_byref), m_envfrom))
ok(m_other == {"StatefulSet": 1, "CronJob": 1, "DaemonSet": 1, "Job": 1, "ReplicaSet": 1, "Pod": 1},
   "B self-check: an env entry in each other kind that carries a pod is counted as not swept (%s)"
   % ", ".join("%s %d" % kv for kv in sorted(m_other.items())))

# Then the render.
read, byref, envfrom, other = sweep(docs)
checked, sib_seen = [], []
for label, place, text, owner in read:
    checked.append(label)
    ok(T not in text, "B %s lacks %s" % (place, T))
    if label.startswith("configmap ") and "uplink" in owner and SIB in text:
        sib_seen.append(owner)
n_env = sum(1 for c in checked if c.startswith("env "))
print("B checked %d lists and configs, kinds: %s" % (len(checked), "; ".join(sorted(set(checked)))))
print("B left out, not read: %d env entries with a swept word whose value is taken by reference%s; "
      "%d envFrom source(s) of Deployments; %d env entries with a swept word in kinds not swept%s"
      % (len(byref), (" (" + "; ".join(byref) + ")") if byref else "", envfrom, sum(other.values()),
         (" (" + ", ".join("%s %d" % kv for kv in sorted(other.items())) + ")") if other else ""))
ok(not byref and not other,
   "B no env entry with a swept word sits where the sweep cannot read it (by reference %d, other kinds %d)"
   % (len(byref), sum(other.values())))
ok(n_env >= ENV_FLOOR and len(checked) - n_env >= CONFIG_FLOOR,
   "B the sweep read %d written env entries and %d config entries, at or above its floors of %d and %d"
   % (n_env, len(checked) - n_env, ENV_FLOOR, CONFIG_FLOOR))
ok(any("BRIDGE_TOPICS" in c for c in checked) and any("uplink" in c for c in checked),
   "B the checked set includes BRIDGE_TOPICS envs and tier uplink configs")
ok(len(sib_seen) > 0, "B control: %s is found in %d tier uplink config(s)" % (SIB, len(sib_seen)))

# C. no writer or reader is declared yet
ann_hits, cfg_hits, anns, cfgs = [], [], 0, 0
for d in docs:
    a = (d["metadata"].get("annotations") or {})
    for k in ("openddil.io/produces-topics", "openddil.io/consumer-groups"):
        if k in a:
            anns += 1
            if T in a[k] or "withheld-tally" in a[k]:
                ann_hits.append(d["metadata"]["name"] + " " + k)
    if d["kind"] == "ConfigMap" and "projector-config" in d["metadata"]["name"]:
        for k, v in (d.get("data") or {}).items():
            cfgs += 1
            if T in str(v):
                cfg_hits.append(d["metadata"]["name"])
ok(anns > 0 and not ann_hits, "C none of %d produces/consumer-groups annotations names %s %s" % (anns, T, ann_hits or ""))
ok(cfgs > 0 and not cfg_hits, "C none of %d projector configs maps %s %s" % (cfgs, T, cfg_hits or ""))
sys.exit(fail)
PYEOF

# The checker's lines (not the render) are held in a variable, with both exit
# statuses on a last line of their own, so that a missing render is named
# before anything the checker said about it.
out="$(helm template t "$CHART" -f "$TMP/values.yaml" 2> "$TMP/err" | "$PY" "$TMP/check.py"
       echo "exits ${PIPESTATUS[0]} ${PIPESTATUS[1]}")"
last="${out##*$'\n'}"
case "$last" in "exits "*) ;; *) echo "FAIL the test lost its own exit line"; exit 1;; esac
read -r _ hrc rc <<<"$last"
if [ "$out" = "$last" ]; then lines=""; else lines="${out%$'\n'*}"; fi
if [ "$hrc" != 0 ]; then echo "FAIL render failed (helm ended $hrc):"; head -5 "$TMP/err"; exit 1; fi
if [ "$rc" = 3 ]; then echo "FAIL the render is empty"; exit 1; fi
[ -z "$lines" ] || printf '%s\n' "$lines"
[ "$rc" -eq 0 ] && echo "PASS test_region_withheld_tally_render" || echo "FAILED test_region_withheld_tally_render"
exit "$rc"
