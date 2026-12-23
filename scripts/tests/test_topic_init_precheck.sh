#!/usr/bin/env bash
# ===========================================================================
# test_topic_init_precheck.sh -- offline proof of scripts/topic-init-precheck.sh
# against a recording stub kafkactl: each output line, each exit code, and the
# read-only proof (the stub's record holds only `get` and `describe` calls).
# Control: a copy of the script that issues one `alter` makes the proof fail,
# and a copy that asks the call builder for `alter` is refused with exit 4.
# The hub Job script is the only thing written to disk from `helm template`
# (piped through a filter; a render holds Secrets). No broker, no port.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
PRECHECK="${PRECHECK:-$HERE/../topic-init-precheck.sh}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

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
SPEC_RE='"[a-z0-9._-]+\|-p [0-9]+ [^"]*"'
NTOPICS=$(grep -oE "$SPEC_RE" "$TMP/hub.sh" | wc -l)
[ "$NTOPICS" -gt 5 ] || { echo "FAIL: found only $NTOPICS topic specs"; exit 1; }
T1=cm-items          # a topic in the spec list, used for the single-topic cases
grep -q "\"$T1|-p " "$TMP/hub.sh" || { echo "FAIL: $T1 not in the hub script"; exit 1; }

# A copy of the hub script with one unknown config key on one topic.
sed "s/\"$T1|-p /\"$T1|-c no.such.key=1 -p /" "$TMP/hub.sh" > "$TMP/hub-badkey.sh"
grep -q -- 'no.such.key' "$TMP/hub-badkey.sh" || { echo "FAIL: could not build the bad-key copy"; exit 1; }
# the spec regex needs "-p" right after "|": put the key after the -p part instead
sed "s/\"$T1|\(-p [0-9]* -r [0-9]*\)/\"$T1|\1 -c no.such.key=1/" "$TMP/hub.sh" > "$TMP/hub-badkey.sh"
grep -qE "\"$T1\|-p [0-9]+ -r [0-9]+ -c no.such.key=1" "$TMP/hub-badkey.sh" || { echo "FAIL: could not build the bad-key copy"; exit 1; }
printf 'echo no specs here\n' > "$TMP/empty.sh"

# Stub kafkactl; every call is recorded in $STUB_LOG.
#   STUB_DOWN=1            every call exits 1 with a connection error
#   STUB_EXISTING=all|none|"t1 t2"   topics that exist (default all)
#   STUB_DIFF=topic:key    that live value differs from the spec
#   STUB_SPECS=<file>      the script the live values are taken from
cat > "$TMP/bin/kafkactl" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
cat > /dev/null   # a client that reads stdin, as a container wrapper with -i does
if [ -n "${STUB_DOWN:-}" ]; then
  echo "failed to create cluster admin: kafka: client has run out of available brokers"; exit 1
fi
case "$1 $2" in
  "get topics") echo "TOPIC PARTITIONS REPLICATION FACTOR" ;;
  "describe topic")
    t="$3"
    case "${STUB_EXISTING:-all}" in
      all) ;;
      none) echo "topic '$t' does not exist"; exit 1 ;;
      *) case " $STUB_EXISTING " in *" $t "*) ;; *) echo "topic '$t' does not exist"; exit 1 ;; esac ;;
    esac
    echo "CONFIG VALUE"
    # the spec's own keys at the spec's values, then the keys the broker lists
    # for every topic at a default (the chart's keys are all among them)
    {
      grep -oE "\"$t\|-p [0-9]+ [^\"]*\"" "$STUB_SPECS" | head -1 | grep -oE -- '-c [^ "]+' | sed 's/^-c //' \
        | while IFS== read -r k v; do
            [ "$k" = no.such.key ] && continue
            [ "${STUB_DIFF:-}" = "$t:$k" ] && v="changed"
            echo "$k $v"
          done
      for k in cleanup.policy compression.type max.message.bytes min.cleanable.dirty.ratio retention.bytes retention.ms segment.ms flush.ms write.caching; do echo "$k default"; done
    } | awk '!seen[$1]++'
    echo
    echo "PARTITION OLDEST_OFFSET"; echo "0 0" ;;
  *) echo "stub: unexpected call $*" >&2; exit 9 ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/kafkactl"

FAIL=0; RUNS=0; CALLS=0; VIOLATIONS=0
LAST=""; RC=0
# run name script [env assignments...]  -> sets LAST (output), RC
run() {
  local name="$1" script="$2"; shift 2
  RUNS=$((RUNS + 1))
  : > "$TMP/calls.log"
  LAST=$(env PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/calls.log" STUB_SPECS="$TMP/hub.sh" "$@" \
    KAFKACTL="$TMP/bin/kafkactl" bash "${PRECHECK_UNDER_TEST:-$PRECHECK}" brk.example:9093 "$script" 2>&1 < /dev/null); RC=$?
  # the read-only proof, per case: only get and describe appear in the record
  CALLS=$((CALLS + $(wc -l < "$TMP/calls.log")))
  VIOLATIONS=$((VIOLATIONS + $(grep -cvE '^(get|describe) ' "$TMP/calls.log")))
  echo "--- $name: exit=$RC calls=$(wc -l < "$TMP/calls.log")"
  [ -z "${DEBUG:-}" ] || printf '%s\n' "$LAST" | head -8 | sed 's/^/    /'
}
expect_rc() { [ "$RC" -eq "$1" ] || { echo "FAIL: exit $RC, expected $1"; FAIL=1; }; }
expect_line() { printf '%s\n' "$LAST" | grep -qxF -- "$1" || { echo "FAIL: missing line: $1"; FAIL=1; }; }
expect_none() { ! printf '%s\n' "$LAST" | grep -q -- "$1" || { echo "FAIL: unexpected line matching: $1"; FAIL=1; }; }
B=brk.example:9093

spec_names() { grep -oE "$SPEC_RE" "$TMP/hub.sh" | sed 's/^"//; s/|.*//'; }

suite() {
  # 1. everything exists at the wanted values
  run all-present "$TMP/hub.sh" STUB_EXISTING=all
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS broker=$B"
  expect_none '^PRECHECK_WOULD\|^PRECHECK_NOT'
  # 2. one topic missing: its create is not checked
  run one-missing "$TMP/hub.sh" STUB_EXISTING="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  expect_rc 3; expect_line "PRECHECK_NOT_CHECKED topic=$T1 step=create reason=broker_does_not_validate"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=0 topics=$NTOPICS broker=$B"
  # 3. a wanted key the broker does not list: would fail
  run unknown-key-present "$TMP/hub-badkey.sh" STUB_EXISTING=all
  expect_rc 1; expect_line "PRECHECK_WOULD_FAIL topic=$T1 step=alter reason=unknown_key key=no.such.key"
  expect_line "PRECHECK_RESULT would_fail=1 not_checked=0 would_change=0 topics=$NTOPICS broker=$B"
  # 3b. the same key on a missing topic is checked against another topic's list
  run unknown-key-missing-topic "$TMP/hub-badkey.sh" STUB_EXISTING="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  expect_rc 1; expect_line "PRECHECK_WOULD_FAIL topic=$T1 step=alter reason=unknown_key key=no.such.key"
  expect_line "PRECHECK_NOT_CHECKED topic=$T1 step=create reason=broker_does_not_validate"
  # 3c. nothing exists: keys cannot be checked
  run none-present "$TMP/hub-badkey.sh" STUB_EXISTING=none
  expect_rc 3; expect_none '^PRECHECK_WOULD_FAIL'
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=$NTOPICS would_change=0 topics=$NTOPICS broker=$B"
  # 4. a live value differs: reported, counted as not checked
  run value-differs "$TMP/hub.sh" STUB_EXISTING=all STUB_DIFF="$T1:retention.ms"
  expect_rc 3; expect_line "PRECHECK_WOULD_CHANGE topic=$T1 key=retention.ms live=changed wanted=-1"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=1 topics=$NTOPICS broker=$B"
  # 5. the broker does not answer
  run broker-down "$TMP/hub.sh" STUB_DOWN=1
  expect_rc 2; expect_line "PRECHECK_BROKER_UNREACHABLE broker=$B"
  expect_none '^PRECHECK_WOULD_FAIL\|^PRECHECK_RESULT'
  # 6. no spec in the file; and a wrong argument count
  run no-spec "$TMP/empty.sh"
  expect_rc 2
  RUNS=$((RUNS + 1)); bash "${PRECHECK_UNDER_TEST:-$PRECHECK}" onlyone >/dev/null 2>&1; RC=$?; echo "--- one-argument: exit=$RC"; expect_rc 2
}

suite
echo "read-only proof: calls=$CALLS non-read=$VIOLATIONS runs=$RUNS"
[ "$VIOLATIONS" -eq 0 ] || { echo "FAIL: $VIOLATIONS call(s) other than get/describe"; FAIL=1; }
[ "$CALLS" -gt 100 ] || { echo "FAIL: only $CALLS calls recorded; the proof would be vacuous"; FAIL=1; }
[ "$RUNS" -eq 9 ] || { echo "FAIL: ran $RUNS of 9 cases"; FAIL=1; }

# Control 1: a copy that issues one alter (bypassing the call builder) must make the proof fail.
awk '{print} /^if ! kc get topics/ && !d {getline; print; getline; print; getline; print; print "BROKERS=\"$BROKER\" \"${KAFKACTL:-kafkactl}\" alter topic probe -c a=b >/dev/null 2>&1"; d=1}' "$PRECHECK" > "$TMP/control-alter.sh"
grep -q 'alter topic probe' "$TMP/control-alter.sh" || { echo "FAIL: control copy not built"; FAIL=1; }
c_calls=0; c_viol=0
SAVE_V=$VIOLATIONS; SAVE_C=$CALLS; VIOLATIONS=0; CALLS=0
PRECHECK_UNDER_TEST="$TMP/control-alter.sh"; suite >/dev/null 2>&1
c_viol=$VIOLATIONS; c_calls=$CALLS; unset PRECHECK_UNDER_TEST
VIOLATIONS=$SAVE_V; CALLS=$SAVE_C; FAIL_C=$FAIL
echo "control (copy issuing one alter): calls=$c_calls non-read=$c_viol"
[ "$c_viol" -gt 0 ] || { echo "FAIL: the control did not trip the proof"; FAIL=1; }
FAIL=$FAIL_C; [ "$c_viol" -gt 0 ] || FAIL=1

# Control 2: a copy whose call builder is asked for alter refuses it (exit 4, no call recorded).
sed 's/^specs=\$(grep/kc alter topic probe -c a=b\nspecs=$(grep/' "$PRECHECK" > "$TMP/control-guard.sh"
: > "$TMP/calls.log"
env PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/calls.log" STUB_SPECS="$TMP/hub.sh" KAFKACTL="$TMP/bin/kafkactl" bash "$TMP/control-guard.sh" $B "$TMP/hub.sh" >/dev/null 2>"$TMP/guard.err"; g=$?
echo "control (builder asked for alter): exit=$g recorded=$(wc -l < "$TMP/calls.log")"
[ "$g" -eq 4 ] && [ ! -s "$TMP/calls.log" ] && grep -q 'a write verb was asked for' "$TMP/guard.err" || { echo "FAIL: the guard did not refuse alter"; FAIL=1; }

if [ "$FAIL" -eq 0 ]; then echo "topic-init precheck: PASS"; else echo "topic-init precheck: FAIL"; fi
exit "$FAIL"
