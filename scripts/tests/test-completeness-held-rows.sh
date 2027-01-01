#!/usr/bin/env bash
# Offline proof that the completeness gate counts a row the projector holds
# as a named exception, keyed on the projector's own hold mark and never on
# the missing nation. Drives the REAL gate through a fake kubectl (same
# approach as test-completeness-declaration-state.sh). Ids synthetic.
#
# A held row is hidden (originator_nation NULL, releasable_to '{}') and its
# label_key starts refused: (any reason).
# One synthetic declared-unlabelled asset contributes 1|1 to the counts in
# every case, and is excused by the declared path.
#   (a) held rows only                      -> rc 0, HELD 2 printed, excused
#   (b) a marked row that is not hidden     -> rc 1, HELD BUT NOT HIDDEN, named
#   (c) hidden, no nation, no mark          -> rc 1, "append off" line
#   (d) unlabelled, no mark, not hidden     -> rc 1, no "append off" line
#   (e) held count errors / is malformed    -> rc 3, GATE NOT RUN
#   (f) table has no label_key column       -> no held query, rows fail as before
#   (g) held and unlabelled rows together   -> rc 1, held not counted or named
#   (h) held rows with updated_at           -> rc 0, oldest age printed, HELD-ROWS line
#   (i) a held row days old                 -> rc 0: no age limit fails the gate
#   (j) held rows, no updated_at column     -> rc 0, age named unmeasured
#   (k) held age errors / is malformed      -> rc 3, GATE NOT RUN
#   (l) held and unlabelled, with an age    -> rc 1, the age still printed
#   (m) no held row                         -> no age query, HELD-ROWS 0 none
# (a) to (m) run with the PEP's label-key filter unset (off), so "hidden" is
# the projector's shape. The mode cases:
#   (n) off, unset or "false"; a tier store -> the mode printed, the shape rule,
#                                              the store's own PEP read
#   (o) on                                  -> the key rule (a refused: key) on a
#       table the PEP filters by key, the shape rule on one it does not; a
#       held row's NULLs excused whatever its nation holds; a refused: key
#       other than the projector's two is HELD and excused
#   (p) the mode cannot be told             -> rc 3, GATE NOT RUN, nothing judged
# Reasons (any refused: key is a hold mark, counted and printed by reason):
#   (q) three reasons, one no code names    -> rc 0, HELD 3, a line per reason
#   (r) a reason that cannot be printed     -> rc 0, counted, never printed raw
#   (s) sum differs, or a line malformed    -> rc 3, GATE NOT RUN
#   (t) on, an unnamed reason, row keeps nation and release list
#                                           -> rc 0, HELD, printed by reason
#   (u) off, the same row keeps a nation    -> rc 1, HELD BUT NOT HIDDEN, named
#   (v) no held row                         -> no reason query, no reason line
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
# (1 = the table has label_key), hasupd (1 = it has updated_at), age (the
# oldest held row's age query answer), reasons (the by-reason query's
# answer). heldsql, listsql, agesql and reasonsql log what was asked. The PEP Deployment read by the key-filter mode: pepnames (its
# container names), envfrom (its envFrom), env/<VAR> (VAR set to the file's
# value), env/<VAR>.vf (VAR set from a reference), env/<VAR>.dup (VAR set
# twice), nodeploy (the Deployment is missing); getlog logs what was asked.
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
  get)
    jp=""; for a in "$@"; do case "$a" in jsonpath=*) jp="${a#jsonpath=}" ;; esac; done
    [ -n "$jp" ] || exit 0
    printf '%s\n' "$*" >> "$FK/getlog"
    if [ -f "$FK/nodeploy" ]; then
      echo 'Error from server (NotFound): deployments.apps not found'; exit 1
    fi
    case "$jp" in
      *'{.metadata.generation}'|*'{.status.observedGeneration}') echo 3; exit 0 ;;
      *'{.spec.replicas}'|*'{.status.replicas}'|*'{.status.updatedReplicas}'|*'{.status.availableReplicas}') echo 1; exit 0 ;;
    esac
    case "$jp" in
      *'containers[*].name'*) cat "$FK/pepnames" ;;
      *'.envFrom}') cat "$FK/envfrom" ;;
      *'env[?(@.name=="'*)
        var="${jp##*'env[?(@.name=="'}"; var="${var%%'"'*}"
        f="${jp##*'")].'}"; f="${f%'}'}"
        [ -f "$FK/env/$var" ] || exit 0
        case "$f" in
          name) if [ -f "$FK/env/$var.dup" ]; then echo "$var $var"; else echo "$var"; fi ;;
          value) cat "$FK/env/$var" ;;
          valueFrom) [ -f "$FK/env/$var.vf" ] && echo '{"configMapKeyRef":{"key":"k","name":"n"}}' ;;
        esac ;;
    esac
    exit 0 ;;
  exec)
    shift; sql=""; prev=""
    for a in "$@"; do [ "$prev" = "-c" ] && sql="$a"; prev="$a"; done
    case "$sql" in
      *"to_regclass('public.asset_declaration')"*) echo t ;;
      *"FROM asset_declaration"*) : ;;
      *"column_name='label_key'"*) cat "$FK/haslk" ;;
      *"column_name='updated_at'"*) cat "$FK/hasupd" ;;
      *"min(updated_at)"*)
        printf '%s\n' "$sql" >> "$FK/agesql"
        cat "$FK/age" ;;
      *"column_name='asset_id'"*) echo 1 ;;
      *"column_name='"*) echo 0 ;;
      *"END AS reason, count(*)"*)
        printf '%s\n' "$sql" >> "$FK/reasonsql"
        cat "$FK/reasons" ;;
      *"SELECT DISTINCT"*"OR releasable_to IS NULL"*)
        printf '%s\n' "$sql" >> "$FK/listsql"
        echo "inventory_items [asset_id] synth:unlabelled:1" ;;
      *"SELECT DISTINCT"*"LIKE 'refused:%' AND NOT "*)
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

setup() { # counts held haslk [hasupd [age]]
  echo "$1" > "$FK/counts"; printf '%s\n' "$2" > "$FK/held"; echo "$3" > "$FK/haslk"
  echo "${4:-0}" > "$FK/hasupd"; printf '%s\n' "${5:-}" > "$FK/age"
  : > "$FK/heldsql"; : > "$FK/listsql"; : > "$FK/agesql"; : > "$FK/getlog"; : > "$FK/reasonsql"
  # By default every held row carries one reason, so the sum matches.
  reasons "refused:no_label_record|${2%%|*}"
  mode off-absent
}
reasons() { printf '%s\n' "$@" > "$FK/reasons"; }
# mode off-absent | env VAR=value... [vf:VAR] [dup:VAR] [envfrom] [names:LIST] [nodeploy]
# Sets the PEP Deployment the gate reads. env VAR=value sets VAR; the rest
# change the read as named.
mode() {
  rm -rf "$FK/env" "$FK/nodeploy"; mkdir -p "$FK/env"; echo pep > "$FK/pepnames"; : > "$FK/envfrom"
  [ "$1" = off-absent ] && return 0
  shift
  for a in "$@"; do
    case "$a" in
      vf:*) printf '' > "$FK/env/${a#vf:}"; : > "$FK/env/${a#vf:}.vf" ;;
      dup:*) : > "$FK/env/${a#dup:}.dup" ;;
      envfrom) echo '[{"configMapRef":{"name":"n"}}]' > "$FK/envfrom" ;;
      names:*) echo "${a#names:}" > "$FK/pepnames" ;;
      nodeploy) : > "$FK/nodeploy" ;;
      *=*) printf '%s' "${a#*=}" > "$FK/env/${a%%=*}" ;;
    esac
  done
}
run() { out="$(bash "$GATE" --context synthetic-offline-ctx -n openddil --root-only 2>&1)"; rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
show() { echo "$out" | tail -12; }

setup "3|1" "2|2|0|0|0" 1; run
if [ $rc -eq 0 ] && has "HELD (a named exception, not a failure): 2 row(s) hidden with the projector's hold mark: inventory_items(2)" \
   && has "(2 HELD: hidden, hold mark)" && has "2 held row(s) excused" && has "GATE PASSES" \
   && grep -qF "asset_id NOT IN ('synth:fixture:1')" "$FK/heldsql" \
   && grep -qF "COALESCE(label_key,'') LIKE 'refused:%'" "$FK/heldsql" && ! grep -qF "IN ('refused:" "$FK/heldsql"; then
  pass "(a) held rows only: rc 0, held count printed, the declared asset left to its own path"
else fail "(a) rc=$rc"; show; fi

setup "3|1" "2|2|0|1|0" 1; run
if [ $rc -eq 1 ] && has "<-- 1 HELD BUT NOT HIDDEN" \
   && has "GATE FAILS: 1 row(s) carry the projector's hold mark but are NOT hidden: inventory_items" \
   && has "inventory_items [asset_id] synth:heldvisible:1" && has "HELD (a named exception, not a failure): 2 row(s)" \
   && ! has "GATE PASSES"; then
  pass "(b) marked but not hidden: rc 1, named"
else fail "(b) rc=$rc"; show; fi

setup "3|1" "0|0|0|0|2" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 2 unlabelled value(s)" \
   && has "2 of them: hidden rows with no nation and no hold mark, append off." \
   && has "HELD (a named exception, not a failure): 0 row(s)" && has "synth:unlabelled:1"; then
  pass "(c) hidden with no mark: rc 1, the message says append off"
else fail "(c) rc=$rc"; show; fi

setup "2|2" "0|0|0|0|0" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 2 unlabelled value(s)" && ! has "append off"; then
  pass "(d) unlabelled, not hidden, no mark: rc 1, no append-off line"
else fail "(d) rc=$rc"; show; fi

setup "3|1" "ERROR:  relation does not exist" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN" && ! has "GATE PASSES"; then pass "(e1) held count error: rc 3"; else fail "(e1) rc=$rc"; show; fi
setup "3|1" "2|2|0" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN"; then pass "(e2) held count with three fields: rc 3"; else fail "(e2) rc=$rc"; show; fi
setup "3|1" "" 1; run
if [ $rc -eq 3 ] && has "GATE NOT RUN"; then pass "(e3) held count empty: rc 3"; else fail "(e3) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 0; run
if [ $rc -eq 1 ] && [ ! -s "$FK/heldsql" ] && has "GATE FAILS: 2 unlabelled value(s)" \
   && has "HELD (a named exception, not a failure): 0 row(s)"; then
  pass "(f) no label_key column: no held query, the rows fail as before"
else fail "(f) rc=$rc heldsql=$(wc -l < "$FK/heldsql")"; show; fi

setup "4|1" "2|2|0|0|0" 1; run
if [ $rc -eq 1 ] && has "GATE FAILS: 1 unlabelled value(s)" && has "(not counting 2 held row(s): hidden, with the projector's hold mark)" \
   && grep -qF "AND NOT (COALESCE(label_key,'') LIKE 'refused:%' AND (originator_nation IS NULL" "$FK/listsql"; then
  pass "(g) held and unlabelled together: rc 1, held rows neither counted nor named"
else fail "(g) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1 1 11520; run
if [ $rc -eq 0 ] && has "(2 HELD: hidden, hold mark) by reason: refused:no_label_record=2   (oldest held: 3h12m)" \
   && has "  oldest held row: 3h12m (11520 s), in inventory_items, by updated_at (its last write). No age limit applies." \
   && has "HELD-ROWS: 2 OLDEST-HELD-AGE-S: 11520" && has "GATE PASSES" \
   && grep -qF "asset_id NOT IN ('synth:fixture:1')" "$FK/agesql" \
   && grep -qF "cardinality(releasable_to) = 0" "$FK/agesql"; then
  pass "(h) held rows with updated_at: rc 0, the oldest age printed, the declared asset left out of it"
else fail "(h) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1 1 950400; run
if [ $rc -eq 0 ] && has "oldest held row: 11d0h (950400 s)" && has "HELD-ROWS: 2 OLDEST-HELD-AGE-S: 950400" \
   && has "GATE PASSES"; then
  pass "(i) a held row 11 days old: rc 0, printed, no age limit fails the gate"
else fail "(i) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1 0; run
if [ $rc -eq 0 ] && [ ! -s "$FK/agesql" ] && has "(age unmeasured: no updated_at)" \
   && has "held-row age unmeasured (no updated_at column): inventory_items" \
   && has "HELD-ROWS: 2 OLDEST-HELD-AGE-S: unmeasured"; then
  pass "(j) no updated_at column: no age query, the age named unmeasured"
else fail "(j) rc=$rc agesql=$(wc -l < "$FK/agesql")"; show; fi

setup "3|1" "2|2|0|0|0" 1 1 "ERROR:  column does not exist"; run
if [ $rc -eq 3 ] && has "GATE NOT RUN" && ! has "GATE PASSES"; then pass "(k1) held age error: rc 3"; else fail "(k1) rc=$rc"; show; fi
setup "3|1" "2|2|0|0|0" 1 1 ""; run
if [ $rc -eq 3 ] && has "GATE NOT RUN"; then pass "(k2) held age empty: rc 3"; else fail "(k2) rc=$rc"; show; fi

setup "4|1" "2|2|0|0|0" 1 1 300; run
if [ $rc -eq 1 ] && has "GATE FAILS: 1 unlabelled value(s)" && has "oldest held row: 5m0s (300 s)" \
   && has "HELD-ROWS: 2 OLDEST-HELD-AGE-S: 300"; then
  pass "(l) held and unlabelled together: rc 1, the held count and age still printed"
else fail "(l) rc=$rc"; show; fi

setup "1|1" "0|0|0|0|0" 1 1 11520; run
if [ $rc -eq 0 ] && [ ! -s "$FK/agesql" ] && has "HELD-ROWS: 0 OLDEST-HELD-AGE-S: none"; then
  pass "(m) no held row: no age query, HELD-ROWS 0 none"
else fail "(m) rc=$rc"; show; fi

# THE KEY-FILTER MODE. Every case above ran with the variable unset (off).
key_sql() { grep -qF "LIKE 'refused:%'" "$FK/heldsql" && ! grep -qF "cardinality" "$FK/heldsql"; }
shape_sql() { grep -qF "cardinality(releasable_to) = 0" "$FK/heldsql"; }

setup "3|1" "2|2|0|0|0" 1; run
if [ $rc -eq 0 ] && has "key filter: off, read from deploy/openddil-pep container pep (OPENDDIL_LABEL_KEY_FILTER not set: the gateway's default)" \
   && has "hidden by the projector's shape only" && has "KEY-FILTER-MODE: off" && shape_sql \
   && grep -qF "get deploy -n openddil openddil-pep" "$FK/getlog"; then
  pass "(n1) off, variable unset: the mode printed, the shape rule, the root PEP read"
else fail "(n1) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=false; run
if [ $rc -eq 0 ] && has "key filter: off, read from deploy/openddil-pep container pep (OPENDDIL_LABEL_KEY_FILTER=false, which the gateway reads as off)" \
   && has "KEY-FILTER-MODE: off" && shape_sql; then
  pass "(n2) off, variable \"false\": printed as off, the shape rule"
else fail "(n2) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1
out="$(bash "$GATE" --context synthetic-offline-ctx -n openddil --tier edge-01 2>&1)"; rc=$?
if has "key filter: off, read from deploy/openddil-tier-pep-edge-01 container pep" \
   && grep -qF "get deploy -n openddil openddil-tier-pep-edge-01" "$FK/getlog" && ! grep -qF " openddil-pep " "$FK/getlog"; then
  pass "(n3) a tier store: the mode read from that tier's PEP, not the root's"
else fail "(n3) rc=$rc"; show; fi

# A held row with a nation (nation set, release list NULL): the shape rule
# does not hide it; the key rule does. Counts: the declared asset's 1|1,
# one held row with no nation, one held row with no release list.
setup "2|2" "2|1|1|0|0" 1; mode env "OPENDDIL_LABEL_KEY_FILTER= TRUE "; run
if [ $rc -eq 0 ] && has "key filter: on, read from deploy/openddil-pep container pep (OPENDDIL_LABEL_KEY_FILTER= TRUE )" \
   && has "hidden by key (a refused: label_key) on every table: the PEP sets no table list" \
   && has "KEY-FILTER-MODE: on" && key_sql && has "(2 HELD: hidden, hold mark)" && has "GATE PASSES"; then
  pass "(o1) on (\" TRUE \"), no table list: the key rule, a held row with a nation or no release list excused"
else fail "(o1) rc=$rc"; show; fi

setup "2|2" "2|1|1|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true OPENDDIL_LABELED_TABLES=other,inventory_items; run
if [ $rc -eq 0 ] && has "on the PEP's nation-filtered tables; others by the projector's shape" && key_sql && has "GATE PASSES"; then
  pass "(o2) on, the table in the labelled list: the key rule"
else fail "(o2) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true OPENDDIL_LABELED_TABLES=other_table; run
if [ $rc -eq 0 ] && has "KEY-FILTER-MODE: on" && shape_sql && has "GATE PASSES"; then
  pass "(o3) on, the table not in the labelled list: the shape rule"
else fail "(o3) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true OPENDDIL_ROLE_SERVED_TABLES=r1; run
if [ $rc -eq 0 ] && has "KEY-FILTER-MODE: on" && shape_sql; then
  pass "(o4) on, only a role list set: the table is not key-filtered, the shape rule"
else fail "(o4) rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true; reasons "refused:other_reason|2"; run
if [ $rc -eq 0 ] && key_sql && has "(2 HELD: hidden, hold mark) by reason: refused:other_reason=2" \
   && has "2 held row(s) excused" && has "GATE PASSES" && ! has "that is not a hold mark"; then
  pass "(o5) on, a refused: key other than the projector's two: HELD and excused"
else fail "(o5) rc=$rc"; show; fi

setup "3|1" "2|2|0|1|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true OPENDDIL_LABELED_TABLES=other_table; run
if [ $rc -eq 1 ] && has "<-- 1 HELD BUT NOT HIDDEN" && has "the key filter is on"; then
  pass "(o6) on, marked but not hidden on a shape-rule table: rc 1, the mode named"
else fail "(o6) rc=$rc"; show; fi

# A held row with both columns NULL: only the key rule hides it, and both of
# its NULLs come off the counts (the declared asset's 1|1 plus this row's).
setup "2|2" "1|1|1|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true; run
if [ $rc -eq 0 ] && key_sql && has "(1 HELD: hidden, hold mark)" && has "GATE PASSES" && ! has "<-- UNLABELLED"; then
  pass "(o7) on, a held row with no nation and no release list: both NULLs excused"
else fail "(o7) rc=$rc"; show; fi

# CANNOT TELL: rc 3, nothing judged.
ct() { # label, then mode args
  local l="$1"; shift
  setup "3|1" "2|2|0|0|0" 1; mode "$@"; run
  if [ $rc -eq 3 ] && has "cannot tell the label-key filter mode from deploy/openddil-pep" && has "GATE NOT RUN" \
     && [ ! -s "$FK/heldsql" ] && ! has "GATE PASSES"; then
    pass "(p) cannot tell, $l: rc 3"
  else fail "(p) $l rc=$rc"; show; fi
}
ct "no Deployment" env nodeploy
ct "no pep container" env names:sidecar
ct "set from a reference" env vf:OPENDDIL_LABEL_KEY_FILTER
ct "set twice" env OPENDDIL_LABEL_KEY_FILTER=true dup:OPENDDIL_LABEL_KEY_FILTER
ct "unset with envFrom" env envfrom
ct "on, the labelled list from a reference" env OPENDDIL_LABEL_KEY_FILTER=true vf:OPENDDIL_LABELED_TABLES
ct "on, a table list unset with envFrom" env OPENDDIL_LABEL_KEY_FILTER=true envfrom

# REASONS. Any refused: key is a hold mark; the held count is split by key.
# Counts: the declared asset's 1|1 plus three held rows with no nation.
THREE=("refused:dimension_undeclared|1" "refused:label_record_unlabelled|1" "refused:no_label_record|1")
setup "4|1" "3|3|0|0|0" 1; reasons "${THREE[@]}"; run
if [ $rc -eq 0 ] && has "HELD (a named exception, not a failure): 3 row(s)" \
   && has "  held by reason: refused:dimension_undeclared 1" \
   && has "  held by reason: refused:label_record_unlabelled 1" \
   && has "  held by reason: refused:no_label_record 1" \
   && [ "$(grep -c 'held by reason:' <<<"$out")" = 3 ] \
   && has "(3 HELD: hidden, hold mark) by reason: refused:dimension_undeclared=1, refused:label_record_unlabelled=1, refused:no_label_record=1" \
   && grep -qF "LIKE 'refused:%' AND (originator_nation IS NULL" "$FK/reasonsql" \
   && grep -qF "asset_id NOT IN ('synth:fixture:1')" "$FK/reasonsql" \
   && grep -qF "CASE WHEN label_key ~ '^refused:[A-Za-z0-9_.:-]{1,80}\$' THEN label_key ELSE 'refused:<not printable>' END" "$FK/reasonsql" \
   && grep -qF "GROUP BY 1 ORDER BY 1" "$FK/reasonsql" && has "GATE PASSES"; then
  pass "(q) three reasons, one no code names: rc 0, HELD 3, printed by reason"
else fail "(q) rc=$rc"; show; fi

unprintable() { # label, key, a fragment of the key that must not be printed
  setup "3|1" "2|2|0|0|0" 1; reasons "$2|1" "refused:no_label_record|1"; run
  if [ $rc -eq 0 ] && has "HELD (a named exception, not a failure): 2 row(s)" \
     && has "  held by reason: refused:<not printable> 1" && has "  held by reason: refused:no_label_record 1" \
     && has "refused:<not printable>=1" && ! has "$3" && has "GATE PASSES"; then
    pass "(r) unprintable reason, $1: rc 0, counted, not printed"
  else fail "(r) $1 rc=$rc"; show; fi
}
unprintable "space and semicolon" "refused:bad key;drop" "bad key"
unprintable "control character" $'refused:bad\033[31mkey' $'\033'
unprintable "81 characters" "refused:$(printf 'z%.0s' {1..81})" "zzzz"
unprintable "a bar in the key" "refused:left|right" "left"

# The database maps an unprintable key (a newline in it, say) before the
# answer leaves it; the gate counts that mapped line like any other.
setup "3|1" "2|2|0|0|0" 1; reasons "refused:<not printable>|1" "refused:no_label_record|1"; run
if [ $rc -eq 0 ] && has "  held by reason: refused:<not printable> 1" && has "  held by reason: refused:no_label_record 1" \
   && has "HELD (a named exception, not a failure): 2 row(s)" && has "GATE PASSES"; then
  pass "(r) the database's own unprintable line: rc 0, counted once"
else fail "(r) mapped line rc=$rc"; show; fi

setup "3|1" "2|2|0|0|0" 1; reasons "refused:no_label_record|1"; run
if [ $rc -eq 3 ] && has "sum to 1, not the 2 held" && has "GATE NOT RUN" && ! has "GATE PASSES"; then
  pass "(s1) reasons sum short of the held count: rc 3"
else fail "(s1) rc=$rc"; show; fi
for bad in "refused:no_label_record" "refused:no_label_record|two" "ERROR:  relation does not exist" ""; do
  setup "3|1" "2|2|0|0|0" 1; reasons "$bad"; run
  if [ $rc -eq 3 ] && has "is not <key>|<count>" && has "GATE NOT RUN" && ! has "GATE PASSES"; then
    pass "(s2) malformed reason answer '$bad': rc 3"
  else fail "(s2) '$bad' rc=$rc"; show; fi
done

setup "1|1" "1|0|0|0|0" 1; mode env OPENDDIL_LABEL_KEY_FILTER=true; reasons "refused:dimension_undeclared|1"; run
if [ $rc -eq 0 ] && key_sql && has "(1 HELD: hidden, hold mark) by reason: refused:dimension_undeclared=1" \
   && has "  held by reason: refused:dimension_undeclared 1" && has "1 held row(s) excused" && has "GATE PASSES" \
   && ! grep -qF "cardinality" "$FK/reasonsql"; then
  pass "(t) on, an unnamed reason on a row keeping nation and release list: HELD, excused, by reason"
else fail "(t) rc=$rc"; show; fi

setup "1|1" "0|0|0|1|0" 1; reasons "refused:dimension_undeclared|1"; run
if [ $rc -eq 1 ] && has "<-- 1 HELD BUT NOT HIDDEN" \
   && has "GATE FAILS: 1 row(s) carry the projector's hold mark but are NOT hidden: inventory_items" \
   && has "inventory_items [asset_id] synth:heldvisible:1" && ! has "GATE PASSES" \
   && grep -qF "COALESCE(label_key,'') LIKE 'refused:%' AND NOT (originator_nation IS NULL" "$FK/heldsql"; then
  pass "(u) off, an unnamed reason on a row keeping a nation: rc 1, HELD BUT NOT HIDDEN, named"
else fail "(u) rc=$rc"; show; fi

setup "1|1" "0|0|0|0|0" 1; run
if [ $rc -eq 0 ] && [ ! -s "$FK/reasonsql" ] && ! has "held by reason:" && ! has "by reason"; then
  pass "(v) no held row: no reason query, no reason line"
else fail "(v) rc=$rc"; show; fi

if [ -s "$FK/nocontext" ]; then fail "a kubectl call named no context: $(head -1 "$FK/nocontext")"; fi
if [ -s "$FK/currentcontext" ]; then fail "the current context was read"; fi

echo
[ "$FAIL" -eq 0 ] && echo "test-completeness-held-rows.sh: ALL PASS" || echo "test-completeness-held-rows.sh: AT LEAST ONE FAILURE" >&2
exit "$FAIL"
