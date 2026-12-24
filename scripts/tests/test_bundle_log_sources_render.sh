#!/usr/bin/env bash
# ===========================================================================
# test_bundle_log_sources_render.sh -- render tests for bundle.logSources.
#
# With the switch off (the default) no bundle-loader prints anything about the
# bundle's sources. With it on, every bundle-loader's command starts with a
# block that prints each line of /bundle/SOURCES, or says the bundle names
# none. A value that is not a boolean fails the render. The block is also run
# with sh against a 5-line file with no final newline, an empty file and a
# missing file.
#
# Renders go into shell variables and pipes only; nothing rendered is written
# to disk. The red check runs the same steps against a copy of the chart whose
# helper prints nothing when the switch is on: the on-render and the behaviour
# steps must fail there.
#
# CHART can be set to another chart directory. BLS_NO_RED=1 skips the red check.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CHART="${CHART:-$ROOT/openddil-demo}"

if ! command -v helm >/dev/null 2>&1; then
  echo "FAIL: helm needed"
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP:?}"' EXIT

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

MARK='# Sources of this bundle (bundle.logSources).'
NONE='bundle-loader: this bundle names no sources'

# Step 1: the default render has bundle-loaders and prints nothing about sources.
# Prints the loader count on stdout; returns non-zero on a failure.
step_default() {
  local chart="$1" out n s
  out="$(helm template t "$chart" 2>/dev/null)" || return 1
  n="$(printf '%s\n' "$out" | grep -c 'name: bundle-loader$')"
  s="$(printf '%s\n' "$out" | grep -c 'bundle-loader: source')"
  echo "$n"
  [ "$n" -ge 1 ] && [ "$s" = 0 ]
}

# Step 2: with the switch on, every bundle-loader carries the block, and the
# count of loaders equals the default render's. $3.. are extra helm arguments.
step_on() {
  local chart="$1" want="$2" out n b e
  shift 2
  out="$(helm template t "$chart" --set bundle.logSources=true "$@" 2>/dev/null)" || return 1
  n="$(printf '%s\n' "$out" | grep -c 'name: bundle-loader$')"
  b="$(printf '%s\n' "$out" | grep -cF -- "$MARK")"
  e="$(printf '%s\n' "$out" | grep -cF -- "$NONE")"
  echo "$n"
  [ "$n" = "$want" ] && [ "$n" -ge 1 ] && [ "$b" = "$n" ] && [ "$e" = "$n" ]
}

# Step 4: take the block from one rendered command, point it at a temp file
# and run it with sh in the three cases.
step_behaviour() {
  local chart="$1" out blk f got want ok=0
  out="$(helm template t "$chart" --set bundle.logSources=true 2>/dev/null)" || return 1
  blk="$(printf '%s\n' "$out" | awk -v m="$MARK" '
    index($0, m) { on = 1 }
    on { print }
    on && $0 ~ /^ *fi$/ { exit }')"
  [ -n "$blk" ] || return 1
  printf '%s\n' "$blk" | sed "s|/bundle/SOURCES|$TMP/SOURCES|g" > "$TMP/block.sh"
  grep -q "$TMP/SOURCES" "$TMP/block.sh" || return 1

  printf 'helm %s\ncontracts %s\nstack %s\ntactical-agents %s\ndemo %s' \
    aaaa bbbb cccc dddd eeee > "$TMP/SOURCES"
  got="$(sh "$TMP/block.sh" 2>&1)"
  want="$(printf 'bundle-loader: source helm aaaa\nbundle-loader: source contracts bbbb\nbundle-loader: source stack cccc\nbundle-loader: source tactical-agents dddd\nbundle-loader: source demo eeee')"
  [ "$got" = "$want" ] || ok=1

  : > "$TMP/SOURCES"
  got="$(sh "$TMP/block.sh" 2>&1)"
  [ "$got" = "$NONE" ] || ok=1

  rm -f -- "$TMP/SOURCES"
  got="$(sh "$TMP/block.sh" 2>&1)"
  [ "$got" = "$NONE" ] || ok=1
  return "$ok"
}

# ---- 1. default render -------------------------------------------------------
if N0="$(step_default "$CHART")"; then
  pass "1 default render: $N0 bundle-loader containers, none prints sources"
else
  fail "1 default render (loaders: ${N0:-none})"
fi

# ---- 2. switch on, default values and tiers on -------------------------------
# The tier-on argument is the one test_algorithms_render.sh uses.
if N1="$(step_on "$CHART" "$N0")"; then
  pass "2 logSources=true: all $N1 bundle-loaders carry the block"
else
  fail "2 logSources=true (loaders $N1, default $N0)"
fi
NT0="$(helm template t "$CHART" --set tierNode.enabled=true 2>/dev/null | grep -c 'name: bundle-loader$')"
if NT1="$(step_on "$CHART" "$NT0" --set tierNode.enabled=true)"; then
  pass "2 tiers on, logSources=true: all $NT1 bundle-loaders carry the block (default $NT0)"
else
  fail "2 tiers on, logSources=true (loaders $NT1, default $NT0)"
fi

# ---- 3. a string is refused --------------------------------------------------
if helm template t "$CHART" --set-string bundle.logSources=false > /dev/null 2> "$TMP/err.txt"; then
  fail "3 a string value rendered"
elif grep -q 'bundle.logSources' "$TMP/err.txt"; then
  pass "3 a string value fails the render and the error names bundle.logSources"
else
  fail "3 a string value failed without naming bundle.logSources"
fi

# ---- 4. behaviour ------------------------------------------------------------
if step_behaviour "$CHART"; then
  pass "4 the block prints 5 lines in order, and the none line for an empty and a missing file"
else
  fail "4 the block's behaviour"
fi

# ---- 5. red check ------------------------------------------------------------
if [ "${BLS_NO_RED:-0}" != 1 ]; then
  cp -r "$CHART" "$TMP/redchart"
  sed 's/{{- if \.root\.Values\.bundle\.logSources }}/{{- if false }}/' \
    "$CHART/templates/_helpers.tpl" > "$TMP/redchart/templates/_helpers.tpl"
  RED=0
  if RN0="$(step_default "$TMP/redchart")"; then :; else RED=$((RED + 100)); fi
  if step_on "$TMP/redchart" "$RN0" > /dev/null; then :; else RED=$((RED + 1)); fi
  if step_behaviour "$TMP/redchart"; then :; else RED=$((RED + 10)); fi
  if [ "$RED" -ge 100 ]; then
    fail "5 red check: step 1 failed on the broken copy, so it did not run"
  elif [ "$RED" = 11 ]; then
    pass "5 red check: the broken helper fails steps 2 and 4"
  else
    fail "5 red check: the broken helper did not fail steps 2 and 4 (code $RED)"
  fi
fi

if [ "$FAIL" = 0 ]; then
  echo "all bundle log sources render checks passed"
else
  echo "bundle log sources render checks FAILED"
fi
exit "$FAIL"
