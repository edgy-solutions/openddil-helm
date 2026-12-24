#!/usr/bin/env bash
# test_hook_job_deadline.sh -- hookJobs.deadlineSeconds gives every hook Job that has no deadline
# of its own an activeDeadlineSeconds, and changes nothing when unset.
#
# Every render is held in memory: helm's output goes straight into a Python lister that prints
# one line per hook Job (its name and its activeDeadlineSeconds) and nothing else, so no render
# and no Secret is written anywhere. helm's own exit status is read at every render, so a failed
# render is named as one, never read as a render with no Jobs in it.
#
#   U  unset: no hook Job has a deadline but the image check, which keeps its own 600
#   S  set: every hook Job but the image check carries exactly the value; the image check
#      keeps imagesPullable.deadlineSeconds
#   R  a bad value fails the render, and helm's error names the value
#
# Each check reads every hook Job in the render, so a hook template added later without the
# helper's call fails S by the Job's name. A render with fewer hook Jobs than the case's floor
# fails too, so an empty render cannot pass.
#
# Usage: bash scripts/tests/test_hook_job_deadline.sh   (needs helm, and python3 with PyYAML)
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python3 python; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP"' EXIT
fail=0

# Prints "<name>\t<activeDeadlineSeconds or ->" for each Job that carries a helm.sh/hook
# annotation. The value is printed as Python reads it, so 900 read as a float prints 900.0.
LISTER='
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if not isinstance(d, dict) or d.get("kind") != "Job":
        continue
    meta = d.get("metadata") or {}
    if "helm.sh/hook" not in (meta.get("annotations") or {}):
        continue
    v = (d.get("spec") or {}).get("activeDeadlineSeconds", "-")
    print("%s\t%s" % (meta.get("name"), v))
'

# A set with every hook-bearing part on. Its tier ids are all different, so no Job is rendered
# twice under one name.
cat > "$TMP/all-on.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
  - id: relay-east
    region: hq
    hasChildren: true
  - id: sector-7
    parent: relay-east
    hasChildren: true
releasability:
  enabled: true
exerciseControl:
  enabled: true
  adapter:
    endpoint: https://example.invalid/api
    operations:
      pause: {method: POST, path: /pause}
  stubAdapter:
    enabled: true
    simSourceConfigMap: my-sim-src
cmService:
  failureEpisodesBackfill:
    enabled: true
cmReports:
  enabled: true
YAML

printf 'hookJobs:\n  deadlineSeconds: 900\n' > "$TMP/file-900.yaml"
# A fraction reaches the chart as a number only from a values file; --set passes 1.5 as a string.
printf 'hookJobs:\n  deadlineSeconds: 1.5\n' > "$TMP/file-1.5.yaml"

# jobs <label> <helm flags...>: sets JOBS to the lister's lines, and returns helm's status.
jobs() {
  local label=$1 out; shift
  out="$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null | "$PY" -c "$LISTER"; echo "@${PIPESTATUS[0]} ${PIPESTATUS[1]}")"
  JOBS="${out%@*}" JOBS="${JOBS%$'\n'}"
  local st="${out##*@}"
  if [ "$st" != "0 0" ]; then
    echo "FAIL $label: helm template and the lister exited $st ($(grep -m1 . "$TMP/err"))"
    fail=1; return 1
  fi
}

# expect <label> <floor> <value for the rest, or -> <image check's value> <helm flags...>
expect() {
  local label=$1 floor=$2 rest=$3 img=$4; shift 4
  jobs "$label" "$@" || return
  local n bad
  n="$(printf '%s\n' "$JOBS" | grep -c .)"
  bad="$(printf '%s\n' "$JOBS" | awk -F'\t' -v r="$rest" -v i="$img" '
    $1 ~ /-images-pullable(-[0-9]+)?$/ { seen = 1; if ($2 != i) print $1 "=" $2 " (want " i ")"; next }
    $2 != r { print $1 "=" $2 " (want " r ")" }
    END { if (!seen) print "no images-pullable Job" }' | head -5 | tr '\n' ';')"
  if [ "$n" -lt "$floor" ]; then
    echo "FAIL $label: $n hook Jobs, fewer than $floor"; fail=1
  elif [ -n "$bad" ]; then
    echo "FAIL $label: $bad"; fail=1
  else
    echo "PASS $label: $n hook Jobs, the image check at $img, the rest at $rest"
  fi
}

# refused <label> <text helm's error must hold> <helm flags...>
refused() {
  local label=$1 want=$2 st; shift 2
  st="$(helm template t "$CHART" "$@" 2>"$TMP/err" </dev/null >/dev/null; echo $?)"
  if [ "$st" = 0 ]; then
    echo "FAIL $label: the render succeeded"; fail=1
  elif ! grep -qF -- "$want" "$TMP/err"; then
    echo "FAIL $label: refused without naming it ($(grep -m1 . "$TMP/err"))"; fail=1
  else
    echo "PASS $label: refused, naming it"
  fi
}

expect "U1 default, unset" 8 - 600
expect "U2 all-on, unset" 20 - 600 -f "$TMP/all-on.yaml"
expect "U3 default, set to null" 8 - 600 --set hookJobs.deadlineSeconds=null
expect "S1 default, 900" 8 900 600 --set hookJobs.deadlineSeconds=900
expect "S2 all-on, 900" 20 900 600 -f "$TMP/all-on.yaml" --set hookJobs.deadlineSeconds=900
expect "S3 default, 900 from a values file" 8 900 600 -f "$TMP/file-900.yaml"
expect "S4 default, 1" 8 1 600 --set hookJobs.deadlineSeconds=1
expect "S5 image check's own value kept" 8 900 300 --set hookJobs.deadlineSeconds=900 --set imagesPullable.deadlineSeconds=300

# The restate wipe Job renders only with restate.ephemeralOnUpgrade on.
if jobs "S6 restate wipe, 900" --set restate.ephemeralOnUpgrade=true --set hookJobs.deadlineSeconds=900; then
  w="$(printf '%s\n' "$JOBS" | awk -F'\t' '$1 ~ /-restate-wipe-/ { print $2 }')"
  if [ "$w" = 900 ]; then echo "PASS S6 restate wipe, 900: the wipe Job at 900"
  else echo "FAIL S6 restate wipe, 900: the wipe Job's deadline is '${w:-no wipe Job}'"; fail=1; fi
fi

E=hookJobs.deadlineSeconds
refused "R1 zero" "$E" --set hookJobs.deadlineSeconds=0
refused "R2 negative" "$E" --set hookJobs.deadlineSeconds=-5
refused "R3 fraction from --set" "$E" --set hookJobs.deadlineSeconds=1.5
refused "R3b fraction from a values file" "$E" -f "$TMP/file-1.5.yaml"
refused "R4 the string 900" "$E" --set-string hookJobs.deadlineSeconds=900
refused "R5 a word" "$E" --set hookJobs.deadlineSeconds=abc
refused "R6 a boolean" "$E" --set hookJobs.deadlineSeconds=true
refused "R7 the empty string" "$E" --set-string hookJobs.deadlineSeconds=
refused "R8 a map" "$E" --set hookJobs.deadlineSeconds.x=1
refused "R9 a list" "$E" --set 'hookJobs.deadlineSeconds={1,2}'
refused "R10 hookJobs not a map" "hookJobs must be a map" --set hookJobs=abc

[ "$fail" = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit "$fail"
