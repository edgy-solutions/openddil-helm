# cluster-client-refused.sh: sourced by the reset tests, before they source
# reset-scenario.sh. Not a test itself.
#
# It puts a kubectl first on PATH that refuses: each call is written to a log
# and answered with exit 97, and nothing is sent anywhere. A test's own fakes
# still answer first (a kubectl function, or a folder the test puts in front
# of PATH later), so the stand-in sees only a call that no fake in the test
# answers: one made while the script is sourced, or one made by a child
# process that does not inherit the test's functions.
#
# Before its verdict, the test calls cluster_client_refused_check. It prints
# one PASS line, or a FAIL line and each call that reached the stand-in, and
# returns 1 if any did. It removes the stand-in's folder.
#
# A test can end before its verdict: an early exit, a failed command under
# set -e, a signal. A trap here would not cover that, because a test sets its
# own EXIT trap after sourcing this file and replaces it. So a watcher started
# here removes the folder once the test's shell is gone, however it ended,
# within a second. The watcher sets INT, HUP and TERM aside, so a signal sent
# to the test's whole process group (a terminal's Ctrl-C, or a job's time
# limit) ends the test and not the watcher. A KILL sent to the whole group
# ends the watcher too, and the folder is left behind: nothing here covers
# that. The check stops the watcher with KILL for the same reason. The
# watcher closes its input and its output, so a caller reading the test's
# output is not kept waiting. Other descriptors the test inherited stay open
# in the watcher until it ends. The watcher is disowned, so a test that runs
# wait with no arguments does not wait for it, and its end is not reported
# on the test's output.
#
# PATH may not be the only way in. A test that runs a program by its full path,
# or empties PATH, gets past the stand-in.

_ccr_dir="$(mktemp -d "${TMPDIR:-/tmp}/refused-kubectl.XXXXXX")" || {
  echo "FAIL: could not make the refusing kubectl's folder" >&2
  exit 1
}
CLUSTER_CLIENT_REFUSED_LOG="$_ccr_dir/calls"
: > "$CLUSTER_CLIENT_REFUSED_LOG"
{
  printf '#!/bin/sh\n'
  printf 'printf "refused: kubectl %%s\\n" "$*" >> %s\n' "'$CLUSTER_CLIENT_REFUSED_LOG'"
  printf 'echo "refused: kubectl (a reset test reached the cluster client)" >&2\n'
  printf 'exit 97\n'
} > "$_ccr_dir/kubectl"
chmod +x "$_ccr_dir/kubectl"
_ccr_owner=$$
(
  exec < /dev/null > /dev/null 2>&1
  trap '' INT HUP TERM
  while kill -0 "$_ccr_owner" 2> /dev/null; do sleep 1; done
  rm -rf -- "$_ccr_dir"
) &
_ccr_watcher=$!
disown "$_ccr_watcher" 2> /dev/null || true
PATH="$_ccr_dir:$PATH"
export PATH

cluster_client_refused_check() {
  local n
  n="$(grep -c '^refused: kubectl' "$CLUSTER_CLIENT_REFUSED_LOG" 2>/dev/null)" || true
  if [ ! -f "$CLUSTER_CLIENT_REFUSED_LOG" ]; then
    echo "FAIL: the refusing kubectl's log is gone, so no call can be counted"
    return 1
  fi
  if [ "${n:-0}" != 0 ]; then
    echo "FAIL: $n call(s) reached the refusing kubectl:"
    sed 's/^/    /' "$CLUSTER_CLIENT_REFUSED_LOG"
    rm -rf -- "$_ccr_dir"
    kill -KILL "$_ccr_watcher" 2> /dev/null || true
    return 1
  fi
  echo "PASS: no call reached the refusing kubectl"
  rm -rf -- "$_ccr_dir"
  kill -KILL "$_ccr_watcher" 2> /dev/null || true
  return 0
}
