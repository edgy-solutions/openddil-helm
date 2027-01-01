#!/usr/bin/env bash
# Offline proof of four things about the completeness gate, against a fake
# kubectl: it takes an explicit context and names it on every call; it bounds
# its in-pod reads and never judges an unfinished one; it runs only when the
# PEP's rollout is complete; and it trims only the ends of the mode value.
# Names are synthetic. OPENDDIL_TEST_GATE overrides the gate driven (used to
# prove the cases can go red against a mutated copy).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${OPENDDIL_TEST_GATE:-$(cd "$HERE/.." && pwd)/check-releasability-completeness.sh}"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
mkdir -p "$WORK/bin"
export FK="$WORK/state"; mkdir -p "$FK"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Fake kubectl. State files under $FK: mode (the PEP's filter value; absent =
# unset), ro.<field> (a rollout read; empty = missing), pods (the get pods
# answer), pods_rc (its exit code; absent = 0), fail_sql (a fragment of the query that fails), fail_rc, fail_out.
# Logs: calls (every call), nocontext, currentcontext, unbounded.
printf '%s\n' "$*" >> "$FK/calls"
ctx=""
case "${1:-}" in
  --context) ctx="${2:-}"; shift 2 ;;
  --context=*) ctx="${1#--context=}"; shift ;;
esac
[ "$ctx" = synthetic-offline-ctx ] || echo "$*" >> "$FK/nocontext"
bounded=0
args=()
for a in "$@"; do case "$a" in --request-timeout=*) bounded=1 ;; *) args+=("$a") ;; esac; done
set -- "${args[@]}"
case "${1:-}" in
  config) echo "$*" >> "$FK/currentcontext"; exit 1 ;;
  get)
    [ "$bounded" = 1 ] || echo "$*" >> "$FK/unbounded"
    case "$*" in
      "get pods"*)
        if [ -f "$FK/pods_rc" ]; then cat "$FK/pods" >&2; exit "$(cat "$FK/pods_rc")"; fi
        cat "$FK/pods" ;;
      *'containers[*].name'*) echo pep ;;
      *'env[?(@.name=="OPENDDIL_LABEL_KEY_FILTER")].name}') [ -f "$FK/mode" ] && echo OPENDDIL_LABEL_KEY_FILTER ;;
      *'env[?(@.name=="OPENDDIL_LABEL_KEY_FILTER")].value}') cat "$FK/mode" ;;
      *'{.metadata.generation}') cat "$FK/ro.gen" ;;
      *'{.status.observedGeneration}') cat "$FK/ro.obs" ;;
      *'{.spec.replicas}') cat "$FK/ro.want" ;;
      *'{.status.replicas}') cat "$FK/ro.have" ;;
      *'{.status.updatedReplicas}') cat "$FK/ro.upd" ;;
      *'{.status.availableReplicas}') cat "$FK/ro.avail" ;;
    esac
    exit 0 ;;
  exec)
    case " $* " in *" -- timeout 45 psql "*) : ;; *) echo "$*" >> "$FK/unbounded" ;; esac
    [ "$bounded" = 1 ] || echo "$*" >> "$FK/unbounded"
    sql=""; prev=""
    for a in "$@"; do [ "$prev" = "-c" ] && sql="$a"; prev="$a"; done
    if [ -s "$FK/fail_sql" ] && grep -qF -- "$(cat "$FK/fail_sql")" <<<"$sql"; then
      cat "$FK/fail_out"; exit "$(cat "$FK/fail_rc")"
    fi
    case "$sql" in
      *"column_name='"*) echo 0 ;;
      *"column_name = 'originator_nation'"*|*"table_type='BASE TABLE'"*|*"column_name IN ('originator_nation','releasable_to')"*)
        echo synthetic_asset_table ;;
      *"FILTER (WHERE originator_nation IS NULL)"*) echo "synthetic_asset_table|2|0|0" ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH"
export OPENDDIL_EXPECT_CONTEXT="synthetic-offline-ctx"
export OPENDDIL_NAMESPACE="openddil"
export OPENDDIL_EXPECTED_EMPTY="$WORK/no-such-expected-empty.yaml"
export OPENDDIL_DECLARED_UNLABELLED="$WORK/no-such-declared-unlabelled.yaml"
unset OPENDDIL_DECLARED_UNLABELLED_EXTRA OPENDDIL_NAMED_CONTEXT

ro() { echo "$1" > "$FK/ro.gen"; echo "$2" > "$FK/ro.obs"; echo "$3" > "$FK/ro.want"
       echo "$4" > "$FK/ro.have"; echo "$5" > "$FK/ro.upd"; echo "$6" > "$FK/ro.avail"; }
setup() {
  rm -f "${FK:?}"/*
  : > "$FK/pods"; : > "$FK/calls"
  ro 3 3 1 1 1 1
}
gate() { out="$(bash "$GATE" "$@" 2>&1)"; rc=$?; }
run() { gate --context synthetic-offline-ctx -n openddil --root-only; }
has() { grep -qF -- "$1" <<<"$out"; }
show() { echo "$out" | tail -12; }
clean_logs() { [ ! -s "$FK/nocontext" ] && [ ! -s "$FK/currentcontext" ] && [ ! -s "$FK/unbounded" ]; }

NOCTX="no --context given: this gate names its cluster on every call and never reads the current context. GATE NOT RUN."
noctx_case() { # label, args...
  local l="$1"; shift
  setup; gate "$@"
  if [ $rc -eq 3 ] && has "$NOCTX" && [ ! -s "$FK/calls" ]; then pass "(1) $l: rc 3, no kubectl call"
  else fail "(1) $l rc=$rc calls=$(wc -l < "$FK/calls")"; show; fi
}
noctx_case "no --context" -n openddil --root-only
noctx_case "--context with no value" -n openddil --root-only --context
noctx_case "--context= empty" -n openddil --root-only --context=

setup; run
if [ $rc -eq 0 ] && clean_logs && has "context:   synthetic-offline-ctx" \
   && has "cluster: synthetic-offline-ctx (asserted, named by the caller)" && has "GATE PASSES"; then
  pass "(2) with --context: rc 0, every call named and bounded, the banner shows it"
else fail "(2) rc=$rc"; show; fi

setup; gate --context=synthetic-offline-ctx -n openddil --root-only
if [ $rc -eq 0 ] && clean_logs; then pass "(2) --context= form: rc 0"; else fail "(2) --context= rc=$rc"; show; fi

setup; echo "pod/openddil-tier-pg-edge-01-0" > "$FK/pods"; gate --context synthetic-offline-ctx -n openddil
if [ $rc -eq 0 ] && clean_logs && has "ALL 2 STORES PASS" && grep -qF "openddil-tier-pg-edge-01-0" "$FK/calls"; then
  pass "(3) all tiers: each sub-run gets --context, no call lacks it"
else fail "(3) rc=$rc"; show; fi

# Tier discovery: a list that did not answer is not an empty list.
discovery_case() { # label, exit code, error text
  setup; printf '%s\n' "$3" > "$FK/pods"; echo "$2" > "$FK/pods_rc"
  gate --context synthetic-offline-ctx -n openddil
  if [ $rc -eq 3 ] && clean_logs && has "cannot list pods in namespace openddil on context synthetic-offline-ctx (exit $2): $3" \
     && has "GATE NOT RUN." && ! has "PASSES"; then pass "$1: rc 3, no pass line"
  else fail "$1 rc=$rc"; show; fi
}
discovery_case "(10a) get pods fails" 1 "Unable to connect to the server: synthetic"
discovery_case "(10b) get pods timed out" 124 "synthetic timeout"

setup; echo "pod/openddil-redpanda-hq-0" > "$FK/pods"; gate --context synthetic-offline-ctx -n openddil
if [ $rc -eq 0 ] && clean_logs && has "THE ROOT STORE PASSES. No tier store exists in this deployment,"; then
  pass "(10c) no tier pods: the root-only pass, rc 0"
else fail "(10c) rc=$rc"; show; fi

rollout_case() { # label, six values, expected numbers in the message
  local l="$1"; setup; ro "$2" "$3" "$4" "$5" "$6" "$7"; run
  if [ $rc -eq 3 ] && has "$8" && has "may run a mode other than the template's" && has "GATE NOT RUN" && ! has "GATE PASSES"; then
    pass "(4) $l: rc 3"
  else fail "(4) $l rc=$rc"; show; fi
}
rollout_case "a observedGeneration behind" 3 2 1 1 1 1 "generation=3 observedGeneration=2 spec.replicas=1 status.replicas=1 updatedReplicas=1 availableReplicas=1"
rollout_case "b updatedReplicas 0" 3 3 1 1 0 1 "generation=3 observedGeneration=3 spec.replicas=1 status.replicas=1 updatedReplicas=0 availableReplicas=1"
rollout_case "c availableReplicas missing" 3 3 1 1 1 "" "updatedReplicas=1 availableReplicas=0"
rollout_case "d spec.replicas 0" 3 3 0 "" "" "" "spec.replicas=0 status.replicas=0 updatedReplicas=0 availableReplicas=0"
rollout_case "e an old pod still counted" 3 3 1 2 1 1 "spec.replicas=1 status.replicas=2"

setup; run
if [ $rc -eq 0 ] && has "KEY-FILTER-ROLLOUT: complete generation=3 observed=3 replicas=1 updated=1 available=1"; then
  pass "(5) complete rollout: the line is printed"
else fail "(5) rc=$rc"; show; fi

mode_case() { # label, on|off, value (omit = unset)
  setup; [ $# -ge 3 ] && printf '%s' "$3" > "$FK/mode"; run
  if [ $rc -eq 0 ] && has "KEY-FILTER-MODE: $2"; then pass "(6) $1: reads $2"; else fail "(6) $1 rc=$rc"; show; fi
}
mode_case '" true "' on " true "
mode_case '"TRUE\r"' on $'TRUE\r'
mode_case '"\ttrue\n"' on $'\ttrue\n'
mode_case '"t rue"' off "t rue"
mode_case 'unset' off

fails() { printf '%s' "$1" > "$FK/fail_sql"; echo "$2" > "$FK/fail_rc"; printf '%s' "$3" > "$FK/fail_out"; }
NOTDONE="GATE NOT RUN: an in-pod read did not finish"

setup; fails "column_name = 'originator_nation'" 124 ""; run
if [ $rc -eq 3 ] && has "$NOTDONE" && has "exit 124: SELECT table_name"; then pass "(7) table-list read timed out: rc 3"
else fail "(7) rc=$rc"; show; fi

# The label_key probe's answer is only compared to 1, so without the EXIT trap
# the gate would go on to pass.
setup; fails "column_name='label_key'" 124 ""; run
if [ $rc -eq 3 ] && has "$NOTDONE" && has "GATE PASSES"; then pass "(8) a later count timed out: the trap replaces the pass with rc 3"
else fail "(8) rc=$rc"; show; fi

setup; fails "column_name='label_key'" 1 "Unable to connect to the server: synthetic"; run
if [ $rc -eq 3 ] && has "$NOTDONE" && has "exit 1: SELECT count(*)"; then pass "(8) kubectl could not connect: rc 3"
else fail "(8) kubectl failure rc=$rc"; show; fi

setup; fails "column_name = 'originator_nation'" 1 "ERROR:  synthetic psql error"; run
if [ $rc -eq 3 ] && has "could not read information_schema" && ! has "in-pod read did not finish"; then
  pass "(9) psql error: rc 3 from the information_schema check, no unfinished-read line"
else fail "(9) rc=$rc"; show; fi

echo
[ "$FAIL" -eq 0 ] && echo "test-completeness-context-and-rollout.sh: ALL PASS" || echo "test-completeness-context-and-rollout.sh: AT LEAST ONE FAILURE" >&2
exit "$FAIL"
