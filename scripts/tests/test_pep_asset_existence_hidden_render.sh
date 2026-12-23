#!/usr/bin/env bash
# ===========================================================================
# test_pep_asset_existence_hidden_render.sh -- releasability.pep.assetExistenceHidden.
#
# Renders are piped straight from `helm template` into a python reader (no
# render is saved, and no file is written at all).
#   unset (the default), and set to null: OPENDDIL_ASSET_EXISTENCE_HIDDEN is
#          on no container of the release.
#   false: every PEP container carries it exactly once with the value
#          "false": the hub PEP and each tier PEP. The number of PEP
#          containers is counted from the default render, not typed here, and
#          the test fails if that count has no hub PEP or no tier PEP.
#   true:  the same with "true".
#   the exact text "false" or "true" (--set-string) renders the same.
#   any other value fails the render and the error names the value.
# The gateway reads every text but the literal false as hidden, so a value
# that rendered as anything else would hide with nothing to say so.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
VAL=releasability.pep.assetExistenceHidden
NAME=OPENDDIL_ASSET_EXISTENCE_HIDDEN

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "FAIL: helm not found"; exit 1; }

# Prints one line: "hub=<n> tier=<n> hubset=<values> tierset=<values> other=<n>"
#   hub, tier      PEP containers found (Deployment t-pep, Deployments t-tier-pep-*; container "pep")
#   hubset, tierset  the variable's values on those containers, comma-joined, "-" for none
#   other          containers that are not a PEP and carry the variable
READ='
import sys, yaml
NAME = sys.argv[1]
hub = tier = other = 0
hubset, tierset = [], []
for d in yaml.safe_load_all(sys.stdin):
    if not d or d.get("kind") not in ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Pod"):
        continue
    n = d["metadata"]["name"]
    spec = d.get("spec", {})
    if d["kind"] == "CronJob":
        spec = spec.get("jobTemplate", {}).get("spec", {})
    if d["kind"] != "Pod":
        spec = spec.get("template", {}).get("spec", {})
    for c in spec.get("initContainers", []) + spec.get("containers", []):
        vals = [e.get("value") for e in c.get("env", []) if e["name"] == NAME]
        is_hub = d["kind"] == "Deployment" and n == "t-pep" and c["name"] == "pep"
        is_tier = d["kind"] == "Deployment" and n.startswith("t-tier-pep-") and c["name"] == "pep"
        if is_hub:
            hub += 1
            hubset += [repr(v) for v in vals] or ["none"]
        elif is_tier:
            tier += 1
            tierset += [repr(v) for v in vals] or ["none"]
        elif vals:
            other += 1
print("hub=%d tier=%d hubset=%s tierset=%s other=%d" % (hub, tier, ",".join(hubset) or "-", ",".join(tierset) or "-", other))
'

rc=0
fail() { echo "FAIL $*"; rc=1; }
pass() { echo "PASS $*"; }

render() { # <extra helm args...> -> the reader's line, or "RENDER FAILED: <first error line>"
  local out
  if out="$(helm template t "$CHART" --set releasability.enabled=true --set tierNode.enabled=true "$@" 2>&1 >/dev/null)"; then
    helm template t "$CHART" --set releasability.enabled=true --set tierNode.enabled=true "$@" 2>/dev/null | "$PY" -c "$READ" "$NAME"
  else
    echo "RENDER FAILED: $(printf '%s\n' "$out" | grep -m1 -E 'assetExistenceHidden|Error')"
  fi
}
repeat() { # <text> <n> -> the text n times, comma-joined
  local s="" i
  for ((i = 0; i < $2; i++)); do s="${s:+$s,}$1"; done
  echo "$s"
}

# --- the default: absent everywhere, and the PEP containers are there to be looked at
U="$(render)"
HUB="$(printf '%s' "$U" | sed -n 's/^hub=\([0-9]*\) .*/\1/p')"
TIER="$(printf '%s' "$U" | sed -n 's/^hub=[0-9]* tier=\([0-9]*\) .*/\1/p')"
if [ "${HUB:-0}" = 1 ] && [ "${TIER:-0}" -ge 1 ]; then pass "default render holds $HUB hub PEP and $TIER tier PEP container(s)"
else fail "default render: wanted 1 hub PEP and at least 1 tier PEP, got '$U'"; fi
NONE_HUB="$(repeat none "${HUB:-0}")"; NONE_TIER="$(repeat none "${TIER:-0}")"
[ "$U" = "hub=$HUB tier=$TIER hubset=$NONE_HUB tierset=$NONE_TIER other=0" ] \
  && pass "unset: the variable is on no container" || fail "unset: got '$U'"

N="$(render --set "$VAL=null")"
[ "$N" = "hub=$HUB tier=$TIER hubset=$NONE_HUB tierset=$NONE_TIER other=0" ] \
  && pass "null: the variable is on no container" || fail "null: got '$N'"

# --- set: on every PEP container once, with the exact text, and nowhere else
for pair in "--set|false" "--set|true" "--set-string|false" "--set-string|true"; do
  flag="${pair%%|*}"; v="${pair##*|}"
  G="$(render "$flag" "$VAL=$v")"
  want="hub=$HUB tier=$TIER hubset=$(repeat "'$v'" "${HUB:-0}") tierset=$(repeat "'$v'" "${TIER:-0}") other=0"
  [ "$G" = "$want" ] && pass "$flag $v: \"$v\" once on each of the $HUB hub and $TIER tier PEP container(s), nowhere else" \
    || fail "$flag $v: wanted '$want', got '$G'"
done

# --- anything else fails the render, and the error names the value
bad() { # <label> <helm args...>
  local label="$1"; shift
  local B; B="$(render "$@")"
  case "$B" in
    "RENDER FAILED: "*"releasability.pep.assetExistenceHidden: must be true, false or unset"*) pass "$label: the render fails and names the value";;
    *) fail "$label: wanted a failed render naming the value, got '$B'";;
  esac
}
bad 'the text "False"' --set-string "$VAL=False"
bad 'the text "no"' --set-string "$VAL=no"
bad 'the empty text' --set-string "$VAL="
bad 'the number 0' --set "$VAL=0"
bad 'a list' --set-json "$VAL=[false]"
bad 'a map' --set-json "$VAL={\"hub\":false}"

exit $rc
