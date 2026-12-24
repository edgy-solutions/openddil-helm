#!/bin/bash
# Runs one test behind the refusing stand-ins, and fails unless it ran clean behind them.
# usage: run-behind-stand-ins.sh <stand-in folder> <refusal log> <test>
# The test is a shell test, run under bash, or a Python test (.py), run under python3 -B.
#
# Before the test, exit 2, naming why, and the test is not run, unless:
# - stand-ins-ready.sh passes: the folder is first on PATH, each program resolves to its
#   refusing stand-in, and KUBECONFIG names one absolute path that does not exist;
# - the test file, outside its comments, sets PATH only by putting a folder in front of the
#   PATH it was given, does not take PATH away (unset, env -u or --unset, export -n,
#   declare or typeset +x, with other options or names before PATH, after --, or with
#   PATH in quotes), names no stand-in's program by a full path, and runs no program under
#   env -i or command -p. Each of those reaches the real program past the stand-ins: with
#   PATH unset or out of the environment, a program is looked for on a default path;
# - for a Python test, no line outside its comments names PATH as a whole word on a line
#   that also holds environ, putenv or unsetenv, or a fixture's setenv or delenv; clears
#   environ or gives it a new mapping (environ.clear(), environ = ..., or environ on a
#   line that also holds clear=True, as patch.dict takes it); or passes an env= argument.
#   Each of those changes the environment a program is looked for in, so it may be looked
#   for on a default path.
#
# The test runs with GITHUB_PATH, GITHUB_ENV, GITHUB_OUTPUT, GITHUB_STATE and
# GITHUB_STEP_SUMMARY unset. A stand-in it reaches writes its line to the log and to
# descriptor 198, which this script reads into a variable of its own: a test cannot change
# what that record holds. After the test, exit 1, naming why, if:
# - a stand-in was reached, on either record;
# - the log is not the same file, or what it held before the test has changed: it was
#   emptied, removed, moved or rewritten. A line this script adds to it before the test
#   means this is seen even when the log held nothing;
# - the two records differ: a call reached a stand-in with descriptor 198 closed, or its
#   line is missing from the log;
#   Python's subprocess closes inherited descriptors by default, so a call a Python test
#   makes through it is not in the step's own record and fails as the two records differing;
# - the step's GITHUB_PATH or GITHUB_ENV file changed, which would change PATH or the
#   environment of the steps after this one.
# Otherwise it exits with the test's own code.
#
# Not stopped: a test that sets out to defeat both records, closing descriptor 198 and
# rewriting the log to what it held, or that calls a real program through a path held in a
# variable. Only the test file is read, not the scripts it runs, and the reading is of
# single lines, so it also lets through:
# - a variable put in front of PATH that holds a real folder;
# - a program run as ./name after the test changes to a folder that holds a real one;
# - a full path split across lines;
# - PATH set by eval or by printf -v;
# - PATH taken away with its name written with a backslash or built from parts, or held in
#   a variable (unset "$name");
# - a stand-in overwritten while the test runs;
# - for a Python test, a PATH or an environment built in a variable and passed later, or
#   set through a module other than os (beyond a fixture's setenv and delenv);
# - for a Python test, an environment passed positionally, as os.execve, os.execle and
#   os.spawnve take it;
# - for a Python test, environ under another name (from os import environ as e, or
#   e = os.environ), whose clear or new mapping is then not read;
# - for a Python test, a mapping or a call's arguments over several lines, such as
#   setenv( on one line and "PATH" on the next.
# A process the test leaves running with descriptor 198 open keeps this script waiting
# until the job's time limit.
set -u
d="${1:-}" log="${2:-}" t="${3:-}"
no() { echo "not run: $*" >&2; exit 2; }
[ -n "$d" ] && [ -n "$log" ] && [ -n "$t" ] \
  || no "usage: run-behind-stand-ins.sh <stand-in folder> <refusal log> <test>"
[ -f "$t" ] || no "no test $t"
[ -f "$log" ] || no "no refusal log at $log"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$here/stand-ins-ready.sh" "$d" || exit 2
names="$(sed -n 's/^NAMES="\(.*\)"$/\1/p' "$here/stand-ins-ready.sh")"
[ -n "$names" ] || no "no stand-in names in $here/stand-ins-ready.sh"
alt="$(printf '%s' "$names" | tr ' ' '|')"

# The test file with its comment lines blanked, so line numbers still match.
code="$(sed 's/^[[:space:]]*#.*//' "$t")"
re='^"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?(/[^:"]*)?:\$\{?PATH\}?"?$'
while IFS= read -r m; do
  [ -n "$m" ] || continue
  n="${m%%:*}" v="${m#*PATH=}"
  [[ "$v" =~ $re ]] \
    || no "$t:$n sets PATH to $v: a test only puts a folder of its own in front of the PATH it was given"
done < <(printf '%s\n' "$code" | grep -n -o -E '(^|[^A-Za-z0-9_])PATH=("[^"]*"|[^[:space:];)]*)')
# PATH as a whole word, bare or in quotes: after it, any character that cannot be in a
# name, or the end of the line (so sh -c 'unset PATH' and unset PATH>x both count);
# options, --, and other names before it.
q='["'\'']?'
p="(PATH|\"PATH\"|'PATH')([^A-Za-z0-9_]|\$)"
o='([[:space:]]+([-+][A-Za-z]+|--))*'
v="([[:space:]]+([-+][A-Za-z]+|--|${q}[A-Za-z_][A-Za-z0-9_]*${q}))*[[:space:]]+$p"
m="$(printf '%s\n' "$code" | grep -n -m 1 -E "(^|[^-A-Za-z0-9_])(unset$v|export$o[[:space:]]+-[A-Za-z]*n[A-Za-z]*$v|(declare|typeset)$o[[:space:]]+\+[A-Za-z]*x[A-Za-z]*$v|env([[:space:]]+[^[:space:]]+)*[[:space:]]+(-[A-Za-z]*u[[:space:]]*|--unset[=[:space:]])$p)")" \
  && no "$t:${m%%:*} takes PATH out, so a program is looked for on a default path: ${m#*:}"
m="$(printf '%s\n' "$code" | grep -n -m 1 -E "(^|[^-A-Za-z0-9_.\$}/])/([A-Za-z0-9_.-]+/)*($alt)([^-A-Za-z0-9_.]|\$)")" \
  && no "$t:${m%%:*} names a stand-in's program by a full path: ${m#*:}"
m="$(printf '%s\n' "$code" | grep -n -m 1 -E '(^|[^-A-Za-z0-9_])(env([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[A-Za-z]*i[A-Za-z]*|--ignore-environment)|command[[:space:]]+-[A-Za-z]*p)([[:space:]]|$)')" \
  && no "$t:${m%%:*} runs a program under env -i or command -p: ${m#*:}"

case "$t" in
  *.py)
    m="$(printf '%s\n' "$code" | grep -n -m 1 -E "((^|[^A-Za-z0-9_])$p.*(environ|putenv|unsetenv|setenv|delenv)|(environ|putenv|unsetenv|setenv|delenv).*[^A-Za-z0-9_]$p)")" \
      && no "$t:${m%%:*} changes the environment a program is looked for in, so it may be looked for on a default path: ${m#*:}"
    m="$(printf '%s\n' "$code" | grep -n -m 1 -E '(^|[^A-Za-z0-9_])env[[:space:]]*=[^=]')" \
      && no "$t:${m%%:*} changes the environment a program is looked for in, so it may be looked for on a default path: ${m#*:}"
    # environ cleared, given a new mapping, or patched with clear=True: PATH goes with it.
    m="$(printf '%s\n' "$code" | grep -n -m 1 -E '(^|[^A-Za-z0-9_])environ([[:space:]]*\.[[:space:]]*clear[[:space:]]*\(|[[:space:]]*=([^=]|$)|[^A-Za-z0-9_].*[^A-Za-z0-9_]clear[[:space:]]*=[[:space:]]*True)')" \
      && no "$t:${m%%:*} changes the environment a program is looked for in, so it may be looked for on a default path: ${m#*:}"
    ;;
esac

printf -- '--- before %s\n' "$t" >> "$log"
id0="$(stat -c %d:%i "$log")" size="$(stat -c %s "$log")" sum0="$(cksum < "$log")"
fc() { local f; for f in "${GITHUB_PATH:-}" "${GITHUB_ENV:-}"; do [ -z "$f" ] || cksum "$f" 2>&1; done; }
fc0="$(fc)"
exec 3>&1 4>&2
case "$t" in *.py) run=(python3 -B) ;; *) run=(bash) ;; esac
rec="$(env -u GITHUB_PATH -u GITHUB_ENV -u GITHUB_OUTPUT -u GITHUB_STATE -u GITHUB_STEP_SUMMARY \
  "${run[@]}" "$t" 198>&1 1>&3 2>&4 3>&- 4>&-; echo "rc $?")"
exec 3>&- 4>&-
last="${rec##*$'\n'}" calls=
[ "$last" = "$rec" ] || calls="${rec%$'\n'*}"
rc="${last#rc }"

bad=0
fail() { printf '%s: %s\n' "$t" "$*" >&2; bad=1; }
[ -z "$calls" ] || fail "$(printf '%s\n' "$calls" | wc -l) call(s) reached a refusing stand-in:"$'\n'"$calls"
if [ ! -f "$log" ] || [ "$(stat -c %d:%i "$log")" != "$id0" ] \
  || [ "$(head -c "$size" "$log" | cksum)" != "$sum0" ]; then
  fail "the refusal log was emptied, removed, moved or rewritten while the test ran"
else
  new="$(tail -c +"$((size + 1))" "$log" | grep '^refused:' | sort)"
  [ "$new" = "$(printf '%s' "$calls" | sort)" ] \
    || fail "the refusal log and the step's own record differ: a call reached a stand-in with descriptor 198 closed, or its line is not in the log"$'\n'"log: $new"$'\n'"record: $calls"
fi
[ "$(fc)" = "$fc0" ] || fail "the test wrote to GITHUB_PATH or GITHUB_ENV, changing the steps after this one"
[ "$bad" = 0 ] || exit 1
exit "$rc"
