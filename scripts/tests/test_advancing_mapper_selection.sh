#!/usr/bin/env bash
# ===========================================================================
# test_advancing_mapper_selection.sh -- check-advancing.sh finds the per-edge
# mappers by the label openddil.io/relay-role=mapper, and shows each one under
# the name in its app.kubernetes.io/component label minus a leading "relay-".
#
# The real script runs against a stub kubectl on PATH; no cluster is touched.
# The release is called x-relay-y, so every pod name holds "-relay-" and the
# old name grep would pick up all of them. One mapper has an edge id that
# itself starts with "relay-" (the old greedy sed would cut it to "b").
#
# Cases:
#   A. the stub is asked for the label selector, and for nothing by name.
#   B. the kind-gate section lists exactly the two labelled mappers, as
#      "edge-01" and "relay-b".
#   C. neither the bridge pod nor the stall-probe pod named with "-relay-" is
#      listed.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../check-advancing.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'KEOF'
#!/usr/bin/env bash
echo "$*" >> "$KLOG"
case "$*" in
  "config current-context") echo stubctx; exit 0 ;;
esac
if [ "$1 $2" = "get pods" ]; then
  want=""
  case "$*" in *"-l openddil.io/relay-role=mapper"*) want=mapper ;; esac
  rows="x-relay-y-relay-edge-01-6d9f7c8b5-abcde|relay-edge-01|mapper
x-relay-y-relay-relay-b-7c8d9e0f1-fghij|relay-relay-b|mapper
x-relay-y-edge-hq-bridge-edge-01-5b6c7d8e9-klmno|edge-hq-bridge-edge-01|
x-relay-y-relay-stall-probe-4a5b6c7d8-pqrst|relay-stall-probe|
x-relay-y-redpanda-relay-b-0|redpanda-relay-b|"
  case "$*" in
    *"-o name"*) printf '%s\n' "$rows" | awk -F'|' '{print "pod/" $1}' ;;
    *) printf '%s\n' "$rows" | awk -F'|' -v w="$want" 'w == "" || $3 == w { printf "%s\t%s\n", $1, $2 }' ;;
  esac
  exit 0
fi
exit 1
KEOF
chmod +x "$T/bin/kubectl"
export KLOG="$T/kubectl.log"; : > "$KLOG"

OPENDDIL_EXPECT_CONTEXT=stubctx PATH="$T/bin:$PATH" bash "$SCRIPT" testns 0 > "$T/out" 2> "$T/err"
sed -n '/^kind gate/,$p' "$T/out" > "$T/gate"

if grep -q 'get pods -n testns -l openddil.io/relay-role=mapper' "$KLOG" && ! grep -q -- '-o name' "$KLOG"; then
  pass "A: pods listed by the label selector, not by name"
else fail "A: expected a label-selector listing and no name listing; kubectl saw: $(grep 'get pods' "$KLOG" | head -3 | tr '\n' ';')"; fi

if [ "$(grep -c 'UNMEASURED' "$T/gate")" -eq 2 ] \
   && grep -q '^  edge-01 *UNMEASURED' "$T/gate" && grep -q '^  relay-b *UNMEASURED' "$T/gate"; then
  pass "B: exactly the two labelled mappers, shown as edge-01 and relay-b"
else fail "B: kind-gate section was: $(tr '\n' '|' < "$T/gate")"; fi

if ! grep -q 'bridge\|stall-probe\|redpanda' "$T/gate"; then
  pass "C: no bridge, stall-probe or broker pod listed"
else fail "C: a non-mapper pod is listed: $(tr '\n' '|' < "$T/gate")"; fi

[ "$FAIL" -eq 0 ] && { echo "test_advancing_mapper_selection: ALL PASS"; exit 0; }
echo "test_advancing_mapper_selection: FAILED"; exit 1
