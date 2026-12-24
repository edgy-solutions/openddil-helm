#!/usr/bin/env bash
# ===========================================================================
# check-severance-acceptance.sh — does a severed tier keep working, and does
# HQ notice?
# ===========================================================================
# Usage: check-severance-acceptance.sh <tier-id> [namespace]
#   DWELL_S          seconds to dwell under severance before sampling (75)
#   CM_EDGE          the edge label (e) reads. Defaults to the tier id, which
#                    is right for an EDGE tier only: its own telemetry carries
#                    its own id. A regional tier with direct ingest handles
#                    only the telemetry it ingests itself; set CM_EDGE to
#                    the edge id that telemetry carries. A tier without
#                    direct ingest handles no telemetry at all (ADR-0032),
#                    so (e) fails closed there whatever CM_EDGE says. The root is never a target: the
#                    script severs a tier node.
#   CM_METRICS_PORT  the tier cm-service's metrics port (9464)
#   CM_WAIT_S        longest (e) waits, from its first sample, for the series
#                    to advance (120); it stops as soon as it does
#
# Five assertions, and the third is the one that was missing for months:
#
#   (a) THE TIER SERVES ITS OWN FRESHLY COMPUTED DATA while severed — its
#       newest sample timestamp ADVANCES. Not "the tier is up", not "the
#       tier has rows": frozen rows and live rows look identical in every
#       check that reads a count or a pod status.
#
#   (b) THE TIER KEEPS COMPUTING SEVERITY while severed — the derived
#       tables move too, not just the raw projection.
#
#   (c) HQ'S VIEW OF THAT EDGE GOES STALE — its timestamp stops advancing,
#       AND ITS ROWS DO NOT DISAPPEAR. Three outcomes, only one correct:
#         fresh  -> a path still crosses the boundary. The sever is
#                   partial and every severance result is void.
#         empty  -> nothing writes HQ's view at all. That is not the
#                   degraded mode ADR-0036 clause 4 specifies; "no data"
#                   and "old data" say opposite things to an operator.
#         stale  -> correct: HQ holds the last thing it knew, and knows
#                   it is old.
#
#   (d) HEAL CONVERGES — and this is only evidence BECAUSE (c) observed
#       divergence first. Convergence onto a value that never moved is a
#       check that cannot fail, which is what the original rung (iv) was.
#
#   (e) THE TIER'S CM-SERVICE KEEPS HANDLING ITS OWN TELEMETRY while
#       severed — cm_input_last_handled_timestamp_seconds{handler="observe",
#       edge=<this tier's edge>} ADVANCES between two samples taken during
#       severance. (a) and (b) read the tier's store; this reads the
#       consumer that turns telemetry into configuration state. The series
#       is per edge, because the handler is subscribed once per edge
#       cluster and one live edge would keep a handler-wide value fresh
#       while this one stalled. A missing series fails: an image without
#       the gauge cannot pass this step by saying nothing. The second sample
#       is retaken every 5 s until the value moves or CM_WAIT_S passes, so
#       the step assumes no message rate beyond one handled message from
#       CM_EDGE in CM_WAIT_S seconds.
#
#       (e) reads the tier only. No cm-service above the severed tier
#       handles its telemetry: the root subscribes only to edges without a
#       tier node, and a tier above derives nothing for assets below it
#       (ADR-0032). So there is no series upstream to watch go stale; HQ's
#       side of the cut is (c), read from HQ's store.
#
# The sever is scripts/sever-tier.sh, which cuts every path across the
# boundary and proves the cut both ways before returning. A toxiproxy
# toggle is NOT sufficient here and using one is how (c) came to be
# untested in the first place.
# ===========================================================================
set -uo pipefail

# ---------------------------------------------------------------------------
# WHICH CLUSTER. Asserted, never inherited. See lib/require-cluster.sh for
# why this is a mechanism rather than a line in the README.
#
# The `|| exit 1` is load-bearing: these scripts run under `set -u` without
# `-e`, so a missing or unreadable helper would otherwise print a warning and
# let the script continue UNGUARDED -- a guard that fails open is worse than
# none, because it is also reassuring.
# ---------------------------------------------------------------------------
. "$(dirname "$0")/lib/require-cluster.sh" || exit 1


TIER="${1:-}"
NS="${2:-openddil}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DWELL="${DWELL_S:-75}"

if [ -z "$TIER" ]; then
  echo "usage: $0 <tier-id> [namespace]" >&2
  echo "  env: DWELL_S (75), CM_EDGE (the tier id; right for an edge tier only," >&2
  echo "       for a regional tier with direct ingest, the edge id its own" >&2
  echo "       ingested telemetry carries)," >&2
  echo "       CM_METRICS_PORT (9464), CM_WAIT_S (120)" >&2
  exit 2
fi

fail=0
c_froze=0
note() { printf '  %-6s %s\n' "$1" "$2"; }
bad()  { note "FAIL" "$1"; fail=1; }
ok()   { note "ok" "$1"; }

tier_q() {
  kubectl exec -n "$NS" "openddil-tier-pg-${TIER}-0" -- \
    psql -U openddil -d openddil -tAc "$1" 2>/dev/null | tr -d '\r' | head -1
}
hq_q() {
  kubectl exec -n "$NS" openddil-postgres-hq-0 -- \
    psql -U postgres -d openddil -tAc "$1" 2>/dev/null | tr -d '\r' | head -1
}

TIER_NEWEST="select coalesce(max(last_sample_at)::text,'none') from telemetry_latest_state;"
TIER_SEV="select count(*) from asset_logistics_status;"
TIER_SEV_AGE="select coalesce(extract(epoch from now()-max(updated_at))::int, -1) from asset_logistics_status;"
HQ_NEWEST="select coalesce(max(last_sample_at)::text,'none') from telemetry_latest_state where edge_id='${TIER}';"
HQ_ROWS="select count(*) from telemetry_latest_state where edge_id='${TIER}';"

CM_EDGE="${CM_EDGE:-$TIER}"
CM_PORT="${CM_METRICS_PORT:-9464}"
CM_WAIT="${CM_WAIT_S:-120}"
case "$CM_EDGE" in
  *[!A-Za-z0-9._:-]*|"") echo "CM_EDGE ${CM_EDGE@Q} is not an edge id" >&2; exit 2 ;;
esac
case "$CM_PORT" in
  *[!0-9]*|"") echo "CM_METRICS_PORT ${CM_PORT@Q} is not a port" >&2; exit 2 ;;
esac
case "$CM_WAIT" in
  *[!0-9]*|""|0) echo "CM_WAIT_S ${CM_WAIT@Q} is not a positive number of seconds" >&2; exit 2 ;;
esac
# One line: "<unix seconds> <age seconds>" for the observe series of
# ${CM_EDGE}; "ABSENT <observe edges present, or ->"; or "UNREACHABLE".
# Read from inside the pod, as the other checks read admin endpoints, so the
# metrics port needs no Service. The age uses the pod's own clock, the same
# clock that set the value.
cm_q() {
  kubectl exec -n "$NS" "deploy/openddil-tier-cm-${TIER}" -c cm-service -- python -c "
import re, sys, time, urllib.request as u
try:
    body = u.urlopen('http://127.0.0.1:${CM_PORT}/metrics', timeout=10).read().decode()
except Exception:
    print('UNREACHABLE'); sys.exit(0)
seen = {}
for line in body.splitlines():
    if not line.startswith('cm_input_last_handled_timestamp_seconds{'):
        continue
    labels, _, value = line.partition('} ')
    d = dict(re.findall(r'(\w+)=\"([^\"]*)\"', labels))
    if d.get('handler') == 'observe':
        seen[d.get('edge', '')] = float(value.split()[0])
v = seen.get('${CM_EDGE}')
if v is None:
    print('ABSENT ' + (','.join(sorted(seen)) or '-'))
else:
    print('%d %d' % (v, time.time() - v))
" 2>/dev/null | tr -d '\r' | head -1
}

echo "severance acceptance — tier ${TIER}"
echo

# --- 0. baseline, and a non-vacuity floor -----------------------------------
echo "baseline (connected)"
b_tier="$(tier_q "$TIER_NEWEST")"
b_hq="$(hq_q "$HQ_NEWEST")"
b_rows="$(hq_q "$HQ_ROWS")"

if [ -z "$b_tier" ] || [ "$b_tier" = "none" ]; then
  bad "the tier store has no telemetry at all — nothing to test."
  exit 1
fi
if [ -z "$b_rows" ] || [ "$b_rows" -eq 0 ] 2>/dev/null; then
  bad "HQ holds NO rows for ${TIER} before any sever. Assertion (c) could"
  note "" "not distinguish 'went empty' from 'was always empty'."
  exit 1
fi
# HQ must be FRESH here, or assertion (c) cannot mean anything: a view
# that was ALREADY frozen will still be frozen during severance, and the
# check would report "stale as expected" about a staleness the sever did
# not cause. This is the vacuity floor for (c) and it is not optional.
b_hqlag="$(hq_q "select coalesce(extract(epoch from now()-max(last_sample_at))::int, -1) from telemetry_latest_state where edge_id='${TIER}';")"
if [ -z "$b_hqlag" ] || [ "$b_hqlag" -lt 0 ] 2>/dev/null || [ "$b_hqlag" -gt 60 ] 2>/dev/null; then
  bad "HQ's view of ${TIER} is ALREADY ${b_hqlag:-?}s stale before any sever."
  note "" "Assertion (c) would then confirm a staleness the sever did not"
  note "" "cause. Either the bridge is not carrying this edge or nothing"
  note "" "at HQ is projecting it — fix that before running this."
  exit 1
fi
# A PEER EDGE, used as the control for (c). If HQ's view of ${TIER} goes
# stale we need to know that HQ ITSELF is still ingesting -- otherwise a
# stopped projector, a wedged HQ broker or a dead postgres would all
# present as "the severed edge went stale" and pass.
PEER="$(hq_q "select edge_id from telemetry_latest_state where edge_id <> '${TIER}' group by 1 order by max(last_sample_at) desc limit 1;")"
if [ -z "$PEER" ]; then
  bad "HQ holds rows for no edge other than ${TIER} — (c) would have no"
  note "" "control, and an HQ-wide outage would read as a successful sever."
  exit 1
fi
ok "peer edge for control: ${PEER}"
ok "tier newest=${b_tier}"
ok "HQ   newest=${b_hq}  rows=${b_rows}  lag=${b_hqlag}s (fresh — (c) can fail)"

# --- 1. sever ---------------------------------------------------------------
echo
echo "severing (all paths, proven both ways)"
if ! bash "${HERE}/sever-tier.sh" "$TIER" on "$NS"; then
  bad "sever did not prove itself — refusing to report on an unproven cut."
  exit 1
fi

echo
echo "dwelling ${DWELL}s under severance"
sleep "$DWELL"

# FROZEN IS A COMPARISON BETWEEN TWO SAMPLES TAKEN DURING SEVERANCE, never
# a comparison against the baseline. Between reading the baseline and the
# cut taking hold, a few in-flight messages still land at HQ -- measured
# once at 4.4 seconds' worth. Requiring HQ's timestamp to equal the
# baseline exactly fails on that race and reports a working sever as
# broken, which is the mirror image of the bug this whole test exists for.
#
# So: sample, wait, sample again. If HQ did not move BETWEEN those two, it
# has stopped, whatever it did in the first seconds.
d_hq1="$(hq_q "$HQ_NEWEST")"
d_cm1="$(cm_q)"
cm_t1=$SECONDS
echo "  HQ at T1: ${d_hq1}"
echo "  tier cm-service, observe from ${CM_EDGE}, at T1: ${d_cm1:-UNREACHABLE}"
sleep 40
echo "  HQ at T2: $(hq_q "$HQ_NEWEST")"
d_cm2="$(cm_q)"
# (e) does not assume a message rate: while T1 held a value and T2 has not
# moved past it, sample again every 5 s, up to CM_WAIT_S after T1.
case "${d_cm1:-UNREACHABLE}" in
  *UNREACHABLE*|*ABSENT*) ;;
  *)
    while [ $((SECONDS - cm_t1)) -lt "$CM_WAIT" ]; do
      case "${d_cm2:-UNREACHABLE}" in
        *UNREACHABLE*|*ABSENT*) ;;
        *) [ "${d_cm2%% *}" -gt "${d_cm1%% *}" ] 2>/dev/null && break ;;
      esac
      sleep 5
      d_cm2="$(cm_q)"
    done ;;
esac
cm_span=$((SECONDS - cm_t1))
echo "  tier cm-service, observe from ${CM_EDGE}, at T2 (+${cm_span}s): ${d_cm2:-UNREACHABLE}"

d_tier="$(tier_q "$TIER_NEWEST")"
d_sevage="$(tier_q "$TIER_SEV_AGE")"
d_hq="$(hq_q "$HQ_NEWEST")"
d_rows="$(hq_q "$HQ_ROWS")"
d_peerlag="$(hq_q "select coalesce(extract(epoch from now()-max(last_sample_at))::int,-1) from telemetry_latest_state where edge_id='${PEER}';")"
d_hqlag="$(hq_q "select coalesce(extract(epoch from now()-max(last_sample_at))::int,-1) from telemetry_latest_state where edge_id='${TIER}';")"

echo
echo "during severance"
# (a) the tier advances
if [ "$d_tier" != "$b_tier" ] && [ "$d_tier" != "none" ]; then
  ok "(a) tier ADVANCED  ${b_tier} -> ${d_tier}"
else
  bad "(a) tier did NOT advance (still ${d_tier}) — it is frozen, not severance-tolerant."
fi
# (b) severity still computing
if [ -n "$d_sevage" ] && [ "$d_sevage" -ge 0 ] 2>/dev/null && [ "$d_sevage" -lt 60 ]; then
  ok "(b) tier severity still computing (updated ${d_sevage}s ago)"
else
  bad "(b) tier severity stale or absent (age=${d_sevage:-?}s)"
fi
# (c) HQ stale, not fresh, not empty
if [ -z "$d_rows" ] || [ "$d_rows" -eq 0 ] 2>/dev/null; then
  bad "(c) HQ went EMPTY for ${TIER}. Not stale — nothing writes its view."
  note "" "'No data' and 'old data' say opposite things to an operator."
elif [ "$d_hq" != "$d_hq1" ]; then
  bad "(c) HQ IS STILL ADVANCING while the site is severed:"
  note "" "${d_hq1} -> ${d_hq}, 40s apart, both during severance."
  note "" "A path still crosses the boundary. Every severance result from"
  note "" "this deployment is void until it is found."
elif [ -z "$d_hqlag" ] || [ "$d_hqlag" -lt 45 ] 2>/dev/null; then
  bad "(c) HQ stopped advancing but is only ${d_hqlag:-?}s behind — too"
  note "" "little to distinguish a severed edge from a slow one. Dwell longer."
elif [ -z "$d_peerlag" ] || [ "$d_peerlag" -lt 0 ] 2>/dev/null || [ "$d_peerlag" -gt 90 ] 2>/dev/null; then
  bad "(c) ${TIER} froze at HQ, but so did the peer ${PEER} (${d_peerlag:-?}s)."
  note "" "That is an HQ-wide outage wearing a successful sever's clothes."
else
  ok "(c) HQ STALE and intact — frozen at ${d_hq} (${d_hqlag}s behind),"
  note "" "unmoved across 40s of severance, ${d_rows} rows retained"
  note "" "control: peer ${PEER} still fresh at HQ (${d_peerlag}s) — HQ is"
  note "" "healthy and ingesting, so this staleness is ${TIER}-specific"
  c_froze=1
fi
# (e) the tier's cm-service still handles this edge's telemetry. Same
# discipline as (c): two samples, both during severance, never the baseline.
case "${d_cm1:-UNREACHABLE} ${d_cm2:-UNREACHABLE}" in
  *UNREACHABLE*)
    bad "(e) could not read the tier cm-service's metrics (deploy/openddil-tier-cm-${TIER},"
    note "" "port ${CM_PORT}): T1=${d_cm1:-UNREACHABLE} T2=${d_cm2:-UNREACHABLE}" ;;
  *ABSENT*)
    bad "(e) no observe series for edge ${CM_EDGE} on the tier cm-service"
    note "" "(T1: ${d_cm1}; T2: ${d_cm2}). Either the image predates the"
    note "" "input gauge, the tier's telemetry names another edge (set CM_EDGE),"
    note "" "or the tier has no direct ingest and handles no telemetry at all."
    ;;
  *)
    e1="${d_cm1%% *}"; e2="${d_cm2%% *}"; e2age="${d_cm2##* }"
    if [ "$e2" -gt "$e1" ] 2>/dev/null; then
      ok "(e) tier cm-service handled ${CM_EDGE}'s telemetry while severed —"
      note "" "last handled ${e1} -> ${e2} within ${cm_span}s (${e2age}s ago at T2)"
    else
      bad "(e) tier cm-service did NOT handle ${CM_EDGE}'s telemetry in ${cm_span}s"
      note "" "of severance (CM_WAIT_S ${CM_WAIT}; last handled stuck at ${e2}, ${e2age}s"
      note "" "ago). The store may still move — (a) — while configuration state"
      note "" "has stopped."
    fi ;;
esac

# --- 2. heal ----------------------------------------------------------------
echo
echo "healing"
bash "${HERE}/sever-tier.sh" "$TIER" off "$NS" || bad "heal did not prove itself"

echo
echo "waiting for convergence"
converged=0
for i in $(seq 1 20); do
  sleep 6
  a_hq="$(hq_q "$HQ_NEWEST")"
  if [ "$a_hq" != "$d_hq" ] && [ "$a_hq" != "none" ]; then
    converged=1; break
  fi
done

echo
echo "after heal"
if [ "$converged" -eq 1 ] && [ "$c_froze" -eq 1 ]; then
  ok "(d) HQ CONVERGED — ${d_hq} -> ${a_hq} (drained after $((i*6))s)"
  note "" "non-vacuous: HQ was observed frozen at ${d_hq} first"
elif [ "$converged" -eq 1 ]; then
  # HQ resumed advancing, but it had never stopped. That is not a
  # convergence result -- it is the original rung (iv), which passed for
  # months by comparing a moving value to itself. Reporting it as a pass
  # here would launder a failed (c) into a green (d).
  bad "(d) VACUOUS — HQ advanced after heal, but (c) never saw it freeze."
  note "" "There is nothing to converge from. This is not evidence."
else
  bad "(d) HQ did not resume advancing within 120s of heal (stuck at ${d_hq})"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "severance acceptance: PASS (a,b,c,d,e)"
  echo
  echo "WHAT THIS DOES NOT ESTABLISH:"
  echo "  * That HQ's staleness is VISIBLE to an operator. (c) reads the"
  echo "    store; the freshness indicator in the UI is a separate claim"
  echo "    and needs an eye on the screen."
  echo "  * That any tier but ${TIER} behaves this way. One site."
  echo "  * That the tier's configuration state is RIGHT. (e) says its"
  echo "    cm-service finished handling a message from ${CM_EDGE} in the"
  echo "    severed window, dropped messages included; not what it decided."
  exit 0
fi
echo "severance acceptance: FAILED" >&2
exit 1
