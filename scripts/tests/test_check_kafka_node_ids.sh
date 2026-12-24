#!/usr/bin/env bash
# Test of scripts/check-kafka-node-ids.sh against a stand-in kubectl.
# No cluster is reached: the stand-in is first on PATH and KUBECONFIG is /dev/null.
# Exit 0 all pass, 1 a failure, 2 helm missing.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../check-kafka-node-ids.sh"
CHART="${CHART:-$HERE/../../openddil-demo}"

command -v helm >/dev/null 2>&1 || { echo "helm not found"; exit 2; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/pools"
LOG="$T/calls.log"

# Stand-in kubectl. Knobs come from the environment.
cat > "$T/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$KT_LOG"
if [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  echo "${KT_CONTEXT:-test-context}"; exit 0
fi
if [ "${1:-}" = "get" ] && [ "${2:-}" = "namespace" ]; then
  exit "${KT_NS_RC:-0}"
fi
if [ "${1:-}" = "get" ] && [ "${2:-}" = "kafkanodepools.kafka.strimzi.io" ] \
   && [ "${4:-}" = "-n" ] && [ "${6:-}" = "-o" ] && [ "${7:-}" = "jsonpath={.status.nodeIds}" ]; then
  name="$3"
  if [ "${KT_FAIL_POOL:-}" = "$name" ]; then
    echo "Unable to connect to the server: dial tcp: connection refused" >&2; exit 1
  fi
  if [ -f "$KT_POOL_DIR/$name" ]; then
    cat "$KT_POOL_DIR/$name"; exit 0
  fi
  echo "Error from server (NotFound): kafkanodepools.kafka.strimzi.io \"$name\" not found" >&2
  exit 1
fi
echo "UNEXPECTED-CALL"
exit 0
STUB
chmod +x "$T/bin/kubectl"

export PATH="$T/bin:$PATH"
export KUBECONFIG=/dev/null
export OPENDDIL_EXPECT_CONTEXT=test-context
export KT_LOG="$LOG" KT_POOL_DIR="$T/pools"
export TMPDIR="$T"

FAILS=0
ALLOUT=""
ok() { # name, condition rc, detail
  if [ "$2" -eq 0 ]; then echo "PASS $1"; else echo "FAIL $1 $3"; FAILS=$((FAILS + 1)); fi
}

# Values that turn Kafka on, with several brokers and uplinks.
KAF=(--set tierNode.enabled=true --set releasability.enabled=true --set linkControl.enabled=true --set broker.kind=kafka)
RED=(--set tierNode.enabled=true --set releasability.enabled=true)

# Pool names, read in memory from the render.
NAMES="$(helm template t "$CHART" "${KAF[@]}" 2>/dev/null | awk '
  /^---/ { if (k == "KafkaNodePool" && n != "") print n; k = ""; n = ""; m = 0; next }
  /^kind:/ { k = $2; next }
  /^metadata:/ { m = 1; next }
  /^[^ #]/ { m = 0 }
  m && n == "" && /^  name:/ { n = $2 }
  END { if (k == "KafkaNodePool" && n != "") print n }
')"
NPOOLS="$(printf '%s\n' "$NAMES" | grep -c .)"
FIRST="$(printf '%s\n' "$NAMES" | sed -n 1p)"
SECOND="$(printf '%s\n' "$NAMES" | sed -n 2p)"
ok "setup: at least two pools rendered ($NPOOLS)" "$([ "$NPOOLS" -ge 2 ]; echo $?)" ""

reset() { # fill every pool with [0], clear knobs and log
  : > "$LOG"
  for n in $NAMES; do printf '[0]' > "$T/pools/$n"; done
  unset KT_FAIL_POOL
  export KT_CONTEXT=test-context KT_NS_RC=0
  export OPENDDIL_EXPECT_CONTEXT=test-context
}

OUT=""; RC=0
run() {
  OUT="$(OPENDDIL_RELEASE=t CHART="$CHART" bash "$SCRIPT" ns -- "$@" 2>&1)"; RC=$?
  ALLOUT="$ALLOUT
$OUT"
  [ -f "$LOG" ] && cat "$LOG" >> "$T/all-calls.txt"
  # No saved render: no file in the temp folder holds a line starting kind:.
  if grep -rlE '^kind:' "$T" 2>/dev/null | grep -q .; then
    ok "no saved render after run" 1 "a file holds a kind: line"
  fi
}
has() { printf '%s\n' "$OUT" | grep -qxF -- "$1"; }

# 1. Redpanda render
reset; run "${RED[@]}"
ok "1 redpanda render exits 0" "$([ "$RC" -eq 0 ]; echo $?)" "rc=$RC"
NRP="$(helm template t "$CHART" "${RED[@]}" 2>/dev/null | awk '/^---/ { k = ""; m = 0 } /^kind:/ { k = $2 } /^metadata:/ { m = 1; next } /^[^ #]/ { m = 0 } m && /^  name:/ { if (k == "StatefulSet" && index($2, "t-redpanda-") == 1) c++; m = 0 } END { print c + 0 }')"
ok "1 nothing-to-check line" "$(has "broker kind redpanda in this render ($NRP Redpanda brokers, no Kafka node pool): nothing to check"; echo $?)" "$OUT"
ok "1 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 2. all [0]
reset; run "${KAF[@]}"
ok "2 all [0] exits 0" "$([ "$RC" -eq 0 ]; echo $?)" "rc=$RC"
oks="$(printf '%s\n' "$OUT" | grep -c '^OK ')"
ok "2 one OK line per pool ($NPOOLS)" "$([ "$oks" -eq "$NPOOLS" ]; echo $?)" "got $oks"
ok "2 summary" "$(has "Kafka node pools: $NPOOLS rendered, $NPOOLS with node id 0, 0 wrong, 0 absent, 0 not read"; echo $?)" "$OUT"

# 3. [1]
reset; printf '[1]' > "$T/pools/$FIRST"; run "${KAF[@]}"
ok "3 wrong id exits 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"
ok "3 WRONG line" "$(has "WRONG $FIRST: node ids [1], expected [0]"; echo $?)" "$OUT"

# 4. [0,1]
reset; printf '[0,1]' > "$T/pools/$FIRST"; run "${KAF[@]}"
ok "4 two ids exits 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"
ok "4 WRONG line" "$(has "WRONG $FIRST: node ids [0,1], expected [0]"; echo $?)" "$OUT"

# 5. spaces
reset; printf '[ 0 ]' > "$T/pools/$FIRST"; run "${KAF[@]}"
ok "5 spaced [ 0 ] exits 0" "$([ "$RC" -eq 0 ]; echo $?)" "rc=$RC"

# 6. one empty
reset; : > "$T/pools/$FIRST"; run "${KAF[@]}"
ok "6 empty answer exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "6 NOT READ line" "$(has "NOT READ $FIRST: the pool reports no node ids"; echo $?)" "$OUT"

# 7. one empty, another [1]
reset; : > "$T/pools/$FIRST"; printf '[1]' > "$T/pools/$SECOND"; run "${KAF[@]}"
ok "7 empty plus wrong exits 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"

# 8. absent
reset; rm -f "$T/pools/$FIRST"; run "${KAF[@]}"
ok "8 absent exits 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"
ok "8 ABSENT line" "$(has "ABSENT $FIRST"; echo $?)" "$OUT"

# 9. namespace read fails
reset; export KT_NS_RC=1; run "${KAF[@]}"
ok "9 namespace failure exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "9 gate-not-run line" "$(has 'namespace not found or cluster unreachable: GATE NOT RUN'; echo $?)" "$OUT"

# 10. pool read fails
reset; export KT_FAIL_POOL="$FIRST"; run "${KAF[@]}"
ok "10 connection failure exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"

# 11. no declared cluster
reset; unset OPENDDIL_EXPECT_CONTEXT; run "${KAF[@]}"
ok "11 no declared cluster exits 78" "$([ "$RC" -eq 78 ]; echo $?)" "rc=$RC"
ok "11 no get call" "$(! grep -q '^get ' "$LOG"; echo $?)" "$(cat "$LOG")"

# 12. another context
reset; export KT_CONTEXT=some-other-context; run "${KAF[@]}"
ok "12 other context exits 78" "$([ "$RC" -eq 78 ]; echo $?)" "rc=$RC"
ok "12 no get call" "$(! grep -q '^get ' "$LOG"; echo $?)" "$(cat "$LOG")"

# 14 to 18 use a stand-in helm or a PATH with no cluster client; case 13
# below runs last, over the calls of every case.
# The stand-in prints a fixed render chosen by HT_MODE; printf keeps its own
# source free of lines starting kind:, which the no-saved-render check reads.
mkdir -p "$T/hbin"
cat > "$T/hbin/helm" <<'STUB'
#!/usr/bin/env bash
case "${HT_MODE:-}" in
  strimzi)
    printf '%s\n' '---' 'apiVersion: kafka.strimzi.io/v1' 'kind: Kafka' 'metadata:' '  name: t-redpanda-edge-01'
    printf '%s\n' '---' 'apiVersion: kafka.strimzi.io/v1' 'kind: KafkaTopic' 'metadata:' '  name: t-edge-01-telemetry'
    ;;
  none)
    printf '%s\n' '---' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: t-config'
    printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: StatefulSet' 'metadata:' '  name: t-postgres-hq'
    ;;
  mixed)
    printf '%s\n' '---' 'apiVersion: kafka.strimzi.io/v1' 'kind: Kafka' 'metadata:' '  name: t-redpanda-edge-01'
    printf '%s\n' '---' 'apiVersion: kafka.strimzi.io/v1' 'kind: KafkaTopic' 'metadata:' '  name: t-edge-01-telemetry'
    printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: StatefulSet' 'metadata:' '  name: t-redpanda-edge-01'
    ;;
  empty)
    ;;
esac
exit 0
STUB
chmod +x "$T/hbin/helm"

# 14. Strimzi objects but no node pool: broker kind kafka without what the check reads
reset; HT_MODE=strimzi PATH="$T/hbin:$PATH" run "${KAF[@]}"
ok "14 kafka with no pool exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "14 named" "$(has 'broker kind kafka shows in this render (2 Strimzi objects) but no Kafka node pool: GATE NOT RUN'; echo $?)" "$OUT"
ok "14 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 15. no broker of either kind
reset; HT_MODE=none PATH="$T/hbin:$PATH" run "${KAF[@]}"
ok "15 no broker exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "15 named" "$(has 'no broker of either kind in this render: GATE NOT RUN'; echo $?)" "$OUT"
ok "15 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 16. pools rendered, no cluster client on PATH: "not run", before the guard
# (which calls kubectl itself and would refuse with 78)
mkdir -p "$T/nokube"
for t in bash env awk grep tail sed dirname cat mktemp rm helm; do
  p="$(command -v "$t")" && ln -sf "$p" "$T/nokube/$t"
done
reset; PATH="$T/nokube" run "${KAF[@]}"
ok "16 no cluster client exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "16 named" "$(has 'kubectl not found: GATE NOT RUN'; echo $?)" "$OUT"
ok "16 the guard did not run" "$(! printf '%s\n' "$OUT" | grep -q 'REFUSING'; echo $?)" "$OUT"
ok "16 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 17. Strimzi objects and a Redpanda broker together, no node pool: the
# Strimzi check must answer first, so that swapping the two checks, or
# dropping the Strimzi one, reads this render as Redpanda and passes it
reset; HT_MODE=mixed PATH="$T/hbin:$PATH" run "${KAF[@]}"
ok "17 mixed with no pool exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "17 named" "$(has 'broker kind kafka shows in this render (2 Strimzi objects) but no Kafka node pool: GATE NOT RUN'; echo $?)" "$OUT"
ok "17 not read as nothing to check" "$(! printf '%s\n' "$OUT" | grep -q 'nothing to check'; echo $?)" "$OUT"
ok "17 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 18. a render with nothing in it (helm exits 0 and prints nothing): not a pass
reset; HT_MODE=empty PATH="$T/hbin:$PATH" run "${KAF[@]}"
ok "18 empty render exits 3" "$([ "$RC" -eq 3 ]; echo $?)" "rc=$RC"
ok "18 named" "$(has 'no broker of either kind in this render: GATE NOT RUN'; echo $?)" "$OUT"
ok "18 no cluster call" "$([ ! -s "$LOG" ]; echo $?)" "$(cat "$LOG")"

# 13. over all cases
bad="$(grep -vE '^(config current-context|get namespace [^ ]+|get kafkanodepools\.kafka\.strimzi\.io [^ ]+ -n [^ ]+ -o jsonpath=\{\.status\.nodeIds\})$' "$T/all-calls.txt" | head -n 1)"
ok "13 every logged call is an allowed one" "$([ -z "$bad" ]; echo $?)" "$bad"
ok "13 no unexpected call in any output" "$(! printf '%s' "$ALLOUT" | grep -q 'UNEXPECTED-CALL'; echo $?)" ""

if [ "$FAILS" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILED"; exit 1
