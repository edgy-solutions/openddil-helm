#!/usr/bin/env python3
"""check_bundle_lock_behind.py -- what is bundle-sources.lock behind on?

Usage: check_bundle_lock_behind.py [--umbrella DIR] [--lock PATH]
                                   [--dockerfile PATH] [--ref REF]

For each repo in the lock, lists the commits between the locked commit and
REF (default HEAD, in that repo's checkout) that touch a path the bundle
copies. Only those commits can change the bundle; a commit elsewhere in the
repo is not a reason to move the lock. The paths come from the Dockerfile's
`COPY openddil-<repo>/<path> /bundle/...` lines.

It reads local history only and never fetches. A caller who wants the
remote's view fetches first.

This is a local tool. It is not run in CI.

Output, per repo: "<repo> current at <short>", or "<repo> behind by N on
copied paths" followed by one indented "<short> <subject>" per commit,
oldest first.

Exit 0 when every repo is current; 1 when any repo is behind; 2 on an error:
a missing checkout, a locked commit the checkout does not have, a locked
commit that is not an ancestor of REF (the histories diverged), a lock repo
with no COPY line, or a malformed lock. 2 is never a pass.
"""
from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent

# The COPY line pattern is the one check_bundle_sources.py uses. -I runs do not
# put the script's folder on sys.path, so it is added here, and no bytecode is
# written next to the module.
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))
from check_bundle_sources import COPY_RE  # noqa: E402

HEX40 = re.compile(r"^[0-9a-f]{40}$")


class Failure(Exception):
    """An error that makes the answer for one repo, or the run, unusable."""


def read_lock(path: pathlib.Path) -> dict[str, str]:
    """Return {repo: commit} from a lock: comments, blanks, '<repo> <sha>'."""
    lock: dict[str, str] = {}
    for n, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2 or not HEX40.match(parts[1]):
            raise Failure(f"lock line {n} is malformed: {line!r}")
        lock[parts[0]] = parts[1]
    if not lock:
        raise Failure("the lock has no repo lines")
    return lock


def copied_paths(dockerfile: pathlib.Path) -> dict[str, list[str]]:
    """Return {repo: [path, ...]} for each COPY openddil-<repo>/<path> line."""
    paths: dict[str, list[str]] = {}
    for line in dockerfile.read_text(encoding="utf-8").splitlines():
        if not COPY_RE.match(line):
            continue
        words = line.split()[1:]
        while words and words[0].startswith("--"):
            words.pop(0)
        m = re.match(r"^openddil-([^/]+)/(.+?)/*$", words[0])
        if m:
            paths.setdefault(m.group(1), []).append(m.group(2))
    return paths


def git(checkout: pathlib.Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(checkout), *args],
                          capture_output=True, text=True, check=False)


def check_repo(repo: str, locked: str, ref: str, umbrella: pathlib.Path,
               paths: list[str]) -> tuple[bool, list[str]]:
    """Return (behind, lines) for one repo; raise Failure when it cannot be read."""
    checkout = umbrella / f"openddil-{repo}"
    if not checkout.is_dir():
        raise Failure(f"{repo}: no checkout at {checkout}")
    if git(checkout, "rev-parse", "--git-dir").returncode != 0:
        raise Failure(f"{repo}: {checkout} is not a git checkout")
    if git(checkout, "cat-file", "-e", f"{locked}^{{commit}}").returncode != 0:
        raise Failure(f"{repo}: locked commit {locked} is not in the local checkout")
    if git(checkout, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").returncode != 0:
        raise Failure(f"{repo}: ref {ref} is not in the local checkout")
    anc = git(checkout, "merge-base", "--is-ancestor", locked, ref)
    if anc.returncode == 1:
        raise Failure(f"{repo}: the histories diverged: locked commit {locked} is not an ancestor of {ref}")
    if anc.returncode != 0:
        raise Failure(f"{repo}: git merge-base failed: {anc.stderr.strip()}")
    log = git(checkout, "log", "--reverse", "--format=%h%x09%s", f"{locked}..{ref}", "--", *paths)
    if log.returncode != 0:
        raise Failure(f"{repo}: git log failed: {log.stderr.strip()}")
    commits = [ln for ln in log.stdout.splitlines() if ln]
    if not commits:
        short = git(checkout, "rev-parse", "--short", locked).stdout.strip()
        return False, [f"{repo} current at {short}"]
    lines = [f"{repo} behind by {len(commits)} on copied paths"]
    for ln in commits:
        h, _, subject = ln.partition("\t")
        lines.append(f"  {h} {subject}")
    return True, lines


def main() -> int:
    helm_root = HERE.parent
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--umbrella", type=pathlib.Path, default=helm_root.parent)
    ap.add_argument("--lock", type=pathlib.Path, default=helm_root / "bundle-sources.lock")
    ap.add_argument("--dockerfile", type=pathlib.Path, default=helm_root / "bundle" / "Dockerfile")
    ap.add_argument("--ref", default="HEAD")
    a = ap.parse_args()

    try:
        lock = read_lock(a.lock)
        copies = copied_paths(a.dockerfile)
    except (Failure, OSError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 2

    errors = 0
    behind = 0
    for repo, locked in lock.items():
        try:
            if repo not in copies:
                raise Failure(f"{repo}: the Dockerfile has no COPY line for openddil-{repo}")
            is_behind, lines = check_repo(repo, locked, a.ref, a.umbrella, copies[repo])
        except Failure as e:
            print(f"ERROR: {e}", file=sys.stderr)
            errors += 1
            continue
        behind += 1 if is_behind else 0
        print("\n".join(lines))
    if errors:
        return 2
    return 1 if behind else 0


if __name__ == "__main__":
    sys.exit(main())
