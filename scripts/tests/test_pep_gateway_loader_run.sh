#!/usr/bin/env bash
# ===========================================================================
# test_pep_gateway_loader_run.sh -- what the bundle loader's last step DOES
# when releasability.pep.gatewayImage.enabled is on.
#
# test_pep_gateway_image_render.sh holds the loader's lines to their text
# (G10). A wrong mask or a missing exit would pass it. This test runs them.
#
# How: the loader's script is read from a render of the hub PEP pod, piped
# from `helm template` into a python reader and held in a shell variable (no
# render is written to a file). Its comment lines are dropped, its paths
# under /shared and /bundle are pointed at a scratch folder, and it is run by
# `sh` over a made-up bundle, once per case, each case in its own folder. A
# stand-in for chmod, find or cp comes first in the path where a case says so.
# The script is not run unless every path in it lies under the scratch folder.
#
# That guard is a check of the script's text, made against a change to the
# chart's template: it swaps the two path prefixes for the case folder and
# refuses when a quote, a blank or an equals sign is still followed by a
# slash. It is not a guard against a script meant to get out. A path built
# while the script runs, a `..` after the case folder, a link, or a path
# after `>`, `(`, `;` or `|` all pass it. Run this test as a plain user.
#
# What this does NOT show: the same lines in the bundle image. There the shell
# and find are the image's own, not this machine's; a run in a container is a
# separate check. And every failing chmod here is a stand-in: the test runs as
# one user, who can always change the mode of what it has just copied.
#
# Cases:
#   R1  a readable bundle: exit 0, the loader says nothing
#   R2  a file of mode 600 and a folder of mode 700: exit 0, nothing said,
#       and the two end as 644 and 755
#   R3  the same tree, chmod always fails: exit 1, the stop line, the two
#       paths and nothing else
#   R4  the same tree, chmod exits 0 and changes nothing: the same
#   R5  a readable bundle, chmod always fails: exit 0, the warning line,
#       the line that names what follows, and five paths, no more (a failed
#       mode change is not a stop when nothing is left unreadable)
#   R6  a readable bundle, find refuses -perm: exit 1 and the loader's own
#       line that it could not list, and no list
#   R7  seven files of mode 600, chmod changes nothing: exit 1, the stop
#       line and five paths, no more
#   R8  a link to a file no one can read: exit 0, nothing said. A link is
#       not listed. That is a limit, pinned here so a change to it shows.
#   R9  a readable bundle, chmod fails on one file only: exit 0, the warning
#       line, the line that names what follows, and that one path
#   R10 a readable bundle, find refuses -exec, so no mode change is tried
#       and no path is named: exit 0, the warning line and the loader's
#       line that the walk named no path (unknown is not shown as none)
#   R11 cp makes its copy and then exits 1: exit 1, nothing said. The
#       loader stops at the first command that fails. Take `set -e` out of
#       the loader and this case goes on to exit 0.
#   R12 the same with the real cp: a bundle file no one can read, so cp
#       copies the rest and exits 1. Run as root it prints NOT RUN, because
#       root can read it.
#   R13 a readable bundle, chmod fails on one file, and find makes each
#       mode walk whole and then exits 1: exit 0, the warning, the line
#       that names what follows, that one path, and last the line that
#       says a walk also ended with an error, so the list may not be whole.
#       The stand-in walks everything; a real walk that fails may have
#       stopped early, which is why the loader says so.
#   R14 a readable bundle, chmod fails on one file, and the first of the
#       walks that change modes stops before it starts and exits 1, while
#       the others are the real find: the same four lines as R13. One walk
#       erring is enough, whichever walk named the path.
#   R15 the same with the last walk: it errs after another has named the
#       path.
#   R16 a readable bundle, chmod fails on a file whose name holds a
#       backslash and a `t`: exit 0, the warning, and the path with that
#       name unchanged. The loader prints its lists with printf: a shell
#       whose echo reads backslash pairs would print a tab there.
#   R17 a folder of mode 700 whose name holds the same, chmod changes
#       nothing: exit 1, the stop line and the path unchanged. A folder,
#       not a file, so that the count of cases holding an unreadable file
#       stays what the workflow's plant of the files' mask says it is.
#   S1  this test, run again as a child against a chart folder that is not
#       there: exit 1, the no-loader-script FAIL line, and under it a line
#       of the chart tool's own error that names that folder
#   S2  the same against a made-up chart that renders and holds no pep pod:
#       exit 1, the FAIL line, and the line that says the chart tool
#       printed no error
#   M   the listing's mask, one run per mode, on one file or one folder set
#       to that mode by a chmod stand-in after the copy. Listed means exit 1,
#       the stop line and that path. A file must be readable by its owner,
#       its group and others; a folder readable and searchable by all three.
#       Each of a folder's six bits is left out alone in one case: 355 and
#       655 (the owner's), 715 and 745 (the group's), 751 and 754 (others').
#       The folders of mode 355 and 655 cannot be walked by their own owner,
#       so find fails on them: the could-not-list line comes as well. In the
#       folder of 355 find reads no name. In the folder of 655 it reads the
#       file's name and cannot read its mode, and lists that file too: a
#       mode that cannot be read is not taken as a good one. Run as root,
#       those two cases print NOT RUN, because root can walk them.
#
# Exit: 0 no case failed, 1 a failure, 2 not run (no helm, no PyYAML, or a
# temp folder whose name this test will not put into a script). The last
# line is ALL PASS only when every case ran. A run as root leaves three cases
# out, and its last line says NOT RUN and how many.
# Env: CHART (default ../../openddil-demo), LOADER_SH (default sh).
# ===========================================================================
set -u
export KUBECONFIG=/dev/null
umask 022

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
LOADER_SH="${LOADER_SH:-sh}"
ME="test_pep_gateway_loader_run.sh"

command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
REAL_CHMOD="$(command -v chmod)"
REAL_FIND="$(command -v find)"
REAL_CP="$(command -v cp)"
export REAL_CHMOD REAL_FIND REAL_CP
IS_ROOT=0; if [ "$(id -u)" = 0 ]; then IS_ROOT=1; fi

FAIL=0; NOTRUN=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; FAIL=$((FAIL + 1)); }
notrun() { echo "NOT RUN $1"; NOTRUN=$((NOTRUN + 1)); }
finish() {
  echo
  if [ "$FAIL" -eq 0 ] && [ "$NOTRUN" -eq 0 ]; then echo "$ME: ALL PASS"
  elif [ "$FAIL" -eq 0 ]; then echo "$ME: no case failed, $NOTRUN NOT RUN as root"
  elif [ "$NOTRUN" -eq 0 ]; then echo "$ME: $FAIL FAILED"
  else echo "$ME: $FAIL FAILED, $NOTRUN NOT RUN as root"; fi
  [ "$FAIL" -eq 0 ]; exit $?
}

# The loader's script of the first pod that has a container named pep, without
# its comment lines. Nothing is printed when there is no such pod, or when the
# loader is not `sh -c <script>`.
READER='
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if not d or d.get("kind") != "Deployment":
        continue
    spec = d["spec"]["template"]["spec"]
    if not any(c.get("name") == "pep" for c in spec.get("containers") or []):
        continue
    for c in spec.get("initContainers") or []:
        if c.get("name") == "bundle-loader" and (c.get("command") or [])[:2] == ["sh", "-c"]:
            print("\n".join(l for l in c["command"][2].splitlines() if not l.lstrip().startswith("#")))
            sys.exit(0)
'
DIGEST="sha256:$(printf 'a%.0s' $(seq 1 64))"
RENDER_ARGS=(--set releasability.enabled=true
  --set releasability.pep.gatewayImage.enabled=true --set "releasability.pep.gatewayImage.digest=$DIGEST")
SCRIPT="$(helm template t "$CHART" "${RENDER_ARGS[@]}" 2>/dev/null | "$PY" -c "$READER")"
if [ -z "$SCRIPT" ]; then
  fail "the render gave no loader script for a pep pod"
  # Why: the chart tool's own error lines of the same render, its output dropped.
  why="$(helm template t "$CHART" "${RENDER_ARGS[@]}" 2>&1 >/dev/null | grep -v '^WARNING: Kubernetes configuration file' | tail -n 5)"
  if [ -n "$why" ]; then printf '%s\n' "$why" | sed 's/^/  helm: /'
  else echo "  helm printed no error: the render holds no pep pod whose bundle loader is sh -c <script>"; fi
  finish
fi

# The bundle paths the script copies from, in the order it names them. The
# first one's copy is /shared/app, where every case puts what it adds.
mapfile -t SRCS < <(printf '%s\n' "$SCRIPT" | grep -o '"/bundle/[^"]*"' | sed -e 's|^"/bundle/||' -e 's|"$||' -e 's|/\.$||' | awk '!seen[$0]++')
if [ "${#SRCS[@]}" -eq 0 ]; then fail "the loader script names no /bundle path"; finish; fi
if ! printf '%s\n' "$SCRIPT" | grep -qF "cp -r \"/bundle/${SRCS[0]}\" \"/shared/app\""; then
  fail "the first bundle path, ${SRCS[0]}, is not the one copied to /shared/app"; finish
fi

R="$(mktemp -d)" && [ -d "$R" ] || { echo "SKIP: no temp folder"; exit 2; }
trap 'chmod -R u+rwx "$R" 2>/dev/null; rm -rf "$R"' EXIT
case "$R" in *[!A-Za-z0-9_./-]*) echo "SKIP: the temp folder's name holds a character this test will not put into a script"; exit 2;; esac

# script_for <case folder>: the loader script with its paths under that
# folder. Prints nothing when a path would stay outside it.
script_for() {
  local c="$1" s rest
  s="${SCRIPT//\/shared\//$c/shared/}"
  s="${s//\/bundle\//$c/bundle/}"
  rest="${s//$c\//}"
  case "$rest" in *'"/'*|*' /'*|*'=/'*) return 1;; esac
  printf '%s\n' "$s"
}

# new_case <name> <tree>: a case folder with a made-up bundle. Every bundle
# path gets a file and a folder with a file. The tree adds to the first path.
new_case() {
  local c="$R/$1" tree="$2" src first i
  mkdir -p "$c/bin" "$c/shared" "$c/outside"
  for src in "${SRCS[@]}"; do
    mkdir -p "$c/bundle/$src/sub"
    echo a > "$c/bundle/$src/a.txt"
    echo b > "$c/bundle/$src/sub/b.txt"
  done
  first="$c/bundle/${SRCS[0]}"
  case "$tree" in
    readable) ;;
    tight)
      echo t > "$first/tight.txt"; chmod 600 "$first/tight.txt"
      mkdir "$first/tightdir"; echo c > "$first/tightdir/c.txt"; chmod 700 "$first/tightdir" ;;
    seven)
      for i in 1 2 3 4 5 6 7; do echo s > "$first/s$i.txt"; chmod 600 "$first/s$i.txt"; done ;;
    link)
      echo n > "$c/outside/noread"; chmod 000 "$c/outside/noread"
      ln -s "$c/outside/noread" "$first/lnk" ;;
    probe)
      echo p > "$first/probe.txt"
      mkdir "$first/probedir"; echo i > "$first/probedir/in.txt" ;;
    noread)
      echo n > "$first/noread.txt"; chmod 000 "$first/noread.txt" ;;
    # the two names hold a backslash and a t, two characters, not a tab
    backfile)
      echo p > "$first/"'back\tslash.txt' ;;
    backdir)
      mkdir "$first/"'back\tdir'; echo i > "$first/"'back\tdir/in.txt'; chmod 700 "$first/"'back\tdir' ;;
  esac
  printf '%s\n' "$c"
}

# stand_in <case folder> <tool> <kind>
stand_in() {
  local f="$1/bin/$2"
  case "$2-$3" in
    chmod-fails) printf '%s\n' '#!/bin/sh' 'echo "chmod stand-in: refused" >&2' 'exit 1' > "$f" ;;
    chmod-nothing) printf '%s\n' '#!/bin/sh' 'exit 0' > "$f" ;;
    # sets FORCE_MODE on the path whose last part is FORCE_NAME; any other path gets the real chmod
    chmod-force) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do t="$a"; done' \
      'if [ "${t##*/}" = "$FORCE_NAME" ]; then exec "$REAL_CHMOD" "$FORCE_MODE" "$t"; fi' 'exec "$REAL_CHMOD" "$@"' > "$f" ;;
    find-noperm) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do if [ "$a" = "-perm" ]; then echo "find stand-in: -perm refused" >&2; exit 1; fi; done' \
      'exec "$REAL_FIND" "$@"' > "$f" ;;
    # fails on the path whose last part is FAIL_NAME; any other path gets the real chmod
    chmod-failone) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do t="$a"; done' \
      'if [ "${t##*/}" = "$FAIL_NAME" ]; then echo "chmod stand-in: refused" >&2; exit 1; fi' 'exec "$REAL_CHMOD" "$@"' > "$f" ;;
    find-noexec) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do if [ "$a" = "-exec" ]; then echo "find stand-in: -exec refused" >&2; exit 1; fi; done' \
      'exec "$REAL_FIND" "$@"' > "$f" ;;
    # a walk that changes modes (-exec) is made whole by the real find, marked in WALK_MARK, and then
    # exits 1; the listing (no -exec) gets the real find
    find-walkthenfails) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do if [ "$a" = "-exec" ]; then "$REAL_FIND" "$@"; echo walked >> "$WALK_MARK"' \
      '  echo "find stand-in: walked, and exits 1" >&2; exit 1; fi; done' 'exec "$REAL_FIND" "$@"' > "$f" ;;
    # every walk that changes modes (-exec) leaves a line in WALK_MARK; the one whose number is FAIL_WALK
    # stops before it starts and exits 1; every other call gets the real find
    find-failnth) printf '%s\n' '#!/bin/sh' 'for a in "$@"; do if [ "$a" = "-exec" ]; then echo walk >> "$WALK_MARK"' \
      '  if [ "$(grep -c walk "$WALK_MARK")" = "$FAIL_WALK" ]; then echo "find stand-in: walk $FAIL_WALK stops, and exits 1" >&2; exit 1; fi' \
      '  break; fi; done' 'exec "$REAL_FIND" "$@"' > "$f" ;;
    # makes the copy with the real cp, then says it failed
    cp-partial) printf '%s\n' '#!/bin/sh' '"$REAL_CP" "$@"' 'echo "cp stand-in: copied, and exits 1" >&2' 'exit 1' > "$f" ;;
  esac
  "$REAL_CHMOD" 755 "$f"
}

# run_case <case folder>: runs the loader; RC and OUT (its standard output) are set.
# The tools' own error lines go to the case folder's err file, which the cases do not read.
RC=0; OUT=""
run_case() {
  local c="$1" s
  s="$(script_for "$c")" || { RC=99; OUT="NOT RUN: a path in the script would lie outside the case folder"; return; }
  OUT="$(cd "$c" && PATH="$c/bin:$PATH" "$LOADER_SH" -c "$s" 2> "$c/err")"; RC=$?
}

STOP="bundle-loader: not readable by every user after the mode step, first five:"
WARN="bundle-loader: warning: a mode change failed, but every copy is readable by every user; going on"
NOLIST="bundle-loader: could not list every copy (find ended 1), so cannot tell that every user can read them"
FAILED_ON="bundle-loader: the mode change failed on, first five:"
NOPATH="bundle-loader: the walk that changes modes ended with an error and named no path"
ALSO="bundle-loader: a walk that changes modes also ended with an error, so the list above may not be whole"

# want <label> <exit wanted> <output wanted, line by line; the lines after the first in any order>
want() {
  local label="$1" rc="$2" exp got first
  shift 2
  exp="$(if [ "$#" -gt 0 ]; then printf '%s\n' "$@" | sort; fi)"
  got="$(if [ -n "$OUT" ]; then printf '%s\n' "$OUT" | sort; fi)"
  first="$(printf '%s\n' "$OUT" | head -n 1)"
  if [ "$RC" = "$rc" ] && [ "$got" = "$exp" ] && [ "$first" = "${1:-}" ]; then pass "$label"
  else fail "$label (exit $RC, wanted $rc; said: $(printf '%s' "$OUT" | tr '\n' '|' | sed "s|$R/||g"))"; fi
}

c="$(new_case r1 readable)"; run_case "$c"
want "R1 a readable bundle: exit 0, nothing said" 0

c="$(new_case r2 tight)"; run_case "$c"
modes="$(stat -c %a "$c/shared/app/tight.txt" "$c/shared/app/tightdir" 2>/dev/null | tr '\n' ' ')"
if [ "$modes" = "644 755 " ]; then want "R2 a 600 file and a 700 folder: exit 0, nothing said, and they end 644 and 755" 0
else fail "R2 a 600 file and a 700 folder: they end as '$modes', wanted 644 and 755 (exit $RC)"; fi

c="$(new_case r3 tight)"; stand_in "$c" chmod fails; run_case "$c"
want "R3 chmod always fails on that tree: exit 1, the stop line and the two paths" 1 "$STOP" "$c/shared/app/tight.txt" "$c/shared/app/tightdir"

c="$(new_case r4 tight)"; stand_in "$c" chmod nothing; run_case "$c"
want "R4 chmod exits 0 and changes nothing: exit 1, the stop line and the two paths" 1 "$STOP" "$c/shared/app/tight.txt" "$c/shared/app/tightdir"

c="$(new_case r5 readable)"; stand_in "$c" chmod fails; run_case "$c"
n_lines="$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
n_paths="$(printf '%s\n' "$OUT" | tail -n +3 | grep -E "^$c/shared/" | sort -u | wc -l | tr -d ' ')"
if [ "$RC" = 0 ] && [ "$(printf '%s\n' "$OUT" | sed -n 1p)" = "$WARN" ] && [ "$(printf '%s\n' "$OUT" | sed -n 2p)" = "$FAILED_ON" ] \
   && [ "$n_lines" = 7 ] && [ "$n_paths" = 5 ]; then
  pass "R5 chmod always fails on a readable bundle: exit 0, the warning, and five of the paths it failed on"
else fail "R5 chmod always fails on a readable bundle: exit $RC, $n_lines line(s), $n_paths of them paths after the second (wanted exit 0, 7 and 5; said: $(printf '%s' "$OUT" | tr '\n' '|' | sed "s|$R/||g"))"; fi

c="$(new_case r6 readable)"; stand_in "$c" find noperm; run_case "$c"
want "R6 find refuses -perm: exit 1 and the loader's could-not-list line, no list" 1 "$NOLIST"

c="$(new_case r7 seven)"; stand_in "$c" chmod nothing; run_case "$c"
n_lines="$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
n_paths="$(printf '%s\n' "$OUT" | grep -E "^$c/shared/app/s[1-7]\.txt\$" | sort -u | wc -l | tr -d ' ')"
if [ "$RC" = 1 ] && [ "$(printf '%s\n' "$OUT" | head -n 1)" = "$STOP" ] && [ "$n_lines" = 6 ] && [ "$n_paths" = 5 ]; then
  pass "R7 seven unreadable files: exit 1, the stop line and five paths"
else fail "R7 seven unreadable files: exit $RC, $n_lines line(s), $n_paths of them paths of the seven (wanted exit 1, 6 and 5)"; fi

c="$(new_case r8 link)"; run_case "$c"
if [ -L "$c/shared/app/lnk" ]; then want "R8 a link to a file no one can read is not listed: exit 0, nothing said" 0
else fail "R8 a link: the copy holds no link at app/lnk, so the case shows nothing (exit $RC)"; fi

c="$(new_case r9 probe)"; stand_in "$c" chmod failone
export FAIL_NAME="probe.txt"; run_case "$c"; unset FAIL_NAME
want "R9 chmod fails on one file of a readable bundle: exit 0, the warning and that one path" 0 "$WARN" "$FAILED_ON" "$c/shared/app/probe.txt"

c="$(new_case r10 readable)"; stand_in "$c" find noexec; run_case "$c"
want "R10 find refuses -exec, so no path is named: exit 0, the warning and the line that says so" 0 "$WARN" "$NOPATH"

c="$(new_case r11 readable)"; stand_in "$c" cp partial; run_case "$c"
if [ -f "$c/shared/app/a.txt" ]; then want "R11 cp makes its copy and exits 1: the loader stops there, exit 1, nothing said" 1
else fail "R11 cp makes its copy and exits 1: the stand-in made no copy, so the case shows nothing (exit $RC)"; fi

if [ "$IS_ROOT" = 1 ]; then notrun "R12 a bundle file no one can read: root can read it, so cp does not fail"
else
  c="$(new_case r12 noread)"; run_case "$c"
  if [ -f "$c/shared/app/a.txt" ] && [ ! -e "$c/shared/app/noread.txt" ]; then
    want "R12 a bundle file no one can read: cp copies the rest and fails, the loader stops there, exit 1, nothing said" 1
  else fail "R12 a bundle file no one can read: the copy is not the rest without that file, so the case shows nothing (exit $RC)"; fi
fi

c="$(new_case r13 probe)"; stand_in "$c" chmod failone; stand_in "$c" find walkthenfails
export FAIL_NAME="probe.txt" WALK_MARK="$c/walked"; run_case "$c"; unset FAIL_NAME WALK_MARK
r13="R13 chmod fails on one file and each mode walk ends with an error after it: exit 0, the warning, that one path, and last the line that the list may not be whole"
if [ ! -s "$c/walked" ]; then fail "$r13: the find stand-in was not reached, so the case shows nothing (exit $RC)"
elif [ "$(printf '%s\n' "$OUT" | tail -n 1)" != "$ALSO" ]; then
  fail "$r13 (exit $RC; the last line is not that line; said: $(printf '%s' "$OUT" | tr '\n' '|' | sed "s|$R/||g"))"
else want "$r13" 0 "$WARN" "$FAILED_ON" "$c/shared/app/probe.txt" "$ALSO"; fi

# one_walk <case> <which walk, in words> <its number>: chmod fails on one file, and one walk that changes
# modes stops with an error while the others are the real find.
N_WALKS="$(printf '%s\n' "$SCRIPT" | grep -c -- ' -exec chmod ')"
one_walk() {
  local name="$1" which="$2" n="$3" c label seen
  c="$(new_case "$(printf '%s' "$name" | tr 'R' 'r')" probe)"; stand_in "$c" chmod failone; stand_in "$c" find failnth
  export FAIL_NAME="probe.txt" WALK_MARK="$c/walks" FAIL_WALK="$n"; run_case "$c"; unset FAIL_NAME WALK_MARK FAIL_WALK
  label="$name chmod fails on one file and the $which of the $N_WALKS mode walks, alone, stops with an error: exit 0, the warning, that one path, and last the line that the list may not be whole"
  seen="$(grep -c walk "$c/walks" 2>/dev/null)"; seen="${seen:-0}"
  if [ "$N_WALKS" -lt 2 ] || [ "$seen" != "$N_WALKS" ]; then
    fail "$label: the find stand-in saw $seen of $N_WALKS walk(s), so the case shows nothing (exit $RC)"
  elif [ "$(printf '%s\n' "$OUT" | tail -n 1)" != "$ALSO" ]; then
    fail "$label (exit $RC; the last line is not that line; said: $(printf '%s' "$OUT" | tr '\n' '|' | sed "s|$R/||g"))"
  else want "$label" 0 "$WARN" "$FAILED_ON" "$c/shared/app/probe.txt" "$ALSO"; fi
}
one_walk R14 first 1
one_walk R15 last "$N_WALKS"

c="$(new_case r16 backfile)"; stand_in "$c" chmod failone
export FAIL_NAME='back\tslash.txt'; run_case "$c"; unset FAIL_NAME
want "R16 chmod fails on a file whose name holds a backslash: exit 0, the warning and that path unchanged" 0 "$WARN" "$FAILED_ON" "$c/shared/app/"'back\tslash.txt'

c="$(new_case r17 backdir)"; stand_in "$c" chmod nothing; run_case "$c"
want "R17 a 700 folder whose name holds a backslash, chmod changes nothing: exit 1, the stop line and that path unchanged" 1 "$STOP" "$c/shared/app/"'back\tdir'

# The mask. mask <file|folder> <mode> <listed|not|listed-and-nolist|listed-with-inside-and-nolist>
mask() {
  local kind="$1" mode="$2" exp="$3" name c p
  if [ "$kind" = file ]; then name="probe.txt"; else name="probedir"; fi
  if [ "$exp" != "${exp%-and-nolist}" ] && [ "$IS_ROOT" = 1 ]; then
    notrun "M $kind $mode: root can walk any folder, so find does not fail on it"; return
  fi
  c="$(new_case "m-$kind-$mode" probe)"; stand_in "$c" chmod force
  p="$c/shared/app/$name"
  export FORCE_NAME="$name" FORCE_MODE="$mode"
  run_case "$c"
  unset FORCE_NAME FORCE_MODE
  if [ "$(stat -c %a "$p" 2>/dev/null)" != "$((10#$mode))" ]; then
    fail "M $kind $mode: the stand-in left it as $(stat -c %a "$p" 2>/dev/null), so the case shows nothing"; return
  fi
  case "$exp" in
    not) want "M $kind $mode is not listed: exit 0, nothing said" 0 ;;
    listed) want "M $kind $mode is listed: exit 1, the stop line and its path" 1 "$STOP" "$p" ;;
    listed-and-nolist) want "M $kind $mode is listed, and find cannot enter it: exit 1, both lines and its path" 1 "$NOLIST" "$STOP" "$p" ;;
    listed-with-inside-and-nolist) want "M $kind $mode is listed with the file in it, whose mode find cannot read: exit 1, both lines and the two paths" 1 "$NOLIST" "$STOP" "$p" "$p/in.txt" ;;
  esac
}
mask file 644 not
mask file 444 not
mask file 640 listed
mask file 604 listed
mask file 044 listed
mask folder 755 not
mask folder 555 not
mask folder 750 listed
mask folder 705 listed
mask folder 751 listed
mask folder 754 listed
mask folder 715 listed
mask folder 745 listed
mask folder 355 listed-and-nolist
mask folder 655 listed-with-inside-and-nolist

# The lines this test prints when the render gives no loader script, read by running the test again
# as a child. A child stops at that check and never comes here; PEP_LOADER_RUN_CHILD makes sure.
# child <chart folder>: CRC and CO (everything the child printed) are set.
CRC=0; CO=""
child() { CO="$(PEP_LOADER_RUN_CHILD=1 CHART="$1" LOADER_SH="$LOADER_SH" bash "$HERE/$ME" 2>&1)"; CRC=$?; }
NORENDER="FAIL the render gave no loader script for a pep pod"
NOERROR="  helm printed no error: the render holds no pep pod whose bundle loader is sh -c <script>"
if [ -z "${PEP_LOADER_RUN_CHILD:-}" ]; then
  child "$R/no-such-chart"
  s1="S1 a chart folder that is not there: exit 1, the no-loader-script line and under it the chart tool's error that names the folder"
  if [ "$CRC" = 1 ] && [ "$(printf '%s\n' "$CO" | sed -n 1p)" = "$NORENDER" ] && printf '%s\n' "$CO" | sed -n 2p | grep -q '^  helm: .' \
     && printf '%s\n' "$CO" | sed -n 2p | grep -qF -- "$R/no-such-chart"; then pass "$s1"
  else fail "$s1 (exit $CRC; said: $(printf '%s' "$CO" | tr '\n' '|' | sed "s|$R/||g"))"; fi

  mkdir -p "$R/empty-chart/templates"
  printf '%s\n' 'apiVersion: v2' 'name: empty-chart' 'version: 0.0.1' > "$R/empty-chart/Chart.yaml"
  printf '%s\n' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: nothing' > "$R/empty-chart/templates/cm.yaml"
  child "$R/empty-chart"
  s2="S2 a chart that renders and holds no pep pod: exit 1, the no-loader-script line and the line that the chart tool printed no error"
  if [ "$CRC" = 1 ] && [ "$(printf '%s\n' "$CO" | sed -n 1p)" = "$NORENDER" ] && [ "$(printf '%s\n' "$CO" | sed -n 2p)" = "$NOERROR" ]; then pass "$s2"
  else fail "$s2 (exit $CRC; said: $(printf '%s' "$CO" | tr '\n' '|' | sed "s|$R/||g"))"; fi
fi

finish
