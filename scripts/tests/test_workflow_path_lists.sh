#!/usr/bin/env bash
# test_workflow_path_lists.sh -- plants for scripts/check-workflow-path-lists.py
# and for scripts/run-offline-tests.sh, so that neither can pass whatever it is
# handed. No render, no cluster, no network: it reads the workflow and the
# tests list, and runs one-line scripts of its own.
#
# The check:
#   A  the checkout as it is: exit 0
#   B  the tests-folder pattern taken out of the pull_request list only:
#      exit 1, FAIL lines for pull_request and none for push
#   C  one line taken off the tests list: exit 1, one FAIL line, that file, and
#      the line that says how it is mended
#   D  a path entry the check does not read (`!`): exit 2, no PASS line
#   E  no workflow at the path given: exit 2
#   K  the entry forms `?`, `+` and `[`: exit 2 each
#   L  a paths-ignore list: exit 2
#   M  a workflow that does not parse, one with no jobs, one whose trigger
#      block is a word, one whose steps name no file: exit 2 each
#   N  a line of the tests list that is none of the kinds: exit 2
#   O  a folder that is not a repository: exit 2
#   P  no PyYAML: exit 2
#   Q  the list names a file that is not tracked: exit 1, that file
#   R  a file on the list that also says nothing runs it: exit 1, that file
#   S  the tests-folder pattern taken out of the push list only: exit 1, FAIL
#      lines for push and none for pull_request
#   T  the push trigger with no path list: exit 0, and the count line says that
#      every change starts it
#   AI a push block that is a list and a pull_request block that is a word:
#      exit 2 each, and the line names the block
#
# The runner:
#   F  a passing, a known-failing and a failing first-run line: exit 0, and the
#      last line does not say PASS alone; under GitHub Actions a warning line
#      names the list's line; with no first-run failure the last line is PASS
#   G  a `run` line that fails: exit 1
#   H  a `known-failing` line that passes: exit 1
#   I  a test that calls kubectl gets the stand-in, and is counted
#   J  an empty list and a line of an unknown kind: exit 2
#   U  a known failure that fails some other way: exit 1
#   V  a known failure that fails as expected and in a second case too: exit 1
#   W  a known failure stopped at the time limit: exit 1
#   X  a known failure whose interpreter is missing: exit 1
#   Y  a known-failing line with no expect line, and an expect line with no
#      known-failing line before it: exit 2 each, each for its own reason
#   Z  a first-run line past its date: exit 1 whether the test passes or fails;
#      on the date itself it still cannot fail the run
#   AA a first-run line with no date: exit 2
#   AB a `run` test that prints SKIP and ends 0: passes, and is counted
#   AC a file on the list that is not there: exit 1
#   AD a test sees an empty settings file of the run's own as KUBECONFIG, not
#      the caller's
#   AE an expect line that holds a `#`, in its text or after it: exit 2 and
#      nothing run. Cut at the `#`, the first text would cover every FAIL line
#   AF an expect line with no text: exit 2
#   AG the run prints the date it holds first-run dates against and where the
#      date came from; under GitHub Actions a date from the variable gets a
#      warning line, and a date from the clock does not
#   AH a date that is not in the calendar, on a first-run line or in the
#      variable: exit 2; a leap day that is in it is taken
#
# RED CHECK: CHECK=<path> or RUNNER=<path> runs this against a changed copy.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PY="${PYTHON:-python3}"
CHECK="${CHECK:-$ROOT/scripts/check-workflow-path-lists.py}"
RUNNER="${RUNNER:-$ROOT/scripts/run-offline-tests.sh}"
WF="$ROOT/.github/workflows/chart-checks.yml"
LIST="$ROOT/scripts/tests/offline-tests.txt"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; FAIL=1; }
show() { sed 's/^/    | /' "$1" | tail -"${2:-6}"; }

# check <label> <args...>: output in $TMP/<label>.out, exit status in RC
check() {
  local label="$1"; shift
  "$PY" "$CHECK" --repo "$ROOT" "$@" > "$TMP/$label.out" 2>&1
  RC=$?
}
count() { grep -c -- "$1" "$2" || true; }
# ends2 <case> <label> <what>: the last check ended 2, with a NOT RUN line and no PASS line
ends2() {
  [ "$RC" = 2 ] && [ "$(count '^PASS' "$TMP/$2.out")" = 0 ] && grep -q '^NOT RUN: ' "$TMP/$2.out" \
    && ok "$1 $3 ends 2, not a pass" \
    || { fail "$1 $3: exit $RC"; show "$TMP/$2.out" 3; }
}

# plant.py <workflow> <out> <what> [<arg>]: one change to a copy of the workflow.
# It fails when the thing it changes is not there, so a plant cannot test nothing.
cat > "$TMP/plant.py" <<'PYEOF'
import sys
import yaml

src, dst, what = sys.argv[1:4]
arg = sys.argv[4] if len(sys.argv) > 4 else ""
doc = yaml.safe_load(open(src, encoding="utf-8"))
key = "on" if "on" in doc else True
on = doc[key]
TESTS = "scripts/tests/**"
LIB = "scripts/lib/**"
if what == "form":
    for ev in ("push", "pull_request"):
        paths = on[ev]["paths"]
        paths[paths.index(LIB)] = arg
elif what == "ignore":
    on["push"]["paths-ignore"] = ["docs/**"]
elif what == "nojobs":
    del doc["jobs"]
elif what == "onword":
    doc[key] = "push"
elif what == "nofile":
    seen = 0
    for job in doc["jobs"].values():
        for st in job.get("steps") or []:
            if isinstance(st.get("run"), str):
                st["run"] = "echo nothing"
                seen += 1
    assert seen, "no step with a run text"
elif what == "gap":
    on[arg]["paths"].remove(TESTS)
elif what == "nolist":
    del on[arg]["paths"]
elif what == "blocklist":
    assert isinstance(on[arg], dict), "the block to change is not a mapping"
    on[arg] = ["main"]
elif what == "blockword":
    assert isinstance(on[arg], dict), "the block to change is not a mapping"
    on[arg] = "all"
else:
    raise SystemExit("unknown plant " + what)
yaml.safe_dump(doc, open(dst, "w", encoding="utf-8"), sort_keys=False)
PYEOF
plant() {  # plant <out file> <what> [<arg>]
  local out="$1"; shift
  "$PY" "$TMP/plant.py" "$WF" "$out" "$@" 2> "$TMP/plant.err"
}

# --- A
check a
[ "$RC" = 0 ] && [ "$(tail -1 "$TMP/a.out")" = "PASS check-workflow-path-lists" ] \
  && ok "A the checkout passes" \
  || { fail "A the checkout does not pass (exit $RC)"; show "$TMP/a.out" 12; }

# --- B and S: the pattern out of one list only
gap() {  # gap <case> <event planted> <other event>
  local c="$1" ev="$2" other="$3" there none
  if plant "$TMP/$c.yml" gap "$ev"; then
    check "$c" --workflow "$TMP/$c.yml"
    there="$(count "^FAIL $ev: scripts/tests/" "$TMP/$c.out")"
    none="$(count "^FAIL $other: " "$TMP/$c.out")"
    [ "$RC" = 1 ] && [ "$there" -ge 1 ] && [ "$none" = 0 ] \
      && [ "$(count '^  to mend a path finding: ' "$TMP/$c.out")" = 1 ] \
      && ok "$c a pattern missing from the $ev list fails for that event only ($there files), and says the mend once" \
      || { fail "$c exit $RC, $there $ev lines, $none $other lines"; show "$TMP/$c.out" 5; }
  else
    fail "$c the plant was not made"; show "$TMP/plant.err" 3
  fi
}
gap B pull_request push
gap S push pull_request

# --- C
victim="$(awk '$1 == "run" { print $2; exit }' "$LIST")"
if [ -n "$victim" ]; then
  awk -v v="$victim" '!($1 == "run" && $2 == v)' "$LIST" > "$TMP/c.txt"
  check c --tests-list "$TMP/c.txt"
  n="$(count '^FAIL ' "$TMP/c.out")"
  [ "$RC" = 1 ] && [ "$n" = 1 ] && grep -q "^FAIL $victim: no workflow step names it" "$TMP/c.out" \
    && [ "$(count '^  to mend a test nothing runs: one `run` line' "$TMP/c.out")" = 1 ] \
    && ok "C a test taken off the list is named ($victim), with the mend under it" \
    || { fail "C exit $RC, $n FAIL lines, looking for $victim"; show "$TMP/c.out" 5; }
else
  fail "C the tests list has no run line to take out"
fi

# --- D and K: entry forms the check does not read
form() {  # form <case> <label> <entry>
  if plant "$TMP/$2.yml" form "$3"; then
    check "$2" --workflow "$TMP/$2.yml"
    ends2 "$1" "$2" "an entry it cannot read ($3)"
  else
    fail "$1 the plant was not made"; show "$TMP/plant.err" 3
  fi
}
form D d '!scripts/lib/**'
form K k1 'scripts/lib/?.sh'
form K k2 'scripts/lib/+(a|b).sh'
form K k3 'scripts/lib/[a-z]*.sh'

# --- E
check e --workflow "$TMP/no-such-workflow.yml"
[ "$RC" = 2 ] && [ "$(count '^PASS' "$TMP/e.out")" = 0 ] \
  && ok "E a missing workflow ends 2" || fail "E exit $RC"

# --- L
if plant "$TMP/l.yml" ignore; then
  check l --workflow "$TMP/l.yml"
  ends2 L l "a paths-ignore list"
else
  fail "L the plant was not made"; show "$TMP/plant.err" 3
fi

# --- M
printf 'jobs: [\n' > "$TMP/m1.yml"
check m1 --workflow "$TMP/m1.yml"
ends2 M m1 "a workflow that does not parse"
for what in nojobs onword nofile; do
  if plant "$TMP/m-$what.yml" "$what"; then
    check "m-$what" --workflow "$TMP/m-$what.yml"
    ends2 M "m-$what" "a workflow planted with $what"
  else
    fail "M the plant $what was not made"; show "$TMP/plant.err" 3
  fi
done

# --- N
{ cat "$LIST"; echo "sometimes scripts/tests/test_workflow_path_lists.sh"; } > "$TMP/n.txt"
check n --tests-list "$TMP/n.txt"
ends2 N n "a list line of no kind"

# --- O
mkdir -p "$TMP/not-a-repo"
"$PY" "$CHECK" --repo "$TMP/not-a-repo" --workflow "$WF" > "$TMP/o.out" 2>&1
RC=$?
ends2 O o "a folder that is not a repository"

# --- P
mkdir -p "$TMP/noyaml"
echo 'raise ImportError("planted: no PyYAML here")' > "$TMP/noyaml/yaml.py"
PYTHONPATH="$TMP/noyaml" "$PY" "$CHECK" --repo "$ROOT" > "$TMP/p.out" 2>&1
RC=$?
ends2 P p "no PyYAML"

# --- Q
{ cat "$LIST"; echo "run scripts/tests/no_such_test.sh"; } > "$TMP/q.txt"
check q --tests-list "$TMP/q.txt"
[ "$RC" = 1 ] && [ "$(count '^FAIL ' "$TMP/q.out")" = 1 ] \
  && grep -q '^FAIL .* names scripts/tests/no_such_test.sh, which is not a tracked file' "$TMP/q.out" \
  && ok "Q a listed file that is not tracked is named" \
  || { fail "Q exit $RC"; show "$TMP/q.out" 4; }

# --- R
marked="scripts/tests/compose-kubectl-shim.sh"
if grep -q 'Not run by a workflow:' "$ROOT/$marked" 2>/dev/null; then
  { cat "$LIST"; echo "run $marked"; } > "$TMP/r.txt"
  check r --tests-list "$TMP/r.txt"
  [ "$RC" = 1 ] && [ "$(count '^FAIL ' "$TMP/r.out")" = 1 ] \
    && grep -q "^FAIL $marked is on .* and also says" "$TMP/r.out" \
    && ok "R a file both listed and marked is named" \
    || { fail "R exit $RC"; show "$TMP/r.out" 4; }
else
  fail "R $marked does not carry the mark: the plant would test nothing"
fi

# --- T
if plant "$TMP/t.yml" nolist push; then
  check t --workflow "$TMP/t.yml"
  [ "$RC" = 0 ] && grep -q 'path entries: push has no list, so every change starts it, pull_request [0-9]' "$TMP/t.out" \
    && ok "T a trigger with no path list passes and is said to start on every change" \
    || { fail "T exit $RC"; show "$TMP/t.out" 3; }
else
  fail "T the plant was not made"; show "$TMP/plant.err" 3
fi

# --- AI: a trigger's own block that is not a mapping
if plant "$TMP/ai1.yml" blocklist push && plant "$TMP/ai2.yml" blockword pull_request; then
  check ai1 --workflow "$TMP/ai1.yml"
  r1=$RC
  check ai2 --workflow "$TMP/ai2.yml"
  r2=$RC
  [ "$r1" = 2 ] && [ "$r2" = 2 ] \
    && [ "$(count '^PASS' "$TMP/ai1.out")" = 0 ] && [ "$(count '^PASS' "$TMP/ai2.out")" = 0 ] \
    && grep -q '^NOT RUN: the push block of .* is not one this check can read' "$TMP/ai1.out" \
    && grep -q '^NOT RUN: the pull_request block of .* is not one this check can read' "$TMP/ai2.out" \
    && ok "AI a push block that is a list and a pull_request block that is a word end 2, and the line names the block" \
    || { fail "AI exits $r1 and $r2"; show "$TMP/ai1.out" 3; show "$TMP/ai2.out" 3; }
else
  fail "AI a plant was not made"; show "$TMP/plant.err" 3
fi

# --- the runner
printf '#!/usr/bin/env bash\necho fine\nexit 0\n' > "$TMP/pass.sh"
printf '#!/usr/bin/env bash\necho "FAIL planted"\nexit 3\n' > "$TMP/fail.sh"
printf '#!/usr/bin/env bash\necho "FAIL other"\nexit 3\n' > "$TMP/other.sh"
printf '#!/usr/bin/env bash\necho "FAIL planted"\necho "FAIL second"\nexit 3\n' > "$TMP/two.sh"
printf '#!/usr/bin/env bash\necho "FAIL planted"\nsleep 20\nexit 3\n' > "$TMP/slow.sh"
printf 'print("FAIL planted")\nraise SystemExit(3)\n' > "$TMP/fail.py"
printf '#!/usr/bin/env bash\necho "SKIP: a tool is missing"\nexit 0\n' > "$TMP/skip.sh"
printf '#!/usr/bin/env bash\nkubectl get pods -n anywhere >/dev/null 2>&1\nkubectl get deploy >/dev/null 2>&1\nexit 0\n' > "$TMP/asks.sh"
echo "outer" > "$TMP/outer-kubeconfig"
cat > "$TMP/sees.sh" <<SEOF
#!/usr/bin/env bash
if [ -n "\${KUBECONFIG:-}" ] && [ -f "\$KUBECONFIG" ] && [ ! -s "\$KUBECONFIG" ] && [ "\$KUBECONFIG" != "$TMP/outer-kubeconfig" ]; then
  exit 0
fi
echo "FAIL KUBECONFIG is \${KUBECONFIG:-unset}"
exit 1
SEOF

# runner <label> <list text> [VAR=value ...]: output in $TMP/<label>.out, exit
# status in RC. The date is fixed, and GitHub's variable is off unless handed in.
DAY=2026-06-01
runner() {
  local label="$1" text="$2"; shift 2
  printf '%s\n' "$text" > "$TMP/$label.list"
  env -u GITHUB_ACTIONS OFFLINE_TESTS_TODAY="$DAY" "$@" bash "$RUNNER" "$TMP/$label.list" > "$TMP/$label.out" 2>&1
  RC=$?
}

F_LIST="# a comment line
run $TMP/pass.sh
known-failing $TMP/fail.sh planted to fail
  expect FAIL planted
first-run $TMP/fail.sh 2026-06-30 not seen yet"
runner f "$F_LIST"
[ "$RC" = 0 ] \
  && [ "$(tail -1 "$TMP/f.out")" = "PASS run-offline-tests, except that 1 first run(s) failed: see the lines that begin with first" ] \
  && grep -q "^known $TMP/fail.sh still fails as its line says, ended 3" "$TMP/f.out" \
  && grep -q "^first $TMP/fail.sh ended 3 .*it cannot fail the run through 2026-06-30" "$TMP/f.out" \
  && grep -q "^3 on the list: 1 passed, 1 known failing, first runs 0 passed and 1 failed, 0 printed a SKIP line, 0 FAIL" "$TMP/f.out" \
  && [ "$(count '^::warning' "$TMP/f.out")" = 0 ] \
  && ok "F a pass, a known failure and a failed first run: exit 0, each on its line, and the last line is not PASS alone" \
  || { fail "F exit $RC"; show "$TMP/f.out" 8; }

runner f2 "$F_LIST" GITHUB_ACTIONS=true
[ "$RC" = 0 ] && [ "$(count '^::warning ' "$TMP/f2.out")" = 1 ] \
  && grep -q "^::warning file=.*f2.list,line=5::A first run failed and the job is green: $TMP/fail.sh ended 3" "$TMP/f2.out" \
  && ok "F under GitHub Actions a failed first run prints one warning that names the list's line" \
  || { fail "F (warning) exit $RC"; show "$TMP/f2.out" 4; }

runner f3 "run $TMP/pass.sh
known-failing $TMP/fail.sh planted to fail
  expect FAIL planted
first-run $TMP/pass.sh 2026-06-30 not seen yet"
[ "$RC" = 0 ] && [ "$(tail -1 "$TMP/f3.out")" = "PASS run-offline-tests" ] \
  && grep -q "^first $TMP/pass.sh passed .*make its line a run line; after 2026-06-30 the line fails the run" "$TMP/f3.out" \
  && ok "F with no failed first run the last line is PASS, and a passed first run is told to move" \
  || { fail "F (no failed first run) exit $RC"; show "$TMP/f3.out" 5; }

runner g "run $TMP/fail.sh
run $TMP/pass.sh"
[ "$RC" = 1 ] && grep -q "^FAIL $TMP/fail.sh ended 3" "$TMP/g.out" && grep -q '    | FAIL planted' "$TMP/g.out" \
  && grep -q "^ok    $TMP/pass.sh" "$TMP/g.out" \
  && ok "G a failing run line fails the run, its last lines are shown, and the test after it still runs" \
  || { fail "G exit $RC"; show "$TMP/g.out" 8; }

runner h "known-failing $TMP/pass.sh said to fail
  expect FAIL planted"
[ "$RC" = 1 ] && grep -q "^FAIL $TMP/pass.sh is listed as known failing and passed" "$TMP/h.out" \
  && ok "H a known failure that passes fails the run" \
  || { fail "H exit $RC"; show "$TMP/h.out" 5; }

runner i "run $TMP/asks.sh"
[ "$RC" = 0 ] && grep -q "^ok    $TMP/asks.sh (.*the stand-in kubectl was asked 2 times" "$TMP/i.out" \
  && ok "I a test that calls kubectl reaches the stand-in, and the calls are counted" \
  || { fail "I exit $RC"; show "$TMP/i.out" 5; }

runner j1 "# nothing but a comment"
r1=$RC
runner j2 "sometimes $TMP/pass.sh"
r2=$RC
[ "$r1" = 2 ] && [ "$r2" = 2 ] && [ "$(count '^PASS' "$TMP/j1.out")" = 0 ] && [ "$(count '^PASS' "$TMP/j2.out")" = 0 ] \
  && ok "J an empty list and an unknown kind end 2" \
  || fail "J exits $r1 and $r2"

# known <case> <label> <what> <line the output must hold> <list text> [VAR=value ...]:
# a known-failing line that must turn the run red, with the reason on a line.
known() {
  local c="$1" label="$2" what="$3" want="$4" text="$5"; shift 5
  runner "$label" "$text" "$@"
  [ "$RC" = 1 ] && [ "$(count '^known ' "$TMP/$label.out")" = 0 ] \
    && grep -q "^FAIL .* is listed as known failing and did not fail the way its line says" "$TMP/$label.out" \
    && grep -q -F -- "$want" "$TMP/$label.out" \
    && [ "$(tail -1 "$TMP/$label.out")" = "FAILED run-offline-tests" ] \
    && ok "$c a known failure that $what fails the run" \
    || { fail "$c ($what) exit $RC"; show "$TMP/$label.out" 8; }
}
known U u "fails some other way" "    * no line of its output begins with: FAIL planted" \
"known-failing $TMP/other.sh planted to fail
  expect FAIL planted"
known V v "fails in a second case too" "    * a failure its line does not name: FAIL second" \
"known-failing $TMP/two.sh planted to fail
  expect FAIL planted"
known W w "is stopped at the time limit" "    * it was stopped at the 1s limit" \
"known-failing $TMP/slow.sh planted to fail
  expect FAIL planted" OFFLINE_TEST_TIMEOUT_S=1
known X x "has no interpreter" "    * no line of its output begins with: FAIL planted" \
"known-failing $TMP/fail.py planted to fail
  expect FAIL planted" PYTHON="$TMP/no-such-python"

# and the same python file with its interpreter is a known failure, so X tests the interpreter
runner x2 "known-failing $TMP/fail.py planted to fail
  expect FAIL planted" PYTHON="$PY"
[ "$RC" = 0 ] && [ "$(count '^known ' "$TMP/x2.out")" = 1 ] \
  && ok "X the same file with its interpreter is a known failure" \
  || { fail "X (with its interpreter) exit $RC"; show "$TMP/x2.out" 5; }

runner y1 "known-failing $TMP/fail.sh planted to fail
run $TMP/pass.sh"
r1=$RC
runner y2 "run $TMP/pass.sh
  expect FAIL planted"
r2=$RC
[ "$r1" = 2 ] && [ "$r2" = 2 ] && [ "$(count '^ok\|^known\|^PASS' "$TMP/y1.out")" = 0 ] && [ "$(count '^ok\|^known\|^PASS' "$TMP/y2.out")" = 0 ] \
  && grep -q '^NOT RUN: .* line 1: a known-failing line is followed by at least one expect line' "$TMP/y1.out" \
  && grep -q '^NOT RUN: .* line 2: an expect line comes after a known-failing line' "$TMP/y2.out" \
  && ok "Y a known-failing line with no expect line, and an expect line after another kind, end 2 with nothing run, each for its own reason" \
  || { fail "Y exits $r1 and $r2"; show "$TMP/y1.out" 3; show "$TMP/y2.out" 3; }

runner z1 "first-run $TMP/pass.sh 2026-05-31 seen long ago"
r1=$RC
runner z2 "first-run $TMP/fail.sh 2026-05-31 seen long ago"
r2=$RC
runner z3 "first-run $TMP/fail.sh $DAY its last day"
r3=$RC
[ "$r1" = 1 ] && [ "$r2" = 1 ] && [ "$r3" = 0 ] \
  && grep -q "^FAIL $TMP/pass.sh: its first-run date 2026-05-31 has passed (it passed this time" "$TMP/z1.out" \
  && grep -q "^FAIL $TMP/fail.sh: its first-run date 2026-05-31 has passed (it ended 3 this time" "$TMP/z2.out" \
  && grep -q "^first $TMP/fail.sh ended 3" "$TMP/z3.out" \
  && ok "Z a first-run line past its date fails the run, passing or failing; on its date it does not" \
  || { fail "Z exits $r1, $r2 and $r3"; show "$TMP/z1.out" 3; show "$TMP/z2.out" 3; show "$TMP/z3.out" 3; }

runner aa "first-run $TMP/pass.sh not seen yet"
[ "$RC" = 2 ] && [ "$(count '^first\|^PASS' "$TMP/aa.out")" = 0 ] && grep -q '^NOT RUN: .*first-run <file> <YYYY-MM-DD> <why>' "$TMP/aa.out" \
  && ok "AA a first-run line with no date ends 2" \
  || { fail "AA exit $RC"; show "$TMP/aa.out" 3; }

runner ab "run $TMP/skip.sh"
[ "$RC" = 0 ] && grep -q "^ok    $TMP/skip.sh (.*it printed a SKIP line" "$TMP/ab.out" \
  && grep -q "^1 on the list: 1 passed, .* 1 printed a SKIP line, 0 FAIL" "$TMP/ab.out" \
  && ok "AB a run test that prints SKIP and ends 0 passes, and the SKIP is counted" \
  || { fail "AB exit $RC"; show "$TMP/ab.out" 3; }

runner ac "run $TMP/no-such-test.sh
run $TMP/pass.sh"
[ "$RC" = 1 ] && grep -q "^FAIL $TMP/no-such-test.sh: on the list and not in the checkout" "$TMP/ac.out" \
  && grep -q "^ok    $TMP/pass.sh" "$TMP/ac.out" \
  && ok "AC a listed file that is not there fails the run, and the test after it still runs" \
  || { fail "AC exit $RC"; show "$TMP/ac.out" 4; }

runner ad "run $TMP/sees.sh" KUBECONFIG="$TMP/outer-kubeconfig"
[ "$RC" = 0 ] && grep -q "^ok    $TMP/sees.sh" "$TMP/ad.out" \
  && ok "AD a test sees an empty settings file of the run's own, not the caller's" \
  || { fail "AD exit $RC"; show "$TMP/ad.out" 4; }

# AE: cut at the `#`, the first list's text would be "FAIL", which begins the
# line the test prints, and the run would end 0 with a known failure.
runner ae1 "known-failing $TMP/other.sh planted to fail
  expect FAIL #3"
r1=$RC
runner ae2 "known-failing $TMP/fail.sh planted to fail
  expect FAIL planted # as its line says"
r2=$RC
[ "$r1" = 2 ] && [ "$r2" = 2 ] && [ "$(count '^ok\|^known\|^PASS' "$TMP/ae1.out")" = 0 ] && [ "$(count '^ok\|^known\|^PASS' "$TMP/ae2.out")" = 0 ] \
  && grep -q '^NOT RUN: .* line 2: an expect line holds a #' "$TMP/ae1.out" \
  && grep -q '^NOT RUN: .* line 2: an expect line holds a #' "$TMP/ae2.out" \
  && ok "AE an expect line that holds a #, in its text or after it, ends 2 with nothing run" \
  || { fail "AE exits $r1 and $r2"; show "$TMP/ae1.out" 3; show "$TMP/ae2.out" 3; }

runner af "known-failing $TMP/fail.sh planted to fail
  expect"
[ "$RC" = 2 ] && [ "$(count '^ok\|^known\|^PASS' "$TMP/af.out")" = 0 ] \
  && grep -q '^NOT RUN: .* line 2: an expect line names no text' "$TMP/af.out" \
  && ok "AF an expect line with no text ends 2" \
  || { fail "AF exit $RC"; show "$TMP/af.out" 3; }

# AG: the third run hands the variable in empty, which is the same as unset,
# so the date is the clock's; it is read here before and after, for midnight.
runner ag1 "run $TMP/pass.sh"
r1=$RC
runner ag2 "run $TMP/pass.sh" GITHUB_ACTIONS=true
r2=$RC
c1="$(date -u +%F)"
runner ag3 "run $TMP/pass.sh" GITHUB_ACTIONS=true OFFLINE_TESTS_TODAY=
r3=$RC
c2="$(date -u +%F)"
[ "$r1" = 0 ] && [ "$r2" = 0 ] && [ "$r3" = 0 ] \
  && [ "$(count "^today is $DAY, set by OFFLINE_TESTS_TODAY and not read from the clock" "$TMP/ag1.out")" = 1 ] \
  && [ "$(count '^::warning' "$TMP/ag1.out")" = 0 ] \
  && [ "$(count "^::warning::OFFLINE_TESTS_TODAY is set ($DAY)" "$TMP/ag2.out")" = 1 ] \
  && [ "$(count '^::warning' "$TMP/ag2.out")" = 1 ] \
  && { grep -q "^today is $c1 (UTC) by the clock" "$TMP/ag3.out" || grep -q "^today is $c2 (UTC) by the clock" "$TMP/ag3.out"; } \
  && [ "$(count 'OFFLINE_TESTS_TODAY' "$TMP/ag3.out")" = 0 ] && [ "$(count '^::warning' "$TMP/ag3.out")" = 0 ] \
  && ok "AG the run says which date it holds against and where it came from, with a warning line only for a date from the variable" \
  || { fail "AG exits $r1, $r2 and $r3"; show "$TMP/ag1.out" 3; show "$TMP/ag2.out" 4; show "$TMP/ag3.out" 3; }

runner ah1 "first-run $TMP/pass.sh 2026-06-31 not seen yet"
r1=$RC
runner ah2 "first-run $TMP/pass.sh 2027-02-29 not seen yet"
r2=$RC
runner ah3 "first-run $TMP/pass.sh 2028-02-29 not seen yet"
r3=$RC
runner ah4 "run $TMP/pass.sh" OFFLINE_TESTS_TODAY=2026-02-30
r4=$RC
[ "$r1" = 2 ] && [ "$r2" = 2 ] && [ "$r3" = 0 ] && [ "$r4" = 2 ] \
  && grep -q '^NOT RUN: .* line 1: a first-run line is: .* a day that is in the calendar; this one reads: 2026-06-31' "$TMP/ah1.out" \
  && grep -q '^NOT RUN: .* this one reads: 2027-02-29' "$TMP/ah2.out" \
  && grep -q "^first $TMP/pass.sh passed" "$TMP/ah3.out" \
  && grep -q '^NOT RUN: the date to hold first runs against is not a date in the calendar: 2026-02-30' "$TMP/ah4.out" \
  && [ "$(count '^ok\|^first\|^PASS' "$TMP/ah1.out")" = 0 ] && [ "$(count '^ok\|^first\|^PASS' "$TMP/ah2.out")" = 0 ] && [ "$(count '^ok\|^first\|^PASS' "$TMP/ah4.out")" = 0 ] \
  && ok "AH a date that is not in the calendar ends 2, on a first-run line and in the variable; a leap day that is in it is taken" \
  || { fail "AH exits $r1, $r2, $r3 and $r4"; show "$TMP/ah1.out" 2; show "$TMP/ah2.out" 2; show "$TMP/ah3.out" 3; show "$TMP/ah4.out" 2; }

if [ "$FAIL" = 0 ]; then echo "PASS test_workflow_path_lists"; else echo "FAILED test_workflow_path_lists"; fi
exit "$FAIL"
