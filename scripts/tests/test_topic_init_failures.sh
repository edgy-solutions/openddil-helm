#!/usr/bin/env bash
# ===========================================================================
# test_topic_init_failures.sh -- offline proof that the hub topic-init Job no
# longer hides a failure: a failed create (topic missing afterwards), a failed
# alter and a failed listing each print a TOPIC_INIT_FAILED marker, the loop
# still visits every topic, and the Job exits 1 with TOPIC_INIT_FAILURES <n>.
#
# The stub kafkactl copies what kafkactl v5.22.0 did against a one-node
# Redpanda (measured, not read from comments):
#   create topic, topic exists   exit 1  "failed to create topic: kafka server: Topic with this name already exists - ..."
#   describe topic, no topic     exit 1  "topic 'X' does not exist"
#   alter topic, unknown key     exit 1  "Could not alter topic config 'X': kafka server: Configuration is invalid: ..."
#   unreachable broker           exit 1  "failed to create cluster admin: kafka: client has run out of available brokers ..."
#   get topics                   exit 0  header "TOPIC PARTITIONS REPLICATION FACTOR", then one row per topic
# The tier Jobs are covered too: the scripts of t-topic-init-edge-01 and
# t-topic-init-region-east run the same cases against their own broker.
# Only the Job scripts (hub, edge-01, region-east) are written to disk:
# `helm template` is piped through a filter that keeps those scripts (a render
# holds Secrets), never the render itself.
# No cluster, no broker.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="${KEEP_TMP:-$(mktemp -d)}"; [ -n "${KEEP_TMP:-}" ] || trap 'rm -rf "$TMP"' EXIT
FAIL=0; RUNS=0
mkdir -p "$TMP/bin"

# The hub script comes from the default render, as before; the tier scripts
# from a tier-node render (the region Job renders only there, and the hub
# script of that render is a different script).
extract_py='
import sys, yaml
out = sys.argv[1]
want = dict(a.split("=", 1) for a in sys.argv[2:])
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Job" and d["metadata"]["name"] in want:
        c = d["spec"]["template"]["spec"]["containers"][0]
        open(out + "/" + want.pop(d["metadata"]["name"]), "w", encoding="utf-8", newline="\n").write("\n".join(c["command"][2:]) + "\n")
if want:
    sys.exit("Job missing from the render: " + ", ".join(sorted(want)))
'
helm template t "$CHART" 2>/dev/null | "$PY" -c "$extract_py" "$TMP" t-topic-init=hub.sh \
  || { echo "FAIL: could not extract the hub topic-init script"; exit 1; }
helm template t "$CHART" --set tierNode.enabled=true 2>/dev/null \
  | "$PY" -c "$extract_py" "$TMP" t-topic-init-edge-01=edge.sh t-topic-init-region-east=region.sh \
  || { echo "FAIL: could not extract the tier topic-init Job scripts (edge-01, region-east)"; exit 1; }

NTOPICS=$(grep -oE '"[a-z0-9-]+\|-p [0-9]+ ' "$TMP/hub.sh" | wc -l)
count_topics() { grep -oE '"[a-z0-9-]+\|-p [0-9]+ ' "$1" | wc -l; }
NEDGE=$(count_topics "$TMP/edge.sh"); NREGION=$(count_topics "$TMP/region.sh")
[ "$NEDGE" -gt 5 ] && [ "$NREGION" -gt 5 ] || { echo "FAIL: too few topic specs: edge $NEDGE, region $NREGION"; exit 1; }
EDGE_BROKER=$(sed -n 's/^echo "Waiting for \(.*\) (Kafka API)\.\.\."$/\1/p' "$TMP/edge.sh")
REGION_BROKER=$(sed -n 's/^echo "Waiting for \(.*\) (Kafka API)\.\.\."$/\1/p' "$TMP/region.sh")
[ -n "$EDGE_BROKER" ] && [ -n "$REGION_BROKER" ] && [ "$EDGE_BROKER" != "$REGION_BROKER" ] || { echo "FAIL: tier broker addresses: '$EDGE_BROKER' '$REGION_BROKER'"; exit 1; }
for t in cm-items; do grep -q "\"$t|-p " "$TMP/edge.sh" && grep -q "\"$t|-p " "$TMP/region.sh" || { echo "FAIL: $t not in a tier script"; exit 1; }; done
grep -q '"region-east-fan-in|-p ' "$TMP/region.sh" && ! grep -q '"region-east-fan-in|-p ' "$TMP/edge.sh" || { echo "FAIL: region-east-fan-in not only in the region script"; exit 1; }
[ "$NTOPICS" -gt 5 ] || { echo "FAIL: found only $NTOPICS topic specs in the hub script"; exit 1; }

# Stub kafkactl. Topic-specific failures come from the environment:
#   STUB_CREATE_FAIL=<topic>      create exits 1 (the "already exists" text)
#   STUB_MISSING=<topic>          describe exits 1 for that topic
#   STUB_ALTER_FAIL=<topic>       alter exits 1
#   STUB_LIST_FAIL=1              `get topics` works once (the wait loop), then exits 1
# Every call is appended to $STUB_LOG.
cat > "$TMP/bin/kafkactl" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
t="${3:-}"
case "$1 $2" in
  "create topic")
    if [ "$t" = "${STUB_CREATE_FAIL:-}" ]; then
      echo "failed to create topic: kafka server: Topic with this name already exists - The topic has already been created"
      exit 1
    fi
    echo "topic created: $t" ;;
  "describe topic")
    if [ "$t" = "${STUB_MISSING:-}" ]; then echo "topic '$t' does not exist"; exit 1; fi
    echo "CONFIG VALUE" ;;
  "alter topic")
    if [ "$t" = "${STUB_ALTER_FAIL:-}" ]; then
      echo "Could not alter topic '$t' config: kafka server: Configuration is invalid: invalid topic property: no.such.key"
      exit 1
    fi
    echo "config has been altered" ;;
  "get topics")
    if [ -n "${STUB_LIST_FAIL:-}" ]; then
      n=$(cat "$STUB_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_COUNT"
      if [ "$n" -gt 1 ]; then
        echo "failed to create cluster admin: kafka: client has run out of available brokers to talk to: dial tcp: lookup nosuchhost: no such host"
        exit 1
      fi
    fi
    echo "TOPIC PARTITIONS REPLICATION FACTOR" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/kafkactl"

# run_case name want_rc want_failures(count of TOPIC_INIT_FAILED lines) [env assignments...]
# runs the hub script; run_script does the work for any script.
run_case() { local name="$1" wantrc="$2" wantn="$3"; shift 3; run_script "$TMP/hub.sh" "$NTOPICS" "$name" "$wantrc" "$wantn" "$@"; }

# run_script script topic_count name want_rc want_failures [env assignments...]
run_script() {
  local script="$1" ntopics="$2" name="$3" wantrc="$4" wantn="$5" out rc n creates; shift 5
  RUNS=$((RUNS + 1))
  rm -f "$TMP/count" "$TMP/calls.log"
  out=$(env PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/calls.log" STUB_COUNT="$TMP/count" "$@" sh -e "$script" 2>&1); rc=$?
  n=$(printf '%s\n' "$out" | grep -c '^TOPIC_INIT_FAILED ')
  creates=$(grep -c '^create topic ' "$TMP/calls.log")
  echo "--- $name: exit=$rc failed_lines=$n creates=$creates/$ntopics"
  printf '%s\n' "$out" | grep -E '^TOPIC_INIT_FAILED |^TOPIC_INIT_FAILURES |opics initialized' | awk 'NR<=3 || !/^TOPIC_INIT_FAILED/' | sed 's/^/    /'
  if [ "$rc" -ne "$wantrc" ]; then echo "FAIL: $name exited $rc, expected $wantrc"; FAIL=1; fi
  if [ "$n" -ne "$wantn" ]; then echo "FAIL: $name expected $wantn TOPIC_INIT_FAILED lines, got $n"; FAIL=1; fi
  if [ "$creates" -ne "$ntopics" ]; then echo "FAIL: $name visited $creates of $ntopics topics"; FAIL=1; fi
  if [ "$wantrc" -eq 0 ]; then
    printf '%s\n' "$out" | grep -qi 'topics initialized' || { echo "FAIL: $name has no 'topics initialized' line"; FAIL=1; }
    printf '%s\n' "$out" | grep -q '^TOPIC_INIT_FAILURES ' && { echo "FAIL: $name printed TOPIC_INIT_FAILURES"; FAIL=1; }
  else
    printf '%s\n' "$out" | grep -qE "^TOPIC_INIT_FAILURES $wantn broker=" || { echo "FAIL: $name has no 'TOPIC_INIT_FAILURES $wantn broker=' line"; FAIL=1; }
    printf '%s\n' "$out" | grep -qi 'topics initialized' && { echo "FAIL: $name printed a 'topics initialized' line"; FAIL=1; }
  fi
  LAST="$out"
}

# 1. create fails and the topic is missing afterwards: one failure (alter is
#    skipped for it), marker names topic, step and broker, kafkactl's output follows.
run_case create-fails-topic-missing 1 1 STUB_CREATE_FAIL=cm-items STUB_MISSING=cm-items
printf '%s\n' "$LAST" | grep -qE '^TOPIC_INIT_FAILED topic=cm-items step=create broker=\S+$' || { echo "FAIL: create marker line"; FAIL=1; }
printf '%s\n' "$LAST" | grep -A1 '^TOPIC_INIT_FAILED topic=cm-items step=create' | grep -q 'already exists' || { echo "FAIL: create marker not followed by kafkactl output"; FAIL=1; }

# 1b. the same in the HQ-only loop, after the first loop finished: the Job still fails.
run_case create-fails-hq-only-topic 1 1 STUB_CREATE_FAIL=egress-c2-status STUB_MISSING=egress-c2-status
printf '%s\n' "$LAST" | grep -q '^TOPIC_INIT_FAILED topic=egress-c2-status step=create ' || { echo "FAIL: HQ-only create marker line"; FAIL=1; }

# 2. create fails (topic exists) and the topic exists afterwards: fine.
run_case create-fails-topic-exists 0 0 STUB_CREATE_FAIL=cm-items

# 3. alter fails.
run_case alter-fails 1 1 STUB_ALTER_FAIL=cm-items
printf '%s\n' "$LAST" | grep -qE '^TOPIC_INIT_FAILED topic=cm-items step=alter broker=\S+$' || { echo "FAIL: alter marker line"; FAIL=1; }

# 4. the listing fails after the wait loop: one failure per topic.
run_case listing-fails 1 "$NTOPICS" STUB_LIST_FAIL=1
printf '%s\n' "$LAST" | grep -qE '^TOPIC_INIT_FAILED topic=cm-items step=list broker=\S+$' || { echo "FAIL: list marker line"; FAIL=1; }

# 5. all fine.
run_case all-fine 0 0

# 6. the tier Jobs: the same five cases on edge-01 and region-east. Each
#    marker names that tier's own broker, not the hub's.
tier_cases() {
  local tier="$1" script="$2" n="$3" broker="$4" t=cm-items
  run_script "$script" "$n" "$tier-create-fails-topic-missing" 1 1 STUB_CREATE_FAIL=$t STUB_MISSING=$t
  printf '%s\n' "$LAST" | grep -qxF "TOPIC_INIT_FAILED topic=$t step=create broker=$broker" || { echo "FAIL: $tier create marker line (broker $broker)"; FAIL=1; }
  printf '%s\n' "$LAST" | grep -qxF "TOPIC_INIT_FAILURES 1 broker=$broker" || { echo "FAIL: $tier failures line (broker $broker)"; FAIL=1; }
  run_script "$script" "$n" "$tier-create-fails-topic-exists" 0 0 STUB_CREATE_FAIL=$t
  run_script "$script" "$n" "$tier-alter-fails" 1 1 STUB_ALTER_FAIL=$t
  printf '%s\n' "$LAST" | grep -qxF "TOPIC_INIT_FAILED topic=$t step=alter broker=$broker" || { echo "FAIL: $tier alter marker line"; FAIL=1; }
  run_script "$script" "$n" "$tier-listing-fails" 1 "$n" STUB_LIST_FAIL=1
  printf '%s\n' "$LAST" | grep -qxF "TOPIC_INIT_FAILED topic=$t step=list broker=$broker" || { echo "FAIL: $tier list marker line"; FAIL=1; }
  run_script "$script" "$n" "$tier-all-fine" 0 0
}
tier_cases edge "$TMP/edge.sh" "$NEDGE" "$EDGE_BROKER"
tier_cases region "$TMP/region.sh" "$NREGION" "$REGION_BROKER"

# 7. a topic only the region script creates (the fan-in): create fails, missing.
run_script "$TMP/region.sh" "$NREGION" region-create-fails-fan-in-missing 1 1 STUB_CREATE_FAIL=region-east-fan-in STUB_MISSING=region-east-fan-in
printf '%s\n' "$LAST" | grep -qxF "TOPIC_INIT_FAILED topic=region-east-fan-in step=create broker=$REGION_BROKER" || { echo "FAIL: fan-in create marker line"; FAIL=1; }

# Vacuity floor: a harness that ran no case proves nothing (6 hub + 2 x 5 tier + 1 fan-in).
[ "$RUNS" -eq 17 ] || { echo "FAIL: ran $RUNS of 17 cases"; FAIL=1; }
if [ "$FAIL" -eq 0 ]; then echo "topic-init failures: PASS"; else echo "topic-init failures: FAIL"; fi
exit "$FAIL"
