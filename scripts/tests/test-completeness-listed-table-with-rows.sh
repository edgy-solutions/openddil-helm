#!/usr/bin/env bash
# Offline proof that a table on the expected-empty list means only "may be
# empty": a listed table WITH rows is checked like any other labelled table.
# Drives the REAL gate through a fake kubectl (same approach as
# test-completeness-declaration-state.sh). The expected-empty file, the table
# names and the ids are synthetic. The fake schema holds the listed table and
# one fully labelled populated table, so the gate has something to check.
#   (a) listed, 0 rows                      -> rc 0, "(empty - DECLARED)", named in the header
#   (b) listed, 1 row, labelled             -> rc 0, shows 1 row, not "(empty - DECLARED)", not unlabelled
#   (c) listed, 2 rows, 1 labelled, 1 not   -> rc 1, the unlabelled row is counted and fails the gate;
#                                              the header still names the table (listing excused nothing)
#   (d) as (c), table NOT listed            -> rc 1, the same count line as (c)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${GATE:-$(cd "$HERE/.." && pwd)/check-releasability-completeness.sh}"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
export FK="$WORK/state"; mkdir -p "$FK"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Fake kubectl. State files under $FK: listed_n (rows in the listed table),
# listed_nn and listed_nr (its rows with a NULL nation / NULL release list).
# Every call names its context and may carry a request timeout: both are
# stripped here. A call without a context, and any current-context read, is
# recorded and fails the test at its end.
ctx=""
case "${1:-}" in
  --context) ctx="${2:-}"; shift 2 ;;
  --context=*) ctx="${1#--context=}"; shift ;;
esac
[ -n "$ctx" ] || echo "$*" >> "$FK/nocontext"
args=()
for a in "$@"; do case "$a" in --request-timeout=*) ;; *) args+=("$a") ;; esac; done
set -- "${args[@]}"
case "${1:-}" in
  config) echo "$*" >> "$FK/currentcontext"; exit 1 ;;
  get)  # the PEP the key-filter mode is read from: filter unset (off), rollout complete
    case "$*" in
      *'{.metadata.generation}'|*'{.status.observedGeneration}') echo 3; exit 0 ;;
      *'{.spec.replicas}'|*'{.status.replicas}'|*'{.status.updatedReplicas}'|*'{.status.availableReplicas}') echo 1; exit 0 ;;
    esac
    case "$*" in *'containers[*].name'*) echo pep ;; esac; exit 0 ;;
  exec)
    shift; sql=""; prev=""
    for a in "$@"; do [ "$prev" = "-c" ] && sql="$a"; prev="$a"; done
    ln="$(cat "$FK/listed_n")"; lnn="$(cat "$FK/listed_nn")"; lnr="$(cat "$FK/listed_nr")"
    case "$sql" in
      *"to_regclass('public.asset_declaration')"*) echo f ;;
      *"column_name='asset_id'"*) echo 1 ;;
      *"column_name='"*) echo 0 ;;
      *"FILTER (WHERE originator_nation IS NULL) AS nn"*)
        echo "synthetic_listed_table|$ln|$lnn|$lnr"
        echo "synthetic_populated_table|1|0|0" ;;
      *"SELECT DISTINCT 'synthetic_listed_table'"*)
        if [ $((lnn + lnr)) -gt 0 ]; then echo "synthetic_listed_table [asset_id] synth:row:2"; fi ;;
      *"column_name = 'originator_nation'"*|*"table_type='BASE TABLE'"*|*"column_name IN ('originator_nation','releasable_to')"*)
        echo synthetic_listed_table; echo synthetic_populated_table ;;
      *) : ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH"
export OPENDDIL_EXPECT_CONTEXT="synthetic-offline-ctx"
export OPENDDIL_NAMESPACE="openddil"
unset OPENDDIL_DECLARED_UNLABELLED_EXTRA
{ echo "context: synthetic-offline-ctx"; echo; echo "declared_unlabelled:"; echo; } > "$WORK/main.yaml"
export OPENDDIL_DECLARED_UNLABELLED="$WORK/main.yaml"
# A plain entry: a reason, no stores:, no producer: (may be empty, in every store).
{ echo "expected_empty:"; echo "  synthetic_listed_table:"; echo "    reason: >-"; echo "      Synthetic: may be empty."; } > "$WORK/listed.yaml"
echo "expected_empty:" > "$WORK/unlisted.yaml"

setup() { # listed(1/0) rows nn nr
  if [ "$1" = 1 ]; then export OPENDDIL_EXPECTED_EMPTY="$WORK/listed.yaml"; else export OPENDDIL_EXPECTED_EMPTY="$WORK/unlisted.yaml"; fi
  echo "$2" > "$FK/listed_n"; echo "$3" > "$FK/listed_nn"; echo "$4" > "$FK/listed_nr"
}
run() { out="$(bash "$GATE" --context synthetic-offline-ctx -n openddil --root-only 2>&1)"; rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
line() { grep -E "^synthetic_listed_table " <<<"$out" | head -1; }
tally() { grep -E '^GATE FAILS: [0-9]+ unlabelled value\(s\) across [0-9]+ populated table\(s\)\.' <<<"$out" | head -1; }

setup 1 0 0 0; run
if [ $rc -eq 0 ] && line | grep -qF "(empty - DECLARED)" && has "declared-empty: synthetic_listed_table"; then pass "(a) listed, 0 rows: rc 0, DECLARED, named in header"; else fail "(a) rc=$rc"; echo "$out" | tail -12; fi

setup 1 1 0 0; run
L="$(line)"
if [ $rc -eq 0 ] && grep -qE '^synthetic_listed_table +1 +0 +0( |$)' <<<"$L" && ! grep -qF "(empty - DECLARED)" <<<"$L" \
   && ! grep -qF "UNLABELLED" <<<"$L" && ! has "GATE FAILS"; then pass "(b) listed, 1 labelled row: rc 0, 1 row shown, not DECLARED, not unlabelled"; else fail "(b) rc=$rc"; echo "$out" | tail -12; fi

setup 1 2 1 1; run
L="$(line)"; TC="$(tally)"
if [ $rc -eq 1 ] && grep -qE '^synthetic_listed_table +2 +1 +1 +<-- UNLABELLED' <<<"$L" && ! grep -qF "(empty - DECLARED)" <<<"$L" \
   && [ "$TC" = "GATE FAILS: 2 unlabelled value(s) across 2 populated table(s)." ] \
   && has "synthetic_listed_table [asset_id] synth:row:2" && has "declared-empty: synthetic_listed_table"; then pass "(c) listed, 1 of 2 rows unlabelled: rc 1, counted (2 values), header still names it"; else fail "(c) rc=$rc"; echo "$out" | tail -14; fi

setup 0 2 1 1; run
L="$(line)"
if [ $rc -eq 1 ] && [ -n "$TC" ] && [ "$(tally)" = "$TC" ] && grep -qE '^synthetic_listed_table +2 +1 +1 +<-- UNLABELLED' <<<"$L" \
   && has "synthetic_listed_table [asset_id] synth:row:2" && ! has "declared-empty: synthetic_listed_table"; then pass "(d) not listed: rc 1, same count line as (c), not in the header"; else fail "(d) rc=$rc (c's line: $TC)"; echo "$out" | tail -14; fi

if [ -s "$FK/nocontext" ]; then fail "a kubectl call named no context: $(head -1 "$FK/nocontext")"; fi
if [ -s "$FK/currentcontext" ]; then fail "the current context was read"; fi

echo
[ "$FAIL" -eq 0 ] && echo "test-completeness-listed-table-with-rows.sh: ALL PASS" || echo "test-completeness-listed-table-with-rows.sh: AT LEAST ONE FAILURE" >&2
exit "$FAIL"
