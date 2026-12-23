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
#      Only a value written in the env entry is read: a value taken from a
#      ConfigMap or Secret key by reference is not. A topic list in a
#      StatefulSet's or a Job's env, or in a ConfigMap named otherwise, is
#      not swept.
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

def envof(d):
    """(name, value) of every env entry of a Deployment's containers and init
    containers. A list, not a map: one name in two containers is two entries."""
    out = []
    spec = d["spec"]["template"]["spec"]
    for c in (spec.get("initContainers") or []) + (spec.get("containers") or []):
        for e in c.get("env") or []:
            out.append((e["name"], e.get("value")))
    return out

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
checked, sib_seen = [], []
for d in docs:
    n = d["metadata"]["name"]
    if d["kind"] == "Deployment":
        for k, v in envof(d):
            if re.search(r"TOPICS|UPLINK|BRIDGE|RELAY|MIRROR", k):
                checked.append("env " + k)
                ok(T not in str(v), "B %s of %s lacks %s" % (k, n, T))
    if d["kind"] == "ConfigMap" and re.search(r"bridge|connect|relay|uplink|mirror", n):
        for k, v in (d.get("data") or {}).items():
            checked.append("configmap " + re.sub(r"(edge|region)-[a-z0-9-]+", "*", n))
            ok(T not in str(v), "B configmap %s/%s lacks %s" % (n, k, T))
            if "uplink" in n and SIB in str(v):
                sib_seen.append(n)
print("B checked %d lists and configs, kinds: %s" % (len(checked), "; ".join(sorted(set(checked)))))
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
