#!/usr/bin/env bash
# ===========================================================================
# test_bundle_loaded.sh -- offline tests for scripts/check-bundle-loaded.sh and
# scripts/check_bundle_loaded.py.
#
# check-bundle-loaded.sh sources lib/require-cluster.sh, which asks kubectl for
# its current context. This test copies the scripts into a scratch tree, so
# the checkout's own .expected-context is never read, puts a stand-in kubectl
# first on PATH, and points KUBECONFIG at a file that does not exist. The
# stand-in answers `config current-context` (the guard's question; FX_CTX
# overrides its answer), `get pods` and `logs` from fixture files, refuses
# every other call with exit 1, and writes every call it gets to a call log,
# so a case can show that nothing was read.
#
# Red checks: the same cases run against two stand-in comparators, one that
# always exits 0 and one that always exits 1 (CHECK_BUNDLE_LOADED_PY
# overrides the comparator); each must fail some cases. Two narrow plants
# follow: a copy of the wrapper with its cluster guard line taken out must
# fail the guard case, and a copy of the comparator that skips lock repos a
# pod did not print must fail the two partial printout cases and still pass
# case 1. The counts print, out of the number of cases counted as they run.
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

# The stand-in kubectl. It reads FX (and FX_CTX, if set) from the environment.
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'printf "%s\n" "$*" >> "$FX/calls"' \
  'case "$1" in' \
  '  config) if [ "$2" = current-context ]; then echo "${FX_CTX:-test-ctx}"; exit 0; fi ;;' \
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
NRUN=0
FAILED=""
QUIET=0
pass() { NRUN=$((NRUN + 1)); [ "$QUIET" = 1 ] || echo "PASS: $1"; }
fail() {
  NRUN=$((NRUN + 1))
  NFAIL=$((NFAIL + 1))
  FAILED="$FAILED ${1%% *}"
  [ "$QUIET" = 1 ] && return 0
  echo "FAIL: $1"
  FAIL=1
}

CMP=""    # comparator override; empty means the real one
WRAP=""   # wrapper override; empty means the real one
FX_CTX="" # the stand-in's current context; empty means test-ctx

# good_logs POD [contracts-sha] [helm-sha]
good_logs() {
  printf '%s\n' \
    "bundle-loader: source helm ${3:-$H}" \
    "bundle-loader: source contracts ${2:-$C}" \
    "bundle-loader: source stack $S" \
    "bundle-loader: source tactical-agents $T" \
    "bundle-loader: source demo $D" > "$FX/logs/$1"
}

# reset_fx: three bundle-loading pods that match the lock, and an empty call log.
reset_fx() {
  rm -f -- "$FX"/logs/* "$FX"/fail/* "$FX/calls"
  : > "$FX/calls"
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
    FX="$FX" ${FX_CTX:+FX_CTX="$FX_CTX"} ${CMP:+CHECK_BUNDLE_LOADED_PY="$CMP"} \
    bash "${WRAP:-$REPO/scripts/check-bundle-loaded.sh}" "$@" 2>&1)"
  RC=$?
}
# run_cmp [args] < input: the comparator alone.
run_cmp() {
  OUT="$(python3 -I "${CMP:-$REPO/scripts/check_bundle_loaded.py}" "$@" 2>&1)"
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
  run_check "$NS_DEFAULT" "$H"
  expect "1 three pods match the lock" 0 '^pods 3, ok 3, differs 0, names-none 0, no-line 0$'

  reset_fx; good_logs pod-b "$OLDC"
  run_check "$NS_DEFAULT" "$H"
  expect "2 an older contracts sha" 1 "^pod-b DIFFERS contracts $OLDC want $C"

  reset_fx; printf '%s\n' 'bundle-loader: this bundle names no sources' > "$FX/logs/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "3 a bundle that names no sources" 1 '^pod-b NAMES-NONE '

  reset_fx; printf '%s\n' 'copied the config' > "$FX/logs/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "4 a pod with no loader line" 1 '^pod-b NO-LINE '

  reset_fx; : > "$FX/fail/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "5 a logs call that fails" 1 '^pod-b NO-LINE '

  reset_fx; printf '%s\n' "bundle-loader: source helm $H" "bundle-loader: source contracts $C dirty" \
    "bundle-loader: source stack $S" "bundle-loader: source tactical-agents $T" \
    "bundle-loader: source demo $D" > "$FX/logs/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "6 a dirty line" 1 '^pod-b DIFFERS .*dirty'

  reset_fx
  run_check "$NS_DEFAULT" "$OTHERH"
  expect "7 the helm commit differs" 1 "^pod-a DIFFERS helm $H want $OTHERH"

  # 8a: no helm commit given. The wrapper refuses with its usage line before
  # the cluster guard runs, so the stand-in is never called.
  reset_fx
  run_check "$NS_DEFAULT"
  if [ "$RC" = 2 ] && printf '%s\n' "$OUT" | grep -q '^usage: check-bundle-loaded.sh <namespace> <helm-commit>$' \
     && [ ! -s "$FX/calls" ] && ! printf '%s\n' "$OUT" | grep -q ' OK '; then
    pass "8a no helm commit: refused with the usage line, nothing read"
  else
    fail "8a no helm commit (rc=$RC, $(wc -l < "$FX/calls") stand-in calls)"
    [ "$QUIET" = 1 ] || printf '%s\n' "$OUT" | tail -n 4
  fi

  # 8b: the comparator alone, without --helm, on pods that printed no helm line.
  run_cmp --lock "$REPO/bundle-sources.lock" < <(printf 'pod-a\tbundle-loader: source contracts %s\npod-a\tbundle-loader: source stack %s\npod-a\tbundle-loader: source tactical-agents %s\npod-a\tbundle-loader: source demo %s\n' "$C" "$S" "$T" "$D")
  if [ "$RC" = 2 ] && ! printf '%s\n' "$OUT" | grep -q ' OK '; then
    pass "8b no --helm: the comparator refuses and no pod reads OK"
  else
    fail "8b no --helm (rc=$RC, want 2 and no OK)"
    [ "$QUIET" = 1 ] || printf '%s\n' "$OUT" | tail -n 4
  fi

  reset_fx; printf 'pod-a\tbundle-loader \npod-b\twait-for-db bundle-loader \npod-c\tbundle-loader \nother\tinit-x \n' > "$FX/pods.txt"
  run_check "$NS_DEFAULT" "$H"
  if [ "$RC" = 0 ] && ! printf '%s\n' "$OUT" | grep -q '^other ' && printf '%s\n' "$OUT" | grep -q '^pods 3, ok 3,'; then
    pass "9 a pod without a bundle-loader is ignored and not counted"
  else
    fail "9 a pod without a bundle-loader (rc=$RC)"
  fi

  reset_fx; printf 'other\tinit-x \n' > "$FX/pods.txt"
  run_check "$NS_DEFAULT" "$H"
  expect "10 no bundle-loading pods" 2 '.'

  printf '%s\n' 'contracts not-a-sha' > "$TMP/bad.lock"
  run_cmp --lock "$TMP/bad.lock" --helm "$H" < <(printf 'pod-a\t#pod\n')
  expect "11 a malformed lock" 2 'lock line 1 is malformed'

  # 12: the cluster guard refuses (the stand-in names another context). Only the
  # guard's own question reaches the stand-in: no get, no logs.
  reset_fx; FX_CTX="other-ctx"
  run_check "$NS_DEFAULT" "$H"
  FX_CTX=""
  if [ "$RC" = 78 ] && printf '%s\n' "$OUT" | grep -q 'REFUSING TO RUN: wrong cluster' \
     && [ "$(cat "$FX/calls")" = "config current-context" ]; then
    pass "12 the cluster guard refuses: no pod or log read"
  else
    fail "12 the cluster guard refuses (rc=$RC, calls: $(paste -sd, "$FX/calls"))"
    [ "$QUIET" = 1 ] || printf '%s\n' "$OUT" | tail -n 4
  fi

  # 13: a pod that printed some of the five lines.
  reset_fx; printf '%s\n' "bundle-loader: source helm $H" "bundle-loader: source contracts $C" \
    "bundle-loader: source stack $S" > "$FX/logs/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "13 a partial printout" 1 "^pod-b DIFFERS tactical-agents missing want $T; demo missing want $D$"

  # 14: a pod that printed only its helm line.
  reset_fx; printf '%s\n' "bundle-loader: source helm $H" > "$FX/logs/pod-b"
  run_check "$NS_DEFAULT" "$H"
  expect "14 only the helm line" 1 "^pod-b DIFFERS contracts missing want $C; stack missing want $S; tactical-agents missing want $T; demo missing want $D$"
}

NS_DEFAULT="openddil"

# ---- the real comparator ----------------------------------------------------
cases
M="$NRUN"

# ---- red checks -------------------------------------------------------------
printf '%s\n' 'import sys' 'sys.stdin.read()' 'print("stand-in")' 'sys.exit(0)' > "$TMP/always0.py"
printf '%s\n' 'import sys' 'sys.stdin.read()' 'print("stand-in")' 'sys.exit(1)' > "$TMP/always1.py"
QUIET=1
for name in always0 always1; do
  CMP="$TMP/$name.py"
  NFAIL=0; NRUN=0; FAILED=""
  cases
  N="$NFAIL"
  QUIET=0
  if [ "$N" -ge 1 ]; then
    pass "red: the stand-in comparator that always exits ${name#always} fails $N of $NRUN cases"
  else
    fail "red: the stand-in comparator that always exits ${name#always} passed every case"
  fi
  QUIET=1
done
CMP=""

# The wrapper with its guard line taken out: case 12 must fail.
sed '/^\. .*lib\/require-cluster\.sh/d' "$REPO/scripts/check-bundle-loaded.sh" > "$REPO/scripts/check-bundle-loaded-noguard.sh"
QUIET=0
if cmp -s "$REPO/scripts/check-bundle-loaded.sh" "$REPO/scripts/check-bundle-loaded-noguard.sh"; then
  fail "red: guard plant target not found, the plant would test nothing"
else
  QUIET=1; WRAP="$REPO/scripts/check-bundle-loaded-noguard.sh"
  NFAIL=0; NRUN=0; FAILED=""
  cases
  WRAP=""; QUIET=0
  case " $FAILED " in
    *" 12 "*) pass "red: the wrapper without its guard fails case 12 (failed:$FAILED, of $NRUN)" ;;
    *) fail "red: the wrapper without its guard passed case 12 (failed:${FAILED:- none})" ;;
  esac
fi

# The comparator that skips lock repos a pod did not print: 13 and 14 must
# fail, and case 1 must still pass.
sed 's/^            diffs.append("%s missing want %s" % (repo, want))$/            pass/' \
  "$REPO/scripts/check_bundle_loaded.py" > "$TMP/skip-missing.py"
if cmp -s "$REPO/scripts/check_bundle_loaded.py" "$TMP/skip-missing.py"; then
  fail "red: missing-repo plant target not found, the plant would test nothing"
else
  QUIET=1; CMP="$TMP/skip-missing.py"
  NFAIL=0; NRUN=0; FAILED=""
  cases
  CMP=""; QUIET=0
  if [[ " $FAILED " == *" 1 "* ]]; then
    fail "red: the missing-repo plant fails case 1 too, so it is not narrow (failed:$FAILED)"
  elif [[ " $FAILED " == *" 13 "* && " $FAILED " == *" 14 "* ]]; then
    pass "red: the comparator that skips missing repos fails cases 13 and 14 (failed:$FAILED, of $NRUN)"
  else
    fail "red: the comparator that skips missing repos passed case 13 or 14 (failed:${FAILED:- none})"
  fi
fi
QUIET=0

if [ "$FAIL" = 0 ]; then
  echo "all bundle loaded checks passed ($M cases)"
else
  echo "bundle loaded checks FAILED"
fi
exit "$FAIL"
