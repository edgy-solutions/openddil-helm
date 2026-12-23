#!/usr/bin/env bash
# ===========================================================================
# test_admin_client_image_pin.sh -- every rendered line that names the admin
# client's repository (kafkaTool.image.repository, kafkactl) carries
# @sha256:<the digest in values.yaml>, for the default values, for a render with
# tiers and link control on, and for the mirror values file; and there are at
# least as many such lines as sites in the templates. With an empty digest every
# such line is the tag form, which shows the check can tell the two apart.
# Control, in a copy of the chart: the tag form at one site makes it fail.
# `helm template` is only ever piped into grep and wc; nothing is saved (a
# render holds Secrets). No cluster, no broker.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
MIRROR_VALUES="${MIRROR_VALUES:-$HERE/../../values-artifactory.yaml}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

DIGEST=$(awk '/^kafkaTool:/ {on=1; next} on && /^[^ #]/ {exit} on && /^    digest:/ {gsub(/"/, "", $2); print $2; exit}' "$CHART/values.yaml")
REPO=$(awk '/^kafkaTool:/ {on=1; next} on && /^[^ #]/ {exit} on && /^    repository:/ {print $2; exit}' "$CHART/values.yaml")
TAG=$(awk '/^kafkaTool:/ {on=1; next} on && /^[^ #]/ {exit} on && /^    tag:/ {gsub(/"/, "", $2); print $2; exit}' "$CHART/values.yaml")
case "$DIGEST" in sha256:????????????????????????????????????????????????????????????????) ;; *) echo "FAIL: no digest for kafkaTool in values.yaml ('$DIGEST')"; exit 1 ;; esac
[ -n "$REPO" ] && [ -n "$TAG" ] || { echo "FAIL: no repository/tag for kafkaTool"; exit 1; }
[ -r "$MIRROR_VALUES" ] || { echo "FAIL: cannot read $MIRROR_VALUES"; exit 1; }

# Sites: the template lines that build the admin client image reference
# (the pull-policy lines also name kafkaTool.image and are not sites).
SITES=$(grep -rn 'kafkaTool\.image' "$CHART/templates" | grep -vc 'pullPolicy')
[ "$SITES" -ge 5 ] || { echo "FAIL: found only $SITES sites in the templates (two Jobs, two connectivity tests, the pre-flight list)"; exit 1; }

FAIL=0; CASES=0
# lines CHART name [helm args...] -> prints the image lines naming the repository
lines() { local chart="$1"; shift; helm template t "$chart" "$@" 2>/dev/null | grep -E "image: .*${REPO}"; }

# check chart name want(pinned|tag) [helm args...]
check() {
  local chart="$1" name="$2" want="$3" n bad; shift 3
  CASES=$((CASES + 1))
  n=$(lines "$chart" "$@" | wc -l)
  if [ "$want" = pinned ]; then
    bad=$(lines "$chart" "$@" | grep -vc "${REPO}@${DIGEST}\"\$")
  else
    bad=$(lines "$chart" "$@" | grep -vc "${REPO}:${TAG}\"\$")
  fi
  echo "--- $name ($want): $n line(s), $bad not in that form, $SITES site(s)"
  [ "$n" -ge "$SITES" ] || { echo "FAIL: $name has $n lines, fewer than $SITES sites"; FAIL=1; }
  [ "$bad" -eq 0 ] || { echo "FAIL: $name has $bad line(s) not in the $want form"; FAIL=1; }
}

all() {
  local chart="$1"
  check "$chart" default pinned
  check "$chart" tiers-and-link-control pinned --set tierNode.enabled=true --set linkControl.enabled=true
  # Shows only that the rendered lines carry the values.yaml digest under the
  # mirror's registry name. It does NOT show that the mirror holds that digest:
  # a mirror copy has its own, which the mirror script's pinned values file supplies.
  check "$chart" mirror-values-render-only pinned -f "$MIRROR_VALUES"
  check "$chart" digest-emptied tag --set kafkaTool.image.digest=
}
all "$CHART"
[ "$CASES" -eq 4 ] || { echo "FAIL: ran $CASES of 4 cases"; FAIL=1; }
REAL_FAIL=$FAIL

# Control: the tag form at one site, in a copy of the chart, must fail the check.
CTL="$(mktemp -d)"; trap 'rm -rf "$CTL"' EXIT
cp -r "$CHART" "$CTL/chart"
f="$CTL/chart/templates/infrastructure.yaml"
sed -i '0,/image: "{{ include "openddil.thirdPartyImage" \$\.Values\.kafkaTool\.image }}"/s//image: "{{ $.Values.kafkaTool.image.repository }}:{{ $.Values.kafkaTool.image.tag }}"/' "$f"
grep -q 'kafkaTool.image.repository }}:' "$f" || { echo "FAIL: control copy not built"; exit 1; }
FAIL=0; CASES=0
all "$CTL/chart" > "$CTL/control.out" 2>&1
CTL_FAIL=$(grep -c '^FAIL: ' "$CTL/control.out")
echo "control (tag form at one site, copy of the chart): $CTL_FAIL FAIL line(s)"
[ "$CTL_FAIL" -ge 1 ] || { echo "FAIL: the control did not trip the check"; REAL_FAIL=1; }

if [ "$REAL_FAIL" -eq 0 ]; then echo "admin client image pin: PASS"; else echo "admin client image pin: FAIL"; fi
exit "$REAL_FAIL"
