#!/usr/bin/env python3
"""Check that the chart's values pin what a suite manifest lists. Offline.

Usage:
  check_values_pins.py --manifest release/suite-vX.yaml --values openddil-demo/values.yaml
                       [--values overlay.yaml]...

Values files are deep-merged in order, the later one winning (mappings merge, lists are
replaced whole), as helm does. Every image block is then read:

  * with a `name` key: an own image, matched by name to manifest images[] (the last path
    part of images[].image) and to the bundle (name runtime-bundle);
  * with a `repository` key, in a mapping of any name (image, utilities.atlas, ...): a
    third-party image, matched to thirdParty[] on the
    repository with docker.io/ and docker.io/library/ stripped.

Verdicts, one line per values block (ABSENT: one line per manifest entry with no block):
  PINNED, DIFFERENT, UNPINNED, ABSENT (note), UNLISTED (note), UNPINNED-AS-LISTED (an
  unpinned third-party entry whose block is empty and whose tag agrees),
  PINNED-BUT-MANIFEST-SAYS-NOT, TAG-DIFFERS (unpinned entries only).

Exit 0: no failing verdict. Exit 1: DIFFERENT, UNPINNED, PINNED-BUT-MANIFEST-SAYS-NOT or
TAG-DIFFERS. Exit 2: bad input, or a manifest that fails check_suite_manifest.check().
"""
import argparse
import os
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_suite_manifest  # noqa: E402

FAILING = ("DIFFERENT", "UNPINNED", "PINNED-BUT-MANIFEST-SAYS-NOT", "TAG-DIFFERS")
ORDER = ("PINNED", "UNPINNED-AS-LISTED", "ABSENT", "UNLISTED") + FAILING
BUNDLE_NAME = "runtime-bundle"


class BadInput(Exception):
    pass


def deep_merge(base, over):
    if isinstance(base, dict) and isinstance(over, dict):
        out = dict(base)
        for k, v in over.items():
            out[k] = deep_merge(base[k], v) if k in base else v
        return out
    return over


def load_yaml(path):
    try:
        with open(path, encoding="utf-8") as f:
            return yaml.safe_load(f)
    except (OSError, yaml.YAMLError) as e:
        raise BadInput("cannot read %s: %s" % (path, e))


def walk_images(node, path="", key=None):
    """Yield (path, block) once for every image block: a mapping with a `repository` key,
    whatever it is named (image, utilities.atlas, ...), or an `image` mapping with a `name`."""
    if isinstance(node, dict):
        if "repository" in node or (key == "image" and "name" in node):
            yield path, node
        for k, v in node.items():
            yield from walk_images(v, "%s.%s" % (path, k) if path else str(k), k)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            yield from walk_images(v, "%s[%d]" % (path, i), None)


def normalise(repo):
    repo = (repo or "").strip()
    for pre in ("docker.io/library/", "docker.io/"):
        if repo.startswith(pre):
            return repo[len(pre):]
    return repo


def s(v):
    return "" if v is None else str(v)


def short(d):
    return d[:19] if d else "(empty)"


def run(manifest_path, values_paths):
    try:
        errs = check_suite_manifest.check(manifest_path)
    except Exception as e:
        raise BadInput("cannot read manifest: %s" % e)
    if errs:
        raise BadInput("manifest fails check_suite_manifest: " + "; ".join(errs))
    m = load_yaml(manifest_path)
    merged = {}
    for p in values_paths:
        v = load_yaml(p)
        if not isinstance(v, dict):
            raise BadInput("%s is not a mapping" % p)
        merged = deep_merge(merged, v)

    own = {}  # name -> digest
    for i in m.get("images") or []:
        own[i["image"].rstrip("/").rsplit("/", 1)[-1]] = s(i["digest"])
    own[BUNDLE_NAME] = s(m["bundle"]["digest"])
    third = {}
    for t in m.get("thirdParty") or []:
        third[normalise(t["image"])] = t

    rows = []  # (manifest name, values path, verdict, detail)
    seen_own, seen_third = set(), set()
    for path, blk in walk_images(merged):
        if "name" in blk:
            name = s(blk["name"])
            dig = s(blk.get("digest"))
            if name not in own:
                rows.append((name, path, "UNLISTED", short(dig)))
                continue
            seen_own.add(name)
            want = own[name]
            if dig == want:
                rows.append((name, path, "PINNED", short(dig)))
            elif dig:
                rows.append((name, path, "DIFFERENT", "values %s manifest %s" % (short(dig), short(want))))
            else:
                rows.append((name, path, "UNPINNED", "manifest %s" % short(want)))
        elif "repository" in blk:
            repo = normalise(s(blk["repository"]))
            t = third.get(repo) if repo else None
            dig = s(blk.get("digest"))
            if t is None:
                rows.append((repo or "(empty repository)", path, "UNLISTED", short(dig)))
                continue
            seen_third.add(repo)
            name, want = t["name"], s(t["digest"])
            if t.get("pinned") is True:
                if dig == want:
                    rows.append((name, path, "PINNED", short(dig)))
                elif dig:
                    rows.append((name, path, "DIFFERENT", "values %s manifest %s" % (short(dig), short(want))))
                else:
                    rows.append((name, path, "UNPINNED", "manifest %s" % short(want)))
            else:
                if dig:
                    rows.append((name, path, "PINNED-BUT-MANIFEST-SAYS-NOT",
                                 "values %s, manifest pinned: false" % short(dig)))
                elif s(blk.get("tag")) != s(t.get("tag")):
                    rows.append((name, path, "TAG-DIFFERS",
                                 "values tag %s manifest tag %s" % (s(blk.get("tag")), s(t.get("tag")))))
                else:
                    rows.append((name, path, "UNPINNED-AS-LISTED", "tag %s" % s(t.get("tag"))))
    for name in own:
        if name not in seen_own:
            rows.append((name, "-", "ABSENT", "manifest %s" % short(own[name])))
    for repo, t in third.items():
        if repo not in seen_third:
            rows.append((t["name"], "-", "ABSENT", "manifest %s" % short(s(t["digest"]))))
    return rows


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--values", action="append", required=True)
    args = ap.parse_args(argv)
    try:
        rows = run(args.manifest, args.values)
    except BadInput as e:
        print("error: %s" % e, file=sys.stderr)
        return 2
    for name, path, verdict, detail in rows:
        print("%s  %s  %s  %s" % (name, path, verdict, detail))
    counts = {}
    for r in rows:
        counts[r[2]] = counts.get(r[2], 0) + 1
    for v in ORDER:
        print("%s: %d" % (v, counts.get(v, 0)))
    bad = [r[2] for r in rows if r[2] in FAILING]
    if bad:
        print("VALUES-PINS: FAIL (%d: %s)" % (len(bad), ", ".join(sorted(set(bad)))))
        return 1
    print("VALUES-PINS: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
