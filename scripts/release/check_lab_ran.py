#!/usr/bin/env python3
"""Check which image digests a lab ran against a suite manifest. Offline.

Usage:
  check_lab_ran.py --pods PODS.json --manifest release/suite-vX.yaml
                   [--mirror FROM=TO]... [--require-all] [--json OUT.json]

PODS.json is the saved output of a read-only pod listing, with or without -A:

  kubectl get pods -A -o json > PODS.json

(a List or PodList with `items`). The script reads no cluster and no network. From each
pod it reads only metadata.namespace, metadata.name, spec.*Containers[].name/image and
status.*Statuses[].name/image/imageID; env and volumes are never read.

Each container is one row. Verdicts: MATCH, DIFFERENT, NOT-IN-MANIFEST, READ, UNLISTED,
UNREAD, NOT-STARTED. Exit 0: every row is MATCH, READ or UNLISTED (or an UNREAD or
NOT-STARTED row on an unpinned third-party image). Exit 1: any failing row, or an unused
manifest entry with --require-all. Exit 2: bad input or a manifest that fails
check_suite_manifest.
"""
import argparse
import hashlib
import json
import os
import re
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_suite_manifest  # noqa: E402

OWN_PREFIX = "ghcr.io/edgy-solutions/openddil/"
REPO_DIGEST = re.compile(r"^(?P<repo>[^@\s]+)@(?P<digest>sha256:[0-9a-f]{64})$")
KINDS = (("containers", "containerStatuses", "main"),
         ("initContainers", "initContainerStatuses", "init"),
         ("ephemeralContainers", "ephemeralContainerStatuses", "ephemeral"))
ALWAYS_FAIL = {"DIFFERENT", "NOT-IN-MANIFEST"}
WEAK_FAIL = {"UNREAD", "NOT-STARTED"}


def normalise(repo):
    if repo.startswith("docker.io/"):
        repo = repo[len("docker.io/"):]
    if repo.startswith("library/"):
        repo = repo[len("library/"):]
    return repo


def apply_mirrors(repo, mirrors):
    for frm, to in mirrors:
        if repo == frm or repo.startswith(frm + "/"):
            repo = to + repo[len(frm):]
    return repo


def image_repo(image):
    """Repo part of an image reference: no digest, no tag."""
    image = (image or "").split("@", 1)[0]
    last = image.rsplit("/", 1)[-1]
    if ":" in last:
        image = image[:image.rindex(":")]
    return image


def read_image_id(image_id):
    s = image_id or ""
    for p in ("docker-pullable://", "docker://"):
        if s.startswith(p):
            s = s[len(p):]
    m = REPO_DIGEST.match(s)
    return (m.group("repo"), m.group("digest")) if m else (None, None)


def sha256_file(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def build_rows(items, mirrors):
    rows = []
    for pod in items:
        meta = pod.get("metadata") or {}
        spec = pod.get("spec") or {}
        status = pod.get("status") or {}
        for spec_key, status_key, kind in KINDS:
            sts = {s.get("name"): s for s in status.get(status_key) or []}
            names = []
            for c in spec.get(spec_key) or []:
                names.append(c.get("name"))
                if c.get("name") not in sts:
                    sts[c.get("name")] = {"name": c.get("name"), "image": c.get("image"), "_nostatus": True}
            for n in sts:
                if n not in names and not sts[n].get("_nostatus"):
                    names.append(n)
            for n in names:
                st = sts[n]
                row = {"namespace": meta.get("namespace", ""), "pod": meta.get("name", ""),
                       "container": n, "kind": kind, "repo": "", "digest": "",
                       "verdict": "", "note": ""}
                if st.get("_nostatus"):
                    row["repo"] = apply_mirrors(normalise(image_repo(st.get("image"))), mirrors)
                    row["verdict"] = "NOT-STARTED"
                    row["note"] = "no container status"
                else:
                    repo, digest = read_image_id(st.get("imageID"))
                    if repo is None:
                        row["repo"] = apply_mirrors(normalise(image_repo(st.get("image"))), mirrors)
                        row["verdict"] = "UNREAD"
                        row["note"] = "imageID is not a repo digest"
                    else:
                        row["repo"] = apply_mirrors(normalise(repo), mirrors)
                        row["digest"] = digest
                rows.append(row)
    return rows


def judge(rows, m):
    own = {normalise(m["bundle"]["image"]): ("bundle", m["bundle"]["digest"])}
    for im in m["images"] or []:
        own[normalise(im["image"])] = (im["name"], im["digest"])
    tp = {normalise(t["image"]): t for t in m.get("thirdParty") or []}
    used = set()
    for r in rows:
        repo = r["repo"]
        is_own = repo.startswith(OWN_PREFIX)
        entry = tp.get(repo)
        r["_fail_class"] = is_own or bool(entry and entry["pinned"])
        if r["verdict"] in WEAK_FAIL:
            continue
        d = r["digest"]
        if is_own:
            if repo in own:
                name, want = own[repo]
                r["verdict"] = "MATCH" if d == want else "DIFFERENT"
                if d != want:
                    r["note"] = "manifest %s has %s" % (name, want[:19])
                used.add(name)
            else:
                r["verdict"] = "NOT-IN-MANIFEST"
        elif entry is not None:
            if entry["pinned"]:
                r["verdict"] = "MATCH" if d == entry["digest"] else "DIFFERENT"
            else:
                r["verdict"] = "READ"
                r["note"] = "same as recorded" if d == entry["digest"] else "differs from recorded"
        else:
            r["verdict"] = "UNLISTED"
    # a used name counts only for MATCH or DIFFERENT rows; recompute defensively
    unused = [n for n in ["bundle"] + [i["name"] for i in m["images"] or []] if n not in used]
    return unused


def row_fails(r):
    v = r["verdict"]
    return v in ALWAYS_FAIL or (v in WEAK_FAIL and r["_fail_class"])


def main(argv):
    ap = argparse.ArgumentParser(description="Check what a lab ran against a suite manifest.")
    ap.add_argument("--pods", required=True)
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--mirror", action="append", default=[], metavar="FROM=TO")
    ap.add_argument("--require-all", action="store_true")
    ap.add_argument("--json", dest="json_out")
    a = ap.parse_args(argv)

    mirrors = []
    for mv in a.mirror:
        if "=" not in mv:
            print("bad --mirror %r, want FROM=TO" % mv)
            return 2
        frm, to = mv.split("=", 1)
        mirrors.append((frm.rstrip("/"), to.rstrip("/")))

    try:
        errs = check_suite_manifest.check(a.manifest)
    except Exception as e:
        errs = ["cannot read: %s" % e]
    if errs:
        for e in errs:
            print("%s: %s" % (a.manifest, e))
        return 2
    with open(a.manifest, encoding="utf-8") as f:
        m = yaml.safe_load(f)
    try:
        with open(a.pods, encoding="utf-8") as f:
            pods = json.load(f)
        items = pods["items"]
        if not isinstance(items, list):
            raise ValueError("items is not a list")
    except Exception as e:
        print("%s: cannot read pods: %s" % (a.pods, e))
        return 2

    rows = build_rows(items, mirrors)
    unused = judge(rows, m)
    counts = {}
    for r in rows:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    failing = [r for r in rows if row_fails(r)]
    fail = bool(failing) or (a.require_all and bool(unused))
    pods_sha, man_sha = sha256_file(a.pods), sha256_file(a.manifest)
    suite = str(m["suite"])

    print("pods sha256:     %s" % pods_sha)
    print("manifest sha256: %s" % man_sha)
    print("suite: %s" % suite)
    print("pods: %d" % len(items))
    for r in rows:
        print("\t".join([r["namespace"], r["pod"], r["container"], r["kind"], r["repo"],
                         r["digest"][:19], r["verdict"], r["note"]]))
    for v in sorted(counts):
        print("%s: %d" % (v, counts[v]))
    if unused:
        print("unused manifest entries (no row matched): %s" % ", ".join(unused))
    if fail:
        vs = sorted({r["verdict"] for r in failing})
        if a.require_all and unused:
            vs.append("UNUSED")
        k = len(failing) + (len(unused) if a.require_all else 0)
        print("LAB-RAN: FAIL (%d of %d: %s)" % (k, len(rows), ", ".join(vs)))
    else:
        print("LAB-RAN: PASS (%d containers, suite %s)" % (len(rows), suite))

    if a.json_out:
        out = {"suite": suite, "pods_sha256": pods_sha, "manifest_sha256": man_sha,
               "rows": [{k: v for k, v in r.items() if not k.startswith("_")} for r in rows],
               "counts": counts, "unused": unused, "verdict": "FAIL" if fail else "PASS"}
        with open(a.json_out, "w", encoding="utf-8") as f:
            json.dump(out, f, sort_keys=True, indent=2)
            f.write("\n")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
