#!/usr/bin/env bash
# ===========================================================================
# test_relay_image_run.sh -- two facts the chart relies on, read from a run of
# the relay image that values.yaml pins.
#
# Cases:
#   A. relay.image and edgeHqBridge.image name the same repository and digest.
#   B. --disable-telemetry is not a flag of this image. In each of four
#      positions (before and after `run`, with and without a config) the image
#      prints "flag provided but not defined: -disable-telemetry" with its
#      usage and exits with status 0. A relay given the flag would stop at once
#      and report no error, which is why guard 30 of check-chart-render.sh
#      refuses it on a relay container.
#   C. a relay that passes messages serves `input_received` and `output_sent`
#      on its metrics endpoint, each with the labels `label` and `path`. The
#      relay-stall probe reads those two names.
#
# If B fails after an image bump, the image gained the flag or changed how it
# refuses it: guard 30 and the decision record that cites this run need a new
# look. If C fails, the stall probe reads names the image no longer serves.
#
# Starts containers with no network; no port is published. A local run still
# starts containers: on a machine where test runs share a lock, run this
# under that lock. The image is run by repository@digest. If it is not local
# it is pulled, unless RELAY_IMAGE_NO_PULL=1; the pull is given
# RELAY_IMAGE_PULL_TIMEOUT seconds (300 by default). Without docker, python3
# with PyYAML, the `timeout` program, or the image, the test skips (exit 2);
# with RELAY_IMAGE_REQUIRED=1 a skip is a failure, which is how CI runs it.
# test_relay_image_run_skips.sh holds the missing-`timeout` case.
#
# What this does not do: it runs the image with its own small config, not a
# rendered relay config, so it does not show what the chart renders (guard 30
# does that). And no case here feeds another image to show B or C failing.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
skip() {
  if [ "${RELAY_IMAGE_REQUIRED:-0}" = 1 ]; then
    echo "FAIL: $1 (a skip is a failure with RELAY_IMAGE_REQUIRED=1)"; exit 1
  fi
  echo "SKIP: $1"; exit 2
}

command -v docker >/dev/null 2>&1 || skip "no docker"
python3 -c 'import yaml' >/dev/null 2>&1 || skip "no python3 with PyYAML"
# The pull and every run of the image are bounded with `timeout`. Without the
# program a run would end 127 and read as a failed case, so it is checked once,
# before docker is asked for anything.
command -v timeout >/dev/null 2>&1 || skip "no timeout program, so neither the image pull nor a run can be bounded"

REFS="$(python3 - "$CHART/values.yaml" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
for key in ("relay", "edgeHqBridge"):
    img = (v.get(key) or {}).get("image") or {}
    print("%s %s@%s" % (key, img.get("repository", ""), img.get("digest", "")))
PY
)" || { fail "A: values.yaml could not be read"; exit 1; }
IMG="$(echo "$REFS" | awk '$1=="relay"{print $2}')"
BRIDGE="$(echo "$REFS" | awk '$1=="edgeHqBridge"{print $2}')"
case "$IMG" in
  ?*@sha256:????????????????????????????????????????????????????????????????) ;;
  *) fail "A: relay.image is not repository@sha256 digest: '$IMG'"; exit 1 ;;
esac
if [ "$IMG" = "$BRIDGE" ]; then pass "A: relay.image and edgeHqBridge.image are the same $IMG"
else fail "A: relay.image is $IMG and edgeHqBridge.image is $BRIDGE"; fi

# No stored registry login is read: the image is public.
DOCKER_CONFIG="$(mktemp -d)"; export DOCKER_CONFIG
T="$(mktemp -d)"; NAME="relay-image-run-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$T" "$DOCKER_CONFIG"' EXIT
chmod 755 "$T"

if ! docker image inspect "$IMG" >/dev/null 2>&1; then
  [ "${RELAY_IMAGE_NO_PULL:-0}" = 1 ] && skip "the image is not local and RELAY_IMAGE_NO_PULL=1"
  timeout "${RELAY_IMAGE_PULL_TIMEOUT:-300}" docker pull -q "$IMG" >/dev/null 2>"$T/pull.err"; prc=$?
  [ "$prc" -eq 124 ] && skip "the image pull did not finish in ${RELAY_IMAGE_PULL_TIMEOUT:-300} s"
  [ "$prc" -eq 0 ] || skip "the image could not be pulled: $(head -c 200 "$T/pull.err" | tr '\n' ' ')"
fi

cat > "$T/cfg.yaml" <<'YAML'
input:
  generate:
    interval: 200ms
    mapping: 'root = {"n": 1}'
output:
  drop: {}
YAML
chmod 644 "$T/cfg.yaml"
RUN=(docker run --rm --pull never --network none -v "$T/cfg.yaml:/cfg.yaml:ro")

# --- B: the flag, in four positions -----------------------------------------
for args in "--disable-telemetry run /cfg.yaml" "run --disable-telemetry /cfg.yaml" \
            "--disable-telemetry -c /cfg.yaml" "-c /cfg.yaml --disable-telemetry"; do
  # shellcheck disable=SC2086
  timeout 30 "${RUN[@]}" "$IMG" $args > "$T/out" 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'flag provided but not defined: -disable-telemetry' "$T/out"; then
    pass "B: '$args' prints the usage error and exits 0"
  else
    fail "B: '$args' exited $rc; first lines: $(head -3 "$T/out" | cut -c1-120 | tr '\n' '|')"
  fi
done

# --- C: the two metric names -------------------------------------------------
PORT=4195   # the image's default HTTP address; the config above sets none
if ! docker run -d --rm --pull never --network none --name "$NAME" \
     -v "$T/cfg.yaml:/cfg.yaml:ro" "$IMG" -c /cfg.yaml >/dev/null 2>"$T/start.err"; then
  fail "C: the relay did not start: $(head -c 200 "$T/start.err" | tr '\n' ' ')"
else
  got=0
  for _ in $(seq 1 30); do
    sleep 1
    docker exec "$NAME" wget -qO- "http://127.0.0.1:$PORT/metrics" > "$T/metrics" 2>/dev/null || continue
    if grep -q '^input_received{' "$T/metrics" && grep -q '^output_sent{' "$T/metrics" \
       && [ "$(awk '/^input_received\{/{print ($NF > 0)}' "$T/metrics" | head -1)" = 1 ]; then
      got=1; break
    fi
  done
  if [ "$got" -ne 1 ]; then
    fail "C: no input_received and output_sent above 0 within 30 s; names served: $(grep -v '^#' "$T/metrics" 2>/dev/null | sed 's/[{ ].*//' | sort -u | tr '\n' ' ' | cut -c1-300)"
  else
    for name in input_received output_sent; do
      line="$(grep "^$name{" "$T/metrics" | head -1)"
      if echo "$line" | grep -q 'label="' && echo "$line" | grep -q 'path="' \
         && [ "$(echo "$line" | awk '{print ($NF > 0)}')" = 1 ]; then
        pass "C: $name is served with the labels label and path, above 0: $line"
      else
        fail "C: $name is served as '$line'"
      fi
    done
  fi
fi

[ "$FAIL" -eq 0 ] && { echo "test_relay_image_run: ALL PASS"; exit 0; }
echo "test_relay_image_run: FAILED"; exit 1
