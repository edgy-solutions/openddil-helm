#!/usr/bin/env bash
# ===========================================================================
# test_bundle_loaded.sh -- offline tests for scripts/check-bundle-loaded.sh and
# scripts/check_bundle_loaded.py.
#
# check-bundle-loaded.sh sources lib/require-cluster.sh, which asks kubectl for
# its current context. This test copies the scripts into a scratch tree, so
# the checkout's own .expected-context is never read, puts a stand-in kubectl
# first on PATH, and points KUBECONFIG at a file that does not exist. The
# stand-in answers `config current-context` (the guard's question), `get pods`
# and `logs` from fixture files and refuses every other call with exit 1.
#
# Red check: the same cases run against two stand-in comparators, one that
# always exits 0 and one that always exits 1 (CHECK_BUNDLE_LOADED_PY
# overrides the comparator). Each must fail some cases; the counts print.
# No network, no cluster, no helm.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"

TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP:?}"' EXIT

REPO="$TMP/repo"
BIN="$TMP/bin"
FX="$TMP/fx"
mkdir -p "$REPO/scripts/lib" "$BIN" "$FX/logs" "$FX/fail"
cp "$SRC/lib/require-cluster.sh" "$REPO/scripts/lib/require-cluster.sh"
cp "$SRC/check-bundle-loaded.sh" "$SRC/check_bundle_loaded.py" "$REPO/scripts/"
printf '%s\n' 'test-ctx' > "$REPO/.expected-context"

H=$(printf 'a%.0s' $(seq 1 40))
C=$(printf 'b%.0s' $(seq 1 40))
S=$(printf 'c%.0s' $(seq 1 40))
T=$(printf 'd%.0s' $(seq 1 40))
D=$(printf 'e%.0s' $(seq 1 40))
OLDC=$(printf '1%.0s' $(seq 1 40))
OTHERH=$(printf '2%.0s' $(seq 1 40))

printf '%s\n' '# test lock' "contracts $C" "stack $S" "tactical-agents $T" "demo $D" > "$REPO/bundle-sources.lock"

# The stand-in kubectl. It reads FX from the environment.
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "$1" in' \
  '  config) if [ "$2" = current-context ]; then echo test-ctx; exit 0; fi ;;' \
  '  get) if [ "$2" = pods ]; then cat "$FX/pods.txt"; exit 0; fi ;;' \
  '  logs) pod="$4"' \
  '        if [ -e "$FX/fail/$pod" ]; then echo "error: logs failed" >&2; exit 1; fi' \
  '        cat "$FX/logs/$pod"; exit 0 ;;' \
  'esac' \
  'echo "stand-in kubectl: refused: $*" >&2' \
  'exit 1' > "$BIN/kubectl"
chmod +x "$BIN/kubectl"

FAIL=0
NFAIL=0
QUIET=0
pass() { [ "$QUIET" = 1 ] || echo "PASS: $1"; }
fail() {
  NFAIL=$((NFAIL + 1))
  [ "$QUIET" = 1 ] && return 0
  echo "FAIL: $1"
  FAIL=1
}

CMP=""   # comparator override; empty means the real one

# good_logs POD [contracts-sha] [helm-sha]
good_logs() {
  printf '%s\n' \
    "bundle-loader: source helm ${3:-$H}" \
    "bundle-loader: source contracts ${2:-$C}" \
    "bundle-loader: source stack $S" \
    "bundle-loader: source tactical-agents $T" \
    "bundle-loader: source demo $D" > "$FX/logs/$1"
}

# reset_fx: three bundle-loading pods that match the lock.
reset_fx() {
  rm -f -- "$FX"/logs/* "$FX"/fail/*
  printf 'pod-a\tbundle-loader \npod-b\twait-for-db bundle-loader \npod-c\tbundle-loader \n' > "$FX/pods.txt"
  good_logs pod-a
  good_logs pod-b
  good_logs pod-c
}

OUT=""
RC=0
# run_check [args]: the whole script, stand-in kubectl first on PATH.
run_check() {
  OUT="$(env -u OPENDDIL_EXPECT_CONTEXT PATH="$BIN:$PATH" KUBECONFIG="$TMP/no-such-kubeconfig" \
    FX="$FX" ${CMP:+CHECK_BUNDLE_LOADED_PY="$CMP"} \
    bash "$REPO/scripts/check-bundle-loaded.sh" "$@" 2>&1)"
  RC=$?
}
# expect NAME RC PATTERN
expect() {
  if [ "$RC" = "$2" ] && printf '%s\n' "$OUT" | grep -qE -- "$3"; then
    pass "$1"
  else
    fail "$1 (rc=$RC, want $2 /$3/)"
    [ "$QUIET" = 1 ] || printf '%s\n' "$OUT" | tail -n 4
  fi
}

cases() {
  reset_fx
  run_check
  expect "1 three pods match the lock" 0 '^pods 3, ok 3, differs 0, names-none 0, no-line 0$'

  reset_fx; good_logs pod-b "$OLDC"
  run_check
  expect "2 an older contracts sha" 1 "^pod-b DIFFERS contracts $OLDC want $C"

  reset_fx; printf '%s\n' 'bundle-loader: this bundle names no sources' > "$FX/logs/pod-b"
  run_check
  expect "3 a bundle that names no sources" 1 '^pod-b NAMES-NONE '

  reset_fx; printf '%s\n' 'copied the config' > "$FX/logs/pod-b"
  run_check
  expect "4 a pod with no loader line" 1 '^pod-b NO-LINE '

  reset_fx; : > "$FX/fail/pod-b"
  run_check
  expect "5 a logs call that fails" 1 '^pod-b NO-LINE '

  reset_fx; printf '%s\n' "bundle-loader: source helm $H" "bundle-loader: source contracts $C dirty" \
    "bundle-loader: source stack $S" "bundle-loader: source tactical-agents $T" \
    "bundle-loader: source demo $D" > "$FX/logs/pod-b"
  run_check
  expect "6 a dirty line" 1 '^pod-b DIFFERS .*dirty'

  reset_fx
  run_check "$NS_DEFAULT" "$OTHERH"
  expect "7 --helm differs" 1 "^pod-a DIFFERS helm $H want $OTHERH"

  reset_fx; good_logs pod-b "$C" "$OTHERH"
  run_check
  expect "8 helm differs, --helm not given" 0 '^pods 3, ok 3,'

  reset_fx; printf 'pod-a\tbundle-loader \npod-b\twait-for-db bundle-loader \npod-c\tbundle-loader \nother\tinit-x \n' > "$FX/pods.txt"
  run_check
  if [ "$RC" = 0 ] && ! printf '%s\n' "$OUT" | grep -q '^other ' && printf '%s\n' "$OUT" | grep -q '^pods 3, ok 3,'; then
    pass "9 a pod without a bundle-loader is ignored and not counted"
  else
    fail "9 a pod without a bundle-loader (rc=$RC)"
  fi

  reset_fx; printf 'other\tinit-x \n' > "$FX/pods.txt"
  run_check
  expect "10 no bundle-loading pods" 2 '.'

  printf '%s\n' 'contracts not-a-sha' > "$TMP/bad.lock"
  OUT="$(printf 'pod-a\t#pod\n' | python3 -I "${CMP:-$REPO/scripts/check_bundle_loaded.py}" --lock "$TMP/bad.lock" 2>&1)"
  RC=$?
  expect "11 a malformed lock" 2 '.'
}

NS_DEFAULT="openddil"

# ---- the real comparator ----------------------------------------------------
cases

# ---- red check --------------------------------------------------------------
printf '%s\n' 'import sys' 'sys.stdin.read()' 'print("stand-in")' 'sys.exit(0)' > "$TMP/always0.py"
printf '%s\n' 'import sys' 'sys.stdin.read()' 'print("stand-in")' 'sys.exit(1)' > "$TMP/always1.py"
QUIET=1
for name in always0 always1; do
  CMP="$TMP/$name.py"
  NFAIL=0
  cases
  N="$NFAIL"
  QUIET=0
  if [ "$N" -ge 1 ]; then
    pass "red: the stand-in comparator that always exits ${name#always} fails $N of 11 cases"
  else
    fail "red: the stand-in comparator that always exits ${name#always} passed every case"
  fi
  QUIET=1
done
QUIET=0

if [ "$FAIL" = 0 ]; then
  echo "all bundle loaded checks passed"
else
  echo "bundle loaded checks FAILED"
fi
exit "$FAIL"
