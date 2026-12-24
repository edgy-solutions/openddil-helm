#!/bin/bash
# Exits 2, naming why, unless the refusing stand-ins are ready for a test to run behind them:
# - the folder is named by an absolute path, exists and is first on PATH;
# - it holds a stand-in for each program below, executable and refusing;
# - each program resolves to its stand-in, not to an exported function ahead of it;
# - the cluster client's config is set to one absolute path that does not exist, so no call
#   can fall back to the default config, and no call made from another folder, or after a
#   test writes a file there, can find one.
# A stand-in counts as refusing when its text holds "exit 97": this reads the stand-in and
# does not run it. The transfer client's stand-in counts as refusing too, though it passes a
# loopback call it knows through by design; the workflow's self-check shows what it refuses.
# Exits 0, printing nothing, when all hold. The script-tests workflow runs it before each test
# step, and a local run of those tests runs it before each test.
# usage: stand-ins-ready.sh <stand-in folder>
set -u
NAMES="kubectl rpk psql docker podman ssh scp sftp rsync socat nc ncat telnet wget gh dig nslookup host drill resolvectl getent curl"
no() { echo "stand-ins not ready: $*" >&2; exit 2; }
d="${1:-}"
[ -n "$d" ] || no "no stand-in folder named"
case "$d" in /*) ;; *) no "$d is not an absolute path" ;; esac
[ -d "$d" ] || no "no folder $d"
[ "${PATH%%:*}" = "$d" ] || no "$d is not first on PATH (first: ${PATH%%:*})"
for p in $NAMES; do
  [ -f "$d/$p" ] && [ -x "$d/$p" ] || no "no stand-in for $p in $d"
  grep -q 'exit 97' "$d/$p" || no "the stand-in for $p does not refuse"
  t="$(type -t "$p")"
  [ "$t" = file ] || no "$p resolves to a $t, not to its stand-in"
  [ "$(type -P "$p")" = "$d/$p" ] || no "$p resolves to $(type -P "$p"), not to its stand-in"
done
k="${KUBECONFIG:-}"
[ -n "$k" ] || no "KUBECONFIG is unset: a call would read the default config"
case "$k" in *:*) no "KUBECONFIG names more than one path" ;; esac
case "$k" in /*) ;; *) no "KUBECONFIG names $k, not an absolute path" ;; esac
[ ! -e "$k" ] && [ ! -L "$k" ] || no "KUBECONFIG names $k, which exists"
exit 0
