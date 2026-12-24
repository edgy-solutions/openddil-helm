#!/usr/bin/env python3
"""Compare the source commits each pod's bundle-loader printed with the lock.

Usage: <records> | check_bundle_loaded.py --lock PATH --helm SHA

Input is read from stdin, one record per line: "<pod>\\t<text>". The text
"#pod" registers a pod that has no lines yet. A line with no tab is malformed.
Only texts that start "bundle-loader: " count. The loader prints, when the
chart's bundle.logSources is true, one "bundle-loader: source <repo> <commit>"
line per repo of the bundle, or "bundle-loader: this bundle names no sources"
when the bundle has no /bundle/SOURCES file.

The lock is the chart repository's bundle-sources.lock: comment lines, blank
lines, and "<repo> <40 lowercase hex>" lines. The lock does not list helm,
whose commit is the chart repository's own, so --helm is required: the helm
commit a pod printed must equal it. Without --helm the script refuses (exit 2)
before it reads any input, because a pod whose helm line went unchecked would
otherwise read as OK.

States, one per pod:
  OK          every lock repo is present with the lock's commit, no line has a
              third field, and the helm commit equals --helm.
  DIFFERS     a lock repo or the helm line is missing, or has another commit,
              or a line has a third field (for example "dirty"). Each
              difference is listed as "<repo> <pod commit or missing> want
              <lock commit>".
  NAMES-NONE  the loader said the bundle names no sources.
  NO-LINE     the pod printed no bundle-loader line: the switch is off, or the
              logs are gone.

Output is one line per pod, sorted, "<pod> <STATE> <details>", then a totals
line. Exit codes:
  0  there is at least one pod and every pod is OK
  1  at least one pod is not OK
  2  --helm is missing, there are no pods, or the lock, the input or an
     argument is malformed.
     2 is never a pass: a check that saw nothing proved nothing.

The script reads its input only; it touches no cluster and writes no file.
"""
import argparse
import re
import sys

PREFIX = "bundle-loader: "
NONE_TEXT = "this bundle names no sources"
HEX40 = re.compile(r"^[0-9a-f]{40}$")


class Malformed(Exception):
    """Raised for a lock or input line that cannot be read."""


def read_lock(path):
    """Return {repo: commit} from a lock file, in file order."""
    lock = {}
    with open(path, encoding="utf-8") as f:
        for n, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) != 2 or not HEX40.match(parts[1]):
                raise Malformed("lock line %d is malformed: %r" % (n, line))
            if parts[0] in lock:
                raise Malformed("lock line %d repeats repo %s" % (n, parts[0]))
            lock[parts[0]] = parts[1]
    if not lock:
        raise Malformed("the lock has no repo lines")
    return lock


def read_records(stream):
    """Return {pod: [text, ...]} from "<pod>\\t<text>" lines."""
    pods = {}
    for n, raw in enumerate(stream, 1):
        line = raw.rstrip("\n").rstrip("\r")
        if "\t" not in line:
            raise Malformed("input line %d has no tab: %r" % (n, line))
        pod, text = line.split("\t", 1)
        if not pod:
            raise Malformed("input line %d has no pod name" % n)
        texts = pods.setdefault(pod, [])
        if text != "#pod":
            texts.append(text)
    return pods


def judge(texts, lock, helm):
    """Return (state, details) for one pod's texts."""
    loader = [t[len(PREFIX):] for t in texts if t.startswith(PREFIX)]
    if not loader:
        return "NO-LINE", "no bundle-loader line"
    sources = {}
    extras = []
    other = []
    for t in loader:
        if t.startswith("source "):
            fields = t[len("source "):].split()
            if len(fields) < 2:
                other.append(t)
                continue
            sources.setdefault(fields[0], []).append(fields[1])
            if len(fields) > 2:
                extras.append((fields[0], fields[1], " ".join(fields[2:])))
        elif t != NONE_TEXT:
            other.append(t)
    if not sources:
        if NONE_TEXT in loader:
            return "NAMES-NONE", "this bundle names no sources"
        return "DIFFERS", "unrecognised loader line: %s" % other[0]
    diffs = []
    for repo, want in lock.items():
        got = sources.get(repo)
        if not got:
            diffs.append("%s missing want %s" % (repo, want))
        elif any(g != want for g in got):
            bad = [g for g in got if g != want][0]
            diffs.append("%s %s want %s" % (repo, bad, want))
    for repo, sha, extra in extras:
        diffs.append("%s %s %s want no third field" % (repo, sha, extra))
    for t in other:
        diffs.append("unrecognised loader line: %s" % t)
    got = sources.get("helm")
    if not got:
        diffs.append("helm missing want %s" % helm)
    elif any(g != helm for g in got):
        bad = [g for g in got if g != helm][0]
        diffs.append("helm %s want %s" % (bad, helm))
    if diffs:
        return "DIFFERS", "; ".join(diffs)
    return "OK", "helm %s" % helm


def main(argv):
    ap = argparse.ArgumentParser(description="Compare pods' printed bundle sources with the lock.")
    ap.add_argument("--lock", required=True, help="path of bundle-sources.lock")
    ap.add_argument("--helm", help="the helm commit every pod must have printed (required)")
    args = ap.parse_args(argv)
    if args.helm is None:
        print("ERROR: --helm is required: without the chart commit a pod's helm line "
              "would go unchecked; nothing was read", file=sys.stderr)
        return 2
    if not HEX40.match(args.helm):
        print("ERROR: --helm must be 40 lowercase hex", file=sys.stderr)
        return 2
    try:
        lock = read_lock(args.lock)
        pods = read_records(sys.stdin)
    except (Malformed, OSError) as e:
        print("ERROR: %s" % e, file=sys.stderr)
        return 2
    if not pods:
        print("ERROR: no pods in the input; nothing was checked", file=sys.stderr)
        return 2
    counts = {"OK": 0, "DIFFERS": 0, "NAMES-NONE": 0, "NO-LINE": 0}
    for pod in sorted(pods):
        state, details = judge(pods[pod], lock, args.helm)
        counts[state] += 1
        print("%s %s %s" % (pod, state, details))
    print("pods %d, ok %d, differs %d, names-none %d, no-line %d" % (
        len(pods), counts["OK"], counts["DIFFERS"], counts["NAMES-NONE"], counts["NO-LINE"]))
    return 0 if counts["OK"] == len(pods) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
