#!/usr/bin/env bash
# The render guard's temp folder: one folder for the whole run, gone on every way out.
#
#   ./scripts/tests/test_render_guard_temp_folder.sh
#
# WHAT THIS RUNS. Not the guard. It takes the lines between the two marker comments at the top of
# scripts/check-chart-render.sh and runs those lines, as they are, in a new shell with a small
# stand-in body after them. No render tool, no chart, no render. So it shows that the folder is
# made, used and removed; it does not show that any guard passes.
#
# WHAT IT CHECKS
#   A  a file and a folder made with `mktemp` land inside the run's folder; a normal end removes it
#   B  an `exit 1` inside a function removes it
#   C  an unset variable (the guard runs under `set -u`) removes it
#   D  a stop signal removes it
#   E  an interrupt removes it
#   F  a child process's temp file lands inside the run's folder
#   G  a body that points TMPDIR elsewhere still gets its `mktemp` files inside the run's folder
#   H  the guard holds exactly one `trap` line, the run's. A second one would replace it.
#   I  every `mktemp` call in the guard is bare or `-d` only, so the function can supply the path
#   J  when the folder cannot be made the guard stops with exit 1 before anything else runs
#   K  every line of the guard that sends a render into a file sends it through drop_secrets
#   L  a Secret document left in the run's folder fails the run, naming the file and printing
#      none of its text, and the folder is still removed; a run that already failed keeps its code
#   M  drop_secrets drops a Secret in each form (YAML, JSON, a List item) and keeps every other
#      document byte for byte
#   N  a run whose files went through drop_secrets ends with exit 0
# After each of A to G the scratch folder the case ran in must hold nothing.
#
# GUARD=<file> runs the same checks on another copy of the guard (the red-check uses it).
# Exit 0 = every check ok. Exit 1 = a check failed, or the marker lines are not in the guard.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
GUARD="${GUARD:-$here/../check-chart-render.sh}"
PY=$(command -v python3 || command -v python || echo py)
BEGIN_MARK="# --- the run's temp folder: begin ---"
END_MARK="# --- the run's temp folder: end ---"
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

[ -f "$GUARD" ] || { echo "  FAIL no guard at $GUARD"; exit 1; }
nb=$(grep -c -x -F -- "$BEGIN_MARK" "$GUARD"); ne=$(grep -c -x -F -- "$END_MARK" "$GUARD")
if [ "$nb" != 1 ] || [ "$ne" != 1 ]; then
  echo "  FAIL the guard's temp-folder lines are not found: $nb begin marker(s), $ne end marker(s), want 1 and 1"
  exit 1
fi

WORK="$(mktemp -d)" || { echo "  FAIL cannot make a work folder"; exit 1; }
trap 'rm -rf "$WORK"' EXIT
awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0 == b { f = 1 } f { print } $0 == e { f = 0 }' "$GUARD" > "$WORK/head.sh"
awk -v b="$BEGIN_MARK" -v e="$END_MARK" '$0 == b { f = 1 } !f { print } $0 == e { f = 0 }' "$GUARD" > "$WORK/rest.sh"

# make_case <name> <body>: $WORK/<name>/run.sh = the guard's lines, then the body.
# The body may use $SEEN (a folder outside the scratch folder) to say what it saw.
make_case() {
  mkdir -p "$WORK/$1/scratch" "$WORK/$1/seen" "$WORK/$1/other"
  { echo 'set -uo pipefail'; cat "$WORK/head.sh"; printf '%s\n' "$2"; } > "$WORK/$1/run.sh"
}
run_case() { # name -> RC; output in $WORK/<name>/out
  TMPDIR="$WORK/$1/scratch" SEEN="$WORK/$1/seen" OTHER="$WORK/$1/other" PY="$PY" \
    bash "$WORK/$1/run.sh" > "$WORK/$1/out" 2>&1
  RC=$?
}
left() { ls -A "$WORK/$1/scratch" | wc -l | tr -d ' '; }
inside() { # name, file under seen/ that holds a path -> 0 when that path is inside the run's folder
  local run p
  run=$(cat "$WORK/$1/seen/run" 2>/dev/null); p=$(cat "$WORK/$1/seen/$2" 2>/dev/null)
  [ -n "$run" ] && [ -n "$p" ] && [ "${p#"$run"/}" != "$p" ] && [ "${run#"$WORK/$1/scratch"/}" != "$run" ]
}
SAY='echo "$RUN_TMP" > "$SEEN/run"'

# A
make_case A "$SAY"'
f=$(mktemp); d=$(mktemp -d); echo x > "$f"; echo y > "$d/y"
echo "$f" > "$SEEN/file"; echo "$d" > "$SEEN/dir"
[ -f "$f" ] && [ -d "$d" ] && echo made > "$SEEN/made"
exit 0'
run_case A
if [ "$RC" = 0 ] && [ -f "$WORK/A/seen/made" ] && inside A file && inside A dir && [ "$(left A)" = 0 ]; then
  ok "A a file and a folder land inside the run's folder, and a normal end removes it"
else bad "A exit $RC, made=$([ -f "$WORK/A/seen/made" ] && echo yes || echo no), left behind: $(left A)"; fi

# B
make_case B "$SAY"'
f=$(mktemp); echo x > "$f"
stop() { exit 1; }
stop
echo reached > "$SEEN/reached"'
run_case B
if [ "$RC" = 1 ] && [ ! -e "$WORK/B/seen/reached" ] && [ "$(left B)" = 0 ]; then
  ok "B an exit 1 inside a function removes the folder"
else bad "B exit $RC, left behind: $(left B)"; fi

# C
make_case C "$SAY"'
f=$(mktemp); echo x > "$f"
echo "$A_VARIABLE_NOBODY_SET"
echo reached > "$SEEN/reached"'
run_case C
if [ "$RC" != 0 ] && [ ! -e "$WORK/C/seen/reached" ] && [ "$(left C)" = 0 ]; then
  ok "C an unset variable removes the folder"
else bad "C exit $RC, left behind: $(left C)"; fi

# D: a stop signal while the body waits
make_case D "$SAY"'
f=$(mktemp); echo x > "$f"
echo ready > "$SEEN/ready"
sleep 20
echo reached > "$SEEN/reached"'
TMPDIR="$WORK/D/scratch" SEEN="$WORK/D/seen" bash "$WORK/D/run.sh" > "$WORK/D/out" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -e "$WORK/D/seen/ready" ] && break; sleep 0.1; done
during=$(left D)
kill -TERM "$pid" 2>/dev/null
wait "$pid" 2>/dev/null; RC=$?
if [ "$during" = 1 ] && [ "$RC" != 0 ] && [ ! -e "$WORK/D/seen/reached" ] && [ "$(left D)" = 0 ]; then
  ok "D a stop signal removes the folder"
else bad "D exit $RC, there while it ran: $during, left behind: $(left D)"; fi

# E: an interrupt while the body waits (sent by timeout, to a foreground run)
make_case E "$SAY"'
f=$(mktemp); echo x > "$f"
sleep 20
echo reached > "$SEEN/reached"'
if command -v timeout > /dev/null 2>&1; then
  TMPDIR="$WORK/E/scratch" SEEN="$WORK/E/seen" timeout -s INT 2 bash "$WORK/E/run.sh" > "$WORK/E/out" 2>&1
  RC=$?
  if [ "$RC" != 0 ] && [ -s "$WORK/E/seen/run" ] && [ ! -e "$WORK/E/seen/reached" ] && [ "$(left E)" = 0 ]; then
    ok "E an interrupt removes the folder"
  else bad "E exit $RC, left behind: $(left E)"; fi
else
  bad "E not run: this machine has no timeout program to send the interrupt"
fi

# F: a child's temp file
make_case F "$SAY"'
"$PY" -c "import tempfile; print(tempfile.mkstemp()[1])" > "$SEEN/child"'
run_case F
if [ "$RC" = 0 ] && inside F child && [ "$(left F)" = 0 ]; then
  ok "F a child process's temp file lands inside the run's folder"
else bad "F exit $RC, the child wrote to '$(cat "$WORK/F/seen/child" 2>/dev/null)', left behind: $(left F)"; fi

# G: the body points TMPDIR elsewhere
make_case G "$SAY"'
export TMPDIR="$OTHER"
f=$(mktemp); d=$(mktemp -d)
echo "$f" > "$SEEN/file"; echo "$d" > "$SEEN/dir"'
run_case G
others=$(ls -A "$WORK/G/other" | wc -l | tr -d ' ')
if [ "$RC" = 0 ] && inside G file && inside G dir && [ "$others" = 0 ] && [ "$(left G)" = 0 ]; then
  ok "G with TMPDIR pointed elsewhere, mktemp still writes inside the run's folder"
else bad "G exit $RC, in the other folder: $others, left behind: $(left G)"; fi

# H: one trap line in the whole guard, and it is the run's
traps_all=$(grep -c -E '^[[:space:]]*trap[[:space:]]' "$GUARD")
traps_head=$(grep -c -E '^trap .*RUN_TMP.* EXIT$' "$WORK/head.sh")
if [ "$traps_all" = 1 ] && [ "$traps_head" = 1 ]; then
  ok "H the guard holds one trap line, the run's"
else bad "H the guard holds $traps_all trap line(s), $traps_head of them the run's; want 1 and 1 (a second trap on EXIT replaces the first)"; fi

# I: every mktemp call outside the marker lines is bare or -d only
calls=$(grep -v -E '^[[:space:]]*#' "$WORK/rest.sh" | grep -c 'mktemp')
odd=$(grep -v -E '^[[:space:]]*#' "$WORK/rest.sh" | sed -E 's/\$\(mktemp( -d)?\)//g' | grep -c 'mktemp')
if [ "$odd" = 0 ]; then
  ok "I every mktemp call is bare or -d only ($calls line(s) with a call)"
else bad "I $odd line(s) call mktemp with something more than -d; the function supplies the path, so such a call breaks"; fi

# J: the folder cannot be made
make_case J 'echo reached > "$SEEN/reached"'
TMPDIR="$WORK/J/no-such-folder" SEEN="$WORK/J/seen" bash "$WORK/J/run.sh" > "$WORK/J/out" 2>&1; RC=$?
if [ "$RC" = 1 ] && grep -q "FAIL: cannot make this run's temp folder" "$WORK/J/out" && [ ! -e "$WORK/J/seen/reached" ]; then
  ok "J when the folder cannot be made the guard stops with exit 1"
else bad "J exit $RC, reached=$([ -e "$WORK/J/seen/reached" ] && echo yes || echo no)"; fi

# K: every render the guard writes to a file goes through drop_secrets (backslash-continued lines
# joined, heredoc bodies and comments skipped). A write to /dev/null or to another stream is not a file.
k_out=$("$PY" - "$GUARD" <<'KPY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
renderish = re.compile(r"(^|[^A-Za-z0-9_])(render|helm template|g[0-9]+_render)( |$)")
redirect = re.compile(r"(\|\s*drop_secrets\s*)?(?<![0-9&<>])>>?\s*(\"[^\"]*\"|[^\s;)]+)")
writes, raw, i, heredoc = 0, [], 0, None
while i < len(src):
    first, line = i + 1, src[i]
    if heredoc:
        heredoc = None if line.strip() == heredoc else heredoc
        i += 1
        continue
    while line.endswith("\\") and i + 1 < len(src):
        i += 1
        line = line[:-1] + " " + src[i].strip()
    i += 1
    m = re.search(r"<<-?\s*'?([A-Za-z0-9_]+)'?", line)
    if m:
        heredoc = m.group(1)
    if line.lstrip().startswith("#") or re.match(r"\s*[A-Za-z0-9_]+\(\)\s*\{", line):
        continue
    if not renderish.search(line):
        continue
    for piped, target in redirect.findall(line):
        if target == "/dev/null" or target.startswith("&"):
            continue
        writes += 1
        if not piped:
            raw.append(str(first))
print(writes, " ".join(raw))
KPY
)
k_writes=${k_out%% *}; k_raw=${k_out#* }
if [ -n "$k_writes" ] && [ "$k_writes" -gt 0 ] 2>/dev/null && [ -z "$k_raw" ]; then
  ok "K every render the guard writes to a file goes through drop_secrets ($k_writes write(s))"
else bad "K $k_writes render write(s) found; not through drop_secrets, at line(s): ${k_raw:-none} (zero writes found also fails: the check would prove nothing)"; fi

# Documents for L, M and N, made here and never kept: the Secret's one value is a fixed fake.
docs_keep() {
  printf '%s\n' '---' '# Source: t/cm.yaml' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: keep-cm' 'data:' '  note: "a value that says kind: Secret stays"'
  printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: keep-deploy' 'spec:' '  template:' '    spec:' '      volumes:' '      - name: x' '        secret:' '          secretName: keep-ref'
}
docs_secret() {
  printf '%s\n' '---' '# Source: t/s.yaml' 'apiVersion: v1' "kind: $1" 'metadata:' '  name: drop-yaml' 'stringData:' '  value: guard-test-fake-value'
  printf '%s\n' '---' "{\"apiVersion\":\"v1\",\"kind\":\"$1\",\"metadata\":{\"name\":\"drop-json\"}}"
  printf '%s\n' '---' 'apiVersion: v1' 'items:' '- apiVersion: v1' "  kind: $1" '  metadata:' '    name: drop-list-item' 'kind: List'
}
SK=Secret

# L: a Secret document left in the run's folder
make_case L "$SAY"
{ declare -f docs_secret; echo "docs_secret $SK > \"\$RUN_TMP/left-behind.yaml\""; } >> "$WORK/L/run.sh"
run_case L
if [ "$RC" = 1 ] && grep -q "FAIL: a Secret object was written into this run's temp folder" "$WORK/L/out" \
   && grep -q '^  left-behind.yaml$' "$WORK/L/out" && ! grep -q 'guard-test-fake-value' "$WORK/L/out" && [ "$(left L)" = 0 ]; then
  l1=ok
else l1="exit $RC, left behind: $(left L)"; fi
make_case L2 "$SAY"
{ declare -f docs_secret; echo "docs_secret $SK > \"\$RUN_TMP/left-behind.yaml\""; echo 'exit 3'; } >> "$WORK/L2/run.sh"
run_case L2
if [ "$l1" = ok ] && [ "$RC" = 3 ] && grep -q '^  left-behind.yaml$' "$WORK/L2/out" && [ "$(left L2)" = 0 ]; then
  ok "L a Secret left in the run's folder fails the run by name only, the folder still goes, and exit 3 stays 3"
else bad "L first run: $l1; second run (exit 3): exit $RC, left behind: $(left L2)"; fi

# M: the filter, through the guard's own lines (sourced in a sub-shell whose folder is removed on exit)
make_case M "$SAY"
{ declare -f docs_keep docs_secret
  echo 'docs_keep | drop_secrets > "$SEEN/keep-only"'
  echo "{ docs_keep; docs_secret $SK; docs_keep; } | drop_secrets > \"\$SEEN/mixed\""
  echo '{ docs_keep; docs_keep; } > "$SEEN/want-mixed"'
  echo "docs_secret $SK | drop_secrets > \"\$SEEN/secrets-only\""; } >> "$WORK/M/run.sh"
run_case M
docs_keep > "$WORK/M/want-keep"
if [ "$RC" = 0 ] && cmp -s "$WORK/M/seen/keep-only" "$WORK/M/want-keep" && cmp -s "$WORK/M/seen/mixed" "$WORK/M/seen/want-mixed" \
   && [ -f "$WORK/M/seen/secrets-only" ] && [ ! -s "$WORK/M/seen/secrets-only" ]; then
  ok "M drop_secrets drops the YAML, JSON and List-item Secret and keeps every other document byte for byte"
else bad "M exit $RC; keep-only same: $(cmp -s "$WORK/M/seen/keep-only" "$WORK/M/want-keep" && echo yes || echo no), mixed same: $(cmp -s "$WORK/M/seen/mixed" "$WORK/M/seen/want-mixed" && echo yes || echo no), secrets-only bytes: $(wc -c < "$WORK/M/seen/secrets-only" 2>/dev/null | tr -d ' ')"; fi
rm -f "$WORK/M/seen/"*

# N: written files that went through the filter end the run with exit 0
make_case N "$SAY"
{ declare -f docs_keep docs_secret; echo "{ docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/render.yaml\""; } >> "$WORK/N/run.sh"
run_case N
if [ "$RC" = 0 ] && ! grep -q 'FAIL' "$WORK/N/out" && [ "$(left N)" = 0 ]; then
  ok "N a run whose renders went through drop_secrets ends with exit 0"
else bad "N exit $RC, left behind: $(left N)"; fi

echo
[ "$fail" -eq 0 ] && echo "render guard temp folder: clean" || echo "render guard temp folder: FAILED"
exit "$fail"
