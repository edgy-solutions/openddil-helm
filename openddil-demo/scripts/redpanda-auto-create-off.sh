#!/bin/sh
# redpanda-auto-create-off.sh — enforce, or assert, the Redpanda cluster
# settings in SETTINGS (default: auto_create_topics_enabled=false) on every
# broker's Admin API. The file keeps its name: hook names and docs refer to it.
#
# ONE SCRIPT, TWO CONSUMERS, SO THEY CANNOT DISAGREE:
#   1. The `{{ .Release.Name }}-redpanda-auto-create-off` post-install/
#      post-upgrade hook Job (templates/hook-redpanda-auto-create-off.yaml)
#      embeds this file verbatim via `.Files.Get`, and supplies BROKERS from
#      the chart's own tier list. This is the fix for FOLLOW-UPS.md "OPEN
#      2026-09-27 — auto_create_topics_enabled=false, as a revision 52 chart
#      change" on a cluster that already exists: infrastructure.yaml's
#      `--set redpanda.auto_create_topics_enabled=false` broker arg only
#      seeds this at FIRST cluster formation (fresh install / fresh emptyDir)
#      and does nothing on a PVC-backed cluster that formed before the flag
#      shipped.
#   2. A standalone red-check against a LIVE cluster, no chart
#      install/upgrade required — see INVOCATION below. Because it is the
#      same file, a red-check that fails here is not "the Job's script
#      diverged from what was tested."
#
# USAGE
#   BROKERS="host1:adminport host2:adminport ..." ASSERT_ONLY=0|1 \
#     SETTINGS="name=value name=value ..." sh redpanda-auto-create-off.sh
#
#   SETTINGS is space-separated name=value pairs; unset, it is
#   `auto_create_topics_enabled=false`, so the invocations below still work.
#   For each broker and each pair: `rpk cluster config set <name> <value>`
#   (unless ASSERT_ONLY=1), then `rpk cluster config get <name>`, compared to
#   <value> with whitespace trimmed. One OK/FAIL line per broker per property,
#   then a `<name>: k/n brokers <value>` line per property; exit 1 on any FAIL.
#   The chart's hook passes the pairs from .Values.redpandaClusterSettings.
#
#   ASSERT_ONLY=1 skips the `rpk cluster config set` step (waits for the
#   Admin API and reads the property back only) — the red-check mode: a
#   broker still at Redpanda's default `true` reports FAIL, the summary
#   line is N/M with N < M, and the script exits nonzero.
#
# ADMIN PORTS (NOT the Kafka port): 9644 for edge/region brokers
# (redpandaEdge.adminPort), 19644 for hq (redpandaHq.adminPort) — see
# openddil-demo/values.yaml.
#
# STANDALONE INVOCATION against a live cluster (same image the chart uses,
# rpk ships in it — no chart install needed). Exec into any already-running
# redpanda pod and pipe this file in over stdin, with BROKERS/ASSERT_ONLY set
# via `env` (a bare `sh -s < file` does not carry env vars on its own):
#
#   kubectl -n <namespace> exec -i <any-redpanda-pod> -- \
#     env BROKERS="<release>-redpanda-edge-01:9644 <release>-redpanda-edge-02:9644 <release>-redpanda-edge-03:9644 <release>-redpanda-region-east:9644 <release>-redpanda-hq:19644" \
#         ASSERT_ONLY=1 \
#     sh -s < openddil-demo/scripts/redpanda-auto-create-off.sh
#
# Substitute the real release name and, if the tier-managed region differs
# from region-east, its broker host. Or, with no running pod to exec into,
# `kubectl run` a one-off with the same image instead:
#
#   kubectl -n <namespace> run redpanda-ac-check --rm -i --restart=Never \
#     --image=docker.redpanda.com/redpandadata/redpanda:v26.1.7 \
#     --overrides='{"spec":{"containers":[{"name":"redpanda-ac-check","image":"docker.redpanda.com/redpandadata/redpanda:v26.1.7","stdin":true,"command":["sh","-s"],"env":[{"name":"BROKERS","value":"<same list as above>"},{"name":"ASSERT_ONLY","value":"1"}]}]}}' \
#     < openddil-demo/scripts/redpanda-auto-create-off.sh

set -u
: "${ASSERT_ONLY:=0}"
: "${SETTINGS:=auto_create_topics_enabled=false}"
: "${BROKERS:?BROKERS must be set to a space-separated list of host:adminport}"

total=0
fail=0
# Per-property count of brokers that read back the wanted value, in a variable
# named ok_<index> (POSIX sh has no arrays).
for B in $BROKERS; do
  total=$((total + 1))
  echo "Waiting for $B (Admin API)..."
  attempts=0
  # Explicit -X admin.hosts=$B on EVERY rpk admin call below. NEVER rely on
  # the localhost fallback: see infrastructure.yaml's topic-init Job comment
  # — rpk falls back to localhost when -X admin.hosts/brokers is omitted,
  # never reaches this pod's actual target broker, and silently wedges the
  # whole hook chain rather than failing visibly.
  until rpk cluster health -X admin.hosts="$B" >/dev/null 2>&1; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 60 ]; then
      # Counted, not fatal: the summary must still say k/n, so an unreachable
      # broker reads as one of the n that is not at the wanted value.
      echo "FAIL: $B Admin API unreachable after ~3min"
      fail=1
      continue 2
    fi
    sleep 3
  done

  i=0
  for pair in $SETTINGS; do
    i=$((i + 1))
    name=${pair%%=*}
    want=${pair#*=}
    if [ "$ASSERT_ONLY" != "1" ]; then
      echo "INFO: Setting $name=$want on $B"
      rpk cluster config set "$name" "$want" -X admin.hosts="$B" || true
    fi

    # READ IT BACK. Never infer the setting from the `set` call's exit code,
    # and never infer it from the broker start arg being present (that arg is
    # a no-op on a cluster old enough to have formed before it shipped — the
    # whole reason this script exists).
    # String-typed properties come back quoted ("false"); strip the quotes too.
    val=$(rpk cluster config get "$name" -X admin.hosts="$B" 2>/dev/null | tr -d '[:space:]"')
    if [ "$val" = "$want" ]; then
      echo "OK:   $B $name=$want"
      eval "ok_$i=\$((\${ok_$i:-0} + 1))"
    else
      echo "FAIL: $B $name='${val:-<empty>}' (want $want)"
      fail=1
    fi
  done

  # For the record only (restart-needed column) — does not gate the job.
  echo "INFO: $B cluster config status:"
  rpk cluster config status -X admin.hosts="$B" || true
  echo
done

i=0
for pair in $SETTINGS; do
  i=$((i + 1))
  eval "k=\${ok_$i:-0}"
  echo "${pair%%=*}: ${k}/${total} brokers ${pair#*=}"
done
if [ "$fail" -ne 0 ]; then
  exit 1
fi
