#!/usr/bin/env bash
# ===========================================================================
# test_asterix_ingest_render.sh -- the off-by-default asterixIngest workload.
#
# Renders are piped straight from `helm template` into a python reader (no
# render is saved). The only files written are small values files in a temp
# dir, removed on exit; they hold no Secret.
#   a. default: no *-asterix-ingest-* object, no ingress-asterix-raw anywhere.
#   b. enabled: one Deployment + one Service per edge, with the command,
#      topic, edge id, annotation and port; no multicast env; each edge's
#      topic-init script creates the topic, HQ's does not.
#   c. multicastGroup set: the env is present.
#   d. bad udpPort / multicastGroup: helm exits non-zero and names the key.
#   e. sensor-ingest Deployments are byte-identical default vs enabled, and
#      each render has at least one of them.
# A render that is empty, or from a helm run that exits non-zero, fails every
# case that reads it, with helm's error lines in the FAIL message.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "FAIL: helm not found"; exit 1; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

printf 'asterixIngest: {enabled: true}\n' > "$TMPD/on.yaml"
printf 'asterixIngest: {enabled: true, multicastGroup: 239.1.2.3}\n' > "$TMPD/mc.yaml"

rc=0
fail() { echo "FAIL $*"; rc=1; }
pass() { echo "PASS $*"; }

# Prints one summary line per check; "ok" when everything holds.
READ='
import sys, yaml
mode = sys.argv[1]
raw = sys.stdin.read()
docs = [d for d in yaml.safe_load_all(raw) if d]
if not docs:
    print("empty render")
    sys.exit()
objs = [(d["kind"], d["metadata"]["name"], d) for d in docs]
ai = [(k, n, d) for k, n, d in objs if "-asterix-ingest-" in n]
if mode == "off":
    print("ok" if not ai and "ingress-asterix-raw" not in raw else "asterix objects=%d topic-in-render=%s" % (len(ai), "ingress-asterix-raw" in raw))
    sys.exit()
mc = (mode == "mc")
edges = sorted(n[len("t-sensor-ingest-"):] for k, n, d in objs if k == "Deployment" and n.startswith("t-sensor-ingest-"))
errs = []
if len(edges) < 2:
    errs.append("expected several edges, got %r" % edges)
deps = {n: d for k, n, d in ai if k == "Deployment"}
svcs = {n for k, n, d in ai if k == "Service"}
if len(ai) != 2 * len(edges) or len(deps) != len(edges) or len(svcs) != len(edges):
    errs.append("object count %d for %d edges" % (len(ai), len(edges)))
for e in edges:
    n = "t-asterix-ingest-" + e
    d = deps.get(n)
    if d is None or n not in svcs:
        errs.append("missing Deployment/Service " + n)
        continue
    c = d["spec"]["template"]["spec"]["containers"][0]
    env = {x["name"]: x.get("value") for x in c["env"]}
    if c.get("command") != ["python", "asterix_ingestor.py"]:
        errs.append(e + " command %r" % c.get("command"))
    if env.get("KAFKA_TOPIC") != "ingress-asterix-raw":
        errs.append(e + " KAFKA_TOPIC %r" % env.get("KAFKA_TOPIC"))
    if env.get("OPENDDIL_EDGE_ID") != e:
        errs.append(e + " OPENDDIL_EDGE_ID %r" % env.get("OPENDDIL_EDGE_ID"))
    if d["metadata"]["annotations"].get("openddil.io/produces-topics") != e + "/ingress-asterix-raw":
        errs.append(e + " annotation %r" % d["metadata"]["annotations"].get("openddil.io/produces-topics"))
    if env.get("ASTERIX_UDP_PORT") != "8600":
        errs.append(e + " ASTERIX_UDP_PORT %r" % env.get("ASTERIX_UDP_PORT"))
    got = env.get("ASTERIX_MULTICAST_GROUP")
    if mc and got != "239.1.2.3":
        errs.append(e + " ASTERIX_MULTICAST_GROUP %r" % got)
    if not mc and "ASTERIX_MULTICAST_GROUP" in env:
        errs.append(e + " has ASTERIX_MULTICAST_GROUP though multicastGroup is empty")
if not mc:
    for e in edges:
        jobs = [d for k, n, d in objs if k == "Job" and n == "t-topic-init-" + e]
        txt = yaml.dump(jobs)
        if "ingress-asterix-raw|" not in txt:
            errs.append("topic-init for %s lacks the spec (%d jobs)" % (e, len(jobs)))
    hq = [d for k, n, d in objs if k == "Job" and n == "t-topic-init"]
    if not hq:
        errs.append("no HQ topic-init job found")
    elif "ingress-asterix-raw" in yaml.dump(hq):
        errs.append("HQ topic-init has the spec")
print("ok" if not errs else "; ".join(errs))
'

# helm_out <values file or ""> -- the render on stdout, held in memory by the
# caller and never written to disk. On a non-zero exit or an empty render it
# prints nothing and returns 1, leaving a one-line reason in $TMPD/why.
helm_out() {
  local out st
  if [ -n "$1" ]; then out="$(helm template t "$CHART" -f "$1" 2>"$TMPD/err")"
  else out="$(helm template t "$CHART" 2>"$TMPD/err")"; fi
  st=$?
  if [ $st -ne 0 ] || [ -z "$out" ]; then
    printf 'helm exit %s, %s bytes: %s' "$st" "${#out}" "$(tail -n 3 "$TMPD/err" | tr '\n' ' ')" > "$TMPD/why"
    return 1
  fi
  printf '%s\n' "$out"
}

render() { # <values file or ""> <mode>
  local out
  out="$(helm_out "$1")" || { cat "$TMPD/why"; return; }
  printf '%s\n' "$out" | "$PY" -c "$READ" "$2"
}

R="$(render "" off)"; [ "$R" = ok ] && pass "default: no asterix object, no topic" || fail "default: $R"
R="$(render "$TMPD/on.yaml" on)"; [ "$R" = ok ] && pass "enabled: Deployment+Service per edge, env, annotation, topic-init" || fail "enabled: $R"
R="$(render "$TMPD/mc.yaml" mc)"; [ "$R" = ok ] && pass "multicast: ASTERIX_MULTICAST_GROUP set" || fail "multicast: $R"

refuse() { # <label> <key> <set value>
  local err
  err="$(helm template t "$CHART" -f "$TMPD/on.yaml" --set "$2=$3" 2>&1 >/dev/null)"
  local st=$?
  if [ $st -ne 0 ] && printf '%s' "$err" | grep -q "$2"; then pass "refuse $1"; else fail "refuse $1 (exit $st): $(printf '%s' "$err" | tail -n 1)"; fi
}
refuse "udpPort 0" asterixIngest.udpPort 0
refuse "udpPort 70000" asterixIngest.udpPort 70000
refuse "udpPort == metricsPort" asterixIngest.udpPort 8081
refuse "multicastGroup 10.0.0.1" asterixIngest.multicastGroup 10.0.0.1
refuse "multicastGroup not-an-ip" asterixIngest.multicastGroup not-an-ip

# si_docs <values file or ""> -- the sensor-ingest Deployments of one render;
# returns 1 with a reason in $TMPD/why when the render failed or has none.
si_docs() {
  local out docs
  out="$(helm_out "$1")" || return 1
  docs="$(printf '%s\n' "$out" | "$PY" "$HERE/sensor_ingest_docs.py" 2>"$TMPD/err")"
  if [ $? -ne 0 ] || [ -z "$docs" ]; then
    printf 'no sensor-ingest Deployment: %s' "$(tail -n 1 "$TMPD/err")" > "$TMPD/why"
    return 1
  fi
  printf '%s' "$docs" | sha256sum
}
if ! D="$(si_docs "")"; then fail "sensor-ingest identity, default render: $(cat "$TMPD/why")"
elif ! E="$(si_docs "$TMPD/on.yaml")"; then fail "sensor-ingest identity, enabled render: $(cat "$TMPD/why")"
elif [ "$D" = "$E" ]; then pass "sensor-ingest Deployments present and identical default vs enabled"
else fail "sensor-ingest differs: $D vs $E"; fi

exit $rc
