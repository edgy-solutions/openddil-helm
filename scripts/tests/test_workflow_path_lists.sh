#!/usr/bin/env bash
# test_workflow_path_lists.sh -- plants for scripts/check-workflow-path-lists.py
# and for scripts/run-offline-tests.sh, so that neither can pass whatever it is
# handed. No render, no cluster, no network: it reads the workflow and the
# tests list, and runs three one-line scripts of its own.
#
#   A  the check on the checkout as it is: exit 0
#   B  the tests-folder pattern taken out of the pull_request list only:
#      exit 1, FAIL lines for pull_request and none for push
#   C  one line taken off the tests list: exit 1, one FAIL line, that file
#   D  a path entry the check does not read (`!`): exit 2, no PASS line
#   E  no workflow at the path given: exit 2
#   F  the runner: a passing, a known-failing and a first-run line: exit 0
#   G  the runner: a `run` line that fails: exit 1
#   H  the runner: a `known-failing` line that passes: exit 1
#   I  the runner: a test that calls kubectl gets the stand-in, and is counted
#   J  the runner: an empty list and a line of an unknown kind: exit 2
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PY="${PYTHON:-python3}"
CHECK="$ROOT/scripts/check-workflow-path-lists.py"
RUNNER="$ROOT/scripts/run-offline-tests.sh"
WF="$ROOT/.github/workflows/chart-checks.yml"
LIST="$ROOT/scripts/tests/offline-tests.txt"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; FAIL=1; }

# check <label> <args...>: output in $TMP/<label>.out, exit status in RC
check() {
  local label="$1"; shift
  "$PY" "$CHECK" --repo "$ROOT" "$@" > "$TMP/$label.out" 2>&1
  RC=$?
}
count() { grep -c -- "$1" "$2" || true; }

# --- A
check a
[ "$RC" = 0 ] && [ "$(tail -1 "$TMP/a.out")" = "PASS check-workflow-path-lists" ] \
  && ok "A the checkout passes" \
  || { fail "A the checkout does not pass (exit $RC)"; sed 's/^/    | /' "$TMP/a.out" | tail -12; }

# --- B
"$PY" - "$WF" "$TMP/b.yml" <<'PYEOF'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
entry = '      - "scripts/tests/**"\n'
assert s.count(entry) == 2, "plant target not found: the red-check would test nothing"
first = s.index(entry)
second = s.index(entry, first + 1)
open(dst, "w", encoding="utf-8").write(s[:second] + s[second + len(entry):])
PYEOF
if [ -f "$TMP/b.yml" ]; then
  check b --workflow "$TMP/b.yml"
  pr="$(count '^FAIL pull_request: scripts/tests/' "$TMP/b.out")"
  pu="$(count '^FAIL push: ' "$TMP/b.out")"
  [ "$RC" = 1 ] && [ "$pr" -ge 1 ] && [ "$pu" = 0 ] \
    && ok "B a pattern missing from one list fails for that event only ($pr files)" \
    || { fail "B exit $RC, $pr pull_request lines, $pu push lines"; tail -5 "$TMP/b.out" | sed 's/^/    | /'; }
else
  fail "B the plant was not made"
fi

# --- C
victim="$(awk '$1 == "run" { print $2; exit }' "$LIST")"
if [ -n "$victim" ]; then
  awk -v v="$victim" '!($1 == "run" && $2 == v)' "$LIST" > "$TMP/c.txt"
  check c --tests-list "$TMP/c.txt"
  n="$(count '^FAIL ' "$TMP/c.out")"
  [ "$RC" = 1 ] && [ "$n" = 1 ] && grep -q "^FAIL $victim: no workflow step names it" "$TMP/c.out" \
    && ok "C a test taken off the list is named ($victim)" \
    || { fail "C exit $RC, $n FAIL lines, looking for $victim"; tail -5 "$TMP/c.out" | sed 's/^/    | /'; }
else
  fail "C the tests list has no run line to take out"
fi

# --- D
sed 's|      - "scripts/lib/\*\*"|      - "!scripts/lib/**"|' "$WF" > "$TMP/d.yml"
if cmp -s "$WF" "$TMP/d.yml"; then
  fail "D the plant changed nothing"
else
  check d --workflow "$TMP/d.yml"
  [ "$RC" = 2 ] && [ "$(count '^PASS' "$TMP/d.out")" = 0 ] && grep -q '^NOT RUN: ' "$TMP/d.out" \
    && ok "D an entry it cannot read ends 2, not a pass" \
    || { fail "D exit $RC"; tail -3 "$TMP/d.out" | sed 's/^/    | /'; }
fi

# --- E
check e --workflow "$TMP/no-such-workflow.yml"
[ "$RC" = 2 ] && [ "$(count '^PASS' "$TMP/e.out")" = 0 ] \
  && ok "E a missing workflow ends 2" || fail "E exit $RC"

# --- the runner
printf '#!/usr/bin/env bash\necho fine\nexit 0\n' > "$TMP/pass.sh"
printf '#!/usr/bin/env bash\necho "FAIL planted"\nexit 3\n' > "$TMP/fail.sh"
printf '#!/usr/bin/env bash\nkubectl get pods -n anywhere >/dev/null 2>&1\nkubectl get deploy >/dev/null 2>&1\nexit 0\n' > "$TMP/asks.sh"

# runner <label> <list text>: output in $TMP/<label>.out, exit status in RC
runner() {
  printf '%s\n' "$2" > "$TMP/$1.list"
  bash "$RUNNER" "$TMP/$1.list" > "$TMP/$1.out" 2>&1
  RC=$?
}

runner f "# a comment line
run $TMP/pass.sh
known-failing $TMP/fail.sh planted to fail
first-run $TMP/fail.sh not seen yet"
[ "$RC" = 0 ] && [ "$(tail -1 "$TMP/f.out")" = "PASS run-offline-tests" ] \
  && grep -q "^known $TMP/fail.sh still fails, ended 3" "$TMP/f.out" \
  && grep -q "^first $TMP/fail.sh ended 3" "$TMP/f.out" \
  && grep -q "^3 on the list: 1 passed, 1 known failing, first runs 0 passed and 1 failed, 0 printed a SKIP line, 0 FAIL" "$TMP/f.out" \
  && ok "F a pass, a known failure and a first run: exit 0, each on its line" \
  || { fail "F exit $RC"; sed 's/^/    | /' "$TMP/f.out" | tail -8; }

runner g "run $TMP/fail.sh
run $TMP/pass.sh"
[ "$RC" = 1 ] && grep -q "^FAIL $TMP/fail.sh ended 3" "$TMP/g.out" && grep -q '    | FAIL planted' "$TMP/g.out" \
  && grep -q "^ok    $TMP/pass.sh" "$TMP/g.out" \
  && ok "G a failing run line fails the run, its last lines are shown, and the test after it still runs" \
  || { fail "G exit $RC"; sed 's/^/    | /' "$TMP/g.out" | tail -8; }

runner h "known-failing $TMP/pass.sh said to fail"
[ "$RC" = 1 ] && grep -q "^FAIL $TMP/pass.sh is listed as known failing and passed" "$TMP/h.out" \
  && ok "H a known failure that passes fails the run" \
  || { fail "H exit $RC"; sed 's/^/    | /' "$TMP/h.out" | tail -5; }

runner i "run $TMP/asks.sh"
[ "$RC" = 0 ] && grep -q "^ok    $TMP/asks.sh (.*the stand-in kubectl was asked 2 times" "$TMP/i.out" \
  && ok "I a test that calls kubectl reaches the stand-in, and the calls are counted" \
  || { fail "I exit $RC"; sed 's/^/    | /' "$TMP/i.out" | tail -5; }

runner j1 "# nothing but a comment"
r1=$RC
runner j2 "sometimes $TMP/pass.sh"
r2=$RC
[ "$r1" = 2 ] && [ "$r2" = 2 ] && [ "$(count '^PASS' "$TMP/j1.out")" = 0 ] && [ "$(count '^PASS' "$TMP/j2.out")" = 0 ] \
  && ok "J an empty list and an unknown kind end 2" \
  || fail "J exits $r1 and $r2"

if [ "$FAIL" = 0 ]; then echo "PASS test_workflow_path_lists"; else echo "FAILED test_workflow_path_lists"; fi
exit "$FAIL"
