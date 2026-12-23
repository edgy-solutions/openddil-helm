#!/usr/bin/env bash
# ===========================================================================
# test_topic_init_precheck.sh -- offline proof of scripts/topic-init-precheck.sh
# against a recording stub kafkactl: each output line, each exit code, and the
# read-only proof (the stub's record holds only `get` and `describe` calls).
# Control: a copy of the script that issues one `alter` makes the proof fail,
# and a copy that asks the call builder for `alter` is refused with exit 4,
# also where the call sits inside a command substitution.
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
T2=ingress-dlq
grep -q "\"$T2|-p " "$TMP/hub.sh" || { echo "FAIL: $T2 not in the hub script"; exit 1; }
# the key only one topic lists (the stub adds it for $T2) wanted by $T1; and a key nobody lists wanted by two topics
sed "s/\"$T1|\(-p [0-9]* -r [0-9]*\)/\"$T1|\1 -c x.extra.key=1/" "$TMP/hub.sh" > "$TMP/hub-extrakey.sh"
sed "s/\"$T1|\(-p [0-9]* -r [0-9]*\)/\"$T1|\1 -c no.such.key=1/; s/\"$T2|\(-p [0-9]* -r [0-9]*\)/\"$T2|\1 -c no.such.key=1/" "$TMP/hub.sh" > "$TMP/hub-badkey2.sh"
grep -q 'x.extra.key' "$TMP/hub-extrakey.sh" && [ "$(grep -o 'no.such.key' "$TMP/hub-badkey2.sh" | wc -l)" -eq 2 ] || { echo "FAIL: could not build the key copies"; exit 1; }

# Stub kafkactl; every call is recorded in $STUB_LOG.
#   STUB_DOWN=1            every call exits 1 with a connection error
#   STUB_EXISTING=all|none|"t1 t2"   topics that exist (default all)
#   STUB_DIFF=topic:key    that live value differs from the spec
#   STUB_SPECS=<file>      the script the live values are taken from
#   STUB_READ_EMPTY="t.."  the listing names these, describe exits 0 and prints nothing
#   STUB_READ_FAIL="t.."   the listing names these, describe exits 1 with $STUB_ERR on stderr
#   STUB_EXTRA=topic:key   that topic lists one more key than the others
#   STUB_LIST=empty|noheader   the listing exits 0 with no output, or with its rows and no header row
#   STUB_LIST=noticefirst|blankfirst|headerword|topicrowfirst
#   STUB_LIST=nameonly     each row holds the topic's name and nothing after it
#                          a notice line before the header; a blank line before it; a topic named
#                          TOPIC in a row after the header; no header and a first row for a topic
#                          named TOPIC
#   STUB_CR=1              every line of every answer, listing and describe, ends in a carriage return
#   STUB_READ_NOKEYS="t.."     the listing names these, describe exits 0 with a CONFIG header and no key under it
#   STUB_READ_NOCONFIG="t.."   the listing names these, describe exits 0 with partition rows and no CONFIG section
cat > "$TMP/bin/kafkactl" <<'STUB'
#!/bin/sh
if [ -n "${STUB_CR:-}" ]; then
  out=$(STUB_CR= "$0" "$@"); rc=$?
  [ -z "$out" ] || printf '%s\n' "$out" | sed 's/$/\r/'
  exit $rc
fi
echo "$*" >> "$STUB_LOG"
cat > /dev/null   # a client that reads stdin, as a container wrapper with -i does
if [ -n "${STUB_DOWN:-}" ]; then
  echo "failed to create cluster admin: kafka: client has run out of available brokers"; exit 1
fi
case "$1 $2" in
  "get topics")
    [ "${STUB_LIST:-}" != "empty" ] || exit 0
    {
      case "${STUB_LIST:-}" in
        noheader) ;;
        noticefirst) echo "a newer release of this client is available"; echo "TOPIC PARTITIONS REPLICATION FACTOR" ;;
        blankfirst) echo; echo "TOPIC PARTITIONS REPLICATION FACTOR" ;;
        headerword) echo "TOPIC PARTITIONS REPLICATION FACTOR"; echo "TOPIC 1 1" ;;
        topicrowfirst) echo "TOPIC 1 1" ;;
        *) echo "TOPIC PARTITIONS REPLICATION FACTOR" ;;
      esac
      case "${STUB_EXISTING:-all}" in
        all) grep -oE '"[a-z0-9._-]+\|-p [0-9]+ ' "$STUB_SPECS" | sed 's/^"//; s/|.*//' ;;
        none) ;;
        *) for n in $STUB_EXISTING; do echo "$n"; done ;;
      esac | awk -v form="${STUB_LIST:-}" '{ if (form == "nameonly") print $1; else print $1, 1, 1 }'
    } ;;
  "describe topic")
    t="$3"
    case "${STUB_EXISTING:-all}" in
      all) ;;
      none) echo "topic '$t' does not exist"; exit 1 ;;
      *) case " $STUB_EXISTING " in *" $t "*) ;; *) echo "topic '$t' does not exist"; exit 1 ;; esac ;;
    esac
    case " ${STUB_READ_EMPTY:-} " in *" $t "*) exit 0 ;; esac
    case " ${STUB_READ_FAIL:-} " in *" $t "*) echo "${STUB_ERR:-describe failed}" >&2; exit 1 ;; esac
    case " ${STUB_READ_NOCONFIG:-} " in *" $t "*) printf 'PARTITION OLDEST_OFFSET NEWEST_OFFSET\n0 0 0\n'; exit 0 ;; esac
    case " ${STUB_READ_NOKEYS:-} " in *" $t "*) printf 'CONFIG VALUE\n\nPARTITION OLDEST_OFFSET NEWEST_OFFSET\n0 0 0\n'; exit 0 ;; esac
    echo "CONFIG VALUE"
    [ "${STUB_EXTRA:-}" = "" ] || [ "${STUB_EXTRA%%:*}" != "$t" ] || echo "${STUB_EXTRA#*:} 1"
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
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  expect_none '^PRECHECK_WOULD\|^PRECHECK_NOT'
  # 2. one topic missing: its create is not checked
  run one-missing "$TMP/hub.sh" STUB_EXISTING="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  expect_rc 3; expect_line "PRECHECK_NOT_CHECKED topic=$T1 step=create reason=broker_does_not_validate"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=0 topics=$NTOPICS described=$((NTOPICS - 1)) read_failed=0 broker=$B"
  # 3. a wanted key the broker does not list: would fail
  run unknown-key-present "$TMP/hub-badkey.sh" STUB_EXISTING=all
  expect_rc 1; expect_line "PRECHECK_WOULD_FAIL topic=$T1 step=alter reason=unknown_key key=no.such.key"
  expect_line "PRECHECK_RESULT would_fail=1 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  # 3b. the same key on a missing topic is checked against another topic's list
  run unknown-key-missing-topic "$TMP/hub-badkey.sh" STUB_EXISTING="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  expect_rc 1; expect_line "PRECHECK_WOULD_FAIL topic=$T1 step=alter reason=unknown_key key=no.such.key"
  expect_line "PRECHECK_NOT_CHECKED topic=$T1 step=create reason=broker_does_not_validate"
  # 3c. nothing exists: keys cannot be checked
  run none-present "$TMP/hub-badkey.sh" STUB_EXISTING=none
  expect_rc 3; expect_none '^PRECHECK_WOULD_FAIL'
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=$NTOPICS would_change=0 topics=$NTOPICS described=0 read_failed=0 broker=$B"
  # 4. a live value differs: reported, counted as not checked
  run value-differs "$TMP/hub.sh" STUB_EXISTING=all STUB_DIFF="$T1:retention.ms"
  expect_rc 3; expect_line "PRECHECK_WOULD_CHANGE topic=$T1 key=retention.ms live=changed wanted=-1"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=1 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  # 5. the broker does not answer
  run broker-down "$TMP/hub.sh" STUB_DOWN=1
  expect_rc 2; expect_line "PRECHECK_BROKER_UNREACHABLE_OR_REFUSED broker=$B"
  expect_none '^PRECHECK_WOULD_FAIL\|^PRECHECK_RESULT'
  # A. the listing names a topic and its describe answers nothing: unread, not absent
  run read-empty "$TMP/hub.sh" STUB_EXISTING=all STUB_READ_EMPTY="$T1"
  expect_rc 5; expect_line "PRECHECK_READ_FAILED topic=$T1 step=describe reason=empty_answer detail=\"\""
  expect_none "step=create"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$((NTOPICS - 1)) read_failed=1 broker=$B"
  # B. describe exits 1 with a line on stderr; and a 300-character line holding a double quote
  run read-exit1 "$TMP/hub.sh" STUB_EXISTING=all STUB_READ_FAIL="$T1" STUB_ERR="not authorized: no access"
  expect_rc 5; expect_line "PRECHECK_READ_FAILED topic=$T1 step=describe reason=exit_1 detail=\"not authorized: no access\""
  long="a\"$(printf 'b%.0s' $(seq 298))"
  run read-long-detail "$TMP/hub.sh" STUB_EXISTING=all STUB_READ_FAIL="$T1" STUB_ERR="$long"
  expect_rc 5
  det=$(printf '%s\n' "$LAST" | sed -n 's/^PRECHECK_READ_FAILED .* detail="\(.*\)"$/\1/p')
  [ "${#det}" -eq 160 ] || { echo "FAIL: detail is ${#det} characters, expected 160"; FAIL=1; }
  case "$det" in *\"*) echo "FAIL: detail holds a double quote"; FAIL=1 ;; esac
  # C. a topic not in the listing: the create line, and no describe call for it
  run absent-no-describe "$TMP/hub.sh" STUB_EXISTING="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  expect_line "PRECHECK_NOT_CHECKED topic=$T1 step=create reason=broker_does_not_validate"
  ! grep -q "^describe topic $T1 " "$TMP/calls.log" || { echo "FAIL: a describe call for the absent topic $T1"; FAIL=1; }
  # D. the known keys are the union over the described topics
  run union-known-keys "$TMP/hub-extrakey.sh" STUB_EXISTING=all STUB_EXTRA="ingress-dlq:x.extra.key"
  expect_none "PRECHECK_WOULD_FAIL topic=$T1 .*key=x.extra.key"
  run union-unknown-both "$TMP/hub-badkey2.sh" STUB_EXISTING=all
  expect_rc 1
  [ "$(printf '%s\n' "$LAST" | grep -c 'PRECHECK_WOULD_FAIL .*key=no.such.key')" -eq 2 ] || { echo "FAIL: expected one would-fail per wanting topic"; FAIL=1; }
  # F. a mix of absent, read-failed and described topics
  mix_exist="$(spec_names | grep -vx "$T1" | tr '\n' ' ')"
  run mix "$TMP/hub.sh" STUB_EXISTING="$mix_exist" STUB_READ_FAIL="$T2"
  expect_rc 5
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=0 topics=$NTOPICS described=$((NTOPICS - 2)) read_failed=1 broker=$B"
  run mix-with-would-fail "$TMP/hub-badkey2.sh" STUB_EXISTING="$mix_exist" STUB_READ_FAIL="$T2"
  expect_rc 1
  printf '%s\n' "$LAST" | grep -q '^PRECHECK_RESULT would_fail=[1-9].* described='"$((NTOPICS - 2))"' read_failed=1 ' || { echo "FAIL: mixed result line"; FAIL=1; }
  # G. the listing exits 0 without its header row: not a listing, nothing is judged from it
  run listing-empty "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=empty
  expect_rc 5; expect_line "PRECHECK_LISTING_UNREAD broker=$B step=list reason=empty_answer"
  expect_none '^PRECHECK_NOT_CHECKED\|^PRECHECK_RESULT\|^PRECHECK_WOULD'
  [ "$(grep -c '^describe ' "$TMP/calls.log")" -eq 0 ] || { echo "FAIL: a describe call after an unread listing"; FAIL=1; }
  run listing-no-header "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=noheader
  expect_rc 5; expect_line "PRECHECK_LISTING_UNREAD broker=$B step=list reason=no_header"
  expect_none '^PRECHECK_NOT_CHECKED\|^PRECHECK_RESULT\|^PRECHECK_WOULD'
  # H. describe exits 0 with text and no CONFIG section: its own reason word
  run read-no-config-section "$TMP/hub.sh" STUB_EXISTING=all STUB_READ_NOCONFIG="$T1"
  expect_rc 5; expect_line "PRECHECK_READ_FAILED topic=$T1 step=describe reason=no_config_section detail=\"\""
  expect_none "step=create"
  run read-config-section-no-keys "$TMP/hub.sh" STUB_EXISTING=all STUB_READ_NOKEYS="$T1"
  expect_rc 5; expect_line "PRECHECK_READ_FAILED topic=$T1 step=describe reason=no_config_section detail=\"\""
  expect_none "step=create"
  # I. where the header may stand. A notice before it: not read (the safe side).
  # A blank line before it: read as usual.
  # Carriage returns at every line end of every answer, as a terminal wrapper
  # adds them: removed before reading. Without that, each live value carries
  # one and every key is reported as a change.
  # A row whose first word is TOPIC, after the header, does not stop the read.
  # It cannot show whether that row was kept as a name: spec names are lower
  # case, so no spec topic can be called TOPIC and the result is the same.
  run listing-notice-before-header "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=noticefirst
  expect_rc 5; expect_line "PRECHECK_LISTING_UNREAD broker=$B step=list reason=no_header"
  expect_none '^PRECHECK_NOT_CHECKED\|^PRECHECK_RESULT\|^PRECHECK_WOULD'
  run listing-blank-line-before-header "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=blankfirst
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  run every-answer-carriage-returns "$TMP/hub.sh" STUB_EXISTING=all STUB_CR=1
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  expect_none '^PRECHECK_WOULD'
  # A carriage return on the name itself: rows that hold the name and nothing
  # after it, so the line end sits on the name. Without the removal every
  # topic would look absent ("would be created", exit 3).
  run listing-names-alone-with-carriage-returns "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=nameonly STUB_CR=1
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  expect_none "step=create"
  run carriage-returns-and-one-real-change "$TMP/hub.sh" STUB_EXISTING=all STUB_CR=1 STUB_DIFF="$T1:retention.ms"
  expect_rc 3; expect_line "PRECHECK_WOULD_CHANGE topic=$T1 key=retention.ms live=changed wanted=-1"
  expect_line "PRECHECK_RESULT would_fail=0 not_checked=1 would_change=1 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  run listing-row-starting-with-a-header-word-is-read-past "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=headerword
  expect_rc 0; expect_line "PRECHECK_RESULT would_fail=0 not_checked=0 would_change=0 topics=$NTOPICS described=$NTOPICS read_failed=0 broker=$B"
  run listing-no-header-first-row-a-header-word "$TMP/hub.sh" STUB_EXISTING=all STUB_LIST=topicrowfirst
  expect_rc 5; expect_line "PRECHECK_LISTING_UNREAD broker=$B step=list reason=no_header"
  expect_none '^PRECHECK_NOT_CHECKED\|^PRECHECK_RESULT\|^PRECHECK_WOULD'
  # 6. no spec in the file; and a wrong argument count
  run no-spec "$TMP/empty.sh"
  expect_rc 2
  RUNS=$((RUNS + 1)); bash "${PRECHECK_UNDER_TEST:-$PRECHECK}" onlyone >/dev/null 2>&1; RC=$?; echo "--- one-argument: exit=$RC"; expect_rc 2
}

suite
echo "read-only proof: calls=$CALLS non-read=$VIOLATIONS runs=$RUNS"
[ "$VIOLATIONS" -eq 0 ] || { echo "FAIL: $VIOLATIONS call(s) other than get/describe"; FAIL=1; }
[ "$CALLS" -gt 100 ] || { echo "FAIL: only $CALLS calls recorded; the proof would be vacuous"; FAIL=1; }
[ "$RUNS" -eq 28 ] || { echo "FAIL: ran $RUNS of 28 cases"; FAIL=1; }

# Control 1: a copy that issues one alter (bypassing the call builder) must make the proof fail.
awk '{print} /^if ! listing=/ && !d {getline; print; getline; print; getline; print; print "BROKERS=\"$BROKER\" \"${KAFKACTL:-kafkactl}\" alter topic probe -c a=b >/dev/null 2>&1"; d=1}' "$PRECHECK" > "$TMP/control-alter.sh"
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

# Controls 3 and 4: the same refusal where the script really builds its calls,
# inside a command substitution. An `exit` there ends only the subshell, so
# without more the run would go on and report an unreachable broker (the
# listing) or unread topics (describe). Each copy must stop with exit 4, with
# no call recorded and no result line printed.
guard_in_substitution() {  # <name> <sed expression that swaps one read verb for a write verb> <text the copy must hold>
  sed "$2" "$PRECHECK" > "$TMP/control-$1.sh"
  grep -qF -- "$3" "$TMP/control-$1.sh" || { echo "FAIL: control copy $1 not built"; FAIL=1; return; }
  : > "$TMP/calls.log"; g=0
  env PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/calls.log" STUB_SPECS="$TMP/hub.sh" STUB_EXISTING=all KAFKACTL="$TMP/bin/kafkactl" \
    bash "$TMP/control-$1.sh" $B "$TMP/hub.sh" >"$TMP/guard-$1.out" 2>"$TMP/guard-$1.err" || g=$?
  echo "control ($1): exit=$g recorded=$(grep -c -v '^get topics' "$TMP/calls.log") lines=$(grep -c '^PRECHECK_' "$TMP/guard-$1.out")"
  [ "$g" -eq 4 ] || { echo "FAIL: control $1 exited $g, expected 4"; FAIL=1; }
  ! grep -q -v '^get topics' "$TMP/calls.log" || { echo "FAIL: control $1 recorded a call past the refusal"; FAIL=1; }
  ! grep -q '^PRECHECK_' "$TMP/guard-$1.out" || { echo "FAIL: control $1 printed a result line"; FAIL=1; }
  grep -q 'a write verb was asked for' "$TMP/guard-$1.err" || { echo "FAIL: control $1 did not say why"; FAIL=1; }
}
guard_in_substitution listing-alter 's/listing=\$(kc get topics/listing=$(kc alter topics/' 'listing=$(kc alter topics'
guard_in_substitution describe-delete 's/e=\$(kc describe topic/e=$(kc delete topic/' 'e=$(kc delete topic'

if [ "$FAIL" -eq 0 ]; then echo "topic-init precheck: PASS"; else echo "topic-init precheck: FAIL"; fi
exit "$FAIL"
