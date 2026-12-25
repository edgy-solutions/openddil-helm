#!/usr/bin/env bash
# test_report_topic_readers_render.sh -- who writes and who reads the report topic (cm-events),
# and whether the two texts that describe it still say so.
#
# The declared-idle entry for cm-events states a limit: the hub's intake writes the topic on the
# hub broker, and the hub's cm bootstrap is handed only the brokers of the edges that have no tier
# node, so nothing in the chart reads it there. The backfill template's header states what that
# means for a fault filed at the hub for such an edge's asset: the gateway refuses it, since the
# edge owns the asset. The refusal is the gateway's own rule and is tested with the gateway; this
# test pins the rendered facts behind the idle entry's statement, and both texts. If a render
# check here fails because the chart now gives the topic a reader, both texts are out of date:
# change them with the chart.
#
# Every render is held in memory: helm's output goes straight into a Python lister that prints
# one line per fact and nothing else, so no render and no Secret is written anywhere. helm's own
# exit status is read at every render.
#
#   M  mixed set (one edge with a tier node, one attached to the hub, reports on):
#      the hub's cm bootstrap is handed exactly the attached edge's broker, and no subscription
#      override; the hub's intake is rendered, marked as writing hq/cm-events, and is where the
#      hub's gateway sends reports; the attached edge gets no intake; the region gets an intake
#      and a bootstrap told it does not ingest directly
#   A  every edge with a tier node: the hub's cm bootstrap is handed no broker at all
#   D  default values: no intake is rendered
#   T  the header and the idle entry's reason each name the limit; the feed check's own reader
#      of the idle file agrees with a YAML load on every entry's status and scope
#
# Usage: bash scripts/tests/test_report_topic_readers_render.sh   (needs helm, and python3 with PyYAML)
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
SCRIPTS="${SCRIPTS:-$HERE/..}"

PY=""
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP"' EXIT
fail=0

# One line per fact:
#   INTAKE <name> <produces-topics>      a Deployment whose name holds cm-intake
#   ENV <kind>/<name> <env name>=<value> the four env names this test reads
LISTER='
import sys, yaml
WANT = ("CM_EDGE_CLUSTERS", "CM_SUBSCRIPTIONS", "TIER_DIRECT_INGEST", "OPENDDIL_CM_INTAKE_URL")
for d in yaml.safe_load_all(sys.stdin):
    if not isinstance(d, dict):
        continue
    kind = d.get("kind"); meta = d.get("metadata") or {}; name = meta.get("name") or ""
    if kind == "Deployment" and "cm-intake" in name:
        print("INTAKE %s %s" % (name, (meta.get("annotations") or {}).get("openddil.io/produces-topics", "-")))
    if kind in ("Job", "Deployment"):
        pod = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
        for c in pod.get("containers") or []:
            for e in c.get("env") or []:
                if e.get("name") in WANT:
                    print("ENV %s/%s %s=%s" % (kind, name, e.get("name"), e.get("value")))
'

cat > "$TMP/mixed.yaml" <<'YAML'
tierNode:
  enabled: true
  tiers: [edge-01, region-east]
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
  - id: edge-09
    region: hq
    attachment: hq
    udpPort: 62049
releasability:
  enabled: true
cmReports:
  enabled: true
YAML

cat > "$TMP/all-tiers.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
cmReports:
  enabled: true
YAML

# facts <label> <helm flags...>: sets FACTS to the lister's lines, and returns helm's status.
facts() {
  local label=$1 out; shift
  out="$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$LISTER"; echo "@${PIPESTATUS[0]} ${PIPESTATUS[1]}")"
  FACTS="${out%@*}" FACTS="${FACTS%$'\n'}"
  local st="${out##*@}"
  if [ "$st" != "0 0" ]; then
    echo "FAIL $label: helm template and the lister exited $st ($(grep -m1 . "$TMP/err"))"
    fail=1; return 1
  fi
}

# has <label> <exact line>: the line is one of FACTS.
has() {
  if printf '%s\n' "$FACTS" | grep -qxF -- "$2"; then echo "PASS $1"
  else echo "FAIL $1: no line '$2'"; fail=1; fi
}

# none <label> <pattern>: no line of FACTS matches the pattern.
none() {
  local hit
  hit="$(printf '%s\n' "$FACTS" | grep -E -m1 -- "$2")"
  if [ -z "$hit" ]; then echo "PASS $1"
  else echo "FAIL $1: found '$hit'"; fail=1; fi
}

if facts "M mixed set" -f "$TMP/mixed.yaml"; then
  has  "M1 the hub's cm bootstrap is handed the attached edge's broker and nothing else" \
       "ENV Job/t-cm-service-bootstrap CM_EDGE_CLUSTERS=edge-09=t-redpanda-edge-09:9092"
  none "M2 the hub's cm bootstrap carries no subscription override" \
       "^ENV Job/t-cm-service-bootstrap CM_SUBSCRIPTIONS="
  has  "M3 the hub's intake is marked as writing the hub broker's report topic" \
       "INTAKE t-cm-intake hq/cm-events"
  has  "M4 the hub's gateway sends reports to the hub's intake" \
       "ENV Deployment/t-pep OPENDDIL_CM_INTAKE_URL=http://t-cm-intake:4197/cm-events"
  none "M5 the attached edge gets no intake of its own" "^INTAKE .*edge-09"
  has  "M6 the managed edge's intake writes its own broker's report topic" \
       "INTAKE t-tier-cm-intake-edge-01 edge-01/cm-events"
  has  "M7 the managed edge's bootstrap is told it ingests directly" \
       "ENV Job/t-tier-restate-bootstrap-edge-01 TIER_DIRECT_INGEST=true"
  has  "M8 the region gets an intake" \
       "INTAKE t-tier-cm-intake-region-east region-east/cm-events"
  has  "M9 the region's bootstrap is told it does not ingest directly" \
       "ENV Job/t-tier-restate-bootstrap-region-east TIER_DIRECT_INGEST=false"
fi

if facts "A every edge with a tier node" -f "$TMP/all-tiers.yaml"; then
  has  "A1 with no attached edge the hub's cm bootstrap is handed no broker" \
       "ENV Job/t-cm-service-bootstrap CM_EDGE_CLUSTERS="
  has  "A2 the hub's intake is still rendered" "INTAKE t-cm-intake hq/cm-events"
fi

if facts "D default values"; then
  none "D1 with reports off no intake is rendered" "^INTAKE "
  n="$(printf '%s\n' "$FACTS" | grep -c '^ENV Job/t-cm-service-bootstrap CM_EDGE_CLUSTERS=.')"
  if [ "$n" = 1 ]; then echo "PASS D2 the default render has the hub's cm bootstrap, with brokers"
  else echo "FAIL D2: $n hub cm bootstrap lines with brokers, want 1"; fail=1; fi
fi

# The two texts, and the feed check's reader against a YAML load. Prints PASS/FAIL lines itself.
"$PY" - "$CHART/templates/hook-failure-episodes-backfill.yaml" "$SCRIPTS" <<'PYEOF'
import pathlib, sys, yaml
template, scripts = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
bad = 0
def check(label, ok, why=""):
    global bad
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not why else ": " + why))
    bad += 0 if ok else 1

# The header is the comment that ends before the first define; compare with runs of
# whitespace folded, so a rewrap does not fail the check.
header = " ".join(template.read_text(encoding="utf-8").split("{{- define", 1)[0].split())
for i, phrase in enumerate((
        "every edge that has no tier node",
        "reaches no cm object, so no episode exists for the backfill to find",
        "the hub's gateway refuses the filing, since the edge owns the asset"), 1):
    check("T%d the backfill header says '%s'" % (i, phrase), phrase in header)

idle = scripts / "declared-idle-topics.yaml"
doc = yaml.safe_load(idle.read_text(encoding="utf-8"))
entry = (doc.get("topics") or {}).get("cm-events") or {}
reason = " ".join(str(entry.get("reason", "")).split())
check("T4 the idle entry for the report topic applies at every tier", "tiers" not in entry)
for i, phrase in enumerate((
        "the hub's intake writes the topic and nothing in the chart reads it",
        "never on the hub broker",
        "a tier without direct ingest"), 5):
    check("T%d the idle entry's reason says '%s'" % (i, phrase), phrase in reason)
revisit = " ".join(str(entry.get("revisit", "")).split())
check("T9 the idle entry's revisit text says the hub reads an attached edge's broker, where nothing writes the topic",
      "subscribes to this topic on that edge's broker, and nothing in the chart writes it there" in revisit
      and "only ever consumed where it is ingested" not in revisit)

sys.path.insert(0, str(scripts))
import check_tier_feed as ctf
ctf.IDLE_DECL = idle
read = ctf.load_idle_declarations()
want = {}
for name, e in (doc.get("topics") or {}).items():
    if e.get("status") in ("declared", "held", "investigate"):
        want[name] = (e["status"], e.get("tiers"), e.get("idle_unless_profiled") is True)
got = {k: (v.get("status"), v.get("tiers"), v.get("idle_unless_profiled", False) is True)
       for k, v in read.items()}
diff = sorted(k for k in set(want) | set(got) if want.get(k) != got.get(k))
check("T8 the feed check reads every idle entry as a YAML load does (%d entries)" % len(want),
      not diff and len(want) >= 5, "differs for " + ", ".join(diff[:5]))
sys.exit(1 if bad else 0)
PYEOF
[ $? = 0 ] || fail=1

if [ "$fail" = 0 ]; then echo "ALL PASS"; else echo "SOME FAILED"; fi
exit "$fail"
