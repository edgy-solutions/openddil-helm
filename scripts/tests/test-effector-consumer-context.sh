#!/usr/bin/env bash
# Offline proof, against a fake kubectl, that check-effector-consumer.sh names a
# given --context on both in-pod reads without reading the current context,
# behaves as before without one, bounds its reads either way, and treats a
# timed-out read as failed. Names are synthetic. OPENDDIL_TEST_PROBE overrides
# the probe driven (used to prove the cases can go red against an older copy).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROBE="${OPENDDIL_TEST_PROBE:-$(cd "$HERE/.." && pwd)/check-effector-consumer.sh}"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
mkdir -p "$WORK/bin"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FK/calls"
case "$*" in
  "config current-context")
    echo x >> "$FK/currentcontext"
    [ -f "$FK/current_ok" ] || exit 1
    echo synthetic-offline-ctx ;;
  *"group describe"*)
    [ -f "$FK/read_rc" ] && exit "$(cat "$FK/read_rc")"
    cat "$FIXTURES/rpk-group-describe-stable.txt" ;;
  *"topic describe"*) cat "$FIXTURES/rpk-topic-describe-good.txt" ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/kubectl"
export FK="$WORK/state" FIXTURES="$HERE/fixtures"
export PATH="$WORK/bin:$PATH"
export OPENDDIL_EXPECT_CONTEXT="synthetic-offline-ctx"
unset OPENDDIL_NAMED_CONTEXT OPENDDIL_EFFECTOR_CONSUMER_SOURCE_ONLY EFFECTOR_REQUEST_TIMEOUT EFFECTOR_REMOTE_TIMEOUT

setup() { rm -rf "${FK:?}"; mkdir -p "$FK"; : > "$FK/calls"; rm -f "$WORK/result"; }
probe() { out="$(OPENDDIL_EFFECTOR_CONSUMER_RESULT="$WORK/result" bash "$PROBE" "$@" 2>&1)"; rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
show() { echo "$out" | tail -8; cat "$FK/calls"; }

# Both reads, twice each, with the given leading arguments.
reads_are() { # prefix
  local pod=openddil-redpanda-hq-0 tail="-n openddil exec --request-timeout=40s"
  [ "$(grep -c ' exec ' "$FK/calls")" -eq 4 ] \
    && [ "$(grep -cxF -- "$1$tail $pod -c redpanda -- timeout 30 rpk group describe projector-effector-launch" "$FK/calls")" -eq 2 ] \
    && [ "$(grep -cxF -- "$1$tail $pod -c redpanda -- timeout 30 rpk topic describe effector-events -p" "$FK/calls")" -eq 2 ]
}

# The window comes first, so a context value taken as the window would replace it.
for form in split joined; do
  setup
  if [ "$form" = split ]; then probe 0 --context synthetic-offline-ctx
  else probe 0 --context=synthetic-offline-ctx; fi
  if [ $rc -eq 0 ] && reads_are "--context synthetic-offline-ctx " && [ ! -e "$FK/currentcontext" ] \
     && has "window: 0s" && has "(asserted, named by the caller)"; then
    pass "--context ($form): both reads named and bounded, current context not read"
  else fail "--context ($form) rc=$rc"; show; fi
done

setup; : > "$FK/current_ok"; probe 0
if [ $rc -eq 0 ] && reads_are "" && [ -s "$FK/currentcontext" ] && ! has "named by the caller"; then
  pass "no --context: reads unnamed and bounded, the guard reads the current context"
else fail "no --context rc=$rc"; show; fi

setup; echo 124 > "$FK/read_rc"; probe 0 --context synthetic-offline-ctx
if [ $rc -eq 3 ] && has "READ-FAILED rc=124" && [ ! -e "$WORK/result" ]; then
  pass "a read that timed out: rc 3, nothing published"
else fail "timed-out read rc=$rc"; show; fi

for args in "--context" "--context="; do
  setup; : > "$FK/current_ok"
  out="$(OPENDDIL_EFFECTOR_CONSUMER_RESULT="$WORK/result" timeout 20 bash "$PROBE" 0 $args 2>&1)"; rc=$?
  if [ $rc -eq 2 ] && has "--context needs a value" && [ ! -s "$FK/calls" ]; then
    pass "$args with no value: rc 2, no kubectl call"
  else fail "$args with no value rc=$rc"; show; fi
done

setup; probe 0 --context synthetic-other-ctx
if [ $rc -eq 78 ] && [ ! -s "$FK/calls" ]; then pass "a context the guard does not expect: rc 78, no kubectl call"
else fail "wrong context rc=$rc"; show; fi

echo
[ "$FAIL" -eq 0 ] && echo "test-effector-consumer-context.sh: ALL PASS" || echo "test-effector-consumer-context.sh: AT LEAST ONE FAILURE" >&2
exit "$FAIL"
