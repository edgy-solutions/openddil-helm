#!/usr/bin/env python3
"""Tests for scripts/release/check_lab_ran.py. Fixtures follow release/suite-v2.0.0.yaml.

Run: python3 scripts/tests/test_check_lab_ran.py   (no cluster, no container, no port)
"""
import contextlib
import hashlib
import io
import json
import os
import shutil
import sys
import tempfile
import unittest

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "scripts", "release"))
import check_lab_ran  # noqa: E402

MANIFEST = os.path.join(ROOT, "release", "suite-v2.0.0.yaml")
with open(MANIFEST, encoding="utf-8") as _f:
    M = yaml.safe_load(_f)

OTHER = "sha256:" + "ab" * 32
CONFIG_ID = "sha256:" + "cd" * 32


def tp(name):
    return next(t for t in M["thirdParty"] if t["name"] == name)


PINNED = tp("postgres")
UNPINNED = tp("redpanda")


def cstat(name, image, image_id):
    return {"name": name, "image": image, "imageID": image_id}


def pod(name, statuses=(), init=(), spec_extra=(), env=None):
    c = {"name": "c"}
    if env:
        c["env"] = env
    return {"metadata": {"namespace": "ns", "name": name},
            "spec": {"containers": [{"name": s["name"], "image": s["image"]} for s in statuses] + list(spec_extra),
                     "initContainers": [{"name": s["name"], "image": s["image"]} for s in init]},
            "status": {"containerStatuses": list(statuses), "initContainerStatuses": list(init)}}


def ref(image, digest, prefix=""):
    return cstat("c-" + image.replace("/", "-"), image + ":tag", "%s%s@%s" % (prefix, image, digest))


def full_lab():
    pods = []
    for im in M["images"]:
        pods.append(pod("p-" + im["name"], [ref(im["image"], im["digest"])]))
    pods.append(pod("p-bundle", init=[ref(M["bundle"]["image"], M["bundle"]["digest"])]))
    pods.append(pod("p-pg", [ref(PINNED["image"], PINNED["digest"])]))
    return pods


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d)

    def run_check(self, pods, *extra, manifest=MANIFEST, raw=None):
        p = os.path.join(self.d, "pods.json")
        with open(p, "w") as f:
            f.write(raw if raw is not None else json.dumps({"kind": "List", "items": pods}))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = check_lab_ran.main(["--pods", p, "--manifest", manifest] + list(extra))
        return rc, out.getvalue()

    def test_01_all_match(self):
        rc, out = self.run_check(full_lab())
        self.assertEqual(rc, 0, out)
        self.assertIn("LAB-RAN: PASS (%d containers, suite v2.0.0)" % (len(M["images"]) + 2), out)
        self.assertNotIn("DIFFERENT", out)

    def test_02_own_different(self):
        pods = full_lab()
        im = M["images"][0]
        pods.append(pod("bad", [ref(im["image"], OTHER)]))
        rc, out = self.run_check(pods)
        self.assertEqual(rc, 1)
        self.assertIn("DIFFERENT", out)
        self.assertIn("LAB-RAN: FAIL", out)

    def test_03_docker_pullable(self):
        im = M["images"][0]
        rc, out = self.run_check([pod("p", [ref(im["image"], im["digest"], "docker-pullable://")])])
        self.assertEqual(rc, 0, out)
        self.assertIn("MATCH", out)
        rc, out = self.run_check([pod("p", [ref(im["image"], im["digest"], "docker://")])])
        self.assertEqual(rc, 0, out)

    def test_04_config_id_own(self):
        im = M["images"][0]
        rc, out = self.run_check([pod("p", [cstat("c", im["image"] + ":t", CONFIG_ID)])])
        self.assertEqual(rc, 1)
        self.assertIn("UNREAD", out)
        self.assertIn("imageID is not a repo digest", out)

    def test_05_config_id_unpinned_third_party(self):
        rc, out = self.run_check([pod("p", [cstat("c", UNPINNED["image"] + ":t", CONFIG_ID)])])
        self.assertEqual(rc, 0, out)
        self.assertIn("UNREAD", out)
        self.assertNotIn("\tREAD\t", out)

    def test_06_pinned_third_party_different(self):
        rc, out = self.run_check([pod("p", [ref(PINNED["image"], OTHER)])])
        self.assertEqual(rc, 1)
        self.assertIn("DIFFERENT", out)

    def test_07_unpinned_third_party_different(self):
        rc, out = self.run_check([pod("p", [ref(UNPINNED["image"], OTHER)])])
        self.assertEqual(rc, 0, out)
        self.assertIn("READ", out)
        self.assertIn("differs from recorded", out)
        rc, out = self.run_check([pod("p", [ref(UNPINNED["image"], UNPINNED["digest"])])])
        self.assertIn("same as recorded", out)

    def test_08_own_not_in_manifest(self):
        rc, out = self.run_check([pod("p", [ref("ghcr.io/edgy-solutions/openddil/nonesuch", OTHER)])])
        self.assertEqual(rc, 1)
        self.assertIn("NOT-IN-MANIFEST", out)

    def test_09_not_started(self):
        im = M["images"][0]
        p = pod("p", [])
        p["spec"]["containers"] = [{"name": "c", "image": im["image"] + ":v2.0.0"}]
        rc, out = self.run_check([p])
        self.assertEqual(rc, 1)
        self.assertIn("NOT-STARTED", out)
        # unpinned third party not started does not fail
        p["spec"]["containers"] = [{"name": "c", "image": UNPINNED["image"] + ":1"}]
        rc, out = self.run_check([p])
        self.assertEqual(rc, 0, out)
        self.assertIn("NOT-STARTED", out)

    def test_10_mirror(self):
        im = M["images"][0]
        mirrored = im["image"].replace("ghcr.io/edgy-solutions/openddil", "artifactory.example/edgy-solutions/openddil")
        pods = [pod("p", [ref(mirrored, im["digest"])])]
        rc, out = self.run_check(pods)
        self.assertEqual(rc, 0, out)  # UNLISTED third party, not a match
        self.assertIn("UNLISTED", out)
        rc, out = self.run_check(pods, "--mirror",
                                 "artifactory.example/edgy-solutions/openddil=ghcr.io/edgy-solutions/openddil")
        self.assertEqual(rc, 0, out)
        self.assertIn("MATCH", out)
        self.assertNotIn("UNLISTED", out)

    def test_11_docker_io_library(self):
        for form in ("docker.io/library/postgres", "library/postgres", "postgres"):
            rc, out = self.run_check([pod("p", [ref(form, PINNED["digest"])])])
            self.assertEqual(rc, 0, form + out)
            self.assertIn("MATCH", out)

    def test_12_require_all(self):
        im = M["images"][0]
        pods = [pod("p", [ref(im["image"], im["digest"])])]
        rc, out = self.run_check(pods)
        self.assertEqual(rc, 0, out)
        self.assertIn("unused manifest entries", out)
        rc, out = self.run_check(pods, "--require-all")
        self.assertEqual(rc, 1)
        rc, out = self.run_check(full_lab(), "--require-all")
        self.assertEqual(rc, 0, out)

    def test_13_bad_input(self):
        rc, _ = self.run_check([], raw="{not json")
        self.assertEqual(rc, 2)
        rc, _ = self.run_check([], raw=json.dumps({"kind": "List"}))
        self.assertEqual(rc, 2)
        bad = os.path.join(self.d, "suite-v9.0.0.yaml")
        m = dict(M)
        m["bundle"] = dict(M["bundle"], digest="sha256:short")
        with open(bad, "w") as f:
            yaml.safe_dump(m, f)
        rc, out = self.run_check(full_lab(), manifest=bad)
        self.assertEqual(rc, 2)
        self.assertIn("bundle.digest malformed", out)

    def test_14_json(self):
        jp = os.path.join(self.d, "out.json")
        rc, _ = self.run_check(full_lab(), "--json", jp)
        self.assertEqual(rc, 0)
        with open(jp, "rb") as f:
            raw = f.read()
        o = json.loads(raw)
        self.assertEqual(sorted(o), ["counts", "manifest_sha256", "pods_sha256", "rows", "suite", "unused", "verdict"])
        self.assertEqual(o["verdict"], "PASS")
        with open(MANIFEST, "rb") as f:
            self.assertEqual(o["manifest_sha256"], hashlib.sha256(f.read()).hexdigest())
        with open(os.path.join(self.d, "pods.json"), "rb") as f:
            self.assertEqual(o["pods_sha256"], hashlib.sha256(f.read()).hexdigest())
        rc, _ = self.run_check(full_lab(), "--json", jp)
        with open(jp, "rb") as f:
            self.assertEqual(f.read(), raw)

    def test_15_env_not_printed(self):
        im = M["images"][0]
        p = pod("p", [ref(im["image"], im["digest"])],
                env=[{"name": "TOKEN", "value": "SECRET-MARKER-1"}])
        p["spec"]["containers"][0]["env"] = [{"name": "TOKEN", "value": "SECRET-MARKER-1"}]
        p["spec"]["volumes"] = [{"name": "v", "secret": {"secretName": "SECRET-MARKER-1"}}]
        jp = os.path.join(self.d, "out.json")
        rc, out = self.run_check([p], "--json", jp)
        self.assertNotIn("SECRET-MARKER-1", out)
        with open(jp) as f:
            self.assertNotIn("SECRET-MARKER-1", f.read())


if __name__ == "__main__":
    unittest.main()
