#!/usr/bin/env bash
# The chart render tests write a render only through the render guard's own Secret filter.
#
#   ./scripts/tests/test_render_tests_filter_secrets.sh
#
# WHAT THIS RUNS. Not the render tests, and not the guard. It reads the tests' text, and it runs the
# loader scripts/lib/render-secrets.sh in small scratch scripts with stand-in renders, and with
# copies of the chart's files for copy_chart. No chart is rendered and no helm is needed.
#
# WHAT IT CHECKS
#   S1  every script in scripts/tests that writes a render to a file sources scripts/lib/render-secrets.sh,
#       writes none of them raw (without drop_secrets or write_render), and sets no EXIT trap after
#       the source line. A script with no render write is an exception, and the exceptions are
#       pinned by name in EXCEPTIONS below: an unlisted script with no render write fails S1, and
#       so does a listed name that now writes a render or is not in the folder.
#       The sweep reads a test's own text. A render written by a program the test calls is not
#       read here: only the run's end check catches it, and only if the file is still in the run's
#       folder when the run ends.
#   S2  the loader works: a filtered write runs clean and prints the dropped count; a raw write of a
#       Secret fails the run, naming the file; the script's own exit code is kept; write_render
#       returns the render command's exit code
#   S3  the loader takes the guard's filter and no other: a guard whose filter keeps everything fails
#       S2's filtered write, and a guard without its begin marker makes sourcing fail
#   S4  the loader refuses to be run
#   S5  the sweep catches a raw write, an EXIT trap after the source line, a missing source line,
#       and a script the reader ends inside a heredoc, on copies of a converted test; and a raw
#       write by `1>`, by `>|`, of a render run through a variable before `template`, and of a
#       function whose body runs one that way
#   S6  copy_chart: a copy of the chart in the run's folder runs clean and leaves out exactly the
#       files that name the Secret kind, and names them; a plain copy fails the run, naming each of
#       them; a target outside the run's folder, or through `..`, is refused; with its leave-out
#       line removed, copy_chart fails on its own second read; a target in a folder that is a link
#       out of the run's folder is refused and nothing is made there; a chart that holds a link is
#       refused; and a chart with a sixth template that names the kind, or with one of the five
#       gone, is refused against the pinned list
#   S7  S1 fails on each of its three pinned-list faults, each on a copy of this folder, by running
#       this test on the copy: a script with no render write that is not in EXCEPTIONS, a listed
#       script that now writes a render, and a listed name that is not in the folder. Each copy
#       must fail S1 alone, naming that script. S7 runs only on this folder, not on a SWEEP_DIR.
#
# SWEEP_DIR=<folder> sweeps another folder of tests (a plant uses it, and S7).
# Exit 0 = every case ok. Exit 1 = a case failed.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
SWEEP_DIR="${SWEEP_DIR:-$here}"
LOADER="$here/../lib/render-secrets.sh"
GUARD="$here/../check-chart-render.sh"
PY=$(command -v python3 || command -v python || echo py)
SCAN="$here/render_writes.py"
SK=Secret
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

WORK="$(mktemp -d)" || { echo "  FAIL cannot make a work folder"; exit 1; }
trap 'rm -rf "$WORK"' EXIT

# sweep <file>: one line, `exception N` for a script with no render write, else `ok N` or
# `bad N: why`, N being the number of render writes the reader found. A script the reader did not
# read to its end, or that ends with a heredoc open, is bad whatever it found: a misread heredoc
# opener hides every line after it, writes included.
sweep() {
  local f="$1" writes raw gones rms traps src lines hd t late="" want
  read -r writes raw gones rms traps src lines hd < <("$PY" -I "$SCAN" "$f" "" "" --learn)
  if [ -z "${writes:-}" ]; then echo "bad 0: the reader printed nothing"; return; fi
  want=$(wc -l < "$f" | tr -d ' ')
  if [ "${lines:-}" != "$want" ] || [ "${hd:-}" != 0 ]; then
    echo "bad $writes: the reader read ${lines:-?} of $want line(s), heredoc open at the end: ${hd:-?};"; return
  fi
  if [ "$writes" -eq 0 ]; then echo "exception 0"; return; fi
  local why=""
  [ "$raw" = - ] || why="$why raw write at line $raw;"
  [ "$src" != - ] || why="$why no line sources lib/render-secrets.sh;"
  if [ "$traps" != - ] && [ "$src" != - ]; then
    for t in ${traps//,/ }; do [ "$t" -gt "$src" ] && late="$late $t"; done
    [ -z "$late" ] || why="$why EXIT trap after the source line at line$late;"
  elif [ "$traps" != - ]; then
    why="$why EXIT trap at line $traps;"
  fi
  if [ -n "$why" ]; then echo "bad $writes:$why"; else echo "ok $writes"; fi
}

# The scripts in scripts/tests with no render write, by name. A name is added only for a script that
# writes no render to a file, and removed when it starts to.
EXCEPTIONS="
compose-kubectl-shim.sh
electric_secret_scripts.sh
test-completeness-declaration-state.sh
test-completeness-declared-extra.sh
test-completeness-sparse-producer.sh
test-effector-consumer-parse.sh
test-subscription-liveness.sh
test_build_bundle_tags.sh
test_bundle_sources_lock.sh
test_dis_appearance_render.sh
test_exercise_restart_env.sh
test_failure_episodes_backfill_render.sh
test_failure_episodes_wiring_render.sh
test_pep_env_render.sh
test_pep_source_bands_render.sh
test_projector_groups_render.sh
test_release_retag.sh
test_reports_carry_up_render.sh
test_require_cluster_allowlist.sh
test_require_cluster_incluster.sh
test_reset_aggregator_check.sh
test_reset_clear_declarations.sh
test_reset_electric_clear.sh
test_reset_exercise_record.sh
test_reset_first_rollup.sh
test_reset_heartbeat_topics.sh
test_reset_ownership.sh
test_reset_policytrim.sh
test_reset_quick.sh
test_reset_quick_fast.sh
test_reset_restate_backlog.sh
test_reset_restate_halt.sh
test_reset_restate_kill.sh
test_reset_simulator_discovery.sh
test_reset_writer_census.sh
test_restart_exercise.sh
test_restate_wipe_backfill_block.sh
"

# S1: the sweep.
scanned=0; with=0; total=0; exc=0; s1_bad=""; s1_exc=""; seen=" "
for f in "$SWEEP_DIR"/*.sh; do
  n=$(basename "$f")
  { [ "$n" = test_render_guard_temp_folder.sh ] || [ "$n" = test_render_tests_filter_secrets.sh ]; } && continue
  scanned=$((scanned + 1)); seen="$seen$n "
  v=$(sweep "$f")
  listed=0; case " $(echo $EXCEPTIONS) " in *" $n "*) listed=1 ;; esac
  case "$v" in
    exception*) [ "$listed" = 1 ] || s1_bad="$s1_bad
    $n: no render write, and not in EXCEPTIONS;" ;;
    *) [ "$listed" = 0 ] || s1_bad="$s1_bad
    $n: in EXCEPTIONS, but the reader read: ${v%;};" ;;
  esac
  case "$v" in
    exception*) exc=$((exc + 1)); s1_exc="$s1_exc $n" ;;
    ok*)  with=$((with + 1)); total=$((total + ${v#ok })) ;;
    bad*) with=$((with + 1)); s1_bad="$s1_bad
    $n: ${v#bad }" ;;
  esac
done
for n in $EXCEPTIONS; do
  case "$seen" in *" $n "*) ;; *) s1_bad="$s1_bad
    $n: in EXCEPTIONS, but not in the folder;" ;; esac
done
if [ "$scanned" -gt 0 ] && [ "$with" -gt 0 ] && [ "$total" -gt 0 ] && [ -z "$s1_bad" ]; then
  ok "S1 $scanned script(s) scanned, $with with render writes ($total write(s), none raw, each sources the loader, no EXIT trap after it), $exc exception(s) with no render write, each named in EXCEPTIONS"
  echo "       exceptions ($exc):$s1_exc" | fold -s -w 110 | sed '2,$s/^/         /'
else
  bad "S1 $scanned scanned, $with with render writes, $total write(s) (zero scanned, zero scripts with writes or zero writes also fails: the sweep would prove nothing):$s1_bad"
fi

# S2: the loader works. Each scratch script sources the loader with RENDER_GUARD set, then runs a body.
# Fake Secret text is built from $SK, so no file here holds a Secret kind line.
mkdir -p "$WORK/s2"
cat > "$WORK/s2/stand.sh" <<'EOF'
stand_secret() { printf '%s\n' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: a' '---' 'apiVersion: v1'; printf 'kind: %s\n' "$SK"; printf '%s\n' 'metadata:' '  name: s'; }
stand_fail() { printf '%s\n' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: a'; return 5; }
EOF
# s2_run <guard> <body>: runs a scratch script that sources the loader and then the body; sets
# s2_rc, s2_out and s2_err. The scratch folder is this test's own, removed by its trap.
s2_run() {
  { printf '%s\n' '. "$STAND"' '. "$LOADER" || exit 1'
    printf '%s\n' "$2"; } > "$WORK/s2/run.sh"
  s2_out=$(STAND="$WORK/s2/stand.sh" LOADER="$LOADER" RENDER_GUARD="$1" SK="$SK" \
           bash "$WORK/s2/run.sh" 2> "$WORK/s2/err"); s2_rc=$?
  s2_err=$(cat "$WORK/s2/err")
}
BODY_A='write_render "$RUN_TMP/r.yaml" stand_secret'
BODY_B='{ printf "kind: %s\n" "$SK"; printf "metadata:\n  name: s\n"; } > "$RUN_TMP/raw.yaml"'
BODY_C='write_render "$RUN_TMP/r.yaml" stand_secret; exit 3'
BODY_D='write_render "$RUN_TMP/x.yaml" stand_fail; echo "rc=$?"'
WANT_A='drop_secrets: 1 Secret document(s) dropped from 1 written render(s)'

s2_bad=""
s2_run "$GUARD" "$BODY_A"
{ [ "$s2_rc" = 0 ] && [ "$s2_out" = "$WANT_A" ]; } || s2_bad="$s2_bad (a) rc=$s2_rc out='$s2_out', want rc 0 and '$WANT_A';"
s2_run "$GUARD" "$BODY_B"
{ [ "$s2_rc" = 1 ] && printf '%s' "$s2_err" | grep -q 'raw.yaml'; } || s2_bad="$s2_bad (b) rc=$s2_rc, stderr names raw.yaml: $(printf '%s' "$s2_err" | grep -c 'raw.yaml');"
s2_run "$GUARD" "$BODY_C"
[ "$s2_rc" = 3 ] || s2_bad="$s2_bad (c) rc=$s2_rc, want 3;"
s2_run "$GUARD" "$BODY_D"
printf '%s\n' "$s2_out" | grep -qx 'rc=5' || s2_bad="$s2_bad (d) write_render did not return 5: '$(printf '%s' "$s2_out" | head -c 80)';"
if [ -z "$s2_bad" ]; then
  ok "S2 write_render drops the Secret and counts it (a), a raw write fails the run naming the file (b), the script's exit code 3 is kept (c), write_render returns the render's exit code 5 (d)"
else bad "S2$s2_bad"; fi

# S3: the loader takes the guard's own filter. A guard whose filter keeps every document must fail S2(a).
sed 's/^drop_secrets() .*$/drop_secrets() { cat; }/' "$GUARD" > "$WORK/guard-keep-all.sh"
sed "/^# --- the run's temp folder: begin ---\$/d" "$GUARD" > "$WORK/guard-no-begin.sh"
s3_bad=""
cmp -s "$GUARD" "$WORK/guard-keep-all.sh" && s3_bad="$s3_bad the filter line was not found, nothing was planted;"
cmp -s "$GUARD" "$WORK/guard-no-begin.sh" && s3_bad="$s3_bad the begin marker was not found, nothing was planted;"
s2_run "$WORK/guard-keep-all.sh" "$BODY_A"
[ "$s2_rc" = 1 ] || s3_bad="$s3_bad a guard that keeps every document gave rc=$s2_rc, want 1;"
s2_run "$WORK/guard-no-begin.sh" "$BODY_A"
{ [ "$s2_rc" = 1 ] && printf '%s' "$s2_err" | grep -q 'no temp-folder header'; } || s3_bad="$s3_bad no begin marker: rc=$s2_rc, stderr 'no temp-folder header' found: $(printf '%s' "$s2_err" | grep -c 'no temp-folder header');"
if [ -z "$s3_bad" ]; then
  ok "S3 with the guard's filter replaced by cat the filtered write fails the run (rc 1); with no begin marker sourcing fails naming 'no temp-folder header'"
else bad "S3$s3_bad"; fi

# S4: the loader refuses to run.
bash "$LOADER" > /dev/null 2>&1; rc=$?
if [ "$rc" = 2 ]; then ok "S4 running the loader as a script exits 2"
else bad "S4 running the loader as a script exited $rc, want 2"; fi

# S5: the sweep catches what it should, on copies of one converted test.
mkdir -p "$WORK/s5"
SRC_T="$here/test_entity_assignment.sh"
s5_bad=""
cp "$SRC_T" "$WORK/s5/clean.sh"
[ "$(sweep "$WORK/s5/clean.sh")" = "ok 9" ] || s5_bad="$s5_bad the unplanted copy reads '$(sweep "$WORK/s5/clean.sh")', want 'ok 9';"
# (1) one write without drop_secrets
sed '0,/ | drop_secrets > "\$M\/fallback-only-render.yaml"/s// > "$M\/fallback-only-render.yaml"/' "$SRC_T" > "$WORK/s5/raw.sh"
cmp -s "$SRC_T" "$WORK/s5/raw.sh" && s5_bad="$s5_bad raw plant: target not found;"
v=$(sweep "$WORK/s5/raw.sh"); case "$v" in "bad 9: raw write at line 164;") ;; *) s5_bad="$s5_bad raw plant read '$v', want one raw write at line 164;" ;; esac
# (2) an EXIT trap after the source line
sed '/render-secrets\.sh/a trap '"'"'rm -rf "$M"'"'"' EXIT' "$SRC_T" > "$WORK/s5/trap.sh"
cmp -s "$SRC_T" "$WORK/s5/trap.sh" && s5_bad="$s5_bad trap plant: target not found;"
v=$(sweep "$WORK/s5/trap.sh"); case "$v" in "bad 9: EXIT trap after the source line"*) ;; *) s5_bad="$s5_bad trap plant read '$v', want an EXIT trap flagged;" ;; esac
# (3) the source line removed
sed '/render-secrets\.sh/d' "$SRC_T" > "$WORK/s5/nosrc.sh"
cmp -s "$SRC_T" "$WORK/s5/nosrc.sh" && s5_bad="$s5_bad source plant: target not found;"
v=$(sweep "$WORK/s5/nosrc.sh"); case "$v" in "bad 9: no line sources"*) ;; *) s5_bad="$s5_bad source plant read '$v', want the missing source flagged;" ;; esac
# (4) a heredoc that never closes: the reader stops seeing writes, so the sweep must refuse the file
{ cat "$SRC_T"; printf '%s\n' "cat <<'NEVER_CLOSED'"; } > "$WORK/s5/open.sh"
s5_n=$(wc -l < "$WORK/s5/open.sh" | tr -d ' ')
v=$(sweep "$WORK/s5/open.sh"); case "$v" in "bad 9: the reader read $s5_n of $s5_n line(s), heredoc open at the end: 1;") ;; *) s5_bad="$s5_bad heredoc plant read '$v', want the open heredoc flagged;" ;; esac
# (5) to (8): the write forms beside `>`. `1>` and `>|` in place of the filter at line 164; the same
# raw write with the chart tool run through a variable; and a function whose body runs it through
# a variable, called with a raw write at the end. The planted text is in here-docs, whose bodies
# the sweep does not read, so that this file does not read as writing a render itself.
sed '0,/ | drop_secrets > "\$M\/fallback-only-render.yaml"/s// 1> "$M\/fallback-only-render.yaml"/' "$SRC_T" > "$WORK/s5/one.sh"
sed '0,/ | drop_secrets > "\$M\/fallback-only-render.yaml"/s// >| "$M\/fallback-only-render.yaml"/' "$SRC_T" > "$WORK/s5/clobber.sh"
cat > "$WORK/s5/var.sed" <<'VARSED'
164s/^helm template /"$HELM" template /
VARSED
sed -f "$WORK/s5/var.sed" "$WORK/s5/raw.sh" > "$WORK/s5/var.sh"
cmp -s "$WORK/s5/raw.sh" "$WORK/s5/var.sh" && s5_bad="$s5_bad var plant: target not found;"
for k in one clobber var; do
  cmp -s "$SRC_T" "$WORK/s5/$k.sh" && s5_bad="$s5_bad $k plant: target not found;"
  v=$(sweep "$WORK/s5/$k.sh"); [ "$v" = "bad 9: raw write at line 164;" ] || s5_bad="$s5_bad $k plant read '$v', want one raw write at line 164;"
done
{ cat "$SRC_T"; cat <<'FNPLANT'
r_var() { "${HELM}" template t "$CHART" "$@"; }
r_var > "$M/var-render.yaml"
FNPLANT
} > "$WORK/s5/fn.sh"
s5_n=$(wc -l < "$WORK/s5/fn.sh" | tr -d ' ')
v=$(sweep "$WORK/s5/fn.sh"); [ "$v" = "bad 10: raw write at line $s5_n;" ] || s5_bad="$s5_bad function plant read '$v', want one raw write at line $s5_n;"
if [ -z "$s5_bad" ]; then
  ok "S5 the sweep reads the copy clean, then flags one raw write, an EXIT trap after the source line, a missing source line, a heredoc left open, and a raw write by 1>, by >|, through a variable before template, and through a function that runs one"
else bad "S5$s5_bad"; fi

# S6: copy_chart, on the chart's own files (nothing is rendered).
CHART_SRC="$(cd "$here/../../openddil-demo" && pwd -P)"  # resolved: a copy below is of the files, never of a link to the chart
q=$(printf '%q' "$CHART_SRC")
want6=$(cd "$CHART_SRC" && grep -rlE "kind:[[:space:]]*[\"']?$SK(List)?[\"']?([^A-Za-z0-9_]|\$)" . | sort)
n6=$(printf '%s\n' "$want6" | grep -c .)
s6_bad=""
[ "$n6" -gt 0 ] || s6_bad="$s6_bad no chart file names the kind, so the leave-out proves nothing;"
# (a) the copy runs clean and leaves out exactly those files
s2_run "$GUARD" "copy_chart $q \"\$RUN_TMP/c\" || exit 4; diff <(cd $q && find . -type f | sort) <(cd \"\$RUN_TMP/c\" && find . -type f | sort) | sed -n 's/^< //p'"
out6=$(printf '%s\n' "$s2_out" | grep -v '^drop_secrets: ')  # the end check's count line
{ [ "$s2_rc" = 0 ] && [ "$out6" = "$want6" ]; } || s6_bad="$s6_bad (a) rc=$s2_rc, left out '$(printf '%s' "$out6" | tr '\n' ' ')', want rc 0 and '$(printf '%s' "$want6" | tr '\n' ' ')';"
named6="copy_chart: left out $n6 template(s) that name the kind: $(printf '%s\n' $want6 | sed 's|^\./||' | tr '\n' ' ' | sed 's/ $//')"
printf '%s\n' "$s2_err" | grep -q -x -F -- "$named6" || s6_bad="$s6_bad (a) the names were not printed as '$named6';"
# (b) a plain copy fails the run, and the end check names each file that names the kind
s2_run "$GUARD" "cp -r $q \"\$RUN_TMP/c\""
miss6=""
for f in $want6; do printf '%s' "$s2_err" | grep -qF "c/${f#./}" || miss6="$miss6 ${f#./}"; done
{ [ "$s2_rc" = 1 ] && [ -z "$miss6" ]; } || s6_bad="$s6_bad (b) a plain copy gave rc=$s2_rc, not named:${miss6:- none};"
# (c) a target outside the run's folder, or through .., is refused and nothing is made
s2_run "$GUARD" "copy_chart $q /copy-chart-outside; echo \"rc=\$?\"; copy_chart $q \"\$RUN_TMP/../copy-chart-up\"; echo \"rc=\$?\"; [ -e \"\$RUN_TMP/../copy-chart-up\" ] && echo made; [ -e /copy-chart-outside ] && echo made; true"
out6=$(printf '%s\n' "$s2_out" | grep -v '^drop_secrets: ')
{ [ "$s2_rc" = 0 ] && [ "$out6" = "$(printf 'rc=1\nrc=1')" ] \
  && printf '%s' "$s2_err" | grep -q 'is not in the run' && printf '%s' "$s2_err" | grep -q 'has a .. part'; } \
  || s6_bad="$s6_bad (c) out '$(printf '%s' "$out6" | tr '\n' ' ')', want 'rc=1 rc=1' and both refusals named;"
# (d) with the leave-out line removed, copy_chart's second read fails it
sed '/# a template source, not a render: the leave-out$/s/.*/    :/' "$LOADER" > "$WORK/loader-no-leave-out.sh"
if cmp -s "$LOADER" "$WORK/loader-no-leave-out.sh"; then
  s6_bad="$s6_bad (d) the leave-out line was not found, nothing was planted;"
else
  LOADER="$WORK/loader-no-leave-out.sh" s2_run "$GUARD" "copy_chart $q \"\$RUN_TMP/c\" || exit 4"
  { [ "$s2_rc" = 4 ] && printf '%s' "$s2_err" | grep -q 'the copy still holds'; } \
    || s6_bad="$s6_bad (d) with no leave-out, rc=$s2_rc, want 4 and 'the copy still holds';"
fi
# (e) a target in a folder of the run's folder that is a link to a folder outside it is refused,
#     and nothing is made outside
mkdir -p "$WORK/s6/outside"
qo=$(printf '%q' "$WORK/s6/outside")
s2_run "$GUARD" "ln -s $qo \"\$RUN_TMP/out\"; copy_chart $q \"\$RUN_TMP/out/c\"; echo \"rc=\$?\""
out6=$(printf '%s\n' "$s2_out" | grep -v '^drop_secrets: ')
{ [ "$s2_rc" = 0 ] && [ "$out6" = rc=1 ] && printf '%s' "$s2_err" | grep -q 'leaves the run.s folder through a link' \
  && [ -z "$(ls -A "$WORK/s6/outside")" ]; } \
  || s6_bad="$s6_bad (e) through a link: out '$out6', rc=$s2_rc, made outside: '$(ls -A "$WORK/s6/outside" | tr '\n' ' ')';"
# (f) a chart that holds a link is refused, naming it, and the copy is removed
# s6_src <name>: a copy of the chart's files in this test's own folder, refused unless it is a real folder
s6_src() { cp -r -- "$CHART_SRC/." "$WORK/s6/$1" && [ -d "$WORK/s6/$1" ] && [ ! -L "$WORK/s6/$1" ] \
  || { echo "  FAIL S6 the chart could not be copied to a folder of this test's own"; exit 1; }; }
s6_src linked
ln -s ../Chart.yaml "$WORK/s6/linked/templates/linked.yaml"
ql=$(printf '%q' "$WORK/s6/linked")
s2_run "$GUARD" "copy_chart $ql \"\$RUN_TMP/c\"; echo \"rc=\$?\"; [ -e \"\$RUN_TMP/c\" ] && echo kept; true"
out6=$(printf '%s\n' "$s2_out" | grep -v '^drop_secrets: ')
{ [ "$s2_rc" = 0 ] && [ "$out6" = rc=1 ] && printf '%s' "$s2_err" | grep -q 'the chart holds a link.*\./templates/linked\.yaml'; } \
  || s6_bad="$s6_bad (f) a chart with a link: out '$(printf '%s' "$out6" | tr '\n' ' ')', rc=$s2_rc;"
# (g) the pinned list: a sixth template that names the kind, then one of the five gone
s6_src sixth
printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: sixth\n' "$SK" > "$WORK/s6/sixth/templates/sixth.yaml"
s6_src four
rm -f "$WORK/s6/four/templates/tier-identity.yaml"
for v in sixth four; do
  qv=$(printf '%q' "$WORK/s6/$v")
  s2_run "$GUARD" "copy_chart $qv \"\$RUN_TMP/c\"; echo \"rc=\$?\"; [ -e \"\$RUN_TMP/c\" ] && echo kept; true"
  out6=$(printf '%s\n' "$s2_out" | grep -v '^drop_secrets: ')
  { [ "$s2_rc" = 0 ] && [ "$out6" = rc=1 ] && printf '%s' "$s2_err" | grep -q 'but COPY_CHART_LEAVES_OUT is'; } \
    || s6_bad="$s6_bad (g) $v: out '$(printf '%s' "$out6" | tr '\n' ' ')', rc=$s2_rc, no pinned-list refusal;"
done
if [ -z "$s6_bad" ]; then
  ok "S6 copy_chart leaves out the $n6 chart file(s) that name the kind, names them, and the run ends clean (a), a plain copy fails naming each (b), a target outside the run's folder or through .. is refused (c), its second read fails a copy it did not clean (d), a target through a link out of the run's folder is refused and nothing is made there (e), a chart holding a link is refused (f), and a sixth template or a missing one fails the pinned list (g)"
else bad "S6$s6_bad"; fi

# S7: S1's three pinned-list faults, each planted in a copy of this folder, each failing S1 alone.
if [ "$SWEEP_DIR" != "$here" ]; then
  echo "  --   S7 not run: this run sweeps a SWEEP_DIR, not this folder"
else
  s7_bad=""
  s7_listed=$(for n in $EXCEPTIONS; do [ -f "$here/$n" ] && { echo "$n"; break; }; done)
  [ -n "$s7_listed" ] || s7_bad="$s7_bad no listed script is in the folder, so two plants have no target;"
  # s7_case <name> <the S1 line the run must print>: runs this test on $WORK/s7/<name>
  s7_case() {
    local log="$WORK/s7/$1.log" rc nf
    SWEEP_DIR="$WORK/s7/$1" bash "$here/$(basename "$0")" > "$log" 2>&1; rc=$?
    nf=$(grep -c '^  FAIL ' "$log")
    { [ "$rc" = 1 ] && [ "$nf" = 1 ] && grep -q '^  FAIL S1 ' "$log" && grep -q -x -F -- "    $2" "$log"; } \
      || s7_bad="$s7_bad $1: exit $rc, $nf failed case(s), want exit 1, S1 alone, and the line '$2';"
  }
  # s7_src <name>: a copy of this folder's files, refused unless it is a real folder of this test's own
  s7_src() { cp -r -- "$here/." "$WORK/s7/$1" && [ -d "$WORK/s7/$1" ] && [ ! -L "$WORK/s7/$1" ] \
    || { echo "  FAIL S7 this folder could not be copied to a folder of this test's own"; exit 1; }; }
  if [ -n "$s7_listed" ]; then
    mkdir -p "$WORK/s7"
    s7_src unlisted; printf '%s\n' '#!/usr/bin/env bash' 'echo "no render here"' > "$WORK/s7/unlisted/test_s7_planted.sh"
    s7_case unlisted "test_s7_planted.sh: no render write, and not in EXCEPTIONS;"
    s7_src writes; printf '%s\n' 'helm template t "$CHART" > "$TMP/planted.yaml"' >> "$WORK/s7/writes/$s7_listed"
    v7=$(sweep "$WORK/s7/writes/$s7_listed")
    s7_case writes "$s7_listed: in EXCEPTIONS, but the reader read: ${v7%;};"
    s7_src gone; rm -f "$WORK/s7/gone/$s7_listed"
    s7_case gone "$s7_listed: in EXCEPTIONS, but not in the folder;"
  fi
  if [ -z "$s7_bad" ]; then
    ok "S7 S1 fails alone, naming the script, on a copy with an unlisted script with no render write, a listed script that writes one ($s7_listed), and a listed name taken out of the folder"
  else bad "S7$s7_bad"; fi
fi

echo
[ "$fail" -eq 0 ] && echo "render tests filter secrets: clean" || echo "render tests filter secrets: FAILED"
exit "$fail"
