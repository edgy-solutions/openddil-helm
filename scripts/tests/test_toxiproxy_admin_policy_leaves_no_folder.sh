#!/usr/bin/env bash
# ===========================================================================
# test_toxiproxy_admin_policy_leaves_no_folder.sh -- the Toxiproxy admin
# policy test leaves nothing behind in the temp folder.
#
#   L1  run with no TEST_SCRATCH and TMPDIR set to a fresh folder: that
#       folder is empty afterwards
#   L2  run with TEST_SCRATCH set to a folder the caller made: the folder is
#       still there afterwards, and none of the test's values files is left
#
# POLICY_TEST names the test to run (default: the sibling file), so a copy
# without the removal can be run to see this check fail.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_TEST="${POLICY_TEST:-$HERE/test_toxiproxy_admin_policy.sh}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
OWN=$(mktemp -d) || { echo "FAIL no temp folder"; exit 1; }
trap 'rm -rf -- "$OWN"' EXIT
FAIL=0

# L1
mkdir "$OWN/tmp"
TMPDIR="$OWN/tmp" bash "$POLICY_TEST" > "$OWN/l1.log" 2>&1 < /dev/null
rc=$?
left=$(cd "$OWN/tmp" && find . -mindepth 1 | sort | tr '\n' ' ')
if [ "$rc" != 0 ]; then
  echo "FAIL L1 the policy test exited $rc: $(tail -1 "$OWN/l1.log" | cut -c1-200)"; FAIL=1
elif [ -n "$left" ]; then
  echo "FAIL L1 left in the temp folder: $left"; FAIL=1
else
  echo "PASS L1 nothing left in the temp folder"
fi

# L2
mkdir "$OWN/given"
TEST_SCRATCH="$OWN/given" TMPDIR="$OWN/tmp" bash "$POLICY_TEST" > "$OWN/l2.log" 2>&1 < /dev/null
rc=$?
if [ "$rc" != 0 ]; then
  echo "FAIL L2 the policy test exited $rc: $(tail -1 "$OWN/l2.log" | cut -c1-200)"; FAIL=1
elif [ ! -d "$OWN/given" ]; then
  echo "FAIL L2 the given folder was removed"; FAIL=1
elif [ -n "$(cd "$OWN/given" && find . -mindepth 1 -name 'toxiproxy-admin-seq-values.yaml*')" ]; then
  echo "FAIL L2 values files left in the given folder"; FAIL=1
else
  echo "PASS L2 the given folder stays, with no values file left"
fi

[ "$FAIL" = 0 ] && echo "ALL PASS" || echo "FAILED"
exit "$FAIL"
