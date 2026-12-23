#!/usr/bin/env bash
# ===========================================================================
# test_check_uplink_tls_secrets.sh -- offline test of scripts/check-uplink-tls-secrets.sh.
#
# The script renders the chart and reads Secret key names from a cluster. Here
# the cluster is a stand-in script named kubectl, first on PATH, driven by knob
# variables; the real kubectl is never run and KUBECONFIG is /dev/null. Renders
# are piped by the script under test and never written to a file.
#
# Topology (the render test's own): brokers region-a and hq take a server
# Secret each; the relays edge-a1, edge-a2, edge-d and region-a take a client
# Secret each. So the switch-on render mounts 6 Secrets.
#
# Cases (release name "t"):
#   1. switch off: exit 0, nothing to check, no cluster call at all.
#   2. all 6 Secrets present with three keys: exit 0, 6 PRESENT, summary exact.
#   3. one client Secret absent: exit 1, ABSENT.
#   4. one server Secret without ca.crt: exit 1, KEY MISSING.
#   5. namespace read fails: exit 3.
#   6. one Secret read fails with a connection error: exit 3.
#   7. no declared cluster: exit 78, no get call.
#   8. the stand-in reports another context: exit 78, no get call.
#   9. certManager on, no Secret present: exit 0, 6 EXCEPTION lines.
#  10. certManager on, one Secret without ca.crt: exit 1, KEY MISSING.
#  11. over all cases: only the three permitted calls were made, the canary
#      printed by any other call appears in no output, and no file holds a
#      rendered document.
#
# Exit 0 = ALL PASS, 1 = FAILED, 2 = skipped (no helm).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../check-uplink-tls-secrets.sh"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0
mkdir -p "$TMP/bin" "$TMP/secrets" "$TMP/tmpdir"

# Values only (no Secrets): safe on disk.
cat > "$TMP/values.yaml" <<'YAML'
tierNode:
  enabled: true
  tiers: [region-a, edge-a1, edge-a2]
linkStatus:
  enabled: true
releasability:
  enabled: true
regions:
  - id: region-a
edges:
  - id: edge-a1
    region: region-a
    udpPort: 62040
  - id: edge-a2
    region: region-a
    udpPort: 62041
  - id: edge-d
    udpPort: 62042
tiers:
  - {id: region-a, kind: region, parent: root, hasChildren: true, label: region-a, publicOrigin: "", directIngest: false, region: region-a}
  - {id: edge-a1, kind: edge, parent: region-a, hasChildren: false, label: edge-a1, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-a2, kind: edge, parent: region-a, hasChildren: false, label: edge-a2, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-d, kind: edge, parent: "", hasChildren: false, label: edge-d, publicOrigin: "", directIngest: true, region: ""}
YAML

# The stand-in kubectl. Knobs (environment): KLOG (call log), SECRET_DIR (a
# file per Secret name holding its key names), KCTX (context name), NS_OK,
# FAIL_SECRET (a Secret whose read fails with a connection error).
cat > "$TMP/bin/kubectl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$KLOG"
TEMPLATE='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
case "$1 $2" in
  "config current-context")
    echo "${KCTX:-test-context}"; exit 0;;
  "get namespace")
    if [ "${NS_OK:-1}" = 1 ]; then exit 0; fi
    echo 'Error from server (NotFound): namespaces "x" not found' >&2; exit 1;;
  "get secret")
    if [ "$#" -eq 7 ] && [ "$4" = "-n" ] && [ "$6" = "-o" ] && [ "$7" = "go-template=$TEMPLATE" ]; then
      if [ "$3" = "${FAIL_SECRET:-}" ]; then echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; exit 1; fi
      if [ -f "$SECRET_DIR/$3" ]; then cat "$SECRET_DIR/$3"; exit 0; fi
      echo "Error from server (NotFound): secrets \"$3\" not found" >&2; exit 1
    fi;;
esac
echo CANARY-fake-not-a-key
exit 0
STUB
chmod +x "$TMP/bin/kubectl"

ALLOUT=""
ALLLOG=""
OUT=""; RC=0
ON=(--set brokerSecurity.uplinkTls.enabled=true)
CM=(--set brokerSecurity.uplinkTls.certManager.enabled=true --set brokerSecurity.uplinkTls.certManager.issuerRef.name=test-issuer)
NAMES=(t-broker-uplink-tls-region-a t-broker-uplink-tls-hq t-uplink-client-tls-edge-a1 t-uplink-client-tls-edge-a2 t-uplink-client-tls-edge-d t-uplink-client-tls-region-a)

# fill_secrets: every needed Secret present with the three keys.
fill_secrets() {
  rm -f "$TMP/secrets"/*
  local n
  for n in "${NAMES[@]}"; do printf 'tls.crt\ntls.key\nca.crt\n' > "$TMP/secrets/$n"; done
}

# run <env assignments...> -- <helm args>: runs the script with the stand-in
# first on PATH. Output in OUT, status in RC; the call log is KLOG.
run() {
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  rm -f "$TMP/klog"
  OUT="$(env PATH="$TMP/bin:$PATH" KUBECONFIG=/dev/null TMPDIR="$TMP/tmpdir" OPENDDIL_EXPECT_CONTEXT=test-context \
        OPENDDIL_RELEASE=t KLOG="$TMP/klog" SECRET_DIR="$TMP/secrets" ${envs[@]+"${envs[@]}"} \
        bash "$SCRIPT" ns -- -f "$TMP/values.yaml" "$@" 2>&1)"
  RC=$?
  ALLOUT="$ALLOUT"$'\n'"$OUT"
  [ -f "$TMP/klog" ] && ALLLOG="$ALLLOG"$'\n'"$(cat "$TMP/klog")"
}

# expect <case> <rc> <line...>: the exit code and every named line (whole-line match).
expect() {
  local name="$1" want_rc="$2"; shift 2
  local miss=""
  [ "$RC" = "$want_rc" ] || miss="$miss exit $RC, want $want_rc;"
  local l
  for l in "$@"; do
    printf '%s\n' "$OUT" | grep -qxF -- "$l" || miss="$miss missing line [$l];"
  done
  if [ -z "$miss" ]; then echo "PASS $name"; else echo "FAIL $name:$miss"; FAIL=1; fi
}

no_get_call() {
  if [ -f "$TMP/klog" ] && grep -q '^get' "$TMP/klog"; then echo "FAIL $1: a get call was made"; FAIL=1; else echo "PASS $1: no get call"; fi
}

# ---- 1 -------------------------------------------------------------------
fill_secrets
run --
expect "1 switch off: nothing to check" 0 "uplink TLS is off in this render: nothing to check"
if [ ! -s "$TMP/klog" ]; then echo "PASS 1 switch off: no cluster call"; else echo "FAIL 1 switch off: the cluster was called"; FAIL=1; fi

# ---- 2 -------------------------------------------------------------------
# The topology gives 6 names: 2 server Secrets (region-a, hq) and 4 client Secrets.
fill_secrets
run -- "${ON[@]}"
lines=()
for n in "${NAMES[@]}"; do lines+=("PRESENT $n"); done
expect "2 all present" 0 "${lines[@]}" "uplink TLS Secrets: 6 needed, 6 present with all keys, 0 absent, 0 with a key missing, 0 exceptions"
c="$(printf '%s\n' "$OUT" | grep -c '^PRESENT ')"
[ "$c" = 6 ] && echo "PASS 2 six PRESENT lines" || { echo "FAIL 2 PRESENT lines: $c, want 6"; FAIL=1; }

# ---- 3 -------------------------------------------------------------------
fill_secrets; rm -f "$TMP/secrets/t-uplink-client-tls-edge-a1"
run -- "${ON[@]}"
expect "3 one client Secret absent" 1 "ABSENT t-uplink-client-tls-edge-a1" "uplink TLS Secrets: 6 needed, 5 present with all keys, 1 absent, 0 with a key missing, 0 exceptions"

# ---- 4 -------------------------------------------------------------------
fill_secrets; printf 'tls.crt\ntls.key\n' > "$TMP/secrets/t-broker-uplink-tls-hq"
run -- "${ON[@]}"
expect "4 one server Secret without ca.crt" 1 "KEY MISSING t-broker-uplink-tls-hq: ca.crt" "uplink TLS Secrets: 6 needed, 5 present with all keys, 0 absent, 1 with a key missing, 0 exceptions"

# ---- 5 -------------------------------------------------------------------
fill_secrets
run NS_OK=0 -- "${ON[@]}"
expect "5 namespace read fails" 3 "namespace not found or cluster unreachable: GATE NOT RUN"

# ---- 6 -------------------------------------------------------------------
fill_secrets
run FAIL_SECRET=t-uplink-client-tls-edge-d -- "${ON[@]}"
expect "6 one read fails with a connection error" 3

# ---- 7 -------------------------------------------------------------------
# No declared cluster. (If the repo root holds a .expected-context file the
# guard may refuse for a different stated reason; the exit code is the same.)
fill_secrets
rm -f "$TMP/klog"
OUT="$(env -u OPENDDIL_EXPECT_CONTEXT PATH="$TMP/bin:$PATH" KUBECONFIG=/dev/null TMPDIR="$TMP/tmpdir" OPENDDIL_RELEASE=t \
      KLOG="$TMP/klog" SECRET_DIR="$TMP/secrets" bash "$SCRIPT" ns -- -f "$TMP/values.yaml" "${ON[@]}" 2>&1)"; RC=$?
ALLOUT="$ALLOUT"$'\n'"$OUT"; [ -f "$TMP/klog" ] && ALLLOG="$ALLLOG"$'\n'"$(cat "$TMP/klog")"
expect "7 no declared cluster" 78
no_get_call "7"

# ---- 8 -------------------------------------------------------------------
fill_secrets
run KCTX=some-other-context -- "${ON[@]}"
expect "8 another context" 78
no_get_call "8"

# ---- 9 -------------------------------------------------------------------
rm -f "$TMP/secrets"/*
run -- "${ON[@]}" "${CM[@]}"
lines=()
for n in "${NAMES[@]}"; do lines+=("EXCEPTION $n: absent; a rendered Certificate makes it after the roll"); done
expect "9 certManager on, nothing present" 0 "${lines[@]}" "uplink TLS Secrets: 6 needed, 0 present with all keys, 0 absent, 0 with a key missing, 6 exceptions"

# ---- 10 ------------------------------------------------------------------
fill_secrets; printf 'tls.crt\ntls.key\n' > "$TMP/secrets/t-uplink-client-tls-edge-d"
run -- "${ON[@]}" "${CM[@]}"
expect "10 certManager on, one Secret without ca.crt" 1 "KEY MISSING t-uplink-client-tls-edge-d: ca.crt"

# ---- 11 ------------------------------------------------------------------
TEMPLATE='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
bad=""
while IFS= read -r l; do
  [ -n "$l" ] || continue
  case "$l" in
    "config current-context") ;;
    "get namespace ns") ;;
    "get secret t-"*)
      # Exactly: get secret <name> -n ns -o go-template=<the template>
      rest="${l#get secret t-}"
      if [ "${rest#* -n ns -o }" = "go-template=$TEMPLATE" ] && [ "${rest%% *}" != "$rest" ]; then :; else bad="$bad [$l]"; fi;;
    *) bad="$bad [$l]";;
  esac
done <<EOF
$ALLLOG
EOF
if [ -z "$bad" ]; then echo "PASS 11 only permitted calls were made"; else echo "FAIL 11 other calls:$bad"; FAIL=1; fi
case "$ALLOUT" in *CANARY*) echo "FAIL 11 canary in the output"; FAIL=1;; *) echo "PASS 11 canary in no output";; esac
saved="$(grep -rlE '^kind:' "$TMP" 2>/dev/null | head -3)"
if [ -z "$saved" ]; then echo "PASS 11 no file holds a rendered document"; else echo "FAIL 11 a file holds a rendered document"; FAIL=1; fi

[ "$FAIL" = 0 ] && echo "ALL PASS" || echo "FAILED"
exit "$FAIL"
