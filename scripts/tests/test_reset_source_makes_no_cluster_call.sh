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
#      "discovered" line prints zeros.
#   C. a `kubectl` function defined before the read is what the discovery
#      calls, the program still gets 0 calls, and the function is still the
#      test's own afterwards.
#   D. with no function defined before the read, none is left behind.
#   E. the script run as a program with the switch (and --dry-run) ends
#      non-zero before any phase, with 0 calls: the switch is no way around
#      the cluster assertion.
#   F. the function that answers nothing is defined once, under the switch
#      and only when the reader has no function of its own. This pins the
#      script's text: a real run asserts its cluster first and cannot be
#      made here.
# Flip: take the guard before the discovery block out of reset-scenario.sh
# and A and E count ten calls each (and F finds no definition); take the line
# that removes the guard's function out and D fails; define the guard's
# function whether or not the caller has one and C and F fail; turn the test
# on the switch round, so that a real run would get the function, and F fails.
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
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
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
   && grep -q '^discovered: postgres=0 restate=0 redpanda=0 electric=0 faust=0 producers=0$' "$T/abd.out"; then
  pass "B: the seven discovery arrays exist and are empty, and the discovered line prints zeros"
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
if grep -qx 'after-read' "$T/c.out" && [ "$n" = 0 ] && [ "${fn:-0}" -gt 0 ] && grep -qx 'function-own yes' "$T/c.out"; then
  pass "C: the discovery called the caller's function ($fn times), the program 0 times, and the function is still the caller's"
else
  fail "C: caller's function called ${fn:-?} time(s) in the read, program $n time(s), $(grep '^function-own' "$T/c.out")"
fi

# --- E: run as a program with the switch -------------------------------------
PATH="$T/bin:$PATH" COUNT_LOG="$T/e.calls" RESET_SCENARIO_SOURCE_ONLY=1 NS=ns RELEASE=rel \
  bash "$SCRIPT" --dry-run > "$T/e.out" 2>&1
erc=$?
n="$(calls "$T/e.calls")"
if [ "$erc" -ne 0 ] && [ "$n" = 0 ] && ! grep -q '=== PHASE' "$T/e.out"; then
  pass "E: run as a program with the switch it ended $erc before any phase, with 0 calls"
else
  fail "E: run as a program with the switch: rc $erc, $n call(s), phase banners $(grep -c '=== PHASE' "$T/e.out")"
  tail -n 3 "$T/e.out" | sed 's/^/     said: /'
fi

# --- F: the function that answers nothing is defined under the switch only ---
# A real run cannot be made here (it asserts its cluster first), so this case
# pins the text: one definition in the script, and the line above it is the
# test on the switch and on the reader having no function of its own.
want_if='if [ "${RESET_SCENARIO_SOURCE_ONLY:-}" = 1 ] && ! declare -F kubectl >/dev/null; then'
defs="$(grep -c '^[[:space:]]*kubectl()' "$SCRIPT")"
above="$(grep -B1 '^[[:space:]]*kubectl()' "$SCRIPT" | head -n 1)"
if [ "$defs" = 1 ] && [ "$above" = "$want_if" ]; then
  pass "F: one kubectl function in the script, defined under the switch and only when the reader has none"
else
  fail "F: $defs kubectl function definition(s) in the script; the line above the first is: $above"
fi

echo
if [ "$FAIL" = 0 ]; then echo "test_reset_source_makes_no_cluster_call: ALL PASS"; else echo "test_reset_source_makes_no_cluster_call: FAILED"; exit 1; fi
