#!/usr/bin/env bash
# Offline proof that the completeness gate counts a row the projector holds
# as a named exception, keyed on the projector's own hold mark and never on
# the missing nation. Drives the REAL gate through a fake kubectl (same
# approach as test-completeness-declaration-state.sh). Ids synthetic.
#
# A held row is hidden (originator_nation NULL, releasable_to '{}') and its
# label_key is refused:no_label_record or refused:label_record_unlabelled.
# One synthetic declared-unlabelled asset contributes 1|1 to the counts in
# every case, and is excused by the declared path.
#   (a) held rows only                      -> rc 0, HELD 2 printed, excused
#   (b) a marked row that is not hidden     -> rc 1, HELD BUT NOT HIDDEN, named
#   (c) hidden, no nation, no mark          -> rc 1, "append off" line
#   (d) unlabelled, no mark, not hidden     -> rc 1, no "append off" line
#   (e) held count errors / is malformed    -> rc 3, GATE NOT RUN
#   (f) table has no label_key column       -> no held query, rows fail as before
#   (g) held and unlabelled rows together   -> rc 1, held not counted or named
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$(cd "$HERE/.." && pwd)/check-releasability-completeness.sh"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
export FK="$WORK/state"; mkdir -p "$FK"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Fake kubectl. State files under $FK: counts (nn|nr of the one table, the
# declared asset's 1|1 included), held (the held query's answer), haslk
# (1 = the table has label_key). heldsql and listsql log what was asked.
case "${1:-}" in
  config) echo "synthetic-offline-ctx"; exit 0 ;;
  exec)
    shift; sql=""; prev=""
    for a in "$@"; do [ "$prev" = "-c" ] && sql="$a"; prev="$a"; done
    case "$sql" in
      *"to_regclass('public.asset_declaration')"*) echo t ;;
      *"FROM asset_declaration"*) : ;;
      *"column_name='label_key'"*) cat "$FK/haslk" ;;
      *"column_name='asset_id'"*) echo 1 ;;
      *"column_name='"*) echo 0 ;;
      *"SELECT DISTINCT"*"OR releasable_to IS NULL"*)
        printf '%s\n' "$sql" >> "$FK/listsql"
        echo "inventory_items [asset_id] synth:unlabelled:1" ;;
      *"SELECT DISTINCT"*"refused:no_label_record"*)
        echo "inventory_items [asset_id] synth:heldvisible:1" ;;
      *"count(*) FILTER (WHERE COALESCE(label_key"*)
        printf '%s\n' "$sql" >> "$FK/heldsql"
        cat "$FK/held" ;;
      *"GROUP BY"*) echo "synth:fixture:1|1|1" ;;
      *"column_name = 'originator_nation'"*|*"table_type='BASE TABLE'"*|*"column_name IN ('originator_nation','releasable_to')"*)
        echo inventory_items ;;
      *"FILTER (WHERE originator_nation IS NULL)"*)
        echo "inventory_items|10|$(cat "$FK/counts")" ;;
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
{ echo "context: synthetic-offline-ctx"; echo; echo "declared_unlabelled:"; echo
  printf '  "synth:fixture:1":\n    stores: [root]\n    reason: >-\n      Synthetic fixture.\n\n'; } > "$WORK/main.yaml"
export OPENDDIL_DECLARED_UNLABELLED="$WORK/main.yaml"

setup() { # counts held haslk
  echo "$1" > "$FK/counts"; printf '%s\n' "$2" > "$FK/held"; echo "$3" > "$FK/haslk"
  : > "$FK/heldsql"; : > "$FK/listsql"
}
run() { out="$(bash "$GATE" -n openddil --root-only 2>&1)"; rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
show() { echo "$out" | tail -12; }

setup "3|1" "2|0|0" 1; run
if [ $rc -eq 0 ] && has "HELD (a named exception, not a failure): 2 row(s) hidden with the projector's hold mark: inventory_items(2)" \
   && has "(2 HELD: hidden, hold mark)" && has "2 held row(s) excused" && has "GATE PASSES" \
   && grep -qF "asset_id NOT IN ('synth:fixture:1')" "$FK/heldsql" \
   && grep -qF "refused:label_record_unlabelled" "$FK/heldsql"; then
  pass "(a) held rows only: rc 0, held count printed, the declared asset left to its own path"
else fail "(a) rc=$rc"; show; fi

setup "3|1" "2|1|0" 1; run
if [ $rc -eq 1 ] && has "<-- 1 HELD BUT NOT HIDDEN" \
   && has "GATE FAILS: 1 row(s) carry the projector's hold mark but are NOT hidden: inventory_items" \
   && has "inventory_items [asset_id] synth:heldvisible:1" && has "HELD (a named exception, not a failure): 2 row(s)" \
   && ! has "GATE PASSES"; then
  pass "(b) marked but not hidden: rc 1, named"
else fail "(b) rc=$rc"; show; fi

setup "3|1" "0|0|2" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 2 unlabelled value(s)" \
   && has "2 of them: hidden rows with no nation and no hold mark, append off." \
   && has "HELD (a named exception, not a failure): 0 row(s)" && has "synth:unlabelled:1"; then
  pass "(c) hidden with no mark: rc 1, the message says append off"
else fail "(c) rc=$rc"; show; fi

setup "2|2" "0|0|0" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 2 unlabelled value(s)" && ! has "append off"; then
  pass "(d) unlabelled, not hidden, no mark: rc 1, no append-off line"
else fail "(d) rc=$rc"; show; fi

setup "3|1" "ERROR:  relation does not exist" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN" && ! has "GATE PASSES"; then pass "(e1) held count error: rc 3"; else fail "(e1) rc=$rc"; show; fi
setup "3|1" "2|0" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN"; then pass "(e2) held count with two fields: rc 3"; else fail "(e2) rc=$rc"; show; fi
setup "3|1" "" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN"; then pass "(e3) held count empty: rc 3"; else fail "(e3) rc=$rc"; show; fi

setup "3|1" "2|0|0" 0; run
if [ $rc -eq 1 ] && [ ! -s "$FK/heldsql" ] && has "GATE FAILS: 2 unlabelled value(s)" \
   && has "HELD (a named exception, not a failure): 0 row(s)"; then
  pass "(f) no label_key column: no held query, the rows fail as before"
else fail "(f) rc=$rc heldsql=$(wc -l < "$FK/heldsql")"; show; fi

setup "4|1" "2|0|0" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 1 unlabelled value(s)" && has "(not counting 2 held row(s): hidden, with the projector's hold mark)" \
   && grep -qF "AND NOT (COALESCE(label_key,'') IN ('refused:no_label_record','refused:label_record_unlabelled') AND (originator_nation IS NULL" "$FK/listsql"; then
  pass "(g) held and unlabelled together: rc 1, held rows neither counted nor named"
else fail "(g) rc=$rc"; show; fi

echo
[ "$FAIL" -eq 0 ] && echo "test-completeness-held-rows.sh: ALL PASS" || echo "test-completeness-held-rows.sh: AT LEAST ONE FAILURE" >&2
exit "$FAIL"
