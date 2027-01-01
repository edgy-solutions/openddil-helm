#!/usr/bin/env python3
"""Unit tests for the ranOn manifest key, --require-ran and record_lab_ran.py."""
import copy
import datetime
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
REL = os.path.join(HERE, "..", "release")
ROOT = os.path.join(HERE, "..", "..")
sys.path.insert(0, REL)
import check_suite_manifest as csm  # noqa: E402

RECORD = os.path.join(REL, "record_lab_ran.py")
CHECKER = os.path.join(REL, "check_suite_manifest.py")
NOW = datetime.datetime(2027, 1, 1, 12, 0, 0)
H1, H2 = "a" * 64, "b" * 64

BASE = {
    "suite": "v2.0.0-rc1", "status": "proposed", "promotedFrom": "",
    "chart": {"name": "openddil-demo", "version": "0.1.1", "commit": ""},
    "bundle": {"image": "ghcr.io/edgy-solutions/openddil/runtime-bundle",
               "digest": "sha256:" + "1" * 64, "loaderPins": [], "sources": {"demo": "2" * 40}},
    "images": [{"name": "projector", "image": "ghcr.io/edgy-solutions/openddil/projector",
                "digest": "sha256:" + "3" * 64, "repo": "x/y", "commit": "4" * 40, "tag": "v2.0.0-rc1"}],
    "blockers": ["x"],
}


def entry(**kw):
    e = {"lab": "lab-a", "chartRevision": 3, "readAt": "2027-01-01T11:00:00Z",
         "podsSha256": H1, "resultSha256": H2, "verdict": "PASS"}
    e.update(kw)
    return e


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def write(self, name, text):
        p = os.path.join(self.tmp.name, name)
        with open(p, "w") as f:
            f.write(text)
        return p

    def run_check(self, ran="absent", require=False):
        m = copy.deepcopy(BASE)
        if ran != "absent":
            m["ranOn"] = ran
        p = self.write("suite-v2.0.0-rc1.yaml", yaml.safe_dump(m))
        return csm.check(p, require, NOW)


class RanOnRules(Base):
    def has(self, errs, text):
        self.assertTrue(any(text in e for e in errs), errs)

    def test_absent_and_empty_pass(self):
        self.assertEqual(self.run_check(), [])
        self.assertEqual(self.run_check([]), [])

    def test_good_entry(self):
        self.assertEqual(self.run_check([entry()]), [])

    def test_not_a_list(self):
        self.has(self.run_check({"lab": "a"}), "not a list")

    def test_entry_not_mapping(self):
        self.has(self.run_check(["x"]), "not a mapping")

    def test_unknown_key(self):
        self.has(self.run_check([entry(extra=1)]), "unknown key extra")

    def test_missing_key(self):
        for k in ("lab", "chartRevision", "readAt", "podsSha256", "resultSha256", "verdict"):
            e = entry()
            del e[k]
            self.has(self.run_check([e]), "missing " + k)

    def test_bad_lab(self):
        for v in ("", "Lab", "-a", "a_b", "a" * 65, 5):
            self.has(self.run_check([entry(lab=v)]), "lab is not")
        self.assertEqual(self.run_check([entry(lab="a" * 64)]), [])

    def test_revision_zero_and_bad(self):
        for v in (0, -1, "3", 1.5, True):
            self.has(self.run_check([entry(chartRevision=v)]), "chartRevision")
        self.assertEqual(self.run_check([entry(chartRevision=1)]), [])

    def test_bad_time(self):
        for v in ("2027-01-01 11:00:00", "2027-01-01T11:00:00", "2027-01-01T11:00:00+00:00",
                  "2027-13-01T11:00:00Z", "x"):
            self.has(self.run_check([entry(readAt=v)]), "readAt is not")

    def test_unquoted_time_is_rejected(self):
        p = self.write("suite-v2.0.0-rc1.yaml", yaml.safe_dump(BASE) +
                       "ranOn:\n- {lab: a, chartRevision: 1, readAt: 2027-01-01T11:00:00Z, podsSha256: %s, resultSha256: %s, verdict: PASS}\n" % (H1, H2))
        self.has(csm.check(p, False, NOW), "readAt is not")

    def test_future_time(self):
        self.has(self.run_check([entry(readAt="2027-01-01T12:10:01Z")]), "in the future")
        self.assertEqual(self.run_check([entry(readAt="2027-01-01T12:10:00Z")]), [])

    def test_order(self):
        a, b = entry(readAt="2027-01-01T10:00:00Z"), entry(readAt="2027-01-01T11:00:00Z")
        self.assertEqual(self.run_check([a, b]), [])
        self.assertEqual(self.run_check([a, a]), [])
        self.has(self.run_check([b, a]), "earlier")

    def test_bad_hashes(self):
        for k in ("podsSha256", "resultSha256"):
            for v in ("A" * 64, "a" * 63, "sha256:" + "a" * 64, 5):
                self.has(self.run_check([entry(**{k: v})]), k)

    def test_bad_verdict(self):
        for v in ("pass", "MATCH", None):
            self.has(self.run_check([entry(verdict=v)]), "verdict")

    def test_any_status(self):
        for st in ("tagged", "promoted"):
            m = copy.deepcopy(BASE)
            m.update(status=st, blockers=[], ranOn=[])
            m["chart"]["commit"] = "5" * 40
            p = self.write("suite-v2.0.0-rc1.yaml", yaml.safe_dump(m))
            self.assertEqual(csm.check(p, False, NOW), [])


class RequireRan(Base):
    def test_none(self):
        self.assertIn("no ranOn entry with verdict PASS", self.run_check(require=True))
        self.assertIn("no ranOn entry with verdict PASS", self.run_check([], require=True))

    def test_only_fail(self):
        self.assertIn("no ranOn entry with verdict PASS", self.run_check([entry(verdict="FAIL")], require=True))

    def test_one_pass(self):
        es = [entry(verdict="FAIL", readAt="2027-01-01T10:00:00Z"), entry()]
        self.assertEqual(self.run_check(es, require=True), [])

    def test_flag_via_cli(self):
        p = self.write("suite-v2.0.0-rc1.yaml", yaml.safe_dump(BASE))
        self.assertEqual(subprocess.run([sys.executable, CHECKER, p]).returncode, 0)
        r = subprocess.run([sys.executable, CHECKER, "--require-ran", p], capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no ranOn entry", r.stdout)


class Record(Base):
    def files(self, pods_hash_ok=True):
        pods = self.write("pods.json", '{"items": []}')
        h = sha(pods)
        res = self.write("result.json", json.dumps({
            "verdict": "PASS", "pods_sha256": h if pods_hash_ok else "0" * 64,
            "manifest_sha256": "c" * 64}))
        return pods, res, h

    def run_rec(self, pods, res, rev="7"):
        return subprocess.run([sys.executable, RECORD, "--result", res, "--pods", pods,
                               "--lab", "lab-b", "--revision", rev], capture_output=True, text=True)

    def test_match_prints_entry_the_checker_accepts(self):
        pods, res, h = self.files()
        r = self.run_rec(pods, res)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("c" * 64, r.stderr)
        e = yaml.safe_load(r.stdout)
        self.assertEqual(e["lab"], "lab-b")
        self.assertEqual(e["chartRevision"], 7)
        self.assertEqual(e["podsSha256"], h)
        self.assertEqual(e["resultSha256"], sha(res))
        self.assertEqual(e["verdict"], "PASS")
        text = yaml.safe_dump(BASE) + "ranOn:\n  - " + r.stdout
        p = self.write("suite-v2.0.0-rc1.yaml", text)
        self.assertEqual(csm.check(p, True), [])

    def test_mismatch_exit_2(self):
        pods, res, _ = self.files(pods_hash_ok=False)
        r = self.run_rec(pods, res)
        self.assertEqual(r.returncode, 2)
        self.assertEqual(r.stdout, "")

    def test_unreadable_result_exit_2(self):
        pods, _, _ = self.files()
        bad = self.write("bad.json", "{}")
        self.assertEqual(self.run_rec(pods, bad).returncode, 2)


class RealManifests(unittest.TestCase):
    def test_real_manifests_pass_without_flag(self):
        for n in ("suite-v2.0.0.yaml", "suite-v2.0.0-rc1.yaml"):
            self.assertEqual(csm.check(os.path.join(ROOT, "release", n)), [], n)


if __name__ == "__main__":
    unittest.main()
