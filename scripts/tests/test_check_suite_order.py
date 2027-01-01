"""Offline tests of scripts/release/check_suite_order.py. Fixtures in a temp folder."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
REL = ROOT / "scripts" / "release"
sys.path.insert(0, str(REL))
from release_common import REGISTRY, fixture_name  # noqa: E402

SCRIPT = str(REL / "check_suite_order.py")
REPO = "edgy-solutions/openddil-projector"
HELM = "edgy-solutions/openddil-helm"
C_IMG = "a" * 40
C_HELM = "b" * 40
C_CHART = "c" * 40
SRC = {"contracts": "1" * 40, "demo": "2" * 40, "stack": "3" * 40,
       "tactical-agents": "4" * 40, "helm": C_HELM}
D_IMG = "sha256:" + "1" * 64
D_BUN = "sha256:" + "2" * 64
SRC_REPO = {k: "edgy-solutions/openddil-" + k for k in SRC}


class Env:
    def __init__(self, base):
        self.base = base

    def put(self, kind, key, obj):
        with open(os.path.join(self.base, fixture_name(kind, key)), "w", encoding="utf-8") as f:
            json.dump(obj, f)

    def build(self, name, digest, repo, sha, event="push", ref="refs/heads/main", att=True, drop_ref=False):
        r = "%s/%s" % (REGISTRY, name)
        att_d = "sha256:e" + digest[8:]
        blob_d = "sha256:f" + digest[8:]
        entries = [{"digest": "sha256:" + "c" * 64, "annotations": {}}]
        if att:
            entries.append({"digest": att_d, "annotations": {"vnd.docker.reference.type": "attestation-manifest"}})
        self.put("manifest", "%s@%s" % (r, digest), {"manifests": entries})
        if not att:
            return
        self.put("manifest", "%s@%s" % (r, att_d), {"layers": [
            {"digest": blob_d, "annotations": {"in-toto.io/predicate-type": "https://slsa.dev/provenance/v1"}}]})
        params = {"github_repository": repo, "github_workflow_sha": sha,
                  "github_event_name": event, "github_run_id": "1"}
        if not drop_ref:
            params["github_ref"] = ref
        self.put("blob", "%s@%s" % (r, blob_d), {"predicate": {
            "buildDefinition": {"internalParameters": params},
            "runDetails": {"metadata": {"startedOn": "2026-12-01T00:00:00Z"}}}})

    def branch(self, repo, name="main"):
        self.put("defaultbranch", repo, name)

    def compare(self, repo, commit, status, base="main"):
        self.put("compare", "%s:%s...%s" % (repo, base, commit), {"status": status})

    def good(self):
        self.build("projector", D_IMG, REPO, C_IMG)
        self.build("runtime-bundle", D_BUN, HELM, C_HELM)
        self.branch(REPO)
        self.compare(REPO, C_IMG, "identical")
        for k, r in SRC_REPO.items():
            self.branch(r)
            self.compare(r, SRC[k], "behind")
        self.compare(HELM, C_CHART, "identical")


def manifest_text():
    m = {"suite": "v2.0.0", "status": "tagged", "promotedFrom": "",
         "chart": {"name": "openddil-demo", "version": "0.1.1", "commit": C_CHART},
         "bundle": {"image": REGISTRY + "/runtime-bundle", "digest": D_BUN, "loaderPins": [],
                    "sources": dict(SRC)},
         "images": [{"name": "projector", "image": REGISTRY + "/projector", "digest": D_IMG,
                     "repo": REPO, "commit": C_IMG, "tag": "projector/v2.0.0"}],
         "blockers": []}
    return yaml.safe_dump(m)


class SuiteOrder(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.fx = os.path.join(self.tmp.name, "fx")
        os.mkdir(self.fx)
        self.env = Env(self.fx)
        self.mpath = os.path.join(self.tmp.name, "suite.yaml")
        self.write_manifest(manifest_text())

    def write_manifest(self, text):
        with open(self.mpath, "w", encoding="utf-8") as f:
            f.write(text)

    def run_check(self):
        p = subprocess.run([sys.executable, SCRIPT, self.mpath, "--fixtures", self.fx],
                           capture_output=True, text=True)
        return p.returncode, p.stdout

    def line(self, out, label):
        for l in out.splitlines():
            if l.startswith(label + ":"):
                return l
        self.fail("no line %s in %s" % (label, out))

    def test_pass(self):
        self.env.good()
        rc, out = self.run_check()
        self.assertEqual(rc, 0, out)
        self.assertIn("SUITE-ORDER: PASS", out)
        self.assertIn("DEFAULT-BRANCH-BUILD=8", out)

    def test_not_on_default(self):
        self.env.good()
        self.env.compare(REPO, C_IMG, "ahead")
        rc, out = self.run_check()
        self.assertEqual(rc, 1)
        self.assertIn("image projector: NOT-ON-DEFAULT", out)
        self.assertIn("SUITE-ORDER: FAIL", out)

    def test_diverged_is_not_on_default(self):
        self.env.good()
        self.env.compare(REPO, C_IMG, "diverged")
        self.assertIn("NOT-ON-DEFAULT", self.run_check()[1])

    def test_feature_branch_push_refused(self):
        self.env.good()
        self.env.build("projector", D_IMG, REPO, C_IMG, ref="refs/heads/feat/x")
        rc, out = self.run_check()
        self.assertEqual(rc, 1)
        self.assertIn("image projector: BUILT-FROM refs/heads/feat/x", out)

    def test_tag_ref_allowed(self):
        self.env.good()
        self.env.build("projector", D_IMG, REPO, C_IMG, ref="refs/tags/projector/v2.0.0")
        rc, out = self.run_check()
        self.assertEqual(rc, 0, out)

    def test_tag_ref_still_needs_default_branch(self):
        self.env.good()
        self.env.build("projector", D_IMG, REPO, C_IMG, ref="refs/tags/projector/v2.0.0")
        self.env.compare(REPO, C_IMG, "diverged")
        self.assertIn("image projector: NOT-ON-DEFAULT", self.run_check()[1])

    def test_wrong_build_checks(self):
        cases = [("1", dict(repo="edgy-solutions/other", sha=C_IMG)),
                 ("2", dict(repo=REPO, sha="9" * 40)),
                 ("3", dict(repo=REPO, sha=C_IMG, event="pull_request"))]
        for which, kw in cases:
            with self.subTest(check=which):
                self.env.good()
                self.env.build("projector", D_IMG, **kw)
                rc, out = self.run_check()
                self.assertEqual(rc, 1)
                self.assertIn("image projector: WRONG-BUILD " + which, out)

    def test_workflow_dispatch_allowed(self):
        self.env.good()
        self.env.build("projector", D_IMG, REPO, C_IMG, event="workflow_dispatch")
        self.assertEqual(self.run_check()[0], 0)

    def test_unread_reasons(self):
        self.env.good()
        self.env.build("projector", D_IMG, REPO, C_IMG, att=False)
        self.assertIn("image projector: UNREAD", self.run_check()[1])
        self.env.build("projector", D_IMG, REPO, C_IMG, drop_ref=True)
        self.assertIn("image projector: UNREAD provenance has no github_ref", self.run_check()[1])
        self.env.build("projector", D_IMG, REPO, C_IMG)
        os.remove(os.path.join(self.fx, fixture_name("compare", "%s:main...%s" % (REPO, C_IMG))))
        self.assertIn("image projector: UNREAD compare", self.run_check()[1])
        os.remove(os.path.join(self.fx, fixture_name("defaultbranch", REPO)))
        self.assertIn("image projector: UNREAD default branch", self.run_check()[1])

    def test_bundle_build_checked_against_helm_repo(self):
        self.env.good()
        self.env.build("runtime-bundle", D_BUN, HELM, C_HELM, ref="refs/heads/feat/y")
        out = self.run_check()[1]
        self.assertIn("bundle: BUILT-FROM refs/heads/feat/y", out)
        self.env.build("runtime-bundle", D_BUN, REPO, C_HELM)
        self.assertIn("bundle: WRONG-BUILD 1", self.run_check()[1])

    def test_bundle_source_not_on_default(self):
        self.env.good()
        self.env.compare(SRC_REPO["stack"], SRC["stack"], "ahead")
        rc, out = self.run_check()
        self.assertEqual(rc, 1)
        self.assertIn("source stack: NOT-ON-DEFAULT", out)
        self.assertIn("source demo: DEFAULT-BRANCH-BUILD", out)

    def test_chart_commit_not_on_default(self):
        self.env.good()
        self.env.compare(HELM, C_CHART, "diverged")
        rc, out = self.run_check()
        self.assertEqual(rc, 1)
        self.assertIn("chart: NOT-ON-DEFAULT", out)

    def test_bad_manifest_exit_2(self):
        self.write_manifest("suite: v2.0.0\n")
        self.assertEqual(self.run_check()[0], 2)
        self.write_manifest("not: [valid")
        self.assertEqual(self.run_check()[0], 2)


if __name__ == "__main__":
    unittest.main()
