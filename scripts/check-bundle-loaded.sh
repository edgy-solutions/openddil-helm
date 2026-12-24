#!/usr/bin/env bash
# ===========================================================================
# check-bundle-loaded.sh — which bundle did each pod load?
# ===========================================================================
# Usage: check-bundle-loaded.sh <namespace> <helm-commit>
#
# Both arguments are required. Without them the script prints this usage line
# and exits 2 before the cluster guard runs, so nothing is read: a pod whose
# helm line went unchecked would otherwise read as a match.
#
# A deploy can report success while pods still run an older bundle. When the
# chart value bundle.logSources is true, every bundle-loader init container
# prints the source commits of the bundle it loaded. This script reads those
# lines from every pod that has a bundle-loader init container and compares
# them with bundle-sources.lock (see check_bundle_loaded.py for the states and
# the exit codes). The helm line each pod printed must equal the helm commit,
# the chart repository commit the bundle was built from (40 lowercase hex).
#
# READ-ONLY. It uses only `kubectl get pods` and `kubectl logs`, writes no
# file, and reads pod names, init container names and the loader's log lines.
# A pod whose logs cannot be read counts as NO-LINE.
#
# Exit 0 when at least one pod was found and every pod printed the lock's
# commits. 1 when any pod did not. 2 when an argument is missing, no pod has a
# bundle-loader, or an input is malformed: 2 is never a pass.
# ===========================================================================
set -uo pipefail

USAGE="usage: check-bundle-loaded.sh <namespace> <helm-commit>"
if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "$USAGE" >&2
  echo "  both are required; nothing was read" >&2
  exit 2
fi
NS="$1"
HELM_ARGS=(--helm "$2")

# ---------------------------------------------------------------------------
# WHICH CLUSTER. Asserted, never inherited. See lib/require-cluster.sh.
# ---------------------------------------------------------------------------
. "$(dirname "$0")/lib/require-cluster.sh" || exit 1

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
CHECK="${CHECK_BUNDLE_LOADED_PY:-$HERE/check_bundle_loaded.py}"

records() {
  local listing pod inits
  if ! listing="$(kubectl get pods -n "$NS" \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.initContainers[*]}{.name}{" "}{end}{"\n"}{end}')"; then
    echo "ERROR: kubectl get pods failed in namespace $NS" >&2
    return 1
  fi
  while IFS=$'\t' read -r pod inits; do
    [ -n "$pod" ] || continue
    case " $inits " in
      *" bundle-loader "*) ;;
      *) continue ;;
    esac
    printf '%s\t#pod\n' "$pod"
    kubectl logs -n "$NS" "$pod" -c bundle-loader --request-timeout=20s 2>/dev/null \
      | while IFS= read -r line || [ -n "$line" ]; do printf '%s\t%s\n' "$pod" "$line"; done
  done <<< "$listing"
}

RECORDS="$(records)" || exit 2
if [ -z "$RECORDS" ]; then
  # No pod has a bundle-loader: the comparator reports that as exit 2.
  python3 -I "$CHECK" --lock "$REPO/bundle-sources.lock" ${HELM_ARGS[@]+"${HELM_ARGS[@]}"} < /dev/null
else
  printf '%s\n' "$RECORDS" | python3 -I "$CHECK" --lock "$REPO/bundle-sources.lock" ${HELM_ARGS[@]+"${HELM_ARGS[@]}"}
fi
exit $?
