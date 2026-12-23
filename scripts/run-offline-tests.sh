#!/usr/bin/env bash
# run-offline-tests.sh [LIST] -- run every test on the list, all of them, and
# say at the end which failed. LIST defaults to scripts/tests/offline-tests.txt.
#
# A line of the list is one of:
#   run <file>                   must pass. A failure fails this run.
#   known-failing <file> <why>   is run and must fail. A pass fails this run,
#                                so the list cannot keep a stale entry.
#   first-run <file> <why>       is run and reported, and cannot fail this run:
#                                nobody has seen it run here yet. It moves to
#                                one of the two lines above after its first run.
#
# No test run from here can reach a cluster. A stand-in `kubectl` is first on
# PATH for every test: it counts the call, prints nothing and ends 1. The
# count is printed next to a test when it is not 0. Fifteen reset tests read
# reset-scenario.sh before a stand-in of their own is on the path, and that
# script reads pods and deployments at its top level. Since its sourced-read
# guard the read asks an empty function of the script's own
# (scripts/tests/test_reset_source_makes_no_cluster_call.sh holds it to
# that), so those tests now show no count. Before the guard each read asked
# this stand-in ten times and, run bare, whatever cluster the caller's
# default context named.
#
# Each test gets a temp folder of its own as TMPDIR, removed at the end, so a
# test that leaves files behind leaves them there.
#
# Exit 0: every `run` line passed and every `known-failing` line failed.
# Exit 1: something else happened; one FAIL line each.
# Exit 2: nothing was run (no list, an empty list, a line it cannot read).
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIST="${1:-$ROOT/scripts/tests/offline-tests.txt}"
PY="${PYTHON:-python3}"
LIMIT="${OFFLINE_TEST_TIMEOUT_S:-600}"

[ -f "$LIST" ] || { echo "NOT RUN: no list at $LIST" >&2; exit 2; }
cd "$ROOT" || { echo "NOT RUN: cannot enter $ROOT" >&2; exit 2; }

WORK="$(mktemp -d)" || { echo "NOT RUN: no temp folder" >&2; exit 2; }
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
CALLS="$WORK/kubectl.calls"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# The stand-in of run-offline-tests.sh: no cluster in this run.
echo "$1 ${2:-}" >> "$OFFLINE_KUBECTL_CALLS"
exit 1
STUB
chmod +x "$WORK/bin/kubectl"

ran=0; fails=0; passed=0; known=0; first_pass=0; first_fail=0; skips=0; n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  line="${line%%#*}"
  read -r kind file why <<<"$line"
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    run|known-failing|first-run) ;;
    *) echo "NOT RUN: $LIST line $n: expected run, known-failing or first-run" >&2; exit 2;;
  esac
  [ -n "${file:-}" ] || { echo "NOT RUN: $LIST line $n names no file" >&2; exit 2; }
  ran=$((ran + 1))
  if [ ! -f "$file" ]; then
    echo "FAIL $file: on the list and not in the checkout"
    fails=$((fails + 1))
    continue
  fi
  case "$file" in *.py) runner="$PY";; *) runner="bash";; esac
  tmp="$WORK/tmp-$ran"
  mkdir -p "$tmp"
  : > "$CALLS"
  start=$SECONDS
  out="$(PATH="$WORK/bin:$PATH" TMPDIR="$tmp" OFFLINE_KUBECTL_CALLS="$CALLS" \
         timeout "$LIMIT" "$runner" "$file" 2>&1 < /dev/null)"
  rc=$?
  took=$((SECONDS - start))
  calls="$(wc -l < "$CALLS" | tr -d ' ')"
  note="${took}s"
  [ "$calls" = 0 ] || note="$note, the stand-in kubectl was asked $calls times"
  if printf '%s\n' "$out" | grep -q '^SKIP'; then
    skips=$((skips + 1))
    note="$note, it printed a SKIP line"
  fi
  [ "$rc" != 124 ] || note="$note, stopped at the ${LIMIT}s limit"
  case "$kind:$rc" in
    run:0)
      passed=$((passed + 1)); echo "ok    $file ($note)";;
    run:*)
      fails=$((fails + 1)); echo "FAIL $file ended $rc ($note). Its last lines:"
      printf '%s\n' "$out" | tail -25 | sed 's/^/    | /';;
    known-failing:0)
      fails=$((fails + 1))
      echo "FAIL $file is listed as known failing and passed ($note): make its line a run line";;
    known-failing:*)
      known=$((known + 1)); echo "known $file still fails, ended $rc ($note): ${why:-no reason given}";;
    first-run:0)
      first_pass=$((first_pass + 1)); echo "first $file passed ($note): make its line a run line";;
    first-run:*)
      first_fail=$((first_fail + 1)); echo "first $file ended $rc ($note). Its last lines:"
      printf '%s\n' "$out" | tail -25 | sed 's/^/    | /';;
  esac
done < "$LIST"

[ "$ran" -gt 0 ] || { echo "NOT RUN: $LIST names no test" >&2; exit 2; }
echo "$ran on the list: $passed passed, $known known failing, first runs $first_pass passed and $first_fail failed, $skips printed a SKIP line, $fails FAIL"
if [ "$fails" -gt 0 ]; then
  echo "FAILED run-offline-tests"
  exit 1
fi
echo "PASS run-offline-tests"
exit 0
