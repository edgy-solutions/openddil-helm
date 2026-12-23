#!/usr/bin/env bash
# The render guard's temp folder: one folder for the whole run, gone on every way out.
#
#   ./scripts/tests/test_render_guard_temp_folder.sh
#
# WHAT THIS RUNS. Not the guard. It takes the lines between the two marker comments at the top of
# scripts/check-chart-render.sh and runs those lines, as they are, in a new shell with a small
# stand-in body after them. So it shows that the folder is made, used and removed; it does not show
# that any guard passes. One case, R, renders the chart once (helm and PyYAML are needed); that
# render is held in a variable and piped, never written to disk.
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
#   K  every line of the guard that sends a render into a file (`>`, `>>`, `&>`, `| tee`, or a
#      variable holding a render printed into one) sends it through drop_secrets, and every removal
#      goes through `gone`. K first checks itself on planted lines. It reads text: a write by a
#      command it does not name (`cp`, `dd`, an unknown function) is not seen.
#   L  a Secret left in the run's folder fails the run, naming the file and printing none of its
#      text, and the folder is still removed: at the top, in a sub-folder, in a form only the YAML
#      reader sees, with a NUL byte, in a file it cannot read, in a run a signal ends; a run that
#      already failed keeps its code
#   M  drop_secrets drops 15 Secret forms (quoted, spaced, tagged, commented, CRLF, flow, JSON, a
#      SecretList, a List item), each a Secret to this test's own YAML reader, counting one each;
#      it keeps every other document byte for byte and counts none
#   N  a run whose files went through drop_secrets ends with exit 0 and prints its total
#   O  a Secret in a folder that a guard removes with `gone` still fails the run, by name
#   P  with no working YAML reader, a run that wrote a file fails instead of passing
#   R  every Secret the chart renders, with every Secret template turned on, is dropped and counted,
#      and every template whose text can emit a Secret kind rendered one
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
run_case() { # name -> RC; output in $WORK/<name>/out (the shell's own note of a signalled run is dropped)
  { TMPDIR="$WORK/$1/scratch" SEEN="$WORK/$1/seen" OTHER="$WORK/$1/other" PY="$PY" \
    bash "$WORK/$1/run.sh" > "$WORK/$1/out" 2>&1; } 2>/dev/null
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

# K: every render the guard writes to a file goes through drop_secrets, and every removal goes
# through gone. Backslash-continued lines are joined; heredoc bodies and comments are skipped.
# A write counts when a line that runs a render, or that prints a variable assigned from one,
# sends it to a file by `>`, `>>`, `&>` or `| tee` (not /dev/null, not another stream).
# It reads the text only: a render written by a command K does not name (`cp`, a `dd`, a function
# whose name it does not know) is not seen. The end check and L to P are the run-time side.
cat > "$WORK/k.py" <<'KPY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
begin, end = sys.argv[2], sys.argv[3]
renderish = re.compile(r"(^|[^A-Za-z0-9_])(render|helm template|g[0-9]+_render)( |$)")
target = r"(\"[^\"]*\"|[^\s;)|&]+)"
redirect = re.compile(r"(\|\s*drop_secrets\s*)?(?<![0-9<>&])&?>>?(?![&>])\s*" + target)
tee = re.compile(r"(\|\s*drop_secrets\s*)?\|\s*tee\s+(?:-a\s+)?" + target)
assign = re.compile(r"^\s*(?:local\s+|export\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=[\"']?\$\((.*)")
remove = re.compile(r"(^|[;&|({]\s*|\s)rm\s")
goneuse = re.compile(r"(^|[;&|({]\s*|\s)gone\s")
held, writes, raw, gones, rms = set(), 0, [], 0, []
i, heredoc, inhead = 0, None, False
while i < len(src):
    first, line = i + 1, src[i]
    if line == begin:
        inhead = True
    if line == end:
        inhead = False
    if heredoc:
        heredoc = None if line.strip() == heredoc else heredoc
        i += 1
        continue
    while line.endswith("\\") and i + 1 < len(src):
        i += 1
        line = line[:-1] + " " + src[i].strip()
    i += 1
    m = re.search(r"(?<![0-9] )(?<![<0-9])<<(?!<)-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", line)
    if m:
        heredoc = m.group(1)
    if line.lstrip().startswith("#"):
        continue
    a = assign.match(line)
    if a and renderish.search(a.group(2)):
        held.add(a.group(1))
    if not inhead:
        rms += [str(first)] * len(remove.findall(line))
        gones += len(goneuse.findall(line))
    printsheld = held and re.search(r"(\bprintf\b|\becho\b|<<<).*\$\{?(" + "|".join(sorted(held)) + r")\b", line)
    if not (renderish.search(line) or printsheld):
        continue
    for piped, tgt in redirect.findall(line) + tee.findall(line):
        if tgt == "/dev/null":
            continue
        writes += 1
        if not piped:
            raw.append(str(first))
print(writes, ",".join(raw) or "-", gones, ",".join(rms) or "-")
KPY
# K's own faults first: a reader that cannot fail proves nothing. Lines 1, 3, 5 and 10 write a
# render raw (tee, &>, a held render printed, a redirect); 2 and 6 go through the filter; 7 removes
# without gone; 9 is a shift (`1 << 30`, in Python the guard carries), not a heredoc, so 10 is read.
printf '%s\n' 'render --set a=1 | tee "$D/a.yaml"' 'render --set a=2 | drop_secrets | tee "$D/b.yaml" >/dev/null' \
  'render --set a=3 &> "$D/c.yaml"' 'out=$(render --set a=4)' "printf '%s\\n' \"\$out\" > \"\$D/d.yaml\"" \
  "printf '%s\\n' \"\$out\" | drop_secrets > \"\$D/e.yaml\"" 'rm -f "$D/a.yaml"' 'gone "$D/b.yaml"' \
  '    b = 1 << 30' 'render --set a=5 > "$D/f.yaml"' > "$WORK/k-plants.sh"
k_self=$("$PY" "$WORK/k.py" "$WORK/k-plants.sh" "$BEGIN_MARK" "$END_MARK")
k_out=$("$PY" "$WORK/k.py" "$GUARD" "$BEGIN_MARK" "$END_MARK")
read -r k_writes k_raw k_gones k_rms <<< "$k_out"
if [ "$k_self" != "6 1,3,5,10 1 7" ]; then
  bad "K its own plants read as '$k_self', want '6 1,3,5,10 1 7' (6 writes, raw at 1, 3, 5 and 10; 1 gone; rm at 7)"
elif [ -n "$k_writes" ] && [ "$k_writes" -gt 0 ] 2>/dev/null && [ "$k_raw" = - ] && [ "$k_gones" -gt 0 ] && [ "$k_rms" = - ]; then
  ok "K every render the guard writes goes through drop_secrets ($k_writes write(s)) and every removal through gone ($k_gones); its own plants fail as they should"
else bad "K $k_writes render write(s), not through drop_secrets at line(s): $k_raw; $k_gones removal(s) through gone, rm at line(s): $k_rms (zero writes or zero gone also fails: the check would prove nothing)"; fi

# The oracle for L, M and R: a YAML parser in this test, not the guard's. It prints the number of
# documents, the number that are Secrets, and per source template the Secret count. Never a value.
cat > "$WORK/oracle.py" <<'OPY'
import collections, re, sys, yaml
text = sys.stdin.buffer.read().decode("utf-8", "replace")
def secret(d):
    if isinstance(d, dict):
        if d.get("kind") in ("Secret", "SecretList"):
            return True
        d = d.get("items")
    return isinstance(d, list) and any(secret(i) for i in d)
docs, secrets, by = 0, 0, collections.Counter()
for chunk in re.split(r"(?m)^---[^\n]*\n?", text):
    d = yaml.safe_load(chunk)
    if d is None:
        continue
    docs += 1
    if secret(d):
        secrets += 1
        m = re.search(r"(?m)^# Source: \S*/(\S+)", chunk)
        by[m.group(1) if m else "-"] += 1
print("docs", docs, "secrets", secrets)
for k in sorted(by):
    print("from", k, by[k])
OPY
oracle() { "$PY" -I "$WORK/oracle.py"; }

# Documents for L, M and N, made here and never kept: each Secret's one value is a fixed fake.
docs_keep() {
  printf '%s\n' '---' '# Source: t/cm.yaml' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: keep-cm' 'data:' '  note: "a value that says kind: Secret stays"'
  printf '%s\n' '---' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: keep-json-text' 'data:' "  policy: '{\"kind\":\"Secret\"}'"
  printf '%s\n' '---' 'apiVersion: v1' 'kind: List' 'items:' '- apiVersion: v1' '  kind: ConfigMap' '  metadata:' '    name: keep-list-item'
  printf '%s\n' '---' 'apiVersion: external-secrets.io/v1' 'kind: SecretStore' 'metadata:' '  name: keep-store'
  printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: keep-deploy' 'spec:' '  template:' '    spec:' '      volumes:' '      - name: x' '        secret:' '          secretName: keep-ref'
}
docs_secret() {
  printf '%s\n' '---' '# Source: t/s.yaml' 'apiVersion: v1' "kind: $1" 'metadata:' '  name: drop-yaml' 'stringData:' '  value: guard-test-fake-value'
  printf '%s\n' '---' "{\"apiVersion\":\"v1\",\"kind\":\"$1\",\"metadata\":{\"name\":\"drop-json\"}}"
  printf '%s\n' '---' 'apiVersion: v1' 'items:' '- apiVersion: v1' "  kind: $1" '  metadata:' '    name: drop-list-item' 'kind: List'
}
SK=Secret

# L: a Secret left in the run's folder, in seven ways. Each must fail the run (exit 1, or the code
# it already had), name the file, print none of its text, and leave no folder behind.
#   top      a YAML, a JSON and a List Secret in one file at the top of the folder
#   code3    the same, in a run that already ends with exit 3: it stays 3
#   sub      a JSON-only Secret in a sub-folder, in a file with no .yaml name
#   yamlonly a Secret the line matcher cannot see (the kind's value on the next line): only the
#            YAML reader finds it, so this one fails if the end check reads with the matcher alone
#   nul      a Secret in a file holding a NUL byte
#   noread   a Secret in a file the end check cannot read (mode 000); a root user reads every
#            file, so as root this one is declared, not run
#   signal   a Secret left by a run that a stop signal ends
l_fail=""
l_case() { # <name> <file, relative to the run's folder> <want exit> <body>
  make_case "L-$1" "$SAY"
  { declare -f docs_secret; printf '%s\n' "$4"; } >> "$WORK/L-$1/run.sh"
  run_case "L-$1"
  if [ "$RC" = "$3" ] && grep -q "FAIL: this run's temp folder held a Secret object" "$WORK/L-$1/out" \
     && grep -q -F -x -- "  $2" "$WORK/L-$1/out" && ! grep -q 'guard-test-fake-value' "$WORK/L-$1/out" && [ "$(left "L-$1")" = 0 ]; then :
  else l_fail="$l_fail $1(exit $RC, left behind $(left "L-$1"))"; fi
}
l_case top left-behind.yaml 1 "docs_secret $SK > \"\$RUN_TMP/left-behind.yaml\""
l_case code3 left-behind.yaml 3 "docs_secret $SK > \"\$RUN_TMP/left-behind.yaml\"; exit 3"
l_case sub sub/blob 1 "mkdir \"\$RUN_TMP/sub\"; printf '%s\n' '{\"apiVersion\":\"v1\",\"kind\":\"$SK\",\"metadata\":{\"name\":\"s\"}}' > \"\$RUN_TMP/sub/blob\""
l_case yamlonly yaml-only.yaml 1 'printf "%s\n" "apiVersion: v1" "kind:" "  Secret" "metadata:" "  name: s" > "$RUN_TMP/yaml-only.yaml"'
l_case nul nul.bin 1 "printf 'apiVersion: v1\nkind: $SK\nmetadata: {name: s}\n\0\n' > \"\$RUN_TMP/nul.bin\""
l_declared=""
if [ "$(id -u)" = 0 ]; then l_declared=" (noread declared, not run: root reads a mode-000 file)"
else l_case noread "locked.yaml (unreadable)" 1 "docs_secret $SK > \"\$RUN_TMP/locked.yaml\"; chmod 000 \"\$RUN_TMP/locked.yaml\""; fi
l_case signal left-behind.yaml 143 "docs_secret $SK > \"\$RUN_TMP/left-behind.yaml\"; kill -TERM \$\$; sleep 5"
if [ -z "$l_fail" ]; then ok "L a Secret left in the run's folder fails the run by name only and the folder still goes, in every form$l_declared"
else bad "L failed for:$l_fail"; fi

# M: the filter, through the guard's own lines. Fifteen Secret forms each come out empty with a
# count of 1, and the oracle reads each as a Secret going in (so a form here is a real one). Every
# kept document comes out byte for byte with a count of 0, and a mixed stream keeps exactly them.
mkdir -p "$WORK/M/forms"
mf() { local n="$1"; shift; printf '%s\n' "$@" > "$WORK/M/forms/$n.in"; }
# Every form's kind comes from $SK, so this file never spells a Secret kind line out.
mf plain 'apiVersion: v1' "kind: $SK" 'metadata:' '  name: f'
mf dquote 'apiVersion: v1' "kind: \"$SK\"" 'metadata:' '  name: f'
mf squote 'apiVersion: v1' "kind: '$SK'" 'metadata:' '  name: f'
mf comment 'apiVersion: v1' "kind: $SK # a comment" 'metadata:' '  name: f'
mf spaced 'apiVersion: v1' "kind : $SK" 'metadata:' '  name: f'
mf dkey 'apiVersion: v1' "\"kind\": $SK" 'metadata:' '  name: f'
mf skey 'apiVersion: v1' "'kind': $SK" 'metadata:' '  name: f'
mf tag 'apiVersion: v1' "kind: !!str $SK" 'metadata:' '  name: f'
mf flow "{apiVersion: v1, kind: $SK, metadata: {name: f}}"
mf flowsq "{'apiVersion': 'v1', 'kind': '$SK', 'metadata': {'name': 'f'}}"
mf json "{\"apiVersion\":\"v1\",\"kind\":\"$SK\",\"metadata\":{\"name\":\"f\"}}"
mf jsonpretty '{' '  "apiVersion": "v1",' "  \"kind\": \"$SK\"," '  "metadata": {"name": "f"}' '}'
mf secretlist 'apiVersion: v1' "kind: ${SK}List" 'items:' '- metadata:' '    name: f'
mf listflow 'apiVersion: v1' 'kind: List' 'items:' "- {apiVersion: v1, kind: $SK, metadata: {name: f}}"
printf 'apiVersion: v1\r\nkind: %s\r\nmetadata:\r\n  name: f\r\n' "$SK" > "$WORK/M/forms/crlf.in"
m_forms=$(ls "$WORK/M/forms" | sed 's/\.in$//' | tr '\n' ' ')
mkdir -p "$WORK/M/keep"
i=0; docs_keep | awk -v d="$WORK/M/keep" '/^---/ { i++ } { print > (d "/" i ".in") }'
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: no-final-newline' > "$WORK/M/keep/nonl.in"
make_case M "$SAY"
cat >> "$WORK/M/run.sh" <<MRUN
for f in "$WORK/M/forms/"*.in "$WORK/M/keep/"*.in; do
  : > "\$RUN_TMP/.secret-drops"
  drop_secrets < "\$f" > "\${f%.in}.out"
  cat "\$RUN_TMP/.secret-drops" > "\${f%.in}.count"
done
$(declare -f docs_keep docs_secret)
{ docs_keep; docs_secret $SK; docs_keep; } | drop_secrets > "\$SEEN/mixed"
{ docs_keep; docs_keep; } > "\$SEEN/want-mixed"
MRUN
run_case M
m_bad=""
for n in $m_forms; do
  f="$WORK/M/forms/$n"
  [ "$(oracle < "$f.in" | head -n 1)" = "docs 1 secrets 1" ] || m_bad="$m_bad $n(not a Secret to the oracle)"
  [ -f "$f.out" ] && [ ! -s "$f.out" ] && [ "$(cat "$f.count" 2>/dev/null)" = 1 ] || m_bad="$m_bad $n(kept, or count $(cat "$f.count" 2>/dev/null))"
done
for f in "$WORK/M/keep/"*.in; do
  n=$(basename "$f" .in); o="${f%.in}.out"
  if [ "$n" = nonl ]; then want=$(cat "$f"; echo x); got=$(cat "$o"; echo x); [ "$got" = "$(printf '%s\nx' "${want%x}")" ] || m_bad="$m_bad keep-$n(changed beyond the final newline)"
  else cmp -s "$f" "$o" || m_bad="$m_bad keep-$n(changed)"; fi
  [ "$(cat "${f%.in}.count" 2>/dev/null)" = 0 ] || m_bad="$m_bad keep-$n(count $(cat "${f%.in}.count" 2>/dev/null))"
done
cmp -s "$WORK/M/seen/mixed" "$WORK/M/seen/want-mixed" || m_bad="$m_bad mixed(changed)"
if [ "$RC" = 0 ] && [ -z "$m_bad" ]; then
  ok "M drop_secrets drops $(echo $m_forms | wc -w) Secret forms (count 1 each) and keeps every other document byte for byte (count 0)"
else bad "M exit $RC;$m_bad"; fi
rm -rf "$WORK/M/seen/"* "$WORK/M/forms" "$WORK/M/keep"

# N: written files that went through the filter end the run with exit 0, and the total is printed
make_case N "$SAY"
{ declare -f docs_keep docs_secret; echo "{ docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/render.yaml\""; } >> "$WORK/N/run.sh"
run_case N
if [ "$RC" = 0 ] && ! grep -q 'FAIL' "$WORK/N/out" && grep -q -x 'drop_secrets: 3 Secret document(s) dropped from 1 written render(s)' "$WORK/N/out" && [ "$(left N)" = 0 ]; then
  ok "N a run whose renders went through drop_secrets ends with exit 0 and prints its total (3 from 1)"
else bad "N exit $RC, left behind: $(left N), total line: $(grep '^drop_secrets:' "$WORK/N/out" || echo none)"; fi

# O: a Secret in a folder a guard removes with gone still fails the run, by name, when it ends
make_case O "$SAY"
{ declare -f docs_secret; echo 'd=$(mktemp -d); mkdir "$d/in"; docs_secret Secret > "$d/in/r.yaml"; gone "$d"; [ -e "$d" ] && echo yes > "$SEEN/still"'; } >> "$WORK/O/run.sh"
run_case O
if [ "$RC" = 1 ] && grep -q -E '^  tmp\.[A-Za-z0-9]+/in/r\.yaml$' "$WORK/O/out" && [ ! -e "$WORK/O/seen/still" ] && ! grep -q 'guard-test-fake-value' "$WORK/O/out" && [ "$(left O)" = 0 ]; then
  ok "O a Secret in a folder removed by gone fails the run by name, and gone removed the folder"
else bad "O exit $RC, still there: $([ -e "$WORK/O/seen/still" ] && echo yes || echo no), left behind: $(left O)"; fi

# P: with no YAML reader (every python on PATH fails), a run that wrote a file fails closed
make_case P "$SAY"
mkdir -p "$WORK/P/bin"; printf '#!/bin/sh\nexit 1\n' > "$WORK/P/bin/python3"; cp "$WORK/P/bin/python3" "$WORK/P/bin/python"; chmod +x "$WORK/P/bin/python3" "$WORK/P/bin/python"
echo 'docs_keep() { printf "%s\n" "kind: ConfigMap"; }; docs_keep | drop_secrets > "$RUN_TMP/plain.yaml"' >> "$WORK/P/run.sh"
PATH="$WORK/P/bin:$PATH" run_case P
if [ "$RC" = 1 ] && grep -q -F '(the YAML reader failed: nothing was read)' "$WORK/P/out" && [ "$(left P)" = 0 ]; then
  ok "P with no YAML reader the end check fails the run instead of passing it"
else bad "P exit $RC, left behind: $(left P)"; fi

# R: the chart's own Secrets. Rendered with every template that can emit a Secret turned on, held
# in a variable and piped, never written. The oracle (not the guard's matcher) counts the Secrets
# going in, per template; drop_secrets must leave none, count exactly that many, and keep every
# other document. Any template file whose text can emit a Secret kind must have rendered one, so
# a new Secret template that this case does not turn on fails it until it does.
CHART="${CHART:-$here/../../openddil-demo}"
R_FLAGS=(--set tierNode.enabled=true --set releasability.enabled=true --set releasability.keycloak.enabled=true
  --set releasability.oidc.enabled=true --set releasability.oidc.clientSecret=guard-test-fake-value --set electric.secure.enabled=true
  --set 'edges[0].id=edge-01' --set 'edges[0].region=region-east' --set 'edges[0].udpPort=62040'
  --set 'edges[0].publicOrigin=http://edge-01.example.test' --set 'edges[0].identity.replica=true')
r_tmpl=$(grep -l -E "kind[\"']?[[:space:]]*:[[:space:]]*(![^[:space:]]*[[:space:]]+)?[\"']?Secret[\"']?([[:space:]]|[,}#]|$)" "$CHART"/templates/* 2>/dev/null | xargs -n1 basename 2>/dev/null | sort)
make_case R "$SAY"
cat >> "$WORK/R/run.sh" <<RRUN
raw=\$(helm template t "$CHART" $(printf '%q ' "${R_FLAGS[@]}") 2>/dev/null) || { echo render-failed > "\$SEEN/status"; exit 0; }
printf '%s\n' "\$raw" | "$PY" -I "$WORK/oracle.py" > "\$SEEN/before"
: > "\$RUN_TMP/.secret-drops"
printf '%s\n' "\$raw" | drop_secrets | "$PY" -I "$WORK/oracle.py" > "\$SEEN/after"
cat "\$RUN_TMP/.secret-drops" > "\$SEEN/dropped"
RRUN
run_case R
r_bad=""
if [ -e "$WORK/R/seen/status" ] || [ ! -s "$WORK/R/seen/before" ]; then r_bad=" the render failed"
else
  read -r _ r_docs _ r_sec < "$WORK/R/seen/before"; read -r _ a_docs _ a_sec < "$WORK/R/seen/after"
  [ "$r_sec" -gt 0 ] || r_bad="$r_bad no Secret rendered (the case proves nothing)"
  [ "$a_sec" = 0 ] || r_bad="$r_bad $a_sec Secret(s) kept"
  [ "$a_docs" = $((r_docs - r_sec)) ] || r_bad="$r_bad $a_docs document(s) out of $r_docs, want $((r_docs - r_sec))"
  [ "$(cat "$WORK/R/seen/dropped")" = "$r_sec" ] || r_bad="$r_bad count $(cat "$WORK/R/seen/dropped"), want $r_sec"
  [ -n "$r_tmpl" ] || r_bad="$r_bad no template found that can emit a Secret"
  for t in $r_tmpl; do grep -q -x "from $t [0-9]*" "$WORK/R/seen/before" || r_bad="$r_bad $t(rendered no Secret)"; done
fi
if [ "$RC" = 0 ] && [ -z "$r_bad" ]; then
  ok "R the chart's $r_sec Secret(s), from $(echo $r_tmpl | wc -w) template file(s), all dropped and counted; the other $a_docs document(s) kept"
else bad "R exit $RC;$r_bad"; fi
rm -rf "$WORK/R/seen/"*

echo
[ "$fail" -eq 0 ] && echo "render guard temp folder: clean" || echo "render guard temp folder: FAILED"
exit "$fail"
