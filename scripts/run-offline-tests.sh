#!/usr/bin/env bash
# run-offline-tests.sh [LIST] -- run every test on the list, all of them, and
# say at the end which failed. LIST defaults to scripts/tests/offline-tests.txt.
#
# A line of the list is one of:
#   run <file>                   must pass. A failure fails this run.
#   known-failing <file> <why>   is run and must fail the way the `expect`
#     expect <text>              lines after it say: it ends non-zero, it is
#                                not stopped at the time limit, every <text>
#                                begins some line of its output, and every
#                                output line whose first word is FAIL, FAILED
#                                or ERROR begins with one of the texts. A pass
#                                fails this run, and so does any other
#                                failure: a second case, a timeout, a missing
#                                interpreter. At least one `expect` line.
#                                "First word": the word at the very start of
#                                the line, then the line's end or a character
#                                that is no letter, digit or underscore. So
#                                FAIL: and ERROR: count, and FAILURE, ERRORS,
#                                an indented or a coloured FAIL line do not.
#   first-run <file> <YYYY-MM-DD> <why>
#                                is run and reported, and cannot fail this run
#                                through that date: nobody has seen it run
#                                here yet. After the date the line itself
#                                fails the run, whatever the test does, until
#                                it is made one of the two kinds above.
# A `#` starts a comment anywhere on a line, except that an `expect` line may
# hold none, in its text or after it: the cut would shorten the text without
# a word, and a shorter text covers more failures. Such a line ends the run 2.
#
# What keeps a test from a cluster here, and what does not. A stand-in
# `kubectl` is first on PATH for every test: it counts the call, prints
# nothing and ends 1; the count is printed next to a test when it is not 0.
# KUBECONFIG names an empty file of this run's own, so a client found some
# other way has no context to use. It is one file for the whole run, not one
# for each test: what a test wrote into it, the next test would read.
# That is all. Not stopped by anything here:
#   - a test that calls a client by its full path, or sets KUBECONFIG itself,
#     or hands the client a settings file or a server on its command line;
#   - a client that finds an account by itself when this runs inside a
#     cluster (the service host variables and the token file of a pod);
#   - any client under another name: `kubectl` is the one name shadowed.
#
# Fifteen reset tests read reset-scenario.sh before a stand-in of their own is
# on the path, and that script reads pods and deployments at its top level.
# Since its sourced-read guard the read asks an empty function of the
# script's own (scripts/tests/test_reset_source_makes_no_cluster_call.sh holds
# it to that), so those tests now show no count. Before the guard each read
# asked this stand-in ten times and, run bare, whatever cluster the caller's
# default context named.
#
# Each test gets a temp folder of its own as TMPDIR, removed at the end, so a
# test that leaves files behind leaves them there.
#
# Exit 0: every `run` line passed, every `known-failing` line failed as
#         expected, and no `first-run` date has passed. When a first run
#         failed, the last line says so beside PASS.
# Exit 1: something else happened; one FAIL line each.
# Exit 2: nothing was run (no list, an empty list, a line it cannot read).
#
# OFFLINE_TEST_TIMEOUT_S: the limit for one test, 600 by default.
# OFFLINE_TESTS_TODAY: the date the first-run dates are held against, in place
#                      of today's (the red-checks set it). Empty is the same
#                      as unset. The run prints the date it holds against and
#                      where it came from; when this variable set it, GitHub
#                      Actions gets a warning line as well, so that a stray
#                      value cannot hold the dates back unseen.
# A date that is not in the calendar (2027-02-30), on a first-run line or in
# that variable, ends the run 2.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIST="${1:-$ROOT/scripts/tests/offline-tests.txt}"
PY="${PYTHON:-python3}"
LIMIT="${OFFLINE_TEST_TIMEOUT_S:-600}"
TODAY="${OFFLINE_TESTS_TODAY:-$(date -u +%F)}"
DATE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
FAIL_RE='^(FAIL|FAILED|ERROR)([^A-Za-z0-9_]|$)'

not_run() { echo "NOT RUN: $*" >&2; exit 2; }

# real_date <text>: 0 when the text is YYYY-MM-DD and that day is in the calendar.
real_date() {
  [[ "$1" =~ $DATE_RE ]] || return 1
  local y=$((10#${1:0:4})) m=$((10#${1:5:2})) d=$((10#${1:8:2})) last=31
  [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] || return 1
  case "$m" in
    4|6|9|11) last=30;;
    2) last=28; if (( y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) )); then last=29; fi;;
  esac
  [ "$d" -le "$last" ]
}

[ -f "$LIST" ] || not_run "no list at $LIST"
cd "$ROOT" || not_run "cannot enter $ROOT"
real_date "$TODAY" || not_run "the date to hold first runs against is not a date in the calendar: $TODAY"

# --- the list, read whole before anything runs --------------------------------
kinds=(); files=(); whys=(); untils=(); expects=(); linenos=()
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  whole="$line"
  line="${line%%#*}"
  kind=""; rest=""
  read -r kind rest <<<"$line"
  [ -n "$kind" ] || continue
  case "$kind" in
    expect)
      [ "$whole" = "$line" ] \
        || not_run "$LIST line $n: an expect line holds a #, which starts a comment: its text would be cut there and cover more than it says"
      last=$(( ${#kinds[@]} - 1 ))
      if [ "$last" -lt 0 ] || [ "${kinds[$last]}" != known-failing ]; then
        not_run "$LIST line $n: an expect line comes after a known-failing line"
      fi
      [ -n "$rest" ] || not_run "$LIST line $n: an expect line names no text"
      expects[$last]+="$rest"$'\n'
      continue;;
    run|known-failing|first-run) ;;
    *) not_run "$LIST line $n: expected run, known-failing, expect or first-run";;
  esac
  file=""; why=""; until=""
  read -r file why <<<"$rest"
  [ -n "$file" ] || not_run "$LIST line $n names no file"
  if [ "$kind" = first-run ]; then
    rest="$why"; why=""
    read -r until why <<<"$rest"
    real_date "$until" \
      || not_run "$LIST line $n: a first-run line is: first-run <file> <YYYY-MM-DD> <why>, with a day that is in the calendar; this one reads: $until"
  fi
  kinds+=("$kind"); files+=("$file"); whys+=("$why"); untils+=("$until"); expects+=(""); linenos+=("$n")
done < "$LIST"

total=${#kinds[@]}
[ "$total" -gt 0 ] || not_run "$LIST names no test"
for ((i = 0; i < total; i++)); do
  if [ "${kinds[$i]}" = known-failing ] && [ -z "${expects[$i]}" ]; then
    not_run "$LIST line ${linenos[$i]}: a known-failing line is followed by at least one expect line"
  fi
done

# --- what stands between a test and a cluster ---------------------------------
WORK="$(mktemp -d)" || not_run "no temp folder"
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
: > "$WORK/kubeconfig"
chmod 600 "$WORK/kubeconfig"

# why_not_known <exit status> <output> <expect texts, one a line>: prints one
# line for each way the failure is not the one the list names; nothing when it is.
why_not_known() {
  local rc="$1" out="$2" exp="$3" l t hit
  if [ "$rc" = 124 ]; then
    echo "it was stopped at the ${LIMIT}s limit"
    return
  fi
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    hit=0
    while IFS= read -r l; do
      case "$l" in "$t"*) hit=1; break;; esac
    done <<<"$out"
    [ "$hit" = 1 ] || echo "no line of its output begins with: $t"
  done <<<"$exp"
  while IFS= read -r l; do
    [[ "$l" =~ $FAIL_RE ]] || continue
    hit=0
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      case "$l" in "$t"*) hit=1; break;; esac
    done <<<"$exp"
    [ "$hit" = 1 ] || echo "a failure its line does not name: $l"
  done <<<"$out"
}

last_lines() { printf '%s\n' "$1" | tail -25 | sed 's/^/    | /'; }

# --- the date first-run lines are held against, said before anything runs ------
if [ -n "${OFFLINE_TESTS_TODAY:-}" ]; then
  echo "today is $TODAY, set by OFFLINE_TESTS_TODAY and not read from the clock: first-run dates are held against it"
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    echo "::warning::OFFLINE_TESTS_TODAY is set ($TODAY): the first-run dates of $LIST are held against it, not against the clock"
  fi
else
  echo "today is $TODAY (UTC) by the clock: first-run dates are held against it"
fi

# --- the run ------------------------------------------------------------------
fails=0; passed=0; known=0; first_pass=0; first_fail=0; skips=0
for ((i = 0; i < total; i++)); do
  kind="${kinds[$i]}"; file="${files[$i]}"; why="${whys[$i]}"; until="${untils[$i]}"
  if [ ! -f "$file" ]; then
    echo "FAIL $file: on the list and not in the checkout"
    fails=$((fails + 1))
    continue
  fi
  case "$file" in *.py) runner="$PY";; *) runner="bash";; esac
  tmp="$WORK/tmp-$((i + 1))"
  mkdir -p "$tmp"
  : > "$CALLS"
  start=$SECONDS
  out="$(PATH="$WORK/bin:$PATH" TMPDIR="$tmp" KUBECONFIG="$WORK/kubeconfig" OFFLINE_KUBECTL_CALLS="$CALLS" \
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
  if [ "$kind" = first-run ] && [[ "$TODAY" > "$until" ]]; then
    if [ "$rc" = 0 ]; then did="it passed"; else did="it ended $rc"; fi
    fails=$((fails + 1))
    echo "FAIL $file: its first-run date $until has passed ($did this time, $note): make its line a run line or a known-failing line"
    [ "$rc" = 0 ] || last_lines "$out"
    continue
  fi
  case "$kind:$rc" in
    run:0)
      passed=$((passed + 1)); echo "ok    $file ($note)";;
    run:*)
      fails=$((fails + 1)); echo "FAIL $file ended $rc ($note). Its last lines:"
      last_lines "$out";;
    known-failing:0)
      fails=$((fails + 1))
      echo "FAIL $file is listed as known failing and passed ($note): make its line a run line";;
    known-failing:*)
      other="$(why_not_known "$rc" "$out" "${expects[$i]}")"
      if [ -z "$other" ]; then
        known=$((known + 1)); echo "known $file still fails as its line says, ended $rc ($note): ${why:-no reason given}"
      else
        fails=$((fails + 1))
        echo "FAIL $file is listed as known failing and did not fail the way its line says, ended $rc ($note):"
        printf '%s\n' "$other" | sed 's/^/    * /'
        echo "    Its last lines:"
        last_lines "$out"
      fi;;
    first-run:0)
      first_pass=$((first_pass + 1))
      echo "first $file passed ($note): make its line a run line; after $until the line fails the run";;
    first-run:*)
      first_fail=$((first_fail + 1))
      echo "first $file ended $rc ($note); it cannot fail the run through $until. Its last lines:"
      last_lines "$out"
      if [ "${GITHUB_ACTIONS:-}" = true ]; then
        echo "::warning file=${LIST#"$ROOT"/},line=${linenos[$i]}::A first run failed and the job is green: $file ended $rc. After $until this line fails the run."
      fi;;
  esac
done

echo "$total on the list: $passed passed, $known known failing, first runs $first_pass passed and $first_fail failed, $skips printed a SKIP line, $fails FAIL"
if [ "$fails" -gt 0 ]; then
  echo "FAILED run-offline-tests"
  exit 1
fi
if [ "$first_fail" -gt 0 ]; then
  echo "PASS run-offline-tests, except that $first_fail first run(s) failed: see the lines that begin with first"
  exit 0
fi
echo "PASS run-offline-tests"
exit 0
