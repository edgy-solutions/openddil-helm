#!/usr/bin/env bash
# ===========================================================================
# check-bundle-loaded.sh — which bundle did each pod load?
# ===========================================================================
# Usage: check-bundle-loaded.sh [namespace] [helm-commit]
#
# A deploy can report success while pods still run an older bundle. When the
# chart value bundle.logSources is true, every bundle-loader init container
# prints the source commits of the bundle it loaded. This script reads those
# lines from every pod that has a bundle-loader init container and compares
# them with bundle-sources.lock (see check_bundle_loaded.py for the states and
# the exit codes). With a helm commit as the second argument, the helm line
# each pod printed must equal it too.
#
# READ-ONLY. It uses only `kubectl get pods` and `kubectl logs`, writes no
# file, and reads pod names, init container names and the loader's log lines.
# A pod whose logs cannot be read counts as NO-LINE.
#
# Exit 0 when at least one pod was found and every pod printed the lock's
# commits. 1 when any pod did not. 2 when no pod has a bundle-loader or an
# input is malformed: 2 is never a pass.
# ===========================================================================
set -uo pipefail

# ---------------------------------------------------------------------------
# WHICH CLUSTER. Asserted, never inherited. See lib/require-cluster.sh.
# ---------------------------------------------------------------------------
. "$(dirname "$0")/lib/require-cluster.sh" || exit 1

NS="${1:-openddil}"
HELM_ARGS=()
if [ -n "${2:-}" ]; then
  HELM_ARGS=(--helm "$2")
fi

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
