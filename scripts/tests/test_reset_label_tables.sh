#!/usr/bin/env bash
# ===========================================================================
# test_reset_label_tables.sh -- offline proof that reset-scenario.sh knows the
# label slice's six new tables, against the script's REAL functions (sourced
# via RESET_SCENARIO_SOURCE_ONLY, as test_reset_clear_declarations.sh does).
# No cluster: every read is stubbed.
#
#   1. keep mode: the four declaration tables / two topics are KEPT_*; clear: empty.
#   2. phase 6, tables present: history + site_declaration skipped in keep, deleted in clear.
#   3. phase 6, tables absent: "(table not present, skipped)", no DELETE.
#   4. delete_table on each label table halts (exit 2) naming EXCLUDED_TABLES.
#   5. quick SQL: keep omits both declaration tables, clear guards each with
#      to_regclass; no line names a label table; quick_refuse_excluded halts
#      if a label table is appended to TABLES.
#   6. phase 1 records the kept counts; phase 8 verify: UNCHANGED / FAIL.
#   7. capture pass: site-declarations left out in keep, kept in clear.
#   8. bash -n.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT:-$HERE/../reset-scenario.sh}"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

LABEL_TABLES="label_policy label_policy_held label_registry label_refusal"
NEW_TABLES="asset_declaration_history site_declaration"

# run_case VALUE PRESENT BODY -- PRESENT=yes: all six new tables exist on the
# stubbed store; PRESENT=no: none of them does.
run_case() {
  local val="$1" present="$2" body="$3"
  (
    if [ "$val" = "UNSET" ]; then unset RESET_CLEAR_DECLARATIONS; else export RESET_CLEAR_DECLARATIONS="$val"; fi
    NS=openddil; RELEASE=openddil; export NS RELEASE
    RESET_SCENARIO_SOURCE_ONLY=1; export RESET_SCENARIO_SOURCE_ONLY
    set --
    # shellcheck source=../reset-scenario.sh
    . "$SCRIPT" >/dev/null
    set +e
    DRY_RUN=true
    POSTGRES_PODS=(pg-a)
    REDPANDA_PODS=(rp-a)
    RESTATE_PODS=()
    ELECTRIC_PODS=()
    PRESENT="$present"
    PG_COUNT_HISTORY=5
    PG_COUNT_SITE=4
    pg_table_exists() {
      case "$2" in
        asset_declaration_history|site_declaration|label_policy|label_policy_held|label_registry|label_refusal)
          [ "$PRESENT" = yes ] ;;
        *) return 0 ;;
      esac
    }
    pg_query() { echo "2026-01-01T00:00:00Z"; }
    pg_count() {
      case "$2" in
        asset_declaration_history) echo "$PG_COUNT_HISTORY" ;;
        site_declaration) echo "$PG_COUNT_SITE" ;;
        *) echo 0 ;;
      esac
    }
    restate_count() { echo 0; }
    measure_restate_cadence() { echo 30; }
    baseline_electric() { :; }
    broker_topics() { printf 'asset-declarations\nsite-declarations\nasset-fielding\n'; }
    topic_partitions() { echo "0 4 4"; }
    topic_policy() { echo compact; }
    topic_shape() { echo "p=1 r=1"; }
    topic_dynamic_config() { echo "cleanup.policy=compact"; }
    TOPIC_CAPTURE_DIR="$(mktemp -d)"
    PRODUCER_DEPLOYS=()
    eval "$body"
  )
}

# --- 1. arrays ---------------------------------------------------------------
for v in UNSET 0; do
  o="$(run_case "$v" yes 'echo "T=${KEPT_TABLES[*]} P=${KEPT_TOPICS[*]}"')"
  [ "$o" = "T=asset_declaration asset_correlation asset_declaration_history site_declaration P=asset-declarations site-declarations" ] \
    && pass "1: value '$v' keeps four tables, two topics" || fail "1: value '$v' -> $o"
done
o="$(run_case 1 yes 'echo "T=${KEPT_TABLES[*]:-} P=${KEPT_TOPICS[*]:-}"')"
[ "$o" = "T= P=" ] && pass "1: value 1 clears (both arrays empty)" || fail "1: value 1 -> $o"

# --- 2. phase 6, tables present -----------------------------------------------
o="$(run_case UNSET yes 'phase6_stores')"
ok=1
for t in $NEW_TABLES; do
  echo "$o" | grep -q "$t .*skipped (kept: clearExerciseDeclarations=false)" || ok=0
  echo "$o" | grep -q "DELETE FROM $t" && ok=0
done
[ "$ok" = 1 ] && pass "2: keep: both new tables skipped (kept), no DELETE" || fail "2: keep phase6: $o"
o="$(run_case 1 yes 'phase6_stores')"
ok=1
for t in $NEW_TABLES; do echo "$o" | grep -q "DELETE FROM $t on pg-a" || ok=0; done
echo "$o" | grep -q 'skipped (kept' && ok=0
[ "$ok" = 1 ] && pass "2: clear: both new tables deleted" || fail "2: clear phase6: $o"

# --- 3. phase 6, tables absent ------------------------------------------------
for v in UNSET 1; do
  o="$(run_case "$v" no 'phase6_stores')"
  ok=1
  case "$v" in
    1) for t in $NEW_TABLES; do echo "$o" | grep -q "$t .*(table not present, skipped)" || ok=0; done ;;
    *) for t in $NEW_TABLES; do echo "$o" | grep -q "$t .*skipped (kept" || ok=0; done ;;
  esac
  for t in $NEW_TABLES $LABEL_TABLES; do echo "$o" | grep -q "DELETE FROM $t" && ok=0; done
  [ "$ok" = 1 ] && pass "3: mode '$v', tables absent: no DELETE names them" || fail "3: mode '$v': $o"
done
# The spec's "each prints (table not present, skipped)" holds where the table
# is not kept (clear mode); in keep mode the kept line comes first by design.

# --- 4. delete_table refuses the label tables ---------------------------------
for v in UNSET 1; do
  for t in $LABEL_TABLES; do
    o="$(run_case "$v" yes "delete_table pg-a $t; echo AFTER" 2>&1)"; rc=$?
    [ "$rc" -eq 2 ] && ! echo "$o" | grep -q AFTER && echo "$o" | grep -q 'EXCLUDED_TABLES' \
      && pass "4: mode '$v': delete_table $t halts (exit 2)" || fail "4: mode '$v' $t rc=$rc out=$o"
  done
done

# --- 5. quick mode ------------------------------------------------------------
o="$(run_case UNSET yes 'quick_stores_sql pg-a')"
ok=1
for t in $NEW_TABLES; do
  echo "$o" | grep -q -- "-- $t: skipped" || ok=0
  echo "$o" | grep -q "DELETE FROM $t" && ok=0
done
for t in $LABEL_TABLES; do echo "$o" | grep -q "$t" && ok=0; done
[ "$ok" = 1 ] && pass "5: keep: quick SQL skips both declaration tables, names no label table" || fail "5: quick keep: $o"
o="$(run_case 1 yes 'quick_stores_sql pg-a')"
ok=1
for t in $NEW_TABLES; do echo "$o" | grep -q "to_regclass('public.${t}') IS NOT NULL THEN DELETE FROM ${t};" || ok=0; done
for t in $LABEL_TABLES; do echo "$o" | grep -q "$t" && ok=0; done
[ "$ok" = 1 ] && pass "5: clear: quick SQL guards and deletes both, names no label table" || fail "5: quick clear: $o"
for t in $LABEL_TABLES; do
  o="$(run_case UNSET yes "TABLES+=($t); quick_refuse_excluded pg-a; echo AFTER" 2>&1)"; rc=$?
  [ "$rc" -eq 2 ] && ! echo "$o" | grep -q AFTER && echo "$o" | grep -q 'EXCLUDED_TABLES' \
    && pass "5: quick_refuse_excluded halts when $t is in TABLES" || fail "5: refuse $t rc=$rc out=$o"
done

# --- 6. baseline + verify ------------------------------------------------------
o="$(run_case UNSET yes 'phase1_baseline >/dev/null; echo "B=${BASE_STORE_COUNT[pg-a|asset_declaration_history]},${BASE_STORE_COUNT[pg-a|site_declaration]}"; verify_stores')"
echo "$o" | grep -q '^B=5,4$' && pass "6: baseline recorded history=5, site_declaration=4" || fail "6: baseline: $o"
ok=1
for t in $NEW_TABLES; do echo "$o" | grep -q "stores pg-a/$t (UNCHANGED, kept.*PASS" || ok=0; done
[ "$ok" = 1 ] && pass "6: verify reports both UNCHANGED (PASS) when equal" || fail "6: verify equal: $o"
o="$(run_case UNSET yes 'phase1_baseline >/dev/null; PG_COUNT_HISTORY=0; PG_COUNT_SITE=0; verify_stores; echo "FAILFLAG=$OVERALL_FAIL"')"
ok=1
for t in $NEW_TABLES; do echo "$o" | grep -q "$t (UNCHANGED.*FAIL" || ok=0; done
echo "$o" | grep -q 'FAILFLAG=1' || ok=0
[ "$ok" = 1 ] && pass "6: verify FAILS when both moved" || fail "6: verify moved: $o"

# --- 7. capture pass ------------------------------------------------------------
o="$(run_case UNSET yes 'phase4_capture_pass >/dev/null; echo "C=${CAPTURED_TOPICS[*]}"')"
[ "$o" = "C=rp-a|asset-fielding" ] && pass "7: keep: site-declarations left out of CAPTURED_TOPICS" || fail "7: keep capture: $o"
o="$(run_case 1 yes 'phase4_capture_pass >/dev/null; echo "C=${CAPTURED_TOPICS[*]}"')"
case "$o" in *"rp-a|site-declarations"*) pass "7: clear: site-declarations captured" ;; *) fail "7: clear capture: $o" ;; esac

# --- 8. syntax -------------------------------------------------------------------
bash -n "$SCRIPT" && pass "8: bash -n passes" || fail "8: bash -n"

if [ "$FAIL" -eq 0 ]; then echo "test_reset_label_tables: ALL PASS"; else echo "test_reset_label_tables: FAILED"; exit 1; fi
