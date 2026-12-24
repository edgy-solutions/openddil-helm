#!/usr/bin/env bash
# ===========================================================================
# test_check_uplink_tls_secrets.sh -- offline test of scripts/check-uplink-tls-secrets.sh.
#
# The script renders the chart and reads, per Secret name, either its existence
# (the default: a table read, never the contents) or, with --key-names, its key
# names. Here the cluster is a stand-in script named kubectl, first on PATH, driven by knob
# variables; the real kubectl is never run and KUBECONFIG is /dev/null. Renders
# are piped by the script under test and never written to a file.
#
# Topology (the render test's own): brokers region-a and hq take a server
# Secret each; the relays edge-a1, edge-a2, edge-d and region-a take a client
# Secret each. So the switch-on render mounts 6 Secrets.
#
# Cases (release name "t"):
#   1. switch off: exit 0, nothing to check, no cluster call at all.
#   2. default mode, all 6 Secrets present: exit 0, 6 PRESENT, the summary
#      says the keys were not checked; every Secret read is the table read
#      (no -o, no go-template, no --server-print=false), each read's output
#      went to the null device (the stand-in records where its output went),
#      and the table row the stand-in prints is in no output.
#   3. one client Secret absent (default mode): exit 1, ABSENT.
#   4. --key-names, one server Secret without ca.crt: exit 1, KEY MISSING.
#  17. --key-names, all present with three keys: exit 0, 6 PRESENT, the key
#      summary exact; every Secret read is the key-name read, and neither the
#      value line nor the canary row the stand-in sends after the key names
#      is in the output.
#      The key-name cases (4, 10, 17) run under script(1), so the script has
#      a terminal for input and output.
#   5. namespace read fails: exit 3.
#   6. one Secret read fails with a connection error: exit 3.
#   7. no declared cluster: exit 78, no get call.
#   8. the stand-in reports another context: exit 78, no get call.
#   9. certManager on, no Secret present: exit 0, 6 EXCEPTION lines.
#  10. --key-names, certManager on, one Secret without ca.crt: exit 1, KEY MISSING.
#  12. a render that names uplink TLS but mounts no Secret by the expected
#      names (a stand-in helm prints one): exit 3, GATE NOT RUN, no cluster
#      call. A render with neither: exit 0, nothing to check.
#  13. no cluster client on PATH, switch on: exit 3, kubectl not found.
#  14. no chart tool on PATH: exit 3, helm not found, no cluster call.
#  15. the render fails (certManager on, no issuer name): exit 3, the
#      render's own error named, no cluster call.
#  16. one Secret read refused (Forbidden): exit 3, the refusal named, not
#      read as absent.
#  18. --key-names with no terminal, with a terminal for input only (output
#      piped), and with one for output only (input from /dev/null): each
#      exit 3 with the refusal line, and no cluster call.
#  11. over all cases: only the four permitted calls were made, the canary
#      printed by any other call appears in no output, and no file holds a
#      rendered document.
#
# Exit 0 = ALL PASS, 1 = FAILED, 2 = skipped (no helm, or no script(1)).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../check-uplink-tls-secrets.sh"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
command -v script >/dev/null 2>&1 || { echo "SKIP: no script (util-linux), which gives the key-name cases their terminal"; exit 2; }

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
# FAIL_SECRET (a Secret whose read fails with a connection error),
# DENY_SECRET (a Secret whose read is refused, Forbidden).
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
    # Two read shapes. keys: the key-name read (-o go-template, the whole
    # object). table: the existence read (--server-print=true --no-headers,
    # a server-side table; kubectl sends Accept as=Table for it, plain JSON
    # for -o, seen against a loopback stand-in API). The NotFound text is
    # kubectl's own, from the same run.
    shape=""
    if [ "$#" -eq 7 ] && [ "$4" = "-n" ] && [ "$6" = "-o" ] && [ "$7" = "go-template=$TEMPLATE" ]; then shape=keys; fi
    if [ "$#" -eq 7 ] && [ "$4" = "-n" ] && [ "$6" = "--server-print=true" ] && [ "$7" = "--no-headers" ]; then shape=table; fi
    if [ -n "$shape" ]; then
      # Where the table read's output goes: "null" when the caller sent it to
      # the null device (a character device that is not a terminal), "kept"
      # otherwise.
      if [ "$shape" = table ] && [ -n "${KOUT:-}" ]; then
        if [ -c /dev/stdout ] && [ ! -t 1 ]; then echo null >> "$KOUT"; else echo kept >> "$KOUT"; fi
      fi
      if [ "$3" = "${FAIL_SECRET:-}" ]; then echo "Unable to connect to the server: dial tcp: i/o timeout" >&2; exit 1; fi
      if [ "$3" = "${DENY_SECRET:-}" ]; then echo "Error from server (Forbidden): secrets \"$3\" is forbidden: User \"u\" cannot get resource \"secrets\" in API group \"\" in the namespace \"ns\"" >&2; exit 1; fi
      if [ -f "$SECRET_DIR/$3" ]; then
        # The key read's answer carries, after the key names, a value line and
        # a canary row the script must never print.
        if [ "$shape" = keys ]; then cat "$SECRET_DIR/$3"; printf '%s\n' VALUE-not-for-output CANARY-row-not-for-output
        else echo "$3   kubernetes.io/tls   TABLE-ROW-not-for-output   1d"; fi
        exit 0
      fi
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
# first on PATH, with the mode flags in MODE (empty: the default mode). Output
# in OUT, status in RC; the call log is KLOG, the table reads' output log KOUT.
# TTY: empty runs it with no terminal; "both" runs it under script(1), which
# gives it a terminal for input and output; "in" the same with its output
# piped through cat; "out" the same with its input from /dev/null.
MODE=()
TTY=""
run() {
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  rm -f "$TMP/klog" "$TMP/kout"
  local E=(PATH="$TMP/bin:$PATH" KUBECONFIG=/dev/null TMPDIR="$TMP/tmpdir" OPENDDIL_EXPECT_CONTEXT=test-context
           OPENDDIL_RELEASE=t KLOG="$TMP/klog" KOUT="$TMP/kout" SECRET_DIR="$TMP/secrets" ${envs[@]+"${envs[@]}"})
  local cmd=(bash "$SCRIPT" ${MODE[@]+"${MODE[@]}"} ns -- -f "$TMP/values.yaml" "$@")
  if [ -z "$TTY" ]; then
    OUT="$(env "${E[@]}" "${cmd[@]}" 2>&1)"
    RC=$?
  else
    local line
    line="$(printf '%q ' "${cmd[@]}")"
    case "$TTY" in
      in) line="set -o pipefail; $line | cat";;
      out) line="$line < /dev/null";;
    esac
    OUT="$(env "${E[@]}" SHELL=/bin/bash script -qec "$line" /dev/null < /dev/null 2>&1)"
    RC=$?
    OUT="${OUT//$'\r'/}"
  fi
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
expect "2 default mode, all present" 0 "${lines[@]}" "uplink TLS Secrets: 6 needed, 6 present, 0 absent, 0 exceptions; keys not checked (existence mode: --key-names, run by hand, checks them)"
c="$(printf '%s\n' "$OUT" | grep -c '^PRESENT ')"
[ "$c" = 6 ] && echo "PASS 2 six PRESENT lines" || { echo "FAIL 2 PRESENT lines: $c, want 6"; FAIL=1; }
# secret_reads <shape>: every get-secret line in this case's log has the named
# shape, and there are six of them.
secret_reads() {
  local want="$1" case_name="$2" l n=0 bad=""
  while IFS= read -r l; do
    case "$l" in "get secret "*) ;; *) continue;; esac
    n=$((n + 1))
    case "$want" in
      table) [ "${l#get secret t-* -n ns }" = "--server-print=true --no-headers" ] || bad="$bad [$l]";;
      keys)  [ "${l#get secret t-* -n ns }" = "-o go-template=$TEMPLATE_K" ] || bad="$bad [$l]";;
    esac
  done < "$TMP/klog"
  if [ -z "$bad" ] && [ "$n" = 6 ]; then echo "PASS $case_name: six reads, each the $want read"
  else echo "FAIL $case_name: $n reads, want 6 $want reads;$bad"; FAIL=1; fi
}
TEMPLATE_K='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
secret_reads table "2 default mode"
if grep -qE '^get secret .*( -o |--output|go-template|jsonpath|server-print=false)' "$TMP/klog"; then
  echo "FAIL 2 default mode: a read asked for the contents"; FAIL=1
else echo "PASS 2 default mode: no read asked for the contents"; fi
case "$OUT" in *TABLE-ROW*) echo "FAIL 2 default mode: the table row reached the output"; FAIL=1;; *) echo "PASS 2 default mode: the table row is in no output";; esac
c="$(grep -cx null "$TMP/kout" 2>/dev/null)"; k="$(grep -cvx null "$TMP/kout" 2>/dev/null)"
if [ "$c" = 6 ] && [ "$k" = 0 ]; then echo "PASS 2 default mode: each table read's output went to the null device"
else echo "FAIL 2 default mode: ${c:-0} of 6 table reads sent their output to the null device, ${k:-?} kept it"; FAIL=1; fi

# ---- 3 -------------------------------------------------------------------
fill_secrets; rm -f "$TMP/secrets/t-uplink-client-tls-edge-a1"
run -- "${ON[@]}"
expect "3 one client Secret absent" 1 "ABSENT t-uplink-client-tls-edge-a1" "uplink TLS Secrets: 6 needed, 5 present, 1 absent, 0 exceptions; keys not checked (existence mode: --key-names, run by hand, checks them)"

# ---- 4 -------------------------------------------------------------------
fill_secrets; printf 'tls.crt\ntls.key\n' > "$TMP/secrets/t-broker-uplink-tls-hq"
MODE=(--key-names); TTY=both
run -- "${ON[@]}"
MODE=(); TTY=""
expect "4 key-name mode, one server Secret without ca.crt" 1 "KEY MISSING t-broker-uplink-tls-hq: ca.crt" "uplink TLS Secrets: 6 needed, 5 present with all keys, 0 absent, 1 with a key missing, 0 exceptions"

# ---- 17 ------------------------------------------------------------------
fill_secrets
MODE=(--key-names); TTY=both
run -- "${ON[@]}"
MODE=(); TTY=""
lines=()
for n in "${NAMES[@]}"; do lines+=("PRESENT $n"); done
expect "17 key-name mode, all present" 0 "${lines[@]}" "uplink TLS Secrets: 6 needed, 6 present with all keys, 0 absent, 0 with a key missing, 0 exceptions"
secret_reads keys "17 key-name mode"
case "$OUT" in *VALUE-not-for-output*|*CANARY*|*TABLE-ROW*) echo "FAIL 17 key-name mode: a value or the canary row reached the output"; FAIL=1;; *) echo "PASS 17 key-name mode: no value and no canary row in the output";; esac
if printf '%s\n' "$OUT" | grep -qxE 'tls\.crt|tls\.key|ca\.crt'; then
  echo "FAIL 17 key-name mode: a bare key name was printed"; FAIL=1
else echo "PASS 17 key-name mode: no bare key name printed"; fi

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
expect "9 certManager on, nothing present" 0 "${lines[@]}" "uplink TLS Secrets: 6 needed, 0 present, 0 absent, 6 exceptions; keys not checked (existence mode: --key-names, run by hand, checks them)"

# ---- 10 ------------------------------------------------------------------
fill_secrets; printf 'tls.crt\ntls.key\n' > "$TMP/secrets/t-uplink-client-tls-edge-d"
MODE=(--key-names); TTY=both
run -- "${ON[@]}" "${CM[@]}"
MODE=(); TTY=""
expect "10 key-name mode, certManager on, one Secret without ca.crt" 1 "KEY MISSING t-uplink-client-tls-edge-d: ca.crt"

no_call() {
  if [ -s "$TMP/klog" ]; then echo "FAIL $1: the cluster was called"; FAIL=1; else echo "PASS $1: no cluster call"; fi
}

# ---- 12 ------------------------------------------------------------------
# A stand-in helm, first on PATH, prints a made-up render. No line of this
# file starts with the kind field, so case 11's file check still holds.
mkdir -p "$TMP/hbin"
cat > "$TMP/hbin/helm" <<'STUB'
#!/bin/sh
printf '%s\n' "---" "# Source: made-up/relay.yaml"
printf 'kind: Deployment\n'
printf '%s\n' "spec:" "  template:" "    spec:" "      volumes:" "        - name: uplink-tls" "          secret:" "            secretName: t-relay-client-cert-edge-a1"
printf '%s\n' "      containers:" "        - volumeMounts:" "            - name: relay-cert" "              mountPath: /etc/uplink-tls"
exit 0
STUB
cat > "$TMP/hbin/helm-plain" <<'STUB'
#!/bin/sh
printf '%s\n' "---" "# Source: made-up/other.yaml"
printf 'kind: ConfigMap\n'
printf '%s\n' "data:" "  a: b"
STUB
chmod +x "$TMP/hbin/helm" "$TMP/hbin/helm-plain"
fill_secrets
run PATH="$TMP/hbin:$TMP/bin:$PATH" -- "${ON[@]}"
expect "12 uplink TLS named, no Secret by the expected names" 3 "uplink TLS shows in this render (2 lines name it) but no Secret is mounted by the names this script checks: GATE NOT RUN"
no_call "12 named, no mount"
mkdir -p "$TMP/hbin2"; cp "$TMP/hbin/helm-plain" "$TMP/hbin2/helm"
run PATH="$TMP/hbin2:$TMP/bin:$PATH" -- "${ON[@]}"
expect "12 neither named nor mounted: nothing to check" 0 "uplink TLS is off in this render: nothing to check"
no_call "12 neither"

# only_tools <folder> <tool...>: a PATH folder holding links to the named tools only.
only_tools() {
  local d="$1" t p; shift
  mkdir -p "$d"
  for t in "$@"; do p="$(command -v "$t")" && ln -sf "$p" "$d/$t"; done
}
BASE_TOOLS=(bash env awk grep tail cut sort dirname basename cat sed head)

# ---- 13 ------------------------------------------------------------------
only_tools "$TMP/nokube" "${BASE_TOOLS[@]}" helm
fill_secrets
run PATH="$TMP/nokube" -- "${ON[@]}"
expect "13 no cluster client" 3 "kubectl not found: GATE NOT RUN"
no_call "13 no cluster client"

# ---- 14 ------------------------------------------------------------------
only_tools "$TMP/nohelm" "${BASE_TOOLS[@]}"
ln -sf "$TMP/bin/kubectl" "$TMP/nohelm/kubectl"
fill_secrets
run PATH="$TMP/nohelm" -- "${ON[@]}"
expect "14 no chart tool" 3 "helm not found: GATE NOT RUN"
no_call "14 no chart tool"

# ---- 15 ------------------------------------------------------------------
fill_secrets
run -- "${ON[@]}" --set brokerSecurity.uplinkTls.certManager.enabled=true
case "$OUT" in
  *"helm template failed: Error: "*"certManager.issuerRef.name"*) echo "PASS 15 failed render: the render's own error named";;
  *) echo "FAIL 15 failed render: the render's error not named"; FAIL=1;;
esac
expect "15 failed render" 3
no_call "15 failed render"

# ---- 16 ------------------------------------------------------------------
fill_secrets
run DENY_SECRET=t-uplink-client-tls-edge-a2 -- "${ON[@]}"
case "$OUT" in
  *"read of t-uplink-client-tls-edge-a2 failed: Error from server (Forbidden)"*) echo "PASS 16 refused read: the refusal named";;
  *) echo "FAIL 16 refused read: the refusal not named"; FAIL=1;;
esac
expect "16 refused read" 3
case "$OUT" in *"ABSENT t-uplink-client-tls-edge-a2"*) echo "FAIL 16 refused read taken as absent"; FAIL=1;; *) echo "PASS 16 refused read not taken as absent";; esac

# ---- 18 ------------------------------------------------------------------
# --key-names without a terminal on both sides: refused before any render or
# cluster call. No terminal at all; a terminal for input only (output piped);
# a terminal for output only (input from /dev/null).
fill_secrets
MODE=(--key-names)
for TTY in "" in out; do
  case "$TTY" in "") t="no terminal";; in) t="input only a terminal";; out) t="output only a terminal";; esac
  run -- "${ON[@]}"
  expect "18 key-name mode, $t: refused" 3 "--key-names runs only at a terminal (input and output both): GATE NOT RUN"
  no_call "18 key-name mode, $t"
done
MODE=(); TTY=""

# ---- 11 ------------------------------------------------------------------
TEMPLATE='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
bad=""
while IFS= read -r l; do
  [ -n "$l" ] || continue
  case "$l" in
    "config current-context") ;;
    "get namespace ns") ;;
    "get secret t-"*)
      # Exactly: get secret <name> -n ns -o go-template=<the template> (key-name
      # mode), or get secret <name> -n ns --server-print=true --no-headers.
      rest="${l#get secret t-}"
      if [ "${rest%% *}" = "$rest" ]; then bad="$bad [$l]"
      elif [ "${rest#* -n ns -o }" = "go-template=$TEMPLATE" ]; then :
      elif [ "${rest#* -n ns }" = "--server-print=true --no-headers" ]; then :
      else bad="$bad [$l]"; fi;;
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
