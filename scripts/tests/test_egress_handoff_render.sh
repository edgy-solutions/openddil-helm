#!/usr/bin/env bash
# ===========================================================================
# test_egress_handoff_render.sh -- one-way routes at render (ADR-0061).
# Every render is piped (to sha256sum, to grep, or to an inline python filter
# that prints names and counts only); no render is ever written to disk.
# Only helm's stderr goes in the temp dir.
#
# Cases:
#   A. default values: no egress-handoff Deployment, and the default render's
#      sha256 equals master ebd462f's (also with releasability.enabled=true,
#      which is what renders egress.yaml).
#   B. one one-way route, handoff enabled: exactly one egress-handoff
#      Deployment, consumer group hq/egress-handoff, the retry env.
#   C. one one-way route, handoff disabled: no Deployment.
#   D. enabled with no one-way route: no Deployment.
#   E. 1g: a forwarder entry on the one-way sink_topic fails the render and
#      names the entry; the same for handoff_topic.
#   F. 1h: an intake entry from the one-way destination fails the render and
#      names the entry.
#   G. a forwarder / intake entry on an ordinary route still renders.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

# sha256 of `helm template r <chart>` at master ebd462f, default values.
MASTER_DEFAULT_SHA256="4383af5d7628190428795445e822539ad75b5103eb9c0644a5abd7529e55b93d"
# Same, with releasability.enabled=true (the default render skips egress.yaml entirely).
MASTER_RELEASABILITY_SHA256="f1965a6fc3676b2844d510e43ab824a63fe5598c28f1c9c27ca281754a6ad548"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "FAIL: helm not found"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

check() {  # $1 = case, $2 = got, $3 = want
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1:"; echo "  got:  $(echo "$2" | tr '\n' ' ')"; echo "  want: $(echo "$3" | tr '\n' ' ')"; FAIL=1; fi
}

# Prints facts about egress-handoff Deployments; never the manifests.
READER='
import sys, yaml
n = 0
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Deployment" and d["metadata"]["name"].endswith("-egress-handoff"):
        n += 1
        print("GROUP", d["metadata"].get("annotations", {}).get("openddil.io/consumer-groups", ""))
        print("PRODUCES", d["metadata"].get("annotations", {}).get("openddil.io/produces-topics", ""))
        for c in d["spec"]["template"]["spec"]["containers"]:
            print("CMD", " ".join(c.get("command") or []))
            for e in c.get("env", []):
                if e["name"] == "OPENDDIL_HANDOFF_RETRY_MAX_S":
                    print("RETRY", e.get("value", ""))
print("COUNT", n)
'

facts() {  # $1 = errfile, rest = helm args
  local err="$1"; shift
  helm template r "$CHART" --set releasability.enabled=true "$@" 2> "$err" | "$PY" -c "$READER" | tr -d '\r'
  return "${PIPESTATUS[0]}"
}

ONEWAY='[{"name":"ow","source_topic":"src-a","destination":"system:ow-dest-atl","sink_topic":"ow-sink","kind":"Status","one_way":true,"handoff_topic":"ow-handoff","manifest":{"every_records":10,"every_s":60},"declared_label":{},"declared_by":"test"}]'
ORDINARY='[{"name":"plain","source_topic":"src-b","destination":"system:plain-bdr","sink_topic":"plain-sink"}]'

# A
got="$(helm template r "$CHART" 2>"$TMP/a.err" | sha256sum | cut -d' ' -f1)"
check "A default render sha256 equals master's" "$got" "$MASTER_DEFAULT_SHA256"
got="$(helm template r "$CHART" --set releasability.enabled=true 2>"$TMP/a1.err" | sha256sum | cut -d' ' -f1)"
check "A releasability on: render sha256 equals master's" "$got" "$MASTER_RELEASABILITY_SHA256"
out="$(facts "$TMP/a2.err")" || { echo "FAIL: default render failed"; head -5 "$TMP/a2.err"; exit 1; }
check "A default: no egress-handoff Deployment" "$out" "COUNT 0"

# B
out="$(facts "$TMP/b.err" --set-json "egress.routes=$ONEWAY" --set egress.handoff.enabled=true)" \
  || { echo "FAIL: render (B) failed"; head -5 "$TMP/b.err"; exit 1; }
check "B one-way + enabled: one Deployment, group, produces, command, retry env" "$out" "GROUP hq/egress-handoff
PRODUCES hq/ow-handoff
CMD python -u /app/handoff.py
RETRY 86400
COUNT 1"
out="$(facts "$TMP/b2.err" --set-json "egress.routes=$ONEWAY" --set egress.handoff.enabled=true --set-string egress.handoff.retryMaxS=30 | grep '^RETRY')"
check "B retryMaxS flows to the env" "$out" "RETRY 30"

# C
out="$(facts "$TMP/c.err" --set-json "egress.routes=$ONEWAY")" || { echo "FAIL: render (C) failed"; head -5 "$TMP/c.err"; exit 1; }
check "C one-way, handoff disabled: no Deployment" "$out" "COUNT 0"

# D
out="$(facts "$TMP/d.err" --set-json "egress.routes=$ORDINARY" --set egress.handoff.enabled=true)" || { echo "FAIL: render (D) failed"; head -5 "$TMP/d.err"; exit 1; }
check "D enabled, no one-way route: no Deployment" "$out" "COUNT 0"

# refused <case> <needle...> -- reads helm args from ARGS; render must fail and the error must hold each needle
refused() {
  local label="$1"; shift
  helm template r "$CHART" --set releasability.enabled=true "${ARGS[@]}" >/dev/null 2>"$TMP/r.err"
  local rc=$?
  if [ "$rc" = 0 ]; then echo "FAIL $label: render succeeded"; FAIL=1; return; fi
  local needle
  for needle in "$@"; do
    if ! grep -q -- "$needle" "$TMP/r.err"; then echo "FAIL $label: error does not name '$needle'"; FAIL=1; return; fi
  done
  echo "PASS $label"
}

# E
ARGS=(--set-json "egress.routes=$ONEWAY" --set egress.forwarder.enabled=true
      --set-json 'egress.forwarder.config=[{"name":"fwd-sink","sink_topic":"ow-sink","url":"https://example.invalid/x","kind":"Status"}]')
refused "E 1g forwarder on the sink_topic" "egress.forwarder.config\[0\]" "fwd-sink" "(ow)"
ARGS=(--set-json "egress.routes=$ONEWAY" --set egress.forwarder.enabled=true
      --set-json 'egress.forwarder.config=[{"name":"fwd-handoff","sink_topic":"ow-handoff","url":"https://example.invalid/x","kind":"Status"}]')
refused "E 1g forwarder on the handoff_topic" "egress.forwarder.config\[0\]" "fwd-handoff" "(ow)"

# F
ARGS=(--set-json "egress.routes=$ONEWAY" --set egress.intake.enabled=true
      --set-json 'egress.intake.config=[{"name":"in-ow","source_destination":"system:ow-dest-atl","kind":"Status"}]')
refused "F 1h intake from the one-way destination" "egress.intake.config\[0\]" "in-ow" "(ow)"

# G
ARGS=(--set-json "egress.routes=$ONEWAY" --set egress.forwarder.enabled=true --set egress.intake.enabled=true
      --set-json 'egress.forwarder.config=[{"name":"fwd-other","sink_topic":"other-sink","url":"https://example.invalid/x","kind":"Status"}]'
      --set-json 'egress.intake.config=[{"name":"in-other","source_destination":"system:plain-bdr","kind":"Status"}]')
helm template r "$CHART" --set releasability.enabled=true "${ARGS[@]}" >/dev/null 2>"$TMP/g.err"
check "G unrelated forwarder and intake entries still render" "$?" "0"

[ "$FAIL" = 0 ] && echo "OVERALL PASS" || echo "OVERALL FAIL"
exit "$FAIL"
