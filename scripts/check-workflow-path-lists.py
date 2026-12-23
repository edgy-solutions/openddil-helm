#!/usr/bin/env python3
"""check-workflow-path-lists.py [--repo DIR] [--workflow FILE] [--tests-list FILE]

The tests list is scripts/tests/offline-tests.txt, the list that
run-offline-tests.sh runs.

Two rules about a check that never starts.

 1. Every tracked file that a step of the workflow names in its run text is
    matched by an entry of each path list the workflow has (push and
    pull_request). A file a step runs and no entry matches can change without
    the workflow starting, so the step that guards it is never asked.
    A file on the tests list counts as named by the step that runs the list.

 2. Every shell or python file at the top of scripts/tests/ is one of: named by a step of some
    workflow; on the tests list; or it says, in its first 30 lines,
    "Not run by a workflow:" with the reason and who runs it. A test nobody
    runs and nobody has said so about is a finding.

Exit 0: both rules hold. Exit 1: a finding, one FAIL line each.
Exit 2: the check did not run (no workflow, no tracked files, a path pattern
it cannot read, a workflow whose steps name no file). Never a pass.

What it does not read: a file a script opens by itself (one outside this
repository included), a path built from a variable, `paths-ignore`, a `!`
entry, the pattern forms `?`, `+` and `[ ]` (any of the last four ends it with
exit 2), and a job that calls another workflow.

What it takes for more than it is: a step whose run text names a file counts
as running it, and a comment inside that text is text like any other. A line
on the tests list counts as run whatever its kind, a `first-run` line too.
"""
import argparse
import glob
import os
import re
import subprocess
import sys

try:
    import yaml
except ImportError:
    print("NOT RUN: PyYAML is not installed", file=sys.stderr)
    sys.exit(2)

MARK = "Not run by a workflow:"
TESTS_DIR = "scripts/tests/"
LIST = "scripts/tests/offline-tests.txt"
RUNNER = "scripts/run-offline-tests.sh"


def not_run(why):
    print(f"NOT RUN: {why}", file=sys.stderr)
    sys.exit(2)


def glob_re(pat):
    """A path entry as GitHub reads it: `*` stops at a slash, `**` does not."""
    if pat.startswith("!") or re.search(r"[?+\[\]]", pat):
        not_run(f"path entry {pat!r} uses a form this check does not read")
    out, i = "", 0
    while i < len(pat):
        if pat.startswith("**", i):
            out += ".*"
            i += 2
        elif pat[i] == "*":
            out += "[^/]*"
            i += 1
        else:
            out += re.escape(pat[i])
            i += 1
    return re.compile("^" + out + "$")


def load(path):
    try:
        with open(path, encoding="utf-8") as fh:
            doc = yaml.safe_load(fh)
    except (OSError, yaml.YAMLError) as err:
        not_run(f"cannot read {path}: {err}")
    if not isinstance(doc, dict) or not isinstance(doc.get("jobs"), dict):
        not_run(f"{path} has no jobs")
    return doc


def steps_of(doc):
    for job in doc["jobs"].values():
        for st in (job or {}).get("steps") or []:
            run = st.get("run")
            if isinstance(run, str):
                yield st.get("name") or "(a step with no name)", run


def named_in(run, tracked):
    """Tracked files the text names: a whole path, with or without a folder in front."""
    found = set()
    for tok in re.findall(r"[A-Za-z0-9_./-]+", run):
        tok = tok.rstrip("./")
        parts = tok.split("/")
        for i in range(len(parts)):
            cand = "/".join(parts[i:])
            if cand in tracked and ("/" in cand or "." in cand):
                found.add(cand)
                break
    return found


def read_list(path):
    """The tests list of run-offline-tests.sh: a kind and a file on each line."""
    rel = path
    if not os.path.exists(path):
        return None
    out = []
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            words = line.split()
            if words[0] == "expect" and len(words) > 1:
                continue  # belongs to the known-failing line above it; the runner reads it
            if words[0] not in ("run", "known-failing", "first-run") or len(words) < 2:
                not_run(f"{rel} line {n}: expected run, known-failing or first-run, then a file")
            out.append(words[1])
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default=".")
    ap.add_argument("--workflow", default=None,
                    help="default: .github/workflows/chart-checks.yml in the repo")
    ap.add_argument("--tests-list", default=None,
                    help=f"the list to read in place of {LIST} (a red-check hands in a planted copy)")
    args = ap.parse_args()
    repo = args.repo
    wf = args.workflow or os.path.join(repo, ".github/workflows/chart-checks.yml")

    try:
        ls = subprocess.run(["git", "-C", repo, "ls-files"], capture_output=True, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as err:
        not_run(f"cannot list the tracked files of {repo}: {err}")
    tracked = set(ls.stdout.splitlines())
    if not tracked:
        not_run(f"{repo} has no tracked files")

    listed = read_list(args.tests_list or os.path.join(repo, LIST))
    fails = []

    # Rule 1: the files this workflow's steps name, against its path lists.
    doc = load(wf)
    named = {}
    for name, run in steps_of(doc):
        for f in named_in(run, tracked):
            named.setdefault(f, name)
            if f in (LIST, RUNNER) and listed:
                named.setdefault(LIST, f"{name} (the list it runs)")
                for t in listed:
                    named.setdefault(t, f"{name} (through {LIST})")
    if not named:
        not_run(f"no step of {wf} names a tracked file")
    on = doc.get("on", doc.get(True))
    if not isinstance(on, dict):
        not_run(f"{wf} has no trigger block this check can read")
    entries = {}
    hints = []
    for ev in ("push", "pull_request"):
        if ev not in on:
            continue
        block = on[ev] or {}
        if not isinstance(block, dict):
            not_run(f"the {ev} block of {wf} is not one this check can read")
        if "paths-ignore" in block:
            not_run(f"{ev} has a paths-ignore list, which this check does not read")
        if "paths" not in block:
            entries[ev] = "has no list, so every change starts it"
            continue
        pats = [glob_re(p) for p in block["paths"]]
        entries[ev] = str(len(pats))
        for f in sorted(named):
            if not any(rx.match(f) for rx in pats):
                fails.append(f'FAIL {ev}: {f} is named by step "{named[f]}" and matched by no path entry')
                hints.append("  to mend a path finding: add an entry that matches the file to the "
                             "push list and to the pull_request list of the workflow.")

    # Rule 2: every file at the top of the tests folder is run, listed or marked.
    in_steps = set()
    for path in sorted(glob.glob(os.path.join(repo, ".github/workflows/*.y*ml"))):
        for _name, run in steps_of(load(path)):
            in_steps |= named_in(run, tracked)
    tests = sorted(f for f in tracked
                   if f.startswith(TESTS_DIR) and f.count("/") == 2 and f.endswith((".sh", ".py")))
    if not tests:
        not_run(f"no tracked file at the top of {TESTS_DIR}")
    counts = {"step": 0, "list": 0, "marked": 0}
    for t in listed or []:
        if t not in tracked:
            fails.append(f"FAIL {LIST} names {t}, which is not a tracked file")
    for f in tests:
        try:
            with open(os.path.join(repo, f), encoding="utf-8", errors="replace") as fh:
                head = "".join(fh.readline() for _ in range(30))
        except OSError as err:
            not_run(f"cannot read {f}: {err}")
        marked = MARK in head
        on_list = bool(listed) and f in listed
        if on_list and marked:
            fails.append(f'FAIL {f} is on {LIST} and also says "{MARK}"')
        if on_list:
            counts["list"] += 1
        elif f in in_steps:
            counts["step"] += 1
        elif marked:
            counts["marked"] += 1
        else:
            fails.append(f'FAIL {f}: no workflow step names it, it is not on {LIST}, '
                         f'and it does not say "{MARK}"')
            hints.append(f"  to mend a test nothing runs: one `run` line for it on {LIST} (or a step that "
                         f'names it, or "{MARK}" and the reason in its first 30 lines). A branch that '
                         "brought a test and merged after this check came needs that line; the branch "
                         "that merges second adds it.")

    for line in fails:
        print(line)
    for line in dict.fromkeys(hints):
        print(line)
    lists = ", ".join(f"{ev} {n}" for ev, n in entries.items()) or "none (no push or pull_request trigger)"
    print(f"{len(named)} files named by steps; path entries: {lists}; "
          f"{len(tests)} files at the top of {TESTS_DIR}: {counts['step']} in a step, "
          f"{counts['list']} on the list, {counts['marked']} marked")
    if fails:
        print(f"FAILED check-workflow-path-lists ({len(fails)})")
        return 1
    print("PASS check-workflow-path-lists")
    return 0


if __name__ == "__main__":
    sys.exit(main())
