#!/usr/bin/env bash
# ===========================================================================
# check-uplink-tls-secrets.sh -- do the Secrets that mutual TLS on the broker
# uplink listeners mounts exist, and hold all three keys?
# ===========================================================================
# usage: check-uplink-tls-secrets.sh <namespace> -- <helm template args>
#
# WHAT IT CHECKS. With brokerSecurity.uplinkTls.enabled=true every parent
# broker mounts a server Secret and every uplink relay mounts a client Secret,
# by fixed name:
#     <release>-broker-uplink-tls-<brokerId>
#     <release>-uplink-client-tls-<tierId>
# each holding tls.crt, tls.key and ca.crt. With certManager.enabled=false
# nothing in the chart makes them, and a missing one leaves a pod waiting on
# its mount. This script renders the chart with the same arguments the roll
# will use, takes the Secret names the render mounts, and reads the live
# namespace for each: present with all three keys, absent, or a key missing.
# A Secret that is absent but is made by a Certificate in the same render is
# reported as an exception, not a failure: cert-manager creates it after the
# roll.
#
# WHEN TO RUN IT. Before a roll that turns the switch on, and before any later
# roll while it is on.
#
# THE RENDER. `helm template` is piped straight into an awk filter that prints
# names only. The render is never written to a file and never held whole in a
# variable. The release name is $OPENDDIL_RELEASE (default openddil); the
# chart is $CHART (default the repo's openddil-demo).
#
# WHAT IT READS. One `kubectl get secret` per name. That call fetches the
# whole Secret, values included, from the API server into the kubectl
# process; its go-template prints the key names of .data and nothing else, the
# output is held in a shell variable for the key check, and nothing is written
# to a file. So the account it runs as needs the right to get Secrets in the
# namespace, the same right that reads their values.
#
# SWITCH OFF. "Nothing to check" (exit 0, no cluster call, no cluster guard)
# only when the render has no Secret mount by the names above AND no line
# naming the uplink TLS mount or client Secret at all. A render that names
# them but mounts no Secret by the expected names (a renamed Secret, a
# different release name in the chart) is not read as "off": exit 3.
#
# EXIT CODES. 0 pass, or the switch off as above; 1 fail (a Secret is absent
# with no Certificate making it, or lacks a key); 3 not run (helm or kubectl
# missing, the render failed, the render names uplink TLS but mounts no Secret
# by the expected names, the namespace unreadable, a read failed for a reason
# other than NotFound, a refused read included); 78 the cluster guard refused.
# ===========================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REL="${OPENDDIL_RELEASE:-openddil}"
CHART="${CHART:-$HERE/../openddil-demo}"

if [ "$#" -lt 2 ] || [ "${2:-}" != "--" ]; then
  echo "usage: $(basename "$0") <namespace> -- <helm template args>" >&2
  exit 3
fi
NS="$1"; shift 2
HELM_ARGS=("$@")

command -v helm >/dev/null 2>&1 || { echo "helm not found: GATE NOT RUN"; exit 3; }

# Names only. Lines starting "Error:" are helm's own failure text, passed on
# tagged so the cause can be printed.
NAMES="$(
  helm template "$REL" "$CHART" ${HELM_ARGS[@]+"${HELM_ARGS[@]}"} 2>&1 | awk -v rel="$REL" '
    function flush(   i, tag) {
      tag = (kind == "Certificate") ? "cert" : "mount"
      for (i = 1; i <= n; i++) print tag " " names[i]
      n = 0; kind = ""
    }
    function starts(s, p) { return length(s) > length(p) && substr(s, 1, length(p)) == p }
    /^---/ { flush(); next }
    /^Error:/ { print "ERR " $0; next }
    /uplink-tls|uplink-client-tls/ { signs++ }
    /^kind:/ { kind = $2; next }
    /^[ -]*secretName:/ {
      v = $0
      sub(/^[ -]*secretName:[ ]*/, "", v)
      sub(/[ ]*(#.*)?$/, "", v)
      gsub(/["\047]/, "", v)
      if (starts(v, rel "-broker-uplink-tls-") || starts(v, rel "-uplink-client-tls-")) names[++n] = v
    }
    END { flush(); print "SIGNS " (signs + 0) }
  '
)"
RC=$?
if [ "$RC" -ne 0 ]; then
  echo "helm template failed: $(printf '%s\n' "$NAMES" | grep '^ERR ' | tail -1 | cut -c5-)"
  exit 3
fi

MOUNTS="$(printf '%s\n' "$NAMES" | awk '$1 == "mount" {print $2}' | sort -u)"
CERTS="$(printf '%s\n' "$NAMES" | awk '$1 == "cert" {print $2}' | sort -u)"
SIGNS="$(printf '%s\n' "$NAMES" | awk '$1 == "SIGNS" {print $2}')"

if [ -z "$MOUNTS" ]; then
  if [ "${SIGNS:-x}" = 0 ]; then
    echo "uplink TLS is off in this render: nothing to check"
    exit 0
  fi
  echo "uplink TLS shows in this render (${SIGNS:-unknown} lines name it) but no Secret is mounted by the names this script checks: GATE NOT RUN"
  exit 3
fi

command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found: GATE NOT RUN"; exit 3; }

# shellcheck source=lib/require-cluster.sh
. "$HERE/lib/require-cluster.sh"
openddil_require_cluster

if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "namespace not found or cluster unreachable: GATE NOT RUN"
  exit 3
fi

TEMPLATE='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
needed=0; present=0; absent=0; keymiss=0; exceptions=0
while IFS= read -r name; do
  [ -n "$name" ] || continue
  needed=$((needed + 1))
  res="$(kubectl get secret "$name" -n "$NS" -o go-template="$TEMPLATE" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if printf '%s\n' "$res" | grep -qiE 'NotFound|not found'; then
      if printf '%s\n' "$CERTS" | grep -qxF -- "$name"; then
        echo "EXCEPTION $name: absent; a rendered Certificate makes it after the roll"
        exceptions=$((exceptions + 1))
      else
        echo "ABSENT $name"
        absent=$((absent + 1))
      fi
      continue
    fi
    echo "read of $name failed: $(printf '%s\n' "$res" | tail -1)"
    exit 3
  fi
  missing=0
  for key in tls.crt tls.key ca.crt; do
    if ! printf '%s\n' "$res" | grep -qxF -- "$key"; then
      echo "KEY MISSING $name: $key"
      missing=1
    fi
  done
  if [ "$missing" = 1 ]; then keymiss=$((keymiss + 1)); else echo "PRESENT $name"; present=$((present + 1)); fi
done <<EOF
$MOUNTS
EOF

echo "uplink TLS Secrets: $needed needed, $present present with all keys, $absent absent, $keymiss with a key missing, $exceptions exceptions"
[ $((absent + keymiss)) -gt 0 ] && exit 1
exit 0
