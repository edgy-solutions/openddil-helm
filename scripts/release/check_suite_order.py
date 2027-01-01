#!/usr/bin/env python3
"""Check that a suite is made of default-branch builds.

Usage: check_suite_order.py MANIFEST [--fixtures DIR]

For each images[] entry and the bundle, read the SLSA provenance at the listed
digest (find_build.provenance) and check:
  1. github_repository is the entry's repo
  2. github_workflow_sha is the entry's commit
  3. github_event_name is push or workflow_dispatch
  4. github_ref (an internalParameters key) is refs/heads/<default branch> or a tag ref
  5. the commit is on the default branch (compare <default>...<commit> is
     identical or behind)
Each bundle source commit and chart.commit get check 5 only.

Verdicts: DEFAULT-BRANCH-BUILD, NOT-ON-DEFAULT, BUILT-FROM <ref>,
WRONG-BUILD <which check>, UNREAD <reason>. A source or chart commit that
passes check 5 is reported as DEFAULT-BRANCH-BUILD.
Exit 0 on pass, 1 on any other verdict, 2 on bad input.
"""
import argparse
import os
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_common as rc  # noqa: E402
import check_suite_manifest  # noqa: E402
from find_build import provenance  # noqa: E402

ORG = "edgy-solutions/"
HELM_REPO = ORG + "openddil-helm"
# bundle.sources key -> GitHub repo
SOURCE_REPOS = {
    "contracts": ORG + "openddil-contracts",
    "demo": ORG + "openddil-demo",
    "stack": ORG + "openddil-stack",
    "tactical-agents": ORG + "openddil-tactical-agents",
    "helm": HELM_REPO,
}
OK = "DEFAULT-BRANCH-BUILD"


def on_default(repo, commit, cache):
    """Return (True|False, None) or (None, reason)."""
    if not commit:
        return None, "no commit"
    if repo not in cache:
        cache[repo] = rc.fetch("defaultbranch", repo)
    branch = cache[repo]
    if not branch:
        return None, "default branch of %s not answered" % repo
    r = rc.fetch("compare", "%s:%s...%s" % (repo, branch, commit))
    status = (r or {}).get("status")
    if not status:
        return None, "compare %s...%s not answered" % (branch, commit[:7])
    return status in ("identical", "behind"), None


def check_build(image, digest, repo, commit, cache):
    try:
        params, _, _ = provenance(image, digest)
    except ValueError as e:
        return "UNREAD " + str(e)
    if not params:
        return "UNREAD no provenance parameters"
    if params.get("github_repository") != repo:
        return "WRONG-BUILD 1 github_repository %r" % params.get("github_repository")
    if params.get("github_workflow_sha") != commit:
        return "WRONG-BUILD 2 github_workflow_sha %r" % params.get("github_workflow_sha")
    if params.get("github_event_name") not in ("push", "workflow_dispatch"):
        return "WRONG-BUILD 3 github_event_name %r" % params.get("github_event_name")
    ref = params.get("github_ref")
    if not ref:
        return "UNREAD provenance has no github_ref"
    if cache.get(repo) is None:
        cache[repo] = rc.fetch("defaultbranch", repo)
    branch = cache[repo]
    if not branch:
        return "UNREAD default branch of %s not answered" % repo
    if ref != "refs/heads/" + branch and not ref.startswith("refs/tags/"):
        return "BUILT-FROM " + ref
    ok, why = on_default(repo, commit, cache)
    if ok is None:
        return "UNREAD " + why
    return OK if ok else "NOT-ON-DEFAULT"


def check_commit(repo, commit, cache):
    ok, why = on_default(repo, commit, cache)
    if ok is None:
        return "UNREAD " + why
    return OK if ok else "NOT-ON-DEFAULT"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("manifest")
    ap.add_argument("--fixtures", default=None)
    a = ap.parse_args()
    rc.configure(fixtures=a.fixtures)
    try:
        errs = check_suite_manifest.check(a.manifest)
        if not errs:
            with open(a.manifest, encoding="utf-8") as f:
                m = yaml.safe_load(f)
    except (OSError, yaml.YAMLError) as e:
        errs = [str(e)]
    if errs:
        for e in errs:
            print("BAD INPUT: " + e)
        return 2
    cache = {}
    rows = []
    for i in m["images"]:
        ref = "%s/%s" % (rc.REGISTRY, i["name"])
        rows.append(("image " + i["name"],
                     check_build(ref, i["digest"], i["repo"], i["commit"], cache)))
    b = m["bundle"]
    src = b["sources"]
    rows.append(("bundle", check_build("%s/runtime-bundle" % rc.REGISTRY, b["digest"],
                                       HELM_REPO, src.get("helm", ""), cache)))
    for name in sorted(src):
        repo = SOURCE_REPOS.get(name)
        if repo is None:
            rows.append(("source " + name, "UNREAD no repo known for source " + name))
        else:
            rows.append(("source " + name, check_commit(repo, src[name], cache)))
    rows.append(("chart", check_commit(HELM_REPO, m["chart"]["commit"], cache)))

    counts = {}
    for label, v in rows:
        print("%s: %s" % (label, v))
        k = v.split(" ")[0]
        counts[k] = counts.get(k, 0) + 1
    print("counts: " + ", ".join("%s=%d" % kv for kv in sorted(counts.items())))
    bad = sum(n for k, n in counts.items() if k != OK)
    if bad:
        print("SUITE-ORDER: FAIL (%d of %d entries not %s)" % (bad, len(rows), OK))
        return 1
    print("SUITE-ORDER: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
