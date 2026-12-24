#!/bin/bash
# Exits 2, naming why, unless the refusing stand-ins are ready for a test to run behind them:
# - the folder is named by an absolute path, exists and is first on PATH;
# - it holds a stand-in for each program below, executable and refusing (it exits 97);
# - each program resolves to its stand-in, not to an exported function ahead of it;
# - the cluster client's config is set, to one path that holds nothing, so no call can fall
#   back to the default config.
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
[ -n "${KUBECONFIG:-}" ] || no "KUBECONFIG is unset: a call would read the default config"
case "$KUBECONFIG" in *:*) no "KUBECONFIG names more than one path" ;; esac
[ ! -s "$KUBECONFIG" ] || no "KUBECONFIG names $KUBECONFIG, which holds a config"
exit 0
