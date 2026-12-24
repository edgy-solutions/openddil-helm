#!/usr/bin/env bash
# ===========================================================================
# test_reset_refused_kubectl_cleanup.sh -- offline proof that the refusing
# kubectl's folder (cluster-client-refused.sh) is removed however a test ends.
#
# Each case runs a child shell that sources the helper, then ends one way. The
# folder must be gone, and the helper's watcher with it, within 5 s.
#   A. The check runs, then exit 0.
#   B. exit 3 before the check.
#   C. set -e, and a command fails before the check.
#   D. kill -TERM while the child waits.
#   E. kill -KILL while the child waits.
#   F. kill -TERM to the child's whole process group while it waits, as a
#      job's time limit sends it. The child leads its own group (setsid).
#      Before the signal, the case checks that the watcher is alive and in
#      that group, and signals nothing if either is not so.
#   G. wait with no arguments, then the check, then more work: the child
#      must end by itself within 10 s.
#   H. the check, then more work, with no wait: the child's error output
#      must not report the watcher's end.
# Flip: HELPER=<a copy without the watcher> and B to F fail, each naming the
# folder left behind; A still passes. With a watcher that does not set TERM
# aside, F fails; with one that is not disowned, G fails, and H fails only
# when that watcher is stopped with KILL, as the helper does (bash does not
# report one stopped with TERM, so H passes then); with one outside the
# child's group, F fails and no group is signalled.
# Not covered: a KILL to the whole group, which ends the watcher too (the
# helper's header says so).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${HELPER:-$HERE/cluster-client-refused.sh}"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

# gone_within <seconds> <path or pid>: 0 once the folder or process is gone.
gone_within() {
  local i=0
  while [ "$i" -lt $(($1 * 10)) ]; do
    case "$2" in
      /*) [ -e "$2" ] || return 0 ;;
      *) kill -0 "$2" 2> /dev/null || return 0 ;;
    esac
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

# The child writes DIR, WATCHER and SLEEP lines to $W/<case>.out.
child_body='. "$1"; echo "DIR:$_ccr_dir"; echo "WATCHER:${_ccr_watcher:-}"'

verdict() {  # <case> <label>
  local dir watcher
  dir="$(grep '^DIR:' "$W/$1.out" | cut -c5-)"
  watcher="$(grep '^WATCHER:' "$W/$1.out" | cut -c9-)"
  if [ -z "$dir" ]; then fail "$1: the child printed no folder"; return; fi
  if gone_within 5 "$dir"; then pass "$1: $2: the folder is gone"
  else fail "$1: $2: the folder is left behind: $dir"; rm -rf -- "$dir"; fi
  if [ -n "$watcher" ]; then
    gone_within 5 "$watcher" && pass "$1: the watcher has ended" \
      || { fail "$1: the watcher $watcher is still running"; kill -KILL "$watcher" 2> /dev/null; }
  fi
}

bash -c "$child_body"'; cluster_client_refused_check > /dev/null; exit 0' _ "$HELPER" > "$W/A.out"
verdict A "the check, then exit 0"

bash -c "$child_body"'; exit 3' _ "$HELPER" > "$W/B.out"
verdict B "exit 3 before the check"

bash -c 'set -e; '"$child_body"'; false; cluster_client_refused_check' _ "$HELPER" > "$W/C.out"
verdict C "a failed command under set -e"

for sig in TERM KILL; do
  c=D; [ "$sig" = KILL ] && c=E
  bash -c "$child_body"'; sleep 30 & echo "SLEEP:$!"; wait "$!"' _ "$HELPER" > "$W/$c.out" &
  cpid=$!
  i=0; until grep -q '^SLEEP:' "$W/$c.out" 2> /dev/null || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
  kill -"$sig" "$cpid"
  wait "$cpid" 2> /dev/null
  kill "$(grep '^SLEEP:' "$W/$c.out" | cut -c7-)" 2> /dev/null
  verdict "$c" "kill -$sig"
done

# F: setsid does not fork here, because the child does not lead a group yet,
# so $! is the child and its group. Checked before any group is signalled,
# and so is the watcher: alive, and in the child's group.
setsid bash -c "$child_body"'; sleep 30 & echo "SLEEP:$!"; wait "$!"' _ "$HELPER" > "$W/F.out" &
cpid=$!
i=0; until grep -q '^SLEEP:' "$W/F.out" 2> /dev/null || [ "$i" -ge 50 ]; do sleep 0.1; i=$((i + 1)); done
pgid="$(ps -o pgid= -p "$cpid" | tr -d ' ')"
wpid="$(grep '^WATCHER:' "$W/F.out" | cut -c9-)"
wpgid="$(ps -o pgid= -p "${wpid:-0}" 2> /dev/null | tr -d ' ')"
if [ -z "$wpid" ] || ! kill -0 "$wpid" 2> /dev/null; then
  fail "F: the watcher (${wpid:-none}) was not alive before the signal, so no group was signalled"
  kill -KILL "$cpid" 2> /dev/null
  wait "$cpid" 2> /dev/null
  verdict F "no group signal"
elif [ "$pgid" != "$cpid" ]; then
  fail "F: the child $cpid does not lead its own group (group ${pgid:-none}), so no group was signalled"
  kill -KILL "$cpid" 2> /dev/null
  wait "$cpid" 2> /dev/null
  verdict F "no group signal"
elif [ "$wpgid" != "$pgid" ]; then
  fail "F: the watcher $wpid is in group ${wpgid:-none}, not the child's group $pgid, so no group was signalled"
  kill -KILL "$cpid" 2> /dev/null
  wait "$cpid" 2> /dev/null
  verdict F "no group signal"
else
  kill -TERM -- "-$pgid"
  wait "$cpid" 2> /dev/null
  verdict F "kill -TERM to the whole group"
fi
kill "$(grep '^SLEEP:' "$W/F.out" | cut -c7-)" 2> /dev/null

timeout 10 bash -c "$child_body"'; wait; cluster_client_refused_check > /dev/null; sleep 0.5; echo DONE' _ "$HELPER" > "$W/G.out" 2> "$W/G.err"
rc=$?
if [ "$rc" = 0 ] && grep -q '^DONE' "$W/G.out"; then pass "G: wait with no arguments returned"
else fail "G: the child did not end by itself (rc $rc): wait with no arguments waited for the watcher"; fi
verdict G "wait, the check, then more work"

# H: no wait, so this half stands on its own: a watcher that is not
# disowned ends by the check's KILL, and the shell reports it after the
# next command.
timeout 10 bash -c "$child_body"'; cluster_client_refused_check > /dev/null; sleep 0.5; true; echo DONE' _ "$HELPER" > "$W/H.out" 2> "$W/H.err"
rc=$?
if [ "$rc" = 0 ] && grep -q '^DONE' "$W/H.out"; then pass "H: the child ended by itself"
else fail "H: the child did not end by itself (rc $rc)"; fi
if grep -q 'Killed\|Terminated' "$W/H.err"; then fail "H: the watcher's end was reported: $(head -1 "$W/H.err")"
else pass "H: the watcher's end was not reported"; fi
verdict H "the check, then more work"

echo
if [ "$FAIL" = 0 ]; then echo "test_reset_refused_kubectl_cleanup: ALL PASS"; else echo "test_reset_refused_kubectl_cleanup: FAILED"; exit 1; fi
