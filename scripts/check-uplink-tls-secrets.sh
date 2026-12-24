#!/usr/bin/env bash
# ===========================================================================
# check-uplink-tls-secrets.sh -- do the Secrets that mutual TLS on the broker
# uplink listeners mounts exist (and, in the key-name mode, hold all three keys)?
# ===========================================================================
# usage: check-uplink-tls-secrets.sh [--key-names] <namespace> -- <helm template args>
#
# TWO MODES.
#   default      existence by name only. It makes no read that asks for a
#                Secret's contents (see WHAT IT READS) and reports the keys as
#                not checked.
#   --key-names  also checks that each Secret holds the three keys. This read
#                fetches the whole Secret into kubectl, so it is turned on by
#                hand only, by the operator who holds that right. It prints key
#                names only, never a value, and writes nothing to disk. It
#                refuses (exit 3, before any render or cluster call) unless
#                its input and its output are both a terminal, so a session
#                with no terminal (an automated job, a pipe) cannot start it
#                by accident. That stops an accident, not a person: anyone at
#                a terminal can run it, and what limits the read is the
#                account's right to get Secrets.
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
# namespace for each: present, absent, or (key-name mode only) a key missing.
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
# WHAT IT READS. One `kubectl get secret` per name.
#   default: `kubectl get secret <name> -n <ns> --server-print=true
#   --no-headers`, its output thrown away; only the exit code and the error
#   text are used. kubectl (1.36, at -v=8) sends this read as
#     Accept: application/json;as=Table;v=v1;g=meta.k8s.io,
#             application/json;as=Table;v=v1beta1;g=meta.k8s.io,
#             application/json
#   with no includeObject parameter: a table first, and plain JSON, the
#   whole object, as its last choice. The Kubernetes API documents that a
#   server without the table form answers a table-only Accept with 406, and
#   answers the whole object when the client lists application/json too, as
#   kubectl does here. So this read never asks for the contents, but it does
#   not refuse them: whatever the server sends reaches the kubectl process
#   and is thrown away there. The account still needs the right to get
#   Secrets.
#   --key-names: `-o go-template` asks for the whole object (plain JSON), so
#   the whole Secret, values included, reaches the kubectl process; the
#   go-template prints the key names of .data and nothing else, the output is
#   held in a shell variable for the key check, and nothing is written to a
#   file.
#
# SWITCH OFF. "Nothing to check" (exit 0, no cluster call, no cluster guard)
# only when the render has no Secret mount by the names above AND no line
# naming the uplink TLS mount or client Secret at all. A render that names
# them but mounts no Secret by the expected names (a renamed Secret, a
# different release name in the chart) is not read as "off": exit 3.
#
# EXIT CODES. 0 pass, or the switch off as above (in the default mode a pass
# says the keys were not checked); 1 fail (a Secret is absent with no
# Certificate making it, or, in the key-name mode, lacks a key); 3 not run
# (--key-names without a terminal on input and output, helm or kubectl
# missing, the render failed, the render names uplink TLS but
# mounts no Secret by the expected names, the namespace unreadable, a read
# failed for a reason other than NotFound, a refused read included); 78 the
# cluster guard refused.
# ===========================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REL="${OPENDDIL_RELEASE:-openddil}"
CHART="${CHART:-$HERE/../openddil-demo}"

KEYS=0
if [ "${1:-}" = "--key-names" ]; then KEYS=1; shift; fi
if [ "$#" -lt 2 ] || [ "${2:-}" != "--" ]; then
  echo "usage: $(basename "$0") [--key-names] <namespace> -- <helm template args>" >&2
  exit 3
fi
NS="$1"; shift 2
HELM_ARGS=("$@")

if [ "$KEYS" = 1 ] && { [ ! -t 0 ] || [ ! -t 1 ]; }; then
  echo "--key-names runs only at a terminal (input and output both): GATE NOT RUN"
  exit 3
fi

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
  if [ "$KEYS" = 1 ]; then
    res="$(kubectl get secret "$name" -n "$NS" -o go-template="$TEMPLATE" 2>&1)"
    rc=$?
  else
    # Error text only; the table row (which holds no .data) is thrown away.
    res="$(kubectl get secret "$name" -n "$NS" --server-print=true --no-headers 2>&1 >/dev/null)"
    rc=$?
  fi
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
  if [ "$KEYS" = 0 ]; then
    echo "PRESENT $name"; present=$((present + 1))
    continue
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

if [ "$KEYS" = 1 ]; then
  echo "uplink TLS Secrets: $needed needed, $present present with all keys, $absent absent, $keymiss with a key missing, $exceptions exceptions"
else
  echo "uplink TLS Secrets: $needed needed, $present present, $absent absent, $exceptions exceptions; keys not checked (existence mode: --key-names, run by hand, checks them)"
fi
[ $((absent + keymiss)) -gt 0 ] && exit 1
exit 0
