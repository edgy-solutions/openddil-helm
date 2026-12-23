#!/usr/bin/env bash
# test_check_broker_fsync.sh — scripts/check-broker-fsync.sh against a stub
# kubectl. No cluster, no container, no port.
#
# The script and the cluster guard are copied into a temp tree, so a real
# .expected-context in the checkout plays no part. kubectl is a stub that
# answers from files in $FAKE and logs every call.
#
# THE FAKES COME FROM LIVE READS, NOT FROM MEMORY:
#   * PID 1's command line is the one read off ten live brokers on 2026-12-20,
#     all running the chart before the fsync flag:
#       /opt/redpanda/bin/redpanda --redpanda-cfg /etc/redpanda/redpanda.yaml
#       --smp=1 --overprovisioned --unsafe-bypass-fsync=true --memory=640M
#       --reserve-memory=0M --lock-memory=false
#     LIVE_OFF below is that line. LIVE_ON is the same line with the flag's
#     value changed; no broker has yet been read running it (the check exists
#     to make that read).
#   * `rpk cluster config get write_caching_default` printed "true", quoted, on
#     the same ten brokers. On a cluster using a licensed feature rpk also
#     prints a line starting "WARNING:"; which stream it uses was not recorded,
#     so the stub can put it on either.
#
# Cases:
#   A  every broker on, write caching false: PASS, rc 0; EXPECT=off then FAILS
#      every broker (the red-check).
#   B  the live line of 2026-12-20: EXPECT=on FAILS every broker; EXPECT=off passes.
#   C  one broker off among the rest: rc 1, and only that broker is named.
#   D  fsync on but write caching true on one broker: rc 1, that broker.
#   E  no flag on the process: its own value, a FAIL under either EXPECT.
#   F  the flag twice (last wins) and the two-word spelling.
#   G  PID 1 is not the broker binary: not counted, FAIL.
#   H  a read that fails: unmeasured, FAIL.
#   I  after a rollback (flag true again, write caching still false): EXPECT=off
#      passes and prints the write caching value.
#   J  a WARNING line next to the value, on stdout and on stderr: still read.
#   K  nothing to check: no broker StatefulSet, or no namespace: rc 3.
#   L  the guard refuses a wrong context with rc 78 before any other call.
#   M  EXPECT is on or off, anything else rc 2.
#   N  read-only: over every run above, the only kubectl verbs are config
#      current-context, get and exec; every exec carries a timeout that runs in
#      the pod; the only in-pod commands are the two reads.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d "${TEST_SCRATCH:-${TMPDIR:-/tmp}}/fsync-check-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/repo/scripts/lib" "$TMP/bin" "$TMP/fake"
cp "$SRC/check-broker-fsync.sh" "$TMP/repo/scripts/"
cp "$SRC/lib/require-cluster.sh" "$TMP/repo/scripts/lib/"
FAKE="$TMP/fake"
ALLLOG="$TMP/all.log"; : > "$ALLLOG"

cat > "$TMP/bin/kubectl" <<'KEOF'
#!/usr/bin/env bash
# Stub. Answers from files in $FAKE; logs each call as one line.
printf '%s\n' "$*" >> "$FAKE/log"
if [ "$1 $2" = "config current-context" ]; then echo "$FAKE_CTX"; exit 0; fi
if [ "$1 $2" = "get ns" ]; then [ -e "$FAKE/no-ns" ] && exit 1; exit 0; fi
if [ "$1 $2" = "get statefulsets" ]; then cat "$FAKE/sts" 2>/dev/null; exit 0; fi
pod=""; prev=""
for a in "$@"; do [ "$prev" = "exec" ] && pod="$a"; prev="$a"; done
[ -n "$pod" ] || exit 9
case "$*" in
  *"/proc/1/cmdline"*)
    [ -e "$FAKE/$pod.cmdline" ] || exit 1
    cat "$FAKE/$pod.cmdline" ;;
  *"rpk cluster config get write_caching_default"*)
    [ -e "$FAKE/$pod.wc" ] || exit 1
    [ -e "$FAKE/$pod.warn-out" ] && echo "WARNING: The following Enterprise features are being used in your Redpanda cluster: [x]"
    [ -e "$FAKE/$pod.warn-err" ] && echo "WARNING: The following Enterprise features are being used in your Redpanda cluster: [x]" >&2
    cat "$FAKE/$pod.wc" ;;
  *) exit 9 ;;
esac
KEOF
chmod +x "$TMP/bin/kubectl"

LIVE_OFF="/opt/redpanda/bin/redpanda --redpanda-cfg /etc/redpanda/redpanda.yaml --smp=1 --overprovisioned --unsafe-bypass-fsync=true --memory=640M --reserve-memory=0M --lock-memory=false"
LIVE_ON="${LIVE_OFF/--unsafe-bypass-fsync=true/--unsafe-bypass-fsync=false}"
NO_FLAG="${LIVE_OFF/--unsafe-bypass-fsync=true /}"
BROKERS="t-redpanda-edge-01 t-redpanda-edge-02 t-redpanda-edge-03 t-redpanda-region-east t-redpanda-hq"

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }

# seed <cmdline> <write-caching output>: every broker gets the same state.
seed() {
  rm -rf "$FAKE"; mkdir -p "$FAKE"
  { for b in $BROKERS; do echo "statefulset.apps/$b"; done; echo "statefulset.apps/t-postgres"; } > "$FAKE/sts"
  for b in $BROKERS; do
    printf '%s\n' $1 > "$FAKE/$b-0.cmdline"
    printf '%s\n' "$2" > "$FAKE/$b-0.wc"
  done
}
# one <broker> <cmdline>: change one broker's process.
one() { printf '%s\n' $2 > "$FAKE/$1-0.cmdline"; }

# run <label> <EXPECT or ""> [context]: leaves $RC and $TMP/<label>.out
run() {
  local label="$1" expect="$2" ctx="${3:-fake-lab}"
  env PATH="$TMP/bin:$PATH" KUBECONFIG=/dev/null KUBERNETES_SERVICE_HOST= \
      OPENDDIL_EXPECT_CONTEXT=fake-lab FAKE="$FAKE" FAKE_CTX="$ctx" ${expect:+EXPECT="$expect"} \
      bash "$TMP/repo/scripts/check-broker-fsync.sh" t-ns > "$TMP/$label.out" 2>&1
  RC=$?
  [ -e "$FAKE/log" ] && cat "$FAKE/log" >> "$ALLLOG"
  return 0
}
# rows <label> <RESULT>: how many broker rows end with that result.
rows() { grep -c -E "^t-redpanda-[a-z0-9-]+ .* $2\$" "$TMP/$1.out" || true; }
# row <label> <broker>: that broker's row, squeezed.
row() { grep -E "^$2 " "$TMP/$1.out" | tr -s ' '; }
is() { if [ "$2" = "$3" ]; then pass "$1 ($2)"; else fail "$1: got '$2', want '$3'"; fi; }

# --- A: all on ---------------------------------------------------------------
seed "$LIVE_ON" '"false"'
run a ""
is "A rc, every broker on" "$RC" 0
is "A broker rows passing" "$(rows a PASS)" 5
is "A a row" "$(row a t-redpanda-hq)" "t-redpanda-hq on false PASS"
grep -q '^cluster: fake-lab (asserted)$' "$TMP/a.out" && pass "A the guard ran first" || fail "A no guard line"
run a2 off
is "A red-check rc (EXPECT=off on a cluster that is on)" "$RC" 1
is "A red-check rows failing" "$(rows a2 FAIL)" 5

# --- B: the live line of 2026-12-20 --------------------------------------------
seed "$LIVE_OFF" '"true"'
run b on
is "B rc, live line with EXPECT=on" "$RC" 1
is "B rows failing" "$(rows b FAIL)" 5
is "B a row" "$(row b t-redpanda-edge-02)" "t-redpanda-edge-02 off true FAIL"
run b2 off
is "B rc, live line with EXPECT=off" "$RC" 0
is "B rows passing" "$(rows b2 PASS)" 5

# --- C: one broker off ---------------------------------------------------------
seed "$LIVE_ON" '"false"'; one t-redpanda-edge-03 "$LIVE_OFF"
run c on
is "C rc" "$RC" 1
is "C rows failing" "$(rows c FAIL)" 1
is "C the row" "$(row c t-redpanda-edge-03)" "t-redpanda-edge-03 off false FAIL"

# --- D: write caching true on one ---------------------------------------------
seed "$LIVE_ON" '"false"'; printf '"true"\n' > "$FAKE/t-redpanda-hq-0.wc"
run d on
is "D rc" "$RC" 1
is "D rows failing" "$(rows d FAIL)" 1
is "D the row" "$(row d t-redpanda-hq)" "t-redpanda-hq on true FAIL"

# --- E: no flag ----------------------------------------------------------------
seed "$LIVE_ON" '"false"'; one t-redpanda-edge-01 "$NO_FLAG"
run e on
is "E rc with EXPECT=on" "$RC" 1
is "E the row" "$(row e t-redpanda-edge-01)" "t-redpanda-edge-01 no-flag false FAIL"
seed "$LIVE_OFF" '"true"'; one t-redpanda-edge-01 "$NO_FLAG"
run e2 off
is "E rc with EXPECT=off" "$RC" 1
is "E the row under off" "$(row e2 t-redpanda-edge-01)" "t-redpanda-edge-01 no-flag true FAIL"

# --- F: twice, and the two-word spelling ---------------------------------------
seed "$LIVE_ON" '"false"'
one t-redpanda-edge-01 "$LIVE_OFF --unsafe-bypass-fsync=false"
one t-redpanda-edge-02 "$LIVE_ON --unsafe-bypass-fsync=true"
one t-redpanda-edge-03 "$NO_FLAG --unsafe-bypass-fsync false"
one t-redpanda-region-east "$NO_FLAG --unsafe-bypass-fsync true"
one t-redpanda-hq "$NO_FLAG --unsafe-bypass-fsync=maybe"
run f on
is "F true then false reads on" "$(row f t-redpanda-edge-01)" "t-redpanda-edge-01 on false PASS"
is "F false then true reads off" "$(row f t-redpanda-edge-02)" "t-redpanda-edge-02 off false FAIL"
is "F two words, false" "$(row f t-redpanda-edge-03)" "t-redpanda-edge-03 on false PASS"
is "F two words, true" "$(row f t-redpanda-region-east)" "t-redpanda-region-east off false FAIL"
is "F a value that is neither" "$(row f t-redpanda-hq)" "t-redpanda-hq unreadable false FAIL"

# --- G: PID 1 is not the broker -------------------------------------------------
seed "$LIVE_ON" '"false"'; one t-redpanda-hq "/usr/bin/rpk redpanda start --unsafe-bypass-fsync=false"
run g on
is "G rc" "$RC" 1
is "G the row" "$(row g t-redpanda-hq)" "t-redpanda-hq not-broker false FAIL"

# --- H: a failed read ------------------------------------------------------------
seed "$LIVE_ON" '"false"'; rm "$FAKE/t-redpanda-edge-02-0.cmdline" "$FAKE/t-redpanda-edge-03-0.wc"
run h on
is "H rc" "$RC" 1
is "H process unread" "$(row h t-redpanda-edge-02)" "t-redpanda-edge-02 unmeasured false FAIL"
is "H setting unread" "$(row h t-redpanda-edge-03)" "t-redpanda-edge-03 on unmeasured FAIL"

# --- I: after a rollback ---------------------------------------------------------
seed "$LIVE_OFF" '"false"'
run i off
is "I rc" "$RC" 0
is "I a row shows write caching still false" "$(row i t-redpanda-hq)" "t-redpanda-hq off false PASS"
run i2 on
is "I the same state with EXPECT=on" "$RC" 1

# --- J: a WARNING line next to the value ------------------------------------------
seed "$LIVE_ON" '"false"'; : > "$FAKE/t-redpanda-hq-0.warn-out"; : > "$FAKE/t-redpanda-edge-01-0.warn-err"
run j on
is "J rc" "$RC" 0
is "J warning on stdout" "$(row j t-redpanda-hq)" "t-redpanda-hq on false PASS"
is "J warning on stderr" "$(row j t-redpanda-edge-01)" "t-redpanda-edge-01 on false PASS"

# --- K: nothing to check ------------------------------------------------------------
seed "$LIVE_ON" '"false"'; echo "statefulset.apps/t-postgres" > "$FAKE/sts"
run k on
is "K no broker StatefulSet" "$RC" 3
seed "$LIVE_ON" '"false"'; : > "$FAKE/no-ns"
run k2 on
is "K no namespace" "$RC" 3

# --- L: the guard ------------------------------------------------------------------
seed "$LIVE_ON" '"false"'
run l on some-other-cluster
is "L rc on a wrong context" "$RC" 78
is "L calls made before the refusal" "$(grep -c -v '^config current-context$' "$FAKE/log" || true)" 0

# --- M: EXPECT ------------------------------------------------------------------------
seed "$LIVE_ON" '"false"'
run m maybe
is "M a bad EXPECT" "$RC" 2

# --- N: read-only, over every call above ------------------------------------------------
verbs="$(awk '{ if ($1 == "config") print $1 " " $2; else if ($1 == "get") print "get"; else if ($1 == "-n") print $3; else print "other:" $1 }' "$ALLLOG" | sort -u | tr '\n' ',')"
is "N kubectl verbs used" "$verbs" "config current-context,exec,get,"
is "N exec calls with no in-pod timeout" "$(grep ' exec ' "$ALLLOG" | grep -c -v -E ' -- timeout [0-9]+ ' || true)" 0
inpod="$(grep ' exec ' "$ALLLOG" | sed -E 's/^.* -- timeout [0-9]+ //' | sort -u | tr '\n' '|')"
is "N in-pod commands" "$inpod" 'rpk cluster config get write_caching_default|sh -c tr "\0" "\n" < /proc/1/cmdline|'
is "N calls logged" "$([ "$(wc -l < "$ALLLOG")" -ge 100 ] && echo enough || echo few)" enough

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
