#!/usr/bin/env python3
"""Read a shell script's text for the lines that write a render into a file.

  python3 -I render_writes.py FILE BEGIN_MARK END_MARK [--learn]

Prints `WRITES RAW GONES RMS LINES HEREDOC` on one line:
  WRITES  lines that send a render into a file by `>`, `1>`, `>|`, `>>`, `&>` or `| tee`
  RAW     the line numbers of those writes that do not go through drop_secrets, or `-`
  GONES   lines outside the marked header that remove something with `gone`
  RMS     the line numbers outside the header that remove something with `rm`, or `-`
  LINES   the number of lines read, which equals `wc -l` of the file when the reader reached its end
  HEREDOC 1 when a heredoc was still open at the end (a misread opener hides the rest), else 0

A write counts when a line that runs a render, or that prints a variable assigned from one, sends
it to a file (not /dev/null, not another stream). A render is `helm template`, a call of `render`
or `gN_render`, or any variable run as a command before `template` (`$HELM template`,
`"${HELM}" template`): the reader cannot know what a variable holds, so any variable counts. Backslash-continued lines are joined; heredoc
bodies and comments are skipped; a comment is skipped before it is read for a heredoc opener, so
`# ... << word` in a comment does not hide the lines after it. Lines between BEGIN_MARK and END_MARK are the header: removals in
it are not counted. With no markers, both arguments are empty strings.

It reads text only: a write by a command it does not name (`cp`, `dd`, a function whose name it
does not know) is not seen. It does not parse quotes, here-docs or subshells: a separator inside a
quoted string or a subshell splits a pipeline there, and a write inside a here-doc's body, such as
a script written out and run later, is not read. Under --learn, a `| drop_secrets` inside a quoted
string before the target counts as a filter, so `render "| drop_secrets" > f` is passed as filtered.

--learn adds what the shell script itself defines:
  - every function whose body runs `helm template`, or a variable before `template`, becomes a name
    that runs a render;
  - a line that calls `write_render FILE ...` is a filtered write;
  - a `| drop_secrets` before the target in the write's own pipeline makes the write filtered: the
    text after the last `;`, `&&`, `||` or lone `&` before it, so a filtered write earlier on the
    line does not count for a later one.
It prints two more fields after RMS: the line numbers that set an EXIT trap (or `-`), and the line
that sources lib/render-secrets.sh (or `-`). LINES and HEREDOC come last.
"""
import re
import sys

args = [a for a in sys.argv[1:] if a != "--learn"]
learn = "--learn" in sys.argv[1:]
# newline="" keeps a lone carriage return inside its line, as the shell reads it, so LINES is wc -l
src = open(args[0], encoding="utf-8", newline="").read().split("\n")
if src and src[-1] == "":
    src.pop()
begin, end = args[1], args[2]

# the chart tool by name or through any variable, then its template command
tool_call = r"(?:helm|\"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\"?)\s+template"
names = ["render", tool_call, r"g[0-9]+_render"]
if learn:
    funcdef = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_-]*)\s*\(\)\s*\{")
    j = 0
    while j < len(src):
        m = funcdef.match(src[j])
        if not m:
            j += 1
            continue
        body, k = src[j], j
        if not re.search(r"\}\s*(#.*)?$", src[j]) or src[j].rstrip().endswith("{"):
            while k + 1 < len(src) and not re.match(r"^\}", src[k + 1]):
                k += 1
                body += "\n" + src[k]
        if re.search(r"(^|[^A-Za-z0-9_])" + tool_call + r"( |$)", body, re.M) and m.group(1) not in ("render", "write_render"):
            names.append(re.escape(m.group(1)))
        j = k + 1
renderish = re.compile(r"(^|[^A-Za-z0-9_])(" + "|".join(names) + r")( |$)")
target = r"(\"[^\"]*\"|[^\s;)|&]+)"
# `>`, `1>`, `>|`, `>>`, `&>`, `&>>`: not `2>` or another stream, not `>&N`
redirect = re.compile(r"(\|\s*drop_secrets\s*)?(?<![0-9<>&])(?:&|1)?(?:>>|>\|?)(?![&>])\s*" + target)
tee = re.compile(r"(\|\s*drop_secrets\s*)?\|\s*tee\s+(?:-a\s+)?" + target)
assign = re.compile(r"^\s*(?:local\s+|export\s+|readonly\s+)?([A-Za-z_][A-Za-z0-9_]*)=[\"']?\$\((.*)")
remove = re.compile(r"(^|[;&|({]\s*|\s)rm\s")
goneuse = re.compile(r"(^|[;&|({]\s*|\s)gone\s")
filtered_before = re.compile(r"\|\s*drop_secrets\b")
separator = re.compile(r";|&&|\|\||(?<![&>|])&(?![>&])")


def own_pipeline(text):  # the text after the last command separator: the pipeline a write is in
    return separator.split(text)[-1]


writer = re.compile(r"(^|[;&|({]\s*|\s)write_render\s")
exit_trap = re.compile(r"(^|[;&|({]\s*|\s)trap\s.*\bEXIT\b")
sourced = re.compile(r"^\s*(\.|source)\s+.*lib/render-secrets\.sh")
held, writes, raw, gones, rms = set(), 0, [], 0, []
traps, sourceline = [], "-"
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
    if line.lstrip().startswith("#"): i += 1; continue  # comment-skip
    while line.endswith("\\") and i + 1 < len(src):
        i += 1
        line = line[:-1] + " " + src[i].strip()
    i += 1
    m = re.search(r"(?<![0-9] )(?<![<0-9])<<(?!<)-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", line)
    if m:
        heredoc = m.group(1)
    if learn:
        if exit_trap.search(line):
            traps.append(str(first))
        if sourced.match(line) and sourceline == "-":
            sourceline = str(first)
    a = assign.match(line)
    if a and renderish.search(a.group(2)):
        held.add(a.group(1))
    if not inhead:
        rms += [str(first)] * len(remove.findall(line))
        gones += len(goneuse.findall(line))
    printsheld = held and re.search(r"(\bprintf\b|\becho\b|<<<).*\$\{?(" + "|".join(sorted(held)) + r")\b", line)
    if learn and writer.search(line):
        writes += 1
    if not (renderish.search(line) or printsheld):
        continue
    for rx in (redirect, tee):
        for found in rx.finditer(line):
            piped, tgt = found.group(1), found.group(2)
            if tgt == "/dev/null":
                continue
            writes += 1
            if not piped and not (learn and filtered_before.search(own_pipeline(line[:found.start()]))):  # own pipe
                raw.append(str(first))
if learn:
    print(writes, ",".join(raw) or "-", gones, ",".join(rms) or "-", ",".join(traps) or "-", sourceline, i, 1 if heredoc else 0)
else:
    print(writes, ",".join(raw) or "-", gones, ",".join(rms) or "-", i, 1 if heredoc else 0)
