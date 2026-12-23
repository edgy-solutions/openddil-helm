#!/usr/bin/env bash
# ===========================================================================
# test_reset_source_makes_no_cluster_call.sh -- reading reset-scenario.sh for
# its functions (RESET_SCENARIO_SOURCE_ONLY=1) makes no call to a kubectl
# program.
#
# The script reads pods and deployments at its top level, before the line
# where a sourced read returns. Most of its tests read it before they define a
# stand-in of their own, so without the guard in the script each read asked
# whatever cluster the caller's default context names.
#
# A counting `kubectl` is first on PATH for every case here, so this test
# itself reaches no cluster whatever the script does.
#
# Cases:
#   A. a read with the switch, no stand-in defined: 0 calls to the program.
#   B. after that read the discovery arrays exist and are empty, and the
#      "discovered" line prints zeros and ends with the note that nothing was
#      asked.
#   C. a `kubectl` function defined before the read is what the discovery
#      calls, the program still gets 0 calls, the function is still the
#      test's own afterwards, and the "discovered" line has no note.
#   D. with no function defined before the read, none is left behind.
#   E. the script run as a program with the switch (and --dry-run) says in
#      one line of its own why it stops, and ends 2 before any phase, with 0
#      calls: the switch is no way around the cluster assertion. The shell's
#      complaint about `return` is not what ends it, and neither is main's
#      first check: its refusal of the value this case plants does not print.
#   F. the function that answers nothing is defined once, under the switch
#      and only when the reader has no function of its own. This pins the
#      script's text.
#   G. the real-run half: without the switch the discovery asks the program.
#      A copy of the script sits beside a library folder that holds one file,
#      the one that asserts the cluster, and that file is empty, so the copy
#      runs with no cluster named. It is run with nothing inherited from the
#      caller: its search path is the counting program's folder and the base
#      tool folders, and the client's settings variable names nothing. The
#      case is NOT RUN, and this test then ends 2, unless the name kubectl
#      resolves to the counting program and `bash` and `timeout` are found
#      on that search path. An invalid declarations value stops the run at
#      the first check of main, so no phase starts. The program must have
#      been asked ten times or more, and the "discovered" line has no note.
# Flip: take the guard before the discovery block out of reset-scenario.sh
# and A and E count ten calls each (and F finds no definition); take the line
# that removes the guard's function out and D fails; define the guard's
# function whether or not the caller has one and C and F fail; turn the test
# on the switch round, so that a real run would get the function, and F and G
# fail (G counts no call); take the note off the "discovered" line and B
# fails; take the script's own stop line out and E fails; take only the exit
# after that line out and E fails too, on main's refusal.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT:-$HERE/../reset-scenario.sh}"

T="$(mktemp -d)" || { echo "FAIL: no temp folder"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# The counting stand-in of test_reset_source_makes_no_cluster_call.sh.
# One line a call: an argument may hold a line feed (a jsonpath does).
printf '%s\n' "$(printf '%s' "$*" | tr '\n' ' ')" >> "$COUNT_LOG"
exit 1
STUB
chmod +x "$T/bin/kubectl"

FAIL=0
NOTRUN=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
not_run() { echo "NOT RUN: $1"; NOTRUN=1; }
calls() { if [ -f "$1" ]; then grep -c '' "$1"; else echo 0; fi; }

# read_script NAME BODY -- a fresh bash, the counting stand-in first on PATH,
# the switch set. BODY runs with the script's path as $1. Output to NAME.out,
# the program's calls to NAME.calls.
read_script() {
  PATH="$T/bin:$PATH" COUNT_LOG="$T/$1.calls" FN_LOG="$T/$1.fn" \
    RESET_SCENARIO_SOURCE_ONLY=1 NS=ns RELEASE=rel \
    bash -c "$2" _ "$SCRIPT" > "$T/$1.out" 2>&1
}

# --- A, B, D: no stand-in defined before the read ---------------------------
read_script abd '
  s="$1"; set --
  . "$s"
  set +e +u
  echo "after-read"
  for a in POSTGRES_PODS RESTATE_PODS REDPANDA_PODS ELECTRIC_PODS ELECTRIC_DEPLOYS FAUST_DEPLOYS PRODUCER_DEPLOYS; do
    if declare -p "$a" >/dev/null 2>&1; then eval "n=\${#$a[@]}"; echo "array $a $n"; else echo "array $a missing"; fi
  done
  if declare -F kubectl >/dev/null; then echo "function-left yes"; else echo "function-left no"; fi
'
n="$(calls "$T/abd.calls")"
if grep -qx 'after-read' "$T/abd.out" && [ "$n" = 0 ]; then
  pass "A: a read with the switch made 0 calls to the kubectl program"
else
  fail "A: the read made $n call(s) to the kubectl program (read came back: $(grep -cx 'after-read' "$T/abd.out"))"
  [ -f "$T/abd.calls" ] && sed 's/^/     asked: /' "$T/abd.calls" | head -12
fi
if [ "$(grep -c '^array [A-Z_]* 0$' "$T/abd.out")" = 7 ] \
   && grep -q '^discovered: postgres=0 restate=0 redpanda=0 electric=0 faust=0 producers=0 (not asked: a sourced read, no cluster was read)$' "$T/abd.out"; then
  pass "B: the seven discovery arrays exist and are empty, and the discovered line prints zeros and says nothing was asked"
else
  fail "B: arrays or the discovered line are not as a failed discovery leaves them"
  grep -E '^array |^discovered:' "$T/abd.out" | sed 's/^/     /'
fi
if grep -qx 'function-left no' "$T/abd.out"; then
  pass "D: no kubectl function is left behind after the read"
else
  fail "D: a kubectl function is still defined after the read ($(grep '^function-left' "$T/abd.out"))"
fi

# --- C: the caller's own function, defined first -----------------------------
read_script c '
  s="$1"; set --
  kubectl() { echo "fn ${1:-}" >> "$FN_LOG"; return 1; }
  . "$s"
  set +e +u
  echo "after-read"
  echo "fn-calls-in-read $(grep -c "" "$FN_LOG" 2>/dev/null || echo 0)"
  if declare -F kubectl >/dev/null; then kubectl marker-call; fi
  if grep -qx "fn marker-call" "$FN_LOG" 2>/dev/null; then echo "function-own yes"; else echo "function-own no"; fi
'
n="$(calls "$T/c.calls")"
fn="$(sed -n 's/^fn-calls-in-read //p' "$T/c.out")"
if grep -qx 'after-read' "$T/c.out" && [ "$n" = 0 ] && [ "${fn:-0}" -gt 0 ] && grep -qx 'function-own yes' "$T/c.out" \
   && grep -q '^discovered: .*producers=[0-9][0-9]*$' "$T/c.out"; then
  pass "C: the discovery called the caller's function ($fn times), the program 0 times, the function is still the caller's, and the discovered line has no note"
else
  fail "C: caller's function called ${fn:-?} time(s) in the read, program $n time(s), $(grep '^function-own' "$T/c.out"), discovered line: $(grep '^discovered:' "$T/c.out")"
fi

# --- E: run as a program with the switch -------------------------------------
# The time limit and the value main refuses are for a script that no longer
# stops: such a run then ends at main's first check and not in a phase.
# That check ends 2 as well, with no call and no phase, so a script that
# printed its stop line and then ran on would look the same by its exit
# code: the case also asserts that main's refusal did not print.
PATH="$T/bin:$PATH" COUNT_LOG="$T/e.calls" RESET_SCENARIO_SOURCE_ONLY=1 NS=ns RELEASE=rel \
  RESET_CLEAR_DECLARATIONS=not-a-value \
  timeout 60 bash "$SCRIPT" --dry-run > "$T/e.out" 2>&1
erc=$?
n="$(calls "$T/e.calls")"
stop_line='reset-scenario: stopped: RESET_SCENARIO_SOURCE_ONLY=1 is for a test that reads this file'
main_refusal='RESET_CLEAR_DECLARATIONS has the invalid value'
if [ "$erc" = 2 ] && [ "$n" = 0 ] && ! grep -q '=== PHASE' "$T/e.out" \
   && [ "$(grep -c "^$stop_line" "$T/e.out")" = 1 ] \
   && ! grep -q "$main_refusal" "$T/e.out" \
   && ! grep -q "can only .return. from a function or sourced script" "$T/e.out"; then
  pass "E: run as a program with the switch it said why it stops and ended 2 before any phase, with 0 calls, and main's first check was not reached"
else
  fail "E: run as a program with the switch: rc $erc, $n call(s), phase banners $(grep -c '=== PHASE' "$T/e.out"), its own stop line $(grep -c "^$stop_line" "$T/e.out") time(s), main's refusal $(grep -c "$main_refusal" "$T/e.out") time(s)"
  tail -n 3 "$T/e.out" | sed 's/^/     said: /'
fi

# --- F: the function that answers nothing is defined under the switch only ---
# This case pins the text: one definition in the script, and the line above
# it is the test on the switch and on the reader having no function of its
# own. Case G below shows the real-run half by what a run does.
want_if='if [ "${RESET_SCENARIO_SOURCE_ONLY:-}" = 1 ] && ! declare -F kubectl >/dev/null; then'
defs="$(grep -c '^[[:space:]]*kubectl()' "$SCRIPT")"
above="$(grep -B1 '^[[:space:]]*kubectl()' "$SCRIPT" | head -n 1)"
if [ "$defs" = 1 ] && [ "$above" = "$want_if" ]; then
  pass "F: one kubectl function in the script, defined under the switch and only when the reader has none"
else
  fail "F: $defs kubectl function definition(s) in the script; the line above the first is: $above"
fi

# --- G: without the switch the discovery asks the program --------------------
# The copy's library folder holds one file, empty: the copy asserts no cluster
# and can name none. `env -i` hands the run nothing of the caller's: no
# switch, no exported function, no settings of a cluster client.
mkdir "$T/real" "$T/real/lib"
cp "$SCRIPT" "$T/real/reset-scenario.sh"
: > "$T/real/lib/require-cluster.sh"
GPATH="$T/bin:/usr/bin:/bin"
gk="$(PATH="$GPATH" command -v kubectl 2>/dev/null || true)"
gmiss=""
for tool in bash timeout; do
  PATH="$GPATH" command -v "$tool" >/dev/null 2>&1 || gmiss="$gmiss $tool"
done
if [ "$gk" != "$T/bin/kubectl" ]; then
  not_run "G: the name kubectl resolves to '${gk:-nothing}', not to the counting program, so the run was not made"
elif [ -n "$gmiss" ]; then
  not_run "G: not found on the search path the case hands its run:$gmiss, so the run was not made"
else
  env -i PATH="$GPATH" HOME="$T" KUBECONFIG=/dev/null COUNT_LOG="$T/g.calls" NS=ns RELEASE=rel \
      RESET_CLEAR_DECLARATIONS=not-a-value \
    timeout 60 bash "$T/real/reset-scenario.sh" --dry-run > "$T/g.out" 2>&1
  grc=$?
  n="$(calls "$T/g.calls")"
  if [ "$grc" = 2 ] && [ "$n" -ge 10 ] && ! grep -q '=== PHASE' "$T/g.out" \
     && grep -q '^HALT: RESET_CLEAR_DECLARATIONS has the invalid value' "$T/g.out" \
     && grep -qx 'discovered: postgres=0 restate=0 redpanda=0 electric=0 faust=0 producers=0' "$T/g.out"; then
    pass "G: without the switch the discovery asked the program ($n calls), the discovered line has no note, and the run stopped at its first check, before any phase"
  else
    fail "G: without the switch: rc $grc, $n call(s) to the program, phase banners $(grep -c '=== PHASE' "$T/g.out"), discovered line: $(grep '^discovered:' "$T/g.out")"
    tail -n 3 "$T/g.out" | sed 's/^/     said: /'
  fi
fi

echo
if [ "$FAIL" != 0 ]; then echo "test_reset_source_makes_no_cluster_call: FAILED"; exit 1; fi
if [ "$NOTRUN" != 0 ]; then echo "test_reset_source_makes_no_cluster_call: NOT RUN, a case was not made, and that is not a pass"; exit 2; fi
echo "test_reset_source_makes_no_cluster_call: ALL PASS"
