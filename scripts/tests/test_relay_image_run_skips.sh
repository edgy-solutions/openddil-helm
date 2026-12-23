#!/usr/bin/env bash
# ===========================================================================
# test_relay_image_run_skips.sh -- test_relay_image_run.sh on a machine with
# no `timeout` program.
#
# The image test bounds its pull and each run with `timeout`. Without the
# program, a run of the image ends 127 ("command not found"), which reads as
# failed cases about the image. The test must say what is missing instead:
#   1. no `timeout`, image local: SKIP naming `timeout`, exit 2;
#   2. the same with RELAY_IMAGE_REQUIRED=1: FAIL naming `timeout`, exit 1;
#   3. in both, docker is never asked to run or pull anything.
#
# No container and no network: `docker` is a stub that says every image is
# local and records what it was asked. PATH holds links to the few programs
# the image test needs and nothing else, so `timeout` is absent whatever the
# machine has. Skips (exit 2) without python3 with PyYAML, which the image
# test needs before it gets as far as `timeout`.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

python3 -c 'import yaml' >/dev/null 2>&1 || { echo "SKIP: no python3 with PyYAML"; exit 2; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
for prog in bash python3 dirname mktemp chmod rm cat grep head tr sed awk cut sort seq sleep env; do
  src="$(command -v "$prog")" || { echo "SKIP: no $prog on this machine"; exit 2; }
  ln -s "$src" "$T/bin/$prog"
done
cat > "$T/bin/docker" <<STUB
#!$(command -v bash)
echo "\$*" >> "$T/docker.calls"
[ "\$1 \$2" = "image inspect" ] && exit 0
exit 1
STUB
chmod 755 "$T/bin/docker"
if PATH="$T/bin" command -v timeout >/dev/null 2>&1; then
  echo "SKIP: timeout is a shell builtin here"; exit 2
fi

# Each case starts from the image test's own defaults: a caller that has set one
# of its settings (the CI job sets RELAY_IMAGE_REQUIRED for the image test's own
# step) must not change what a case sees.
CLEAR="-u RELAY_IMAGE_REQUIRED -u RELAY_IMAGE_NO_PULL -u RELAY_IMAGE_PULL_TIMEOUT"

run() { # extra env assignment or "-" -> stdout in $T/out, exit status in rc
  : > "$T/docker.calls"
  if [ "$1" = "-" ]; then
    # shellcheck disable=SC2086
    PATH="$T/bin" env $CLEAR bash "$HERE/test_relay_image_run.sh" > "$T/out" 2>&1; rc=$?
  else
    # shellcheck disable=SC2086
    PATH="$T/bin" env $CLEAR "$1" bash "$HERE/test_relay_image_run.sh" > "$T/out" 2>&1; rc=$?
  fi
}

run -
if [ "$rc" -eq 2 ] && grep -q '^SKIP: no timeout program' "$T/out"; then
  pass "1: no timeout program, image local: a skip that names timeout (exit 2)"
else
  fail "1: expected exit 2 and 'SKIP: no timeout program'; got exit $rc: $(head -c 300 "$T/out" | tr '\n' ' ')"
fi
if grep -q -E '^(run|pull) ' "$T/docker.calls"; then
  fail "3: docker was asked to run or pull: $(tr '\n' ';' < "$T/docker.calls")"
else
  pass "3: docker was not asked to run or pull anything"
fi

run RELAY_IMAGE_REQUIRED=1
if [ "$rc" -eq 1 ] && grep -q '^FAIL: no timeout program' "$T/out"; then
  pass "2: with RELAY_IMAGE_REQUIRED=1 the same is a failure that names timeout (exit 1)"
else
  fail "2: expected exit 1 and 'FAIL: no timeout program'; got exit $rc: $(head -c 300 "$T/out" | tr '\n' ' ')"
fi
if grep -q -E '^(run|pull) ' "$T/docker.calls"; then
  fail "3: docker was asked to run or pull: $(tr '\n' ';' < "$T/docker.calls")"
fi

[ "$FAIL" -eq 0 ] && { echo "test_relay_image_run_skips: ALL PASS"; exit 0; }
echo "test_relay_image_run_skips: FAILED"; exit 1
