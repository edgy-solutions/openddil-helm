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
#   M  drop_secrets drops 31 Secret forms (among them quoted, spaced, tagged, commented, CRLF, flow,
#      JSON, a SecretList, a List item), each a Secret to this test's own YAML reader, counting one
#      each; it keeps 10 other documents byte for byte and counts none
#   N  a run whose files went through drop_secrets ends with exit 0 and prints its total
#   O  a Secret in a folder that a guard removes with `gone` still fails the run, by name
#   P  with no working YAML reader, a run that wrote a file fails instead of passing
#   R  every Secret the chart renders, with every Secret template turned on, is dropped and counted,
#      and every template whose text can emit a Secret kind rendered one
#   S  input that does not compose as YAML is read as text: an anchored and an escaped kind are
#      dropped and named by the end check, and one with no kind is kept byte for byte
#   T  a filter whose chunk decision keeps a Secret refuses before it prints a byte, and the run
#      fails
#   W  a hangup removes the folder, and the render that went through drop_secrets with it
#   X  a subshell that writes a render and exits early does not end the run: the render is still
#      there after it, the end check runs once, the run keeps the subshell's code, the folder goes
#   Y1 a `set -e` failure inside a function ends the run with its code; the end check runs once
#   Y2 an `exit` inside a command substitution does not end the run: as in X, the render is still
#      there after it, the end check runs once, the run keeps the substitution's code
#   Y3 a quit signal sent to the shell that runs the body does not end the run: that shell ignores
#      it, so the body goes on to its end and the end check runs once there
#   U1 to U9  the end check and the filter fail closed: no Python, no yaml module, a folder that
#      cannot be listed or removed, an unwritable removal record, a gone run folder, a Secret named
#      like a bookkeeping file, an unreadable drop count, and a folder that cannot be removed under
#      set -e (U9: the failed removal does not stop the end function)
#   U10 under set -e, a run that made no removal record still ends clean: the end function's read
#      of the missing record does not stop it, the total line prints and the folder goes
#   Z1 to Z18  the end check reads gzip and tar files: a gzipped Secret render (Z1), a Secret in the
#      second of two gzip members (Z2), a Secret in a tar.gz and in a gzip file inside a tar (Z3)
#      each fail the run by name; a gzip file cut short fails it as unreadable (Z4); a `git archive`
#      of the chart's templates passes only with the repository known, and is printed as declared,
#      left in the folder or removed with gone (Z5); with no repository it fails, naming each
#      template (Z6); in an archive that holds both, only the file that is not committed is named
#      (Z7); and a chart packaged by helm into the run's folder, as guard 18 does, is declared, left
#      in the folder or removed with gone (Z8: needs helm; a template changed and not committed
#      fails it, since its bytes are then no blob of the head commit's tree). In a scratch
#      repository, bytes only in an older commit, on another branch, staged or loose are named,
#      and only the file at its head is declared (Z9); of two files of one name in one tar, the
#      Secret render is named and the committed one declared (Z10). A Secret in the declared record
#      (Z11), the removal record (Z12) or the drop count (Z13) fails the run by name and is not
#      printed; a declared record that cannot be read fails it (Z14). A Secret render in each
#      of the fifteen formats the end check refuses (bzip2, xz, lzma, zstd, lz4, lzip, compress,
#      zlib, zip, 7z, rar, ar, cpio, cab, xar) fails it, named with the format, and one in a tar
#      file without the ustar mark is named (Z15). A run that declares an older commit with
#      declare_tree has that commit's files declared and the commit printed, and a ref that is no
#      commit is refused (Z16); a tree record holding a line that is no commit id fails the run
#      unprinted (Z17). What one file unpacks to is bounded at 64 MiB, all its layers together: a
#      gzip file past it, and a tar of two gzip files that pass it together, fail the run named
#      with the bound, the second of the two by its own name; so does a tar of 10 KiB whose sparse
#      file stands for 100 MiB, counted by its stated size before it is read, and so does a tar
#      whose one plain file is past the bound; a gzip file under the bound is read (Z18)
# After each of A to G, W, X and Y1 to Y3 the scratch folder the case ran in must hold nothing.
#
# GUARD=<file> runs the same checks on another copy of the guard (the red-check uses it).
# Exit 0 = every check ok. Exit 1 = a check failed, or the marker lines are not in the guard, or
# the end marker does not come after the begin marker.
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
# The lines are taken from the begin marker to the end marker. With the two swapped, that would be
# from the begin marker to the end of the guard, so the cases would run the guard's body: stop first.
lb=$(grep -n -x -F -- "$BEGIN_MARK" "$GUARD" | cut -d: -f1); le=$(grep -n -x -F -- "$END_MARK" "$GUARD" | cut -d: -f1)
if [ "$le" -le "$lb" ]; then
  echo "  FAIL the guard's temp-folder markers are in the wrong order: the end marker is at line $le, the begin marker at line $lb"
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
  { echo 'set -uo pipefail'; cat "${HEADFILE:-$WORK/head.sh}"; printf '%s\n' "$2"; } > "$WORK/$1/run.sh"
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
# The reader is scripts/tests/render_writes.py, shared with the sweep of the other render tests.
# K's own faults first: a reader that cannot fail proves nothing. Lines 1, 3, 5, 10 and 12 write a
# render raw (tee, &>, a held render printed, redirects); 2 and 6 go through the filter; 7 removes
# without gone; 9 is a shift (`1 << 30`, in Python the guard carries), not a heredoc, so 10 is read;
# 11 is a comment holding a heredoc opener, which must not hide 12. The last two fields are the
# number of lines read and whether a heredoc was still open at the end (0 or 1).
printf '%s\n' 'render --set a=1 | tee "$D/a.yaml"' 'render --set a=2 | drop_secrets | tee "$D/b.yaml" >/dev/null' \
  'render --set a=3 &> "$D/c.yaml"' 'out=$(render --set a=4)' "printf '%s\\n' \"\$out\" > \"\$D/d.yaml\"" \
  "printf '%s\\n' \"\$out\" | drop_secrets > \"\$D/e.yaml\"" 'rm -f "$D/a.yaml"' 'gone "$D/b.yaml"' \
  '    b = 1 << 30' 'render --set a=5 > "$D/f.yaml"' '# a note << word' 'render --set a=6 > "$D/g.yaml"' > "$WORK/k-plants.sh"
k_want="7 1,3,5,10,12 1 7 12 0"
k_self=$("$PY" -I "$here/render_writes.py" "$WORK/k-plants.sh" "$BEGIN_MARK" "$END_MARK")
# The same reader with its comment skip removed must read the plants differently (the comment opens
# a heredoc that hides line 12 to the end).
sed '/# comment-skip$/d' "$here/render_writes.py" > "$WORK/k-nocomment.py"
k_self_no=$("$PY" -I "$WORK/k-nocomment.py" "$WORK/k-plants.sh" "$BEGIN_MARK" "$END_MARK" 2>&1)
k_out=$("$PY" -I "$here/render_writes.py" "$GUARD" "$BEGIN_MARK" "$END_MARK")
read -r k_writes k_raw k_gones k_rms k_lines k_hd <<< "$k_out"
g_lines=$(wc -l < "$GUARD" | tr -d ' ')
if [ "$k_self" != "$k_want" ]; then
  bad "K its own plants read as '$k_self', want '$k_want' (7 writes, raw at 1, 3, 5, 10 and 12; 1 gone; rm at 7; 12 lines; no heredoc open)"
elif [ "$k_self_no" = "$k_want" ]; then
  bad "K a comment holding a heredoc opener changed nothing when the reader's comment skip was removed: that plant cannot fail"
elif [ "$k_writes" = 36 ] && [ "$k_raw" = - ] && [ "$k_gones" = 18 ] && [ "$k_rms" = - ] && [ "$k_lines" = "$g_lines" ] && [ "$k_hd" = 0 ]; then
  ok "K every render the guard writes goes through drop_secrets ($k_writes write(s)) and every removal through gone ($k_gones); it read all $k_lines line(s) with no heredoc open at the end; its own plants fail as they should"
else bad "K $k_writes render write(s) (want 36), not through drop_secrets at line(s): $k_raw; $k_gones removal(s) through gone (want 18), rm at line(s): $k_rms; read $k_lines of $g_lines line(s), heredoc open at the end: $k_hd (want 0)"; fi

# The oracle for M and R: a YAML parser in this test, not the guard's. It builds objects with its own
# loader and searches them, at any depth, for a mapping whose kind is the Secret word. It prints the
# number of documents, the number that are Secrets, and (without the `whole` argument) per source
# template the Secret count. Never a value. `whole` reads all of stdin as one stream; without it the
# text is cut at each `---` line first (the chart's renders have no other form).
cat > "$WORK/oracle.py" <<'OPY'
import collections, re, sys, yaml
text = sys.stdin.buffer.read().decode("utf-8", "replace")
WORDS = ("Sec" + "ret", "Sec" + "retList")
class Loader(yaml.SafeLoader):
    pass
def any_tag(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        return loader.construct_scalar(node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node, deep=True)
    return loader.construct_mapping(node, deep=True)
Loader.add_multi_constructor("!", any_tag)
def secret(o, seen):
    if id(o) in seen:
        return False
    seen.add(id(o))
    if isinstance(o, dict):
        if o.get("kind") in WORDS:
            return True
        return any(secret(v, seen) for v in o.values())
    if isinstance(o, list):
        return any(secret(v, seen) for v in o)
    return False
whole = len(sys.argv) > 1 and sys.argv[1] == "whole"
docs, secrets, by = 0, 0, collections.Counter()
for chunk in ([text] if whole else re.split(r"(?m)^---[^\n]*\n?", text)):
    for d in yaml.load_all(chunk, Loader=Loader):
        if d is None:
            continue
        docs += 1
        if secret(d, set()):
            secrets += 1
            m = re.search(r"(?m)^# Source: \S*/(\S+)", chunk)
            by[m.group(1) if m else "-"] += 1
print("docs", docs, "secrets", secrets)
for k in sorted(by):
    print("from", k, by[k])
OPY
oracle() { "$PY" -I "$WORK/oracle.py" "$@"; }

# Documents for L, M and N, made here and never kept: each Secret's one value is a fixed fake.
docs_keep() {
  printf '%s\n' '---' '# Source: t/cm.yaml' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: keep-cm' 'data:' '  note: "a value that says kind: Secret stays"'
  printf '%s\n' '---' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: keep-json-text' 'data:' "  policy: '{\"kind\":\"Secret\"}'"
  printf '%s\n' '---' 'apiVersion: v1' 'kind: List' 'items:' '- apiVersion: v1' '  kind: ConfigMap' '  metadata:' '    name: keep-list-item'
  printf '%s\n' '---' 'apiVersion: external-secrets.io/v1' 'kind: SecretStore' 'metadata:' '  name: keep-store'
  printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: keep-deploy' 'spec:' '  template:' '    spec:' '      volumes:' '      - name: x' '        secret:' '          secretName: keep-ref'
  printf '%s\n' '---' 'apiVersion: external-secrets.io/v1' 'kind: ExternalSecret' 'metadata:' '  name: keep-es'
  printf '%s\n' '---' 'apiVersion: example.test/v1' 'kind: Secrets' 'metadata:' '  name: keep-plural'
  printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: keep-keyref' 'spec:' '  template:' '    spec:' '      containers:' '      - name: c' '        env:' '        - name: P' '          valueFrom:' '            secretKeyRef:' '              name: keep-ref' '              key: k'
  printf '%s\n' '---' 'apiVersion: v1' 'kind: List' 'items:' '- apiVersion: v1' '  kind: ConfigMap' '  metadata:' '    name: keep-looks' '  data:' '    note: "kind: Secret"' '- apiVersion: v1' '  kind: ConfigMap' '  metadata:' '    name: keep-second'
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

# M: the filter, through the guard's own lines. Each Secret form is a two-document input, the form
# and then a ConfigMap. It must come out as exactly the ConfigMap, byte for byte, with a count of 1,
# and the oracle must read the input as two documents, one a Secret, and the output as one document
# that is not. Every kept document comes out byte for byte with a count of 0, and a mixed stream
# keeps exactly them.
mkdir -p "$WORK/M/forms"
printf '%s\n' '---' 'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: after-cm' > "$WORK/M/cm.txt"
mf() { local n="$1"; shift; printf '%s\n' "$@" > "$WORK/M/forms/$n.in"; }
# Every form's kind comes from $SK (or is escaped), so this file never spells a Secret kind line out.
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
mf itemsflow 'apiVersion: v1' 'kind: List' "items: [{apiVersion: v1, kind: $SK, metadata: {name: f}}]"
mf nextline 'apiVersion: v1' 'kind:' "  $SK" 'metadata:' '  name: f'
mf sepflow "--- {apiVersion: v1, kind: $SK, metadata: {name: f}}"
mf anchored 'apiVersion: v1' "kind: &a $SK" 'metadata:' '  name: f'
mf alias 'apiVersion: v1' 'metadata:' "  name: &a $SK" 'kind: *a'
mf indented '  apiVersion: v1' "  kind: $SK" '  metadata:' '    name: f'
mf toplist '- apiVersion: v1' '  kind: ConfigMap' '  metadata:' '    name: g' '- apiVersion: v1' "  kind: $SK" '  metadata:' '    name: f'
mf escx 'apiVersion: v1' 'kind: "Sec\x72et"' 'metadata:' '  name: f'
mf escu 'apiVersion: v1' 'kind: "Sec\u0072et"' 'metadata:' '  name: f'
mf blockscalar 'apiVersion: v1' 'kind: |-' "  $SK" 'metadata:' '  name: f'
mf explicit 'apiVersion: v1' '? kind' ": $SK" 'metadata:' '  name: f'
mf customtag 'apiVersion: v1' "kind: !foo $SK" 'metadata:' '  name: f'
mf dupkey 'apiVersion: v1' 'kind: ConfigMap' "kind: $SK" 'metadata:' '  name: f'
mf directive '%YAML 1.1' '---' 'apiVersion: v1' "kind: $SK" 'metadata:' '  name: f'
mf nested 'apiVersion: v1' 'kind: ConfigMap' 'wrapper:' '  inner:' "    kind: $SK"
printf 'apiVersion: v1\r\nkind: %s\r\nmetadata:\r\n  name: f\r\n' "$SK" > "$WORK/M/forms/crlf.in"
printf 'apiVersion: v1\rkind: %s\rmetadata:\r  name: f\r' "$SK" > "$WORK/M/forms/cronly.in"
m_forms=$(ls "$WORK/M/forms" | sed 's/\.in$//' | tr '\n' ' ')
for n in $m_forms; do cat "$WORK/M/cm.txt" >> "$WORK/M/forms/$n.in"; done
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
  [ "$(oracle whole < "$f.in" | head -n 1)" = "docs 2 secrets 1" ] || m_bad="$m_bad $n(not a Secret and a ConfigMap to the oracle)"
  [ -f "$f.out" ] && cmp -s "$f.out" "$WORK/M/cm.txt" && [ "$(cat "$f.count" 2>/dev/null)" = 1 ] || m_bad="$m_bad $n(kept, or count $(cat "$f.count" 2>/dev/null))"
  [ "$(oracle whole < "$f.out" | head -n 1)" = "docs 1 secrets 0" ] || m_bad="$m_bad $n(a Secret in the output)"
done
for f in "$WORK/M/keep/"*.in; do
  n=$(basename "$f" .in); o="${f%.in}.out"
  if [ "$n" = nonl ]; then want=$(cat "$f"; echo x); got=$(cat "$o"; echo x); [ "$got" = "$(printf '%s\nx' "${want%x}")" ] || m_bad="$m_bad keep-$n(changed beyond the final newline)"
  else cmp -s "$f" "$o" || m_bad="$m_bad keep-$n(changed)"; fi
  [ "$(cat "${f%.in}.count" 2>/dev/null)" = 0 ] || m_bad="$m_bad keep-$n(count $(cat "${f%.in}.count" 2>/dev/null))"
done
cmp -s "$WORK/M/seen/mixed" "$WORK/M/seen/want-mixed" || m_bad="$m_bad mixed(changed)"
if [ "$RC" = 0 ] && [ -z "$m_bad" ]; then
  ok "M drop_secrets drops $(echo $m_forms | wc -w) Secret forms (count 1 each, the ConfigMap after each kept byte for byte) and keeps $(ls "$WORK/M/keep/"*.in | wc -l | tr -d ' ') other documents byte for byte (count 0)"
else bad "M exit $RC;$m_bad"; fi
rm -rf "$WORK/M/seen/"* "$WORK/M/forms" "$WORK/M/keep"

# N: written files that went through the filter end the run with exit 0, and the total is printed
make_case N "$SAY"
{ declare -f docs_keep docs_secret; echo "{ docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/render.yaml\""; } >> "$WORK/N/run.sh"
run_case N
if [ "$RC" = 0 ] && ! grep -q 'FAIL' "$WORK/N/out" && grep -q -x 'drop_secrets: 3 Secret document(s) dropped from 1 written render(s)' "$WORK/N/out" && [ "$(left N)" = 0 ]; then
  ok "N a run whose renders went through drop_secrets ends with exit 0 and prints its total (3 from 1)"
else bad "N exit $RC, left behind: $(left N), total line: $(grep '^drop_secrets:' "$WORK/N/out" || echo none)"; fi

# W: a hangup while the body waits, after a render went through drop_secrets. The render is in the
# run's folder while the body waits; after the hangup the end check has counted it, and the folder
# and the render in it are gone.
make_case W "$SAY"
{ declare -f docs_keep docs_secret; printf '%s\n' "{ docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/render.yaml\"" \
  'echo "$RUN_TMP/render.yaml" > "$SEEN/render"; echo ready > "$SEEN/ready"' 'sleep 20' 'echo reached > "$SEEN/reached"'; } >> "$WORK/W/run.sh"
TMPDIR="$WORK/W/scratch" SEEN="$WORK/W/seen" PY="$PY" bash "$WORK/W/run.sh" > "$WORK/W/out" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -e "$WORK/W/seen/ready" ] && break; sleep 0.1; done
u_during=none; [ -s "$(cat "$WORK/W/seen/render" 2>/dev/null)" ] && u_during=held
kill -HUP "$pid" 2>/dev/null
wait "$pid" 2>/dev/null; RC=$?
if [ "$u_during" = held ] && [ "$RC" = 129 ] && [ ! -e "$WORK/W/seen/reached" ] && [ "$(left W)" = 0 ] \
   && grep -q -x 'drop_secrets: 3 Secret document(s) dropped from 1 written render(s)' "$WORK/W/out" && ! grep -q 'FAIL' "$WORK/W/out"; then
  ok "W a hangup removes the folder and the render in it, after the end check counted it (3 from 1, exit 129)"
else bad "W exit $RC, the render while it waited: $u_during, left behind: $(left W), total line: $(grep '^drop_secrets:' "$WORK/W/out" || echo none)"; fi

# X: a subshell that writes a render through drop_secrets and then exits early. Its exit is not the
# run's end: the render is still in the folder after it, the end check runs once, when the run
# ends, the run keeps the subshell's exit 4, and the folder and the render go.
make_case X "$SAY"
{ declare -f docs_keep docs_secret; printf '%s\n' \
  "( { docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/sub.yaml\"; exit 4; echo reached > \"\$SEEN/reached\" )" \
  'rc=$?' '[ -s "$RUN_TMP/sub.yaml" ] && echo held > "$SEEN/after"' 'exit "$rc"'; } >> "$WORK/X/run.sh"
run_case X
v_ends=$(grep -c '^drop_secrets:' "$WORK/X/out")
v_after=$(cat "$WORK/X/seen/after" 2>/dev/null || echo none)
if [ "$RC" = 4 ] && [ "$v_after" = held ] && [ ! -e "$WORK/X/seen/reached" ] && [ "$v_ends" = 1 ] \
   && grep -q -x 'drop_secrets: 3 Secret document(s) dropped from 1 written render(s)' "$WORK/X/out" && ! grep -q 'FAIL' "$WORK/X/out" && [ "$(left X)" = 0 ]; then
  ok "X a subshell's early exit is not the run's end: its render is there after it, the end check runs once (3 from 1), the run keeps exit 4, and the folder goes"
else bad "X exit $RC, the render after the subshell: $v_after, end checks run: $v_ends, left behind: $(left X)"; fi

# Y: three more ways a run can end, or seem to. Each writes a render through drop_secrets first, so
# the end check has one file to count. y_ended <case> <want exit> <what>: the run ended with that
# code, nothing past the end was reached, the end check ran once and counted the render, and the
# folder is gone.
y_ended() {
  local n e
  n=$(grep -c '^drop_secrets:' "$WORK/$1/out")
  if [ "$RC" = "$2" ] && [ ! -e "$WORK/$1/seen/reached" ] && [ "$n" = 1 ] \
     && grep -q -x 'drop_secrets: 3 Secret document(s) dropped from 1 written render(s)' "$WORK/$1/out" \
     && ! grep -q 'FAIL' "$WORK/$1/out" && [ "$(left "$1")" = 0 ]; then
    ok "$1 $3"
  else
    e=$(cat "$WORK/$1/seen/after" 2>/dev/null || echo none)
    bad "$1 exit $RC (want $2), after: $e, end checks run: $n, left behind: $(left "$1")"
  fi
}
y_render="{ docs_keep; docs_secret $SK; } | drop_secrets > \"\$RUN_TMP/y.yaml\""

# Y1: set -e, and a command inside a function fails. The run ends there with that command's code.
make_case Y1 "$SAY"
{ declare -f docs_keep docs_secret; printf '%s\n' 'set -e' "$y_render" \
  'step() { false; echo reached > "$SEEN/reached"; }' 'step' 'echo reached > "$SEEN/reached"'; } >> "$WORK/Y1/run.sh"
run_case Y1
y_ended Y1 1 "a set -e failure inside a function ends the run with exit 1, after one end check (3 from 1), and the folder goes"

# Y2: exit inside a command substitution. Like X, the substitution's exit is not the run's.
make_case Y2 "$SAY"
{ declare -f docs_keep docs_secret; printf '%s\n' "$y_render" \
  'v=$(echo inner; exit 5; echo reached > "$SEEN/reached")' 'rc=$?' \
  '[ "$v" = inner ] && [ -s "$RUN_TMP/y.yaml" ] && echo held > "$SEEN/after"' \
  '[ "$(cat "$SEEN/after" 2>/dev/null)" = held ] || exit 9' 'exit "$rc"'; } >> "$WORK/Y2/run.sh"
run_case Y2
y_ended Y2 5 "an exit inside a command substitution is not the run's end: the render is there after it, one end check (3 from 1), exit 5, and the folder goes"

# Y3: a quit signal sent to the shell that runs the body, while the body waits. That shell ignores
# it, so it ends nothing: the body goes on and exits 6 at its own end, where the end check runs
# once. A forked subshell does not ignore it: it puts back the disposition the shell started with,
# and dies on it (exit 131), so the signal goes to the shell itself, not to a subshell. A job
# started with & ignores the signal before bash sees it, which would pass the case whatever bash
# did, so the run is started through a launcher that puts the signal back to its default, and the
# body records what a child of it inherits (bash hands its children the disposition it started
# with). Signal 3's bit in SigIgn set means the launcher did not work, and the case is not run.
make_case Y3 "$SAY"
{ declare -f docs_keep docs_secret; printf '%s\n' "$y_render" \
  'grep "^SigIgn:" /proc/self/status > "$SEEN/ign" 2>/dev/null || true' \
  'echo ready > "$SEEN/ready"' 'sleep 2' 'echo held > "$SEEN/after"' 'exit 6'; } >> "$WORK/Y3/run.sh"
TMPDIR="$WORK/Y3/scratch" SEEN="$WORK/Y3/seen" PY="$PY" "$PY" -c \
  'import os, signal, sys; signal.signal(signal.SIGQUIT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
  bash "$WORK/Y3/run.sh" > "$WORK/Y3/out" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -e "$WORK/Y3/seen/ready" ] && break; sleep 0.1; done
y_ign=$(sed -n 's/^SigIgn:[[:space:]]*//p' "$WORK/Y3/seen/ign" 2>/dev/null)
kill -QUIT "$pid" 2>/dev/null
wait "$pid" 2>/dev/null; RC=$?
if [ -z "$y_ign" ]; then
  bad "Y3 not run: the body could not read its child's signal mask (no /proc?), so the quit signal's start state is unknown (exit $RC)"
elif [ $(( 0x$y_ign & 4 )) != 0 ]; then
  bad "Y3 not run: the quit signal was still ignored when the run started (SigIgn $y_ign), so the case would pass whatever bash did (exit $RC)"
elif [ "$(cat "$WORK/Y3/seen/after" 2>/dev/null)" = held ]; then
  y_ended Y3 6 "a quit signal does not end the run: the body reaches its end, exits 6, the end check runs once there (3 from 1), and the folder goes"
else bad "Y3 the body did not reach its end after a quit signal (exit $RC, left behind: $(left Y3))"; fi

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

# S: input that does not compose as YAML (a tab where YAML forbids one) cannot be walked, so it is
# read as text. An anchored kind and an escaped kind are dropped (count 1, the ConfigMap after each
# kept), and the end check names a file holding either. One with no kind is kept byte for byte and
# the end check does not name it. Each input is first shown not to compose, by the test's own loader.
mkdir -p "$WORK/S/in"
tab=$(printf '\t')
printf '%s\n' 'apiVersion: v1' "${tab}bad: x" "kind: &a $SK" 'metadata:' '  name: f' > "$WORK/S/in/anchored.in"
printf '%s\n' 'apiVersion: v1' "${tab}bad: x" '"\x6bind": "Sec\x72et"' 'metadata:' '  name: f' > "$WORK/S/in/escaped.in"
printf '%s\n' 'apiVersion: v1' "${tab}bad: x" 'kind: ConfigMap' 'metadata:' '  name: f' > "$WORK/S/in/nokind.in"
s_bad=""
for n in anchored escaped nokind; do
  oracle whole < "$WORK/S/in/$n.in" > /dev/null 2>&1 && s_bad="$s_bad $n(composes: not a text-test input)"
  [ "$n" = nokind ] || cat "$WORK/M/cm.txt" >> "$WORK/S/in/$n.in"
done
make_case S "$SAY"
cat >> "$WORK/S/run.sh" <<SRUN
for f in "$WORK/S/in/"*.in; do
  : > "\$RUN_TMP/.secret-drops"
  drop_secrets < "\$f" > "\${f%.in}.out"
  cat "\$RUN_TMP/.secret-drops" > "\${f%.in}.count"
  cp "\$f" "\$RUN_TMP/\$(basename "\$f" .in).yaml"
done
secret_left "\$RUN_TMP" > "\$SEEN/found"
rm -f "\$RUN_TMP/"*.yaml
SRUN
run_case S
for n in anchored escaped; do
  cmp -s "$WORK/S/in/$n.out" "$WORK/M/cm.txt" && [ "$(cat "$WORK/S/in/$n.count")" = 1 ] || s_bad="$s_bad $n(kept, or count $(cat "$WORK/S/in/$n.count" 2>/dev/null))"
  grep -q -x -F -- "$n.yaml" "$WORK/S/seen/found" || s_bad="$s_bad $n(not named by the end check)"
done
cmp -s "$WORK/S/in/nokind.in" "$WORK/S/in/nokind.out" && [ "$(cat "$WORK/S/in/nokind.count")" = 0 ] || s_bad="$s_bad nokind(changed, or count $(cat "$WORK/S/in/nokind.count" 2>/dev/null))"
grep -q 'nokind' "$WORK/S/seen/found" && s_bad="$s_bad nokind(named by the end check)"
if [ "$RC" = 0 ] && [ -z "$s_bad" ]; then
  ok "S input that does not compose is read as text: an anchored and an escaped kind are dropped and named, one with no kind is kept byte for byte"
else bad "S exit $RC;$s_bad"; fi

# T: the filter reads its own output before it prints a byte. On a copy of the header whose chunk
# decision always keeps, a Secret input prints nothing, the pipe's filter status is 1, the record
# says the filter refused, and the run fails.
sed 's/^\( *\)drop = .*# the chunk decision$/\1drop = False  # the chunk decision/' "$WORK/head.sh" > "$WORK/head-keepall.sh"
if cmp -s "$WORK/head.sh" "$WORK/head-keepall.sh"; then
  bad "T the chunk decision line was not found in the guard: the plant has no target"
else
  HEADFILE="$WORK/head-keepall.sh" make_case T "$SAY"
  { declare -f docs_secret; cat <<'TRUN'
docs_secret Secret | drop_secrets > "$RUN_TMP/o.yaml"
echo "${PIPESTATUS[1]}" > "$SEEN/st"
wc -c < "$RUN_TMP/o.yaml" | tr -d ' ' > "$SEEN/size"
TRUN
  } >> "$WORK/T/run.sh"
  run_case T
  if [ "$RC" = 1 ] && [ "$(cat "$WORK/T/seen/st" 2>/dev/null)" = 1 ] && [ "$(cat "$WORK/T/seen/size" 2>/dev/null)" = 0 ] \
     && grep -q 'drop_secrets refused: a Secret was still in the filtered text' "$WORK/T/out" && ! grep -q 'guard-test-fake-value' "$WORK/T/out" && [ "$(left T)" = 0 ]; then
    ok "T a filter that keeps a Secret refuses before printing: nothing written, the record names the refusal, the run fails"
  else bad "T exit $RC, filter status $(cat "$WORK/T/seen/st" 2>/dev/null), bytes written $(cat "$WORK/T/seen/size" 2>/dev/null), left behind: $(left T)"; fi
fi

# U1 to U9: the end check and the filter fail closed. Each case must end with exit 1 and name why.
u_check() { # <case> <grep -F text that the run must print> [<more>...]
  local c="$1" t; shift
  [ "$RC" = 1 ] || return 1
  for t in "$@"; do grep -q -F -- "$t" "$WORK/$c/out" || return 1; done
  ! grep -q 'guard-test-fake-value' "$WORK/$c/out"
}
# U1: no Python. The filter prints nothing and returns 1 after reading all of its input (a large
# producer ends with status 0), and the run names the refusal.
make_case U1 "$SAY"
{ declare -f docs_secret; cat <<'URUN'
_SECRET_PY=
{ docs_secret Secret; head -c 300000 /dev/zero | tr '\0' a; echo; } | drop_secrets > "$RUN_TMP/o.yaml"
echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}" > "$SEEN/st"
wc -c < "$RUN_TMP/o.yaml" | tr -d ' ' > "$SEEN/size"
URUN
} >> "$WORK/U1/run.sh"
run_case U1
if u_check U1 'drop_secrets refused: no Python' && [ "$(cat "$WORK/U1/seen/st" 2>/dev/null)" = "0 1" ] && [ "$(cat "$WORK/U1/seen/size" 2>/dev/null)" = 0 ] && [ "$(left U1)" = 0 ]; then
  ok "U1 with no Python the filter prints nothing, returns 1, reads all its input, and the run fails naming it"
else bad "U1 exit $RC, statuses '$(cat "$WORK/U1/seen/st" 2>/dev/null)', bytes written $(cat "$WORK/U1/seen/size" 2>/dev/null)"; fi

# U2: a Python with no yaml module (a stand-in that runs the real one with yaml made unimportable).
# Both the filter and the end check fail the run.
make_case U2 "$SAY"
mkdir -p "$WORK/U2/bin"
{ printf '%s\n' '#!/bin/sh' 'prog=$3; shift 3'
  printf 'exec "%s" -I -c %s "$prog" "$@"\n' "$PY" "'import sys; sys.modules[\"yaml\"] = None; prog = sys.argv.pop(1); exec(prog)'"; } > "$WORK/U2/bin/python3"
chmod +x "$WORK/U2/bin/python3"; cp "$WORK/U2/bin/python3" "$WORK/U2/bin/python"
u2_proof=ok
"$WORK/U2/bin/python3" -I -c 'import sys' > /dev/null 2>&1 || u2_proof="the stand-in cannot run Python at all"
"$WORK/U2/bin/python3" -I -c 'import yaml' > /dev/null 2>&1 && u2_proof="the stand-in can still import yaml"
{ declare -f docs_keep; cat <<'URUN'
docs_keep | drop_secrets > "$RUN_TMP/o.yaml"
echo "${PIPESTATUS[1]}" > "$SEEN/st"
URUN
} >> "$WORK/U2/run.sh"
PATH="$WORK/U2/bin:$PATH" run_case U2
if [ "$u2_proof" = ok ] && u_check U2 'drop_secrets refused: no yaml module' '(the YAML reader has no yaml module: nothing was read)' && [ "$(cat "$WORK/U2/seen/st" 2>/dev/null)" = 1 ] && [ "$(left U2)" = 0 ]; then
  ok "U2 with no yaml module the filter refuses and the end check fails the run (the stand-in cannot import yaml)"
else bad "U2 exit $RC, $u2_proof, filter status $(cat "$WORK/U2/seen/st" 2>/dev/null)"; fi

# U3: a folder in the run's folder that cannot be listed. A root user lists every folder.
if [ "$(id -u)" = 0 ]; then ok "U3 not run: root lists a mode-000 folder"
else
  make_case U3 "$SAY"'
mkdir "$RUN_TMP/locked"; chmod 000 "$RUN_TMP/locked"'
  run_case U3
  chmod -R u+rwx "$WORK/U3/scratch" 2>/dev/null
  if u_check U3 '(could not be listed)'; then ok "U3 a folder that cannot be listed fails the run, saying so"
  else bad "U3 exit $RC, no '(could not be listed)' line"; fi
fi

# U4: the removal record cannot be written (a folder where the file belongs). gone removes nothing and
# returns 1, and the end check reads the kept Secret in place and names it.
make_case U4 "$SAY"
{ declare -f docs_secret; cat <<'URUN'
mkdir "$RUN_TMP/.secret-left"
d=$(mktemp -d); docs_secret Secret > "$d/r.yaml"
gone "$d"; echo $? > "$SEEN/gonerc"
[ -e "$d/r.yaml" ] && echo kept > "$SEEN/kept"
URUN
} >> "$WORK/U4/run.sh"
run_case U4
if u_check U4 'gone: the removal record cannot be written; nothing was removed' '(a removal record could not be written)' && grep -q -E '^  tmp\.[A-Za-z0-9]+/r\.yaml$' "$WORK/U4/out" \
   && [ "$(cat "$WORK/U4/seen/gonerc" 2>/dev/null)" = 1 ] && [ -e "$WORK/U4/seen/kept" ] && [ "$(left U4)" = 0 ]; then
  ok "U4 an unwritable removal record: gone removes nothing and returns 1, the end check names the Secret it kept"
else bad "U4 exit $RC, gone returned '$(cat "$WORK/U4/seen/gonerc" 2>/dev/null)', kept: $([ -e "$WORK/U4/seen/kept" ] && echo yes || echo no)"; fi

# U5: the run's folder is gone at the end
make_case U5 "$SAY"'
rm -rf "$RUN_TMP"'
run_case U5
if u_check U5 "the run's folder is gone"; then ok "U5 a run folder that is gone at the end fails the run"
else bad "U5 exit $RC, no 'the run's folder is gone' line"; fi

# U6: a file named like a bookkeeping file, deeper down, is read
make_case U6 "$SAY"
{ declare -f docs_secret; cat <<'URUN'
mkdir "$RUN_TMP/sub"; docs_secret Secret > "$RUN_TMP/sub/.secret-left"
URUN
} >> "$WORK/U6/run.sh"
run_case U6
if u_check U6 && grep -q -F -x -- '  sub/.secret-left' "$WORK/U6/out" && [ "$(left U6)" = 0 ]; then
  ok "U6 a Secret in a file named like a bookkeeping file, in a sub-folder, is named and fails the run"
else bad "U6 exit $RC, left behind: $(left U6)"; fi

# U7: the drop count cannot be read
make_case U7 "$SAY"'
printf "%s\n" abc > "$RUN_TMP/.secret-drops"'
run_case U7
if u_check U7 '(the drop count could not be read)' && [ "$(left U7)" = 0 ]; then ok "U7 an unreadable drop count fails the run"
else bad "U7 exit $RC, left behind: $(left U7)"; fi

# U8: the run's folder cannot be removed (a folder inside it with no write permission). Root removes it.
if [ "$(id -u)" = 0 ]; then ok "U8 not run: root removes a folder with no write permission"
else
  make_case U8 "$SAY"'
mkdir "$RUN_TMP/ro"; echo x > "$RUN_TMP/ro/f"; chmod 500 "$RUN_TMP/ro"'
  run_case U8
  chmod -R u+rwx "$WORK/U8/scratch" 2>/dev/null
  if u_check U8 "FAIL: this run's temp folder could not be removed"; then ok "U8 a folder that cannot be removed fails the run, saying so"
  else bad "U8 exit $RC, no 'could not be removed' line"; fi
fi
# U9: as U8, under set -e. The failed removal must not stop the end function: the total line and
# the removal failure still print, and the run fails with 1.
if [ "$(id -u)" = 0 ]; then ok "U9 not run: root removes a folder with no write permission"
else
  make_case U9 "$SAY"'
set -e
mkdir "$RUN_TMP/ro"; echo x > "$RUN_TMP/ro/f"; chmod 500 "$RUN_TMP/ro"'
  run_case U9
  chmod -R u+rwx "$WORK/U9/scratch" 2>/dev/null
  if u_check U9 "FAIL: this run's temp folder could not be removed" "drop_secrets: 0 Secret document(s) dropped from 0 written render(s)"
  then ok "U9 under set -e, a folder that cannot be removed still fails the run, saying so, after the total line"
  else bad "U9 exit $RC, under set -e: no 'could not be removed' line or no total line"; fi
fi
# U10: under set -e, with no removal record in the run's folder (no `gone` ran). The end function
# reads the record that is not there; that read must not stop it under set -e and pipefail: the
# run ends with 0, prints the total line, and its folder is removed.
make_case U10 "$SAY"'
set -e
rm -f "$RUN_TMP/.secret-left"
[ -e "$RUN_TMP/.secret-left" ] || echo missing > "$SEEN/record"'
run_case U10
if [ "$RC" = 0 ] && [ "$(cat "$WORK/U10/seen/record" 2>/dev/null)" = missing ] \
   && grep -q -F -x -- 'drop_secrets: 0 Secret document(s) dropped from 0 written render(s)' "$WORK/U10/out" \
   && [ "$(left U10)" = 0 ]; then
  ok "U10 under set -e, a run with no removal record ends with 0, prints its total and removes its folder"
else bad "U10 exit $RC, under set -e with no removal record: record $(cat "$WORK/U10/seen/record" 2>/dev/null || echo present), total line $(grep -c -F 'drop_secrets: ' "$WORK/U10/out"), left behind: $(left U10)"; fi

# Z1 to Z18: gzip, tar and other files. Each Secret is built from $SK by docs_secret and packed in the case's run.
z_repo=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null || true)
z_q=$(printf '%q' "$z_repo")
z_case() { # <case> <body>: a run of the guard's lines, then the body, with docs_secret defined
  make_case "$1" "$SAY"
  { declare -f docs_secret docs_keep; printf '%s\n' "$2"; } >> "$WORK/$1/run.sh"
  run_case "$1"
}
z_fail=""
z_named() { # <case> <name the end check must print>...: exit 1, every name printed, no value, folder gone
  local c="$1" n; shift
  [ "$RC" = 1 ] && grep -q "FAIL: this run's temp folder held a Secret object" "$WORK/$c/out" || { z_fail="$z_fail $c(exit $RC)"; return; }
  for n in "$@"; do grep -q -F -x -- "  $n" "$WORK/$c/out" || { z_fail="$z_fail $c(not named: $n)"; return; }; done
  ! grep -q 'guard-test-fake-value' "$WORK/$c/out" && [ "$(left "$c")" = 0 ] || z_fail="$z_fail $c(a value printed, or left behind $(left "$c"))"
}
z_case Z1 "docs_secret $SK | gzip > \"\$RUN_TMP/r.yaml.gz\""
z_named Z1 r.yaml.gz
z_case Z2 "{ docs_keep | gzip; docs_secret $SK | gzip; } > \"\$RUN_TMP/two.gz\""
z_named Z2 two.gz
z_case Z3 "mkdir -p \"\$RUN_TMP/d/sub\"; docs_secret $SK > \"\$RUN_TMP/d/sub/s.yaml\"; docs_keep > \"\$RUN_TMP/d/keep.yaml\"
tar -czf \"\$RUN_TMP/a.tgz\" -C \"\$RUN_TMP/d\" sub keep.yaml
docs_secret $SK | gzip > \"\$RUN_TMP/d/inner.yaml.gz\"; tar -cf \"\$RUN_TMP/n.tar\" -C \"\$RUN_TMP/d\" inner.yaml.gz keep.yaml
rm -r \"\$RUN_TMP/d\""
z_named Z3 "a.tgz :: sub/s.yaml" "n.tar :: inner.yaml.gz"
grep -q -F 'keep.yaml' "$WORK/Z3/out" && z_fail="$z_fail Z3(keep.yaml named)"
z_case Z4 "docs_secret $SK | gzip | head -c 30 > \"\$RUN_TMP/cut.gz\""
[ "$RC" = 1 ] && grep -q -F -x -- '  cut.gz (unreadable)' "$WORK/Z4/out" && [ "$(left Z4)" = 0 ] || z_fail="$z_fail Z4(exit $RC)"
z_note=""
z_skip() { # <cases> <why>: a note on the Z line, or, in CI (CI=true), where git, the repository and
           # helm are set up, a failure: a case that cannot run there is not a pass. The failure is
           # written [cases not run in CI: why], with no case name followed by `(`: the red-check
           # reads ` Zn(` as case n having run and failed, and a case that did not run has not
  if [ "${CI:-}" = true ]; then z_fail="$z_fail [$1 not run in CI: $2]"; else z_note="$z_note ($1 not run: $2)"; fi
}
if [ -z "$z_repo" ] || ! git -C "$z_repo" cat-file -e HEAD:openddil-demo/templates 2>/dev/null; then
  z_skip "Z5 to Z8" "no repository with the chart's templates at HEAD"
else
  z_ntpl=$(git -C "$z_repo" archive --format=tar HEAD openddil-demo/templates | "$PY" -I -c 'import io, re, sys, tarfile
t = tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()))
pat = re.compile(r"kind:[ \t]*[\x22\x27]?" + sys.argv[1] + r"(List)?[\x22\x27]?([^A-Za-z0-9_]|$)", re.M)
print(sum(1 for m in t if m.isfile() and pat.search(t.extractfile(m).read().decode("utf-8", "replace"))))' "$SK")
  z_case Z5 "_SECRET_REPO=$z_q
git -C \"\$_SECRET_REPO\" archive --format=tar.gz HEAD openddil-demo/templates > \"\$RUN_TMP/base.tgz\"
git -C \"\$_SECRET_REPO\" archive --format=tar.gz HEAD openddil-demo/templates > \"\$RUN_TMP/gone.tgz\"
gone \"\$RUN_TMP/gone.tgz\""
  { [ "$RC" = 0 ] && [ "${z_ntpl:-0}" -gt 0 ] \
    && grep -q -F -x -- "drop_secrets: declared, not a render: base.tgz: $z_ntpl file(s) in it name the kind and are committed files of this repository" "$WORK/Z5/out" \
    && grep -q -F -x -- "drop_secrets: declared, not a render: gone.tgz: $z_ntpl file(s) in it name the kind and are committed files of this repository" "$WORK/Z5/out" \
    && ! grep -q FAIL "$WORK/Z5/out" && [ "$(left Z5)" = 0 ]; } || z_fail="$z_fail Z5(exit $RC, $z_ntpl template(s) that name the kind)"
  z_case Z6 "_SECRET_REPO=
git -C $z_q archive --format=tar.gz HEAD openddil-demo/templates > \"\$RUN_TMP/base.tgz\""
  z_named Z6 "base.tgz :: openddil-demo/templates/tier-node.yaml"
  [ "$(grep -c '^  base\.tgz :: openddil-demo/templates/' "$WORK/Z6/out")" = "$z_ntpl" ] || z_fail="$z_fail Z6(not each of the $z_ntpl named)"
  z_case Z7 "_SECRET_REPO=$z_q
mkdir \"\$RUN_TMP/d\"; docs_secret $SK > \"\$RUN_TMP/d/s.yaml\"
tar -czf \"\$RUN_TMP/mix.tgz\" -C \"\$_SECRET_REPO\" openddil-demo/templates/tier-node.yaml -C \"\$RUN_TMP/d\" s.yaml
rm -r \"\$RUN_TMP/d\""
  z_named Z7 "mix.tgz :: s.yaml"
  { grep -q -F -x -- "drop_secrets: declared, not a render: mix.tgz: 1 file(s) in it name the kind and are committed files of this repository" "$WORK/Z7/out" \
    && ! grep -q -F 'mix.tgz :: openddil-demo' "$WORK/Z7/out"; } || z_fail="$z_fail Z7(the committed template named, or not declared)"
  if command -v helm >/dev/null 2>&1; then
    z_chart=$(printf '%q' "$here/../../openddil-demo")
    z_case Z8 "_SECRET_REPO=$z_q
helm package $z_chart --version 0.0.1 -d \"\$RUN_TMP/pkg\" > /dev/null || exit 9
helm package $z_chart --version 0.0.2 -d \"\$RUN_TMP/pkg\" > /dev/null || exit 9
gone \"\$RUN_TMP/pkg/openddil-demo-0.0.2.tgz\""
    { [ "$RC" = 0 ] \
      && grep -q -F -x -- "drop_secrets: declared, not a render: pkg/openddil-demo-0.0.1.tgz: $z_ntpl file(s) in it name the kind and are committed files of this repository" "$WORK/Z8/out" \
      && grep -q -F -x -- "drop_secrets: declared, not a render: pkg/openddil-demo-0.0.2.tgz: $z_ntpl file(s) in it name the kind and are committed files of this repository" "$WORK/Z8/out" \
      && [ "$(left Z8)" = 0 ]; } || z_fail="$z_fail Z8(exit $RC: a packaged chart was not declared)"
  else z_skip Z8 "no helm"; fi
fi
# Z9 and Z10: which bytes are a committed file. A scratch repository outside the run's folder holds
# c.yaml at its head; o.yaml only in an older commit, s.yaml only on another branch, st.yaml only
# staged and u.yaml only as a loose object. Each names the kind, and each differs by a last line.
z_r="$WORK/zrepo"
z_g() { git -C "$z_r" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
z_mk() { { docs_secret "$SK"; echo "# $2"; } > "$1/$2.yaml"; }  # <folder> <n>: the file n.yaml
if command -v git > /dev/null 2>&1 && git init -q "$z_r" 2>/dev/null \
  && z_mk "$z_r" c && z_mk "$z_r" o && z_g add c.yaml o.yaml && z_g commit -q -m one \
  && z_g rm -q o.yaml && z_g commit -q -m two \
  && z_g checkout -q -b other && z_mk "$z_r" s && z_g add s.yaml && z_g commit -q -m three && z_g checkout -q - \
  && z_mk "$z_r" st && z_g add st.yaml && z_mk "$z_r" u && z_g hash-object -w u.yaml > /dev/null && rm "$z_r/u.yaml" \
  && [ "$(z_g ls-tree --name-only HEAD)" = c.yaml ]; then
  z_rq=$(printf '%q' "$z_r")
  z_case Z9 "_SECRET_REPO=$z_rq
SK=$SK
$(declare -f z_mk)
mkdir \"\$RUN_TMP/d\"; for n in c o s st u; do z_mk \"\$RUN_TMP/d\" \"\$n\"; done
tar -czf \"\$RUN_TMP/refs.tgz\" -C \"\$RUN_TMP/d\" c.yaml o.yaml s.yaml st.yaml u.yaml; rm -r \"\$RUN_TMP/d\""
  z_named Z9 "refs.tgz :: o.yaml" "refs.tgz :: s.yaml" "refs.tgz :: st.yaml" "refs.tgz :: u.yaml"
  { grep -q -F -x -- "drop_secrets: declared, not a render: refs.tgz: 1 file(s) in it name the kind and are committed files of this repository" "$WORK/Z9/out" \
    && ! grep -q -F 'refs.tgz :: c.yaml' "$WORK/Z9/out"; } || z_fail="$z_fail Z9(the head file named, or not declared)"
  # Z10: two files of one name in one tar, a Secret render first and the committed c.yaml second
  z_case Z10 "_SECRET_REPO=$z_rq
SK=$SK
$(declare -f z_mk)
mkdir \"\$RUN_TMP/d1\" \"\$RUN_TMP/d2\"; docs_secret $SK > \"\$RUN_TMP/d1/c.yaml\"; z_mk \"\$RUN_TMP/d2\" c
tar -cf \"\$RUN_TMP/same.tar\" -C \"\$RUN_TMP/d1\" c.yaml -C \"\$RUN_TMP/d2\" c.yaml; rm -r \"\$RUN_TMP/d1\" \"\$RUN_TMP/d2\""
  z_named Z10 "same.tar :: c.yaml"
  grep -q -F -x -- "drop_secrets: declared, not a render: same.tar: 1 file(s) in it name the kind and are committed files of this repository" "$WORK/Z10/out" \
    || z_fail="$z_fail Z10(the committed one of the two not declared)"
  # Z16: a run that declares the older commit: o.yaml is declared, s.yaml still named; a ref that is
  # no commit is refused
  z_case Z16 "_SECRET_REPO=$z_rq
SK=$SK
$(declare -f z_mk)
declare_tree HEAD~1 || exit 8
declare_tree no-such-ref 2> \"\$SEEN/bad\" && exit 7
mkdir \"\$RUN_TMP/d\"; for n in o s; do z_mk \"\$RUN_TMP/d\" \"\$n\"; done
tar -czf \"\$RUN_TMP/old.tgz\" -C \"\$RUN_TMP/d\" o.yaml s.yaml; rm -r \"\$RUN_TMP/d\""
  z_named Z16 "old.tgz :: s.yaml"
  z_one=$(z_g rev-parse HEAD~1)
  { grep -q -F -x -- "drop_secrets: declared, not a render: old.tgz: 1 file(s) in it name the kind and are committed files of this repository" "$WORK/Z16/out" \
    && grep -q -F -x -- "drop_secrets: declared commit, whose files are committed too: $z_one" "$WORK/Z16/out" \
    && ! grep -q -F 'old.tgz :: o.yaml' "$WORK/Z16/out" \
    && grep -q -F -x -- 'declare_tree: no-such-ref is not a commit of this repository' "$WORK/Z16/seen/bad"; } \
    || z_fail="$z_fail Z16(the declared commit not taken or not printed, or a bad ref taken)"
else z_skip "Z9, Z10 and Z16" "no git, or the scratch repository could not be made"; fi
# Z11 to Z14: the bookkeeping files are read like any other file, and a record that names the kind
# is named, never printed. Z11 the declared record, Z12 the removal record, Z13 the drop count;
# Z14 a declared record that is a folder, and so cannot be read.
z_case Z11 "docs_secret $SK > \"\$RUN_TMP/.secret-declared\""
z_named Z11 .secret-declared "(the declared record held a line not in its form: none of it is printed)"
grep -q -F 'declared, not a render' "$WORK/Z11/out" && z_fail="$z_fail Z11(the record printed)"
z_case Z12 "docs_secret $SK > \"\$RUN_TMP/.secret-left\""
z_named Z12 .secret-left
z_case Z13 "docs_secret $SK > \"\$RUN_TMP/.secret-drops\""
z_named Z13 .secret-drops "(the drop count could not be read)"
z_case Z14 "mkdir \"\$RUN_TMP/.secret-declared\""
z_named Z14 "(the declared record could not be read)"
# Z17: a tree record with a line that is no commit id fails the run, and none of it is printed
z_case Z17 "printf 'not-a-commit\\n' > \"\$RUN_TMP/.secret-trees\""
z_named Z17 "(the tree record held a line not in its form: none of it is printed)"
grep -q -F 'not-a-commit' "$WORK/Z17/out" && z_fail="$z_fail Z17(the record printed)"
# Z18: the unpack bound. big.gz unpacks to 64 MiB and one byte. pair.tar holds two gzip files of
# 33 MiB each: the first is read, the second takes the file past the bound. sparse.tar holds one
# sparse file of 100 MiB in 10 KiB. plain.tar holds one plain file of 64 MiB and one byte, neither
# gzip nor sparse: only the count of a tar member's size before it is read stops it. small.gz is 1 MiB.
z_case Z18 "head -c 67108865 /dev/zero | gzip > \"\$RUN_TMP/big.gz\"; mkdir \"\$RUN_TMP/p\"
head -c 34603008 /dev/zero | gzip > \"\$RUN_TMP/p/a.gz\"; cp \"\$RUN_TMP/p/a.gz\" \"\$RUN_TMP/p/b.gz\"
tar -C \"\$RUN_TMP/p\" -cf \"\$RUN_TMP/pair.tar\" a.gz b.gz && rm -r \"\$RUN_TMP/p\"
mkdir \"\$RUN_TMP/q\"; truncate -s 100M \"\$RUN_TMP/q/hole\"
tar -S -C \"\$RUN_TMP/q\" -cf \"\$RUN_TMP/sparse.tar\" hole && rm -r \"\$RUN_TMP/q\"
mkdir \"\$RUN_TMP/r\"; head -c 67108865 /dev/zero > \"\$RUN_TMP/r/plain\"
tar -C \"\$RUN_TMP/r\" -cf \"\$RUN_TMP/plain.tar\" plain && rm -r \"\$RUN_TMP/r\"
head -c 1048576 /dev/zero | gzip > \"\$RUN_TMP/small.gz\""
z_named Z18 "big.gz (unpacks past 64 MiB, the bound of the end check: not read)" \
  "pair.tar :: b.gz (unpacks past 64 MiB, the bound of the end check: not read)" \
  "sparse.tar :: hole (unpacks past 64 MiB, the bound of the end check: not read)"
# on its own line, so that a plant that stops the sparse file stops this one too, and says so
grep -q -F -x -- '  plain.tar :: plain (unpacks past 64 MiB, the bound of the end check: not read)' "$WORK/Z18/out" \
  || z_fail="$z_fail Z18(not named: plain.tar :: plain)"
grep -q -F 'small.gz' "$WORK/Z18/out" && z_fail="$z_fail Z18(a file under the bound named)"
grep -q -F 'pair.tar :: a.gz' "$WORK/Z18/out" && z_fail="$z_fail Z18(the first gzip file in the tar named)"
# Z15: a Secret render in another compressed or archive format fails the run, named with the format;
# a tar file without the ustar mark is read. zstd, 7z, lz4, lzip, compress, rar, ar, cpio, cab and xar
# are their first bytes, then the render.
z_pack() { # <format> <in> <out>
  "$PY" -I -c 'import bz2, io, lzma, sys, tarfile, zipfile, zlib
fmt, src, dst = sys.argv[1:4]
raw = open(src, "rb").read()
if fmt == "bzip2": out = bz2.compress(raw)
elif fmt == "xz": out = lzma.compress(raw)
elif fmt == "lzma": out = lzma.compress(raw, format=lzma.FORMAT_ALONE)
elif fmt == "zlib": out = zlib.compress(raw)
elif fmt == "zip":
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z: z.writestr("s.yaml", raw)
    out = b.getvalue()
elif fmt == "v7tar":
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w", format=tarfile.USTAR_FORMAT) as t:
        i = tarfile.TarInfo("s.yaml"); i.size = len(raw); t.addfile(i, io.BytesIO(raw))
    h = bytearray(b.getvalue()); h[257:265] = bytes(8); h[148:156] = b" " * 8
    h[148:156] = b"%06o\0 " % sum(h[:512]); out = bytes(h)
else: out = {"zstd": b"\x28\xb5\x2f\xfd", "7z": b"7z\xbc\xaf\x27\x1c", "lz4": b"\x04\x22\x4d\x18", "lzip": b"LZIP",
             "compress": b"\x1f\x9d", "rar": b"Rar!\x1a\x07", "ar": b"!<arch>\n", "cpio": b"070707", "cab": b"MSCF",
             "xar": b"xar!"}[fmt] + raw
open(dst, "wb").write(out)' "$@"
}
z_case Z15 "$(declare -f z_pack)
docs_secret $SK > \"\$RUN_TMP/s.yaml\"
for f in bzip2 xz lzma zlib zip zstd 7z lz4 lzip compress rar ar cpio cab xar v7tar; do z_pack \"\$f\" \"\$RUN_TMP/s.yaml\" \"\$RUN_TMP/s.\$f\" || exit 9; done
rm \"\$RUN_TMP/s.yaml\""
z_named Z15 "s.bzip2 (refused: bzip2, a format the end check does not read)" "s.xz (refused: xz, a format the end check does not read)" \
  "s.lzma (refused: lzma, a format the end check does not read)" "s.zlib (refused: zlib, a format the end check does not read)" \
  "s.zip (refused: zip, a format the end check does not read)" "s.zstd (refused: zstd, a format the end check does not read)" \
  "s.7z (refused: 7z, a format the end check does not read)" "s.lz4 (refused: lz4, a format the end check does not read)" \
  "s.lzip (refused: lzip, a format the end check does not read)" \
  "s.compress (refused: compress, a format the end check does not read)" \
  "s.rar (refused: rar, a format the end check does not read)" \
  "s.ar (refused: ar, a format the end check does not read)" \
  "s.cpio (refused: cpio, a format the end check does not read)" \
  "s.cab (refused: cab, a format the end check does not read)" \
  "s.xar (refused: xar, a format the end check does not read)" \
  "s.v7tar :: s.yaml"
if [ -z "$z_fail" ]; then ok "Z gzip and tar files are read: each Secret in one fails the run by name, a cut gzip fails as unreadable, committed templates in a chart archive are declared, not passed silently, and only by their own bytes in the head commit; the bookkeeping files are read and never printed whole; other formats are refused by name; what a file unpacks to is bounded$z_note"
else bad "Z failed for:$z_fail"; fi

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
