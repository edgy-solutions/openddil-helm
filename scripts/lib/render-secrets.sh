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
#   - The end check unpacks and reads gzip and tar files, and fails a run on a file in another
#     compressed or archive format it knows. A chart archive (a packaged chart, or a `git archive`
#     of the chart) passes only because the templates in it are files of the head commit's tree,
#     and the run prints each such archive as declared. A chart packaged from a template edited
#     but not committed fails the run. A test that archives an older commit names it first with
#     `declare_tree <ref>`, and the run prints that commit.
#   - The sweep (scripts/tests/test_render_tests_filter_secrets.sh) reads a test's text. A render
#     written by a copy, an archive tool or the chart tool's output-folder flag is not seen there:
#     only this end check catches it, and only while the file is in the run's folder.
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
# the files, and reads the copy again after. It prints the files it left out, by name, on stderr.
# copy_chart fails, and removes any copy it made, when:
#   - <folder> has a `..` part, or is not spelled as a path in the run's folder;
#   - <folder> exists, or is a link;
#   - the folder that would hold <folder> resolves outside the run's folder (a link on the way);
#   - the copy fails, or the copy holds a link (helm reads through one; the end check does not);
#   - a file cannot be read, or the copy still holds a file the end check would fail on;
#   - the files it left out are not exactly COPY_CHART_LEAVES_OUT.
# A case that needs those templates renders a `git archive` of the chart instead: helm renders one
# as it is, and the end check declares its committed templates (see the guard's header).
#
# The files copy_chart leaves out of a copy of openddil-demo, by path in the chart: its templates
# that name the kind. A new template that names the kind, or one that stops naming it, fails every
# copy until this list says so.
COPY_CHART_LEAVES_OUT="templates/electric-secret.yaml templates/infrastructure.yaml templates/releasability.yaml templates/tier-identity.yaml templates/tier-node.yaml"
copy_chart() {
  local src=$1 dst=$2 f left root up links out="" want
  case "$dst" in
    *"/.."|*"/../"*) echo "copy_chart: $dst has a .. part" >&2; return 1 ;;
    "$RUN_TMP"/?*) ;;
    *) echo "copy_chart: $dst is not in the run's folder" >&2; return 1 ;;
  esac
  if [ -e "$dst" ] || [ -L "$dst" ]; then echo "copy_chart: $dst exists" >&2; return 1; fi
  root=$(cd -P -- "$RUN_TMP" 2>/dev/null && pwd -P) && up=$(cd -P -- "$(dirname -- "$dst")" 2>/dev/null && pwd -P) \
    || { echo "copy_chart: the folder that would hold $dst cannot be resolved" >&2; return 1; }
  case "$up/" in
    "$root"/*) ;;
    *) echo "copy_chart: $dst leaves the run's folder through a link (its folder resolves to $up)" >&2; return 1 ;;
  esac
  cp -r -- "$src/." "$dst" && [ -d "$dst" ] && [ ! -L "$dst" ] || { rm -rf -- "$dst"; echo "copy_chart: the copy failed" >&2; return 1; }
  links=$(cd "$dst" && find . -type l -print | sort) || links="(the copy could not be listed)"
  if [ -n "$links" ]; then
    rm -rf -- "$dst"; echo "copy_chart: the chart holds a link, which helm reads through and the end check does not:" $links >&2; return 1
  fi
  while IFS= read -r f; do
    case "$f" in
      "("*|*" (unreadable)"|*" (could not be listed)")
        rm -rf -- "$dst"; echo "copy_chart: $f" >&2; return 1 ;;
    esac
    rm -f -- "$RUN_TMP/$f"  # a template source, not a render: the leave-out
    out="$out ${f#"${dst#"$RUN_TMP"/}"/}"
  done < <(secret_left "$dst")
  left=$(secret_left "$dst")
  if [ -n "$left" ]; then
    rm -rf -- "$dst"; echo "copy_chart: the copy still holds: $left" >&2; return 1
  fi
  out=$(printf '%s\n' $out | sort | tr '\n' ' '); want=$(printf '%s\n' $COPY_CHART_LEAVES_OUT | sort | tr '\n' ' ')
  if [ "$out" != "$want" ]; then
    rm -rf -- "$dst"; echo "copy_chart: left out [ ${out}], but COPY_CHART_LEAVES_OUT is [ ${want}]" >&2; return 1
  fi
  echo "copy_chart: left out $(printf '%s\n' $out | grep -c .) template(s) that name the kind: ${out% }" >&2
}
