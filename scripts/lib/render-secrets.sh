#!/usr/bin/env bash
# Sourced by the chart render tests, never run: gives a test the render guard's own Secret filter.
#
#   HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$HERE/../lib/render-secrets.sh" || exit 1
#   TMP="$RUN_TMP"
#
# WHAT IT DOES. It cuts the lines between the two marker comments at the top of
# scripts/check-chart-render.sh (the markers included) and evaluates them. That defines the guard's
# own `drop_secrets`, `gone`, `secret_left` and the end check, makes the run's folder (RUN_TMP),
# sets TMPDIR, wraps `mktemp` and installs the one EXIT trap. There is one filter, the guard's, and
# not a copy of it here: a change to the guard's filter reaches every test that sources this file.
#
# HOW A TEST USES IT
#   - Source it once, near the top, in place of the test's own `mktemp -d` and `trap ... EXIT`.
#   - After it, the test sets no EXIT trap of its own: a second trap replaces the end check, which
#     reads every file in the folder for a Secret and fails the run when it finds one.
#   - `TMP="$RUN_TMP"` (or the test's own variable name) is the test's folder. It is removed when
#     the run ends.
#   - Every render written to a file goes through `drop_secrets` or `write_render`. A render that is
#     only piped, or held in a variable, is not filtered.
#   - A test removes a render before the end with `gone`, not `rm`, so the end check reads it first.
#   - A chart copied into the folder goes through `copy_chart`. The end check reads a template that
#     names the Secret kind as a Secret, so a plain copy of the chart fails the run.
#
# RENDER_GUARD=<file> reads the header from another copy of the guard.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "usage: . scripts/lib/render-secrets.sh   (sourced by a test, not run)" >&2
  exit 2
fi

_RS_GUARD="${RENDER_GUARD:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../check-chart-render.sh}"
_RS_HEAD=$(sed -n "/^# --- the run's temp folder: begin ---\$/,/^# --- the run's temp folder: end ---\$/p" "$_RS_GUARD" 2>/dev/null)
case "$_RS_HEAD" in
  "# --- the run's temp folder: begin ---"*"# --- the run's temp folder: end ---") ;;
  *) echo "FAIL: no temp-folder header in $_RS_GUARD" >&2; return 1 2>/dev/null || exit 1 ;;
esac
if [ "$(printf '%s\n' "$_RS_HEAD" | wc -l)" -lt 3 ]; then
  echo "FAIL: no temp-folder header in $_RS_GUARD" >&2; return 1 2>/dev/null || exit 1
fi
eval "$_RS_HEAD"
unset _RS_GUARD _RS_HEAD

# write_render <file> <command...>: run the command and write its stdout to the file through
# drop_secrets. Returns the command's exit code, not the filter's. A stderr redirect on the call
# applies to the command (`write_render f helm template ... 2>err`). A render whose stderr is
# merged into the file (`2>&1`) stays an inline pipe, so the merge happens before the filter:
#   cmd 2>&1 | drop_secrets > f; rc=${PIPESTATUS[0]}
write_render() {
  local out=$1
  shift
  "$@" | drop_secrets > "$out"
  return "${PIPESTATUS[0]}"
}

# copy_chart <chart> <folder>: copy a chart to <folder>, a new path in the run's folder, and leave
# out each file of the copy that the end check reads as holding a Secret: the templates that name
# the kind. It is for a case that needs none of those templates. The end check's own reader picks
# the files, and reads the copy again after: copy_chart fails, and removes the copy, when <folder>
# is not new or not in the run's folder, when the copy fails, when a file cannot be read, or when
# the copy still holds a file the end check would fail on. A case that needs those templates
# renders a gzip archive of the chart instead (helm renders one as it is; the end check reads no
# gzip file).
copy_chart() {
  local src=$1 dst=$2 f left
  case "$dst" in
    *"/.."|*"/../"*) echo "copy_chart: $dst has a .. part" >&2; return 1 ;;
    "$RUN_TMP"/?*) ;;
    *) echo "copy_chart: $dst is not in the run's folder" >&2; return 1 ;;
  esac
  if [ -e "$dst" ]; then echo "copy_chart: $dst exists" >&2; return 1; fi
  cp -r -- "$src" "$dst" || { rm -rf -- "$dst"; echo "copy_chart: the copy failed" >&2; return 1; }
  while IFS= read -r f; do
    case "$f" in
      "("*|*" (unreadable)"|*" (could not be listed)")
        rm -rf -- "$dst"; echo "copy_chart: $f" >&2; return 1 ;;
    esac
    rm -f -- "$RUN_TMP/$f"  # a template source, not a render: the leave-out
  done < <(secret_left "$dst")
  left=$(secret_left "$dst")
  if [ -n "$left" ]; then
    rm -rf -- "$dst"; echo "copy_chart: the copy still holds: $left" >&2; return 1
  fi
}
