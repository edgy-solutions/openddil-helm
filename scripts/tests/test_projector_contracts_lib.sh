#!/usr/bin/env bash
# ===========================================================================
# test_projector_contracts_lib.sh -- offline render proof of the
# projector.contractsLib.enabled switch: with it on, every workload that runs
# the projector image (the hub projector, each edge projector, each tier
# projector) copies contracts/lib/python in its bundle loader, mounts it at
# /contracts-lib and gets PYTHONPATH=/proto:/contracts-lib:/app/src; with it
# off, the render is what it was before the switch existed.
#
# Every render lives in memory (helm's stdout is parsed in one Python
# process); the only files written are small values files in a temp folder.
#
# Cases:
#   A. off: the three kinds of projector workload keep one loader that does
#      not copy the library, PYTHONPATH=/proto:/app/src, no /contracts-lib mount.
#   B. on, default render: loader copies both paths, new PYTHONPATH, mount
#      and the bundle-shared volume.
#   C. on, with tier nodes: the same for the tier projectors.
#   D. on changes no document other than the projector workloads.
#   E. no other workload gets /contracts-lib in PYTHONPATH or a mount.
#   F. a value that is not a boolean (the strings "false" and "true", the
#      number 1) fails the render, naming the key.
#   G. a projector block without the key, the key set to null, and
#      `enabled: null` in a values file, read as off.
#   H. pinned bundle that does not list the path: refused when on, renders off.
#   I. pinned bundle that lists the path: renders; loaders carry the digest.
#   J. check_bundle_sources.py passes, and fails on a Dockerfile without the
#      COPY. It declares the one src it does not check as a path (built by
#      printf from a value), with its count of formats and of places; it
#      fails on that src's folder not being copied, and on a src in a form
#      it cannot read. A literal after two blanks passes; a src whose value
#      is on the next line is read like any other.
#   K. on, with a bundle digest and a path list read from ANOTHER bundle that
#      does not list the path: renders. Nothing is checked there; the case
#      records that, so a change to it is seen.
#
# Lines: PASS and FAIL are checks. GAP is not a check of the chart: it records
# a shape in which nothing is checked (case K), and turns to FAIL the day
# that changes. The last line gives the three counts.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
CHECK="$HERE/../check_bundle_sources.py"
DOCKERFILE="$HERE/../../bundle/Dockerfile"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

CHART="$CHART" CHECK="$CHECK" DOCKERFILE="$DOCKERFILE" TMP="$TMP" KUBECONFIG=/dev/null "$PY" - <<'PYEOF'
import os, re, subprocess, sys, pathlib, yaml

CHART, CHECK, DOCKERFILE, TMP = (os.environ[k] for k in ("CHART", "CHECK", "DOCKERFILE", "TMP"))
LIB = "contracts/lib/python"
fails = passes = gaps = 0


def say(ok, msg, gap=False):
    global fails, passes, gaps
    print((("GAP: " if gap else "PASS: ") if ok else "FAIL: ") + msg)
    if not ok:
        fails += 1
    elif gap:
        gaps += 1
    else:
        passes += 1


def helm(*args):
    """Render in memory. Returns (rc, docs, stderr-tail)."""
    p = subprocess.run(["helm", "template", "t", CHART, *args], capture_output=True, text=True)
    docs = []
    if p.returncode == 0:
        docs = [d for d in yaml.safe_load_all(p.stdout) if d]
    return p.returncode, docs, p.stderr[-600:]


def pod_specs(doc):
    """Every dict under the document that has a `containers` list."""
    out = []
    def walk(x):
        if isinstance(x, dict):
            if isinstance(x.get("containers"), list):
                out.append(x)
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)
    walk(doc.get("spec", {}))
    return out


def key(d):
    return "%s/%s" % (d["kind"], d["metadata"]["name"])


def projectors(docs):
    """{kind-of-projector: [(name, doc, podspec)]} for workloads whose container
    `projector` runs the projector image (found by container, not by count)."""
    out = {"hq": [], "edge": [], "tier": []}
    for d in docs:
        if d["kind"] not in ("Deployment", "StatefulSet"):
            continue
        for ps in pod_specs(d):
            if any(c["name"] == "projector" and "/projector" in c["image"] for c in ps["containers"]):
                n = d["metadata"]["name"]
                k = "tier" if "tier-projector-" in n else ("hq" if n.endswith("projector-hq") else "edge")
                out[k].append((n, d, ps))
    return out


def loaders(ps):
    return [c for c in ps.get("initContainers", []) if c["name"] == "bundle-loader"]


def env(c, name):
    return [e.get("value") for e in c.get("env", []) if e["name"] == name]


def shape(ps, on):
    """Problems with one projector pod, for the switch on or off."""
    bad = []
    ld = loaders(ps)
    if len(ld) != 1:
        return ["%d bundle-loader containers" % len(ld)]
    script = "\n".join(ld[0]["command"])
    proj = next(c for c in ps["containers"] if c["name"] == "projector")
    mounts = [m for m in proj.get("volumeMounts", []) if m["mountPath"] == "/contracts-lib"]
    gen = '"/bundle/contracts/gen/python"' in script
    lib = "/bundle/" + LIB in script
    if not gen:
        bad.append("loader does not copy contracts/gen/python")
    if on:
        if not (lib and 'cp -r "/bundle/%s" "/shared/contracts-lib"' % LIB in script):
            bad.append("loader does not copy %s to /shared/contracts-lib" % LIB)
        if env(proj, "PYTHONPATH") != ["/proto:/contracts-lib:/app/src"]:
            bad.append("PYTHONPATH is %s" % env(proj, "PYTHONPATH"))
        if mounts != [{"name": "bundle-shared", "mountPath": "/contracts-lib", "subPath": "contracts-lib"}]:
            bad.append("mount at /contracts-lib is %s" % mounts)
        if not any(v.get("name") == "bundle-shared" for v in ps.get("volumes", [])):
            bad.append("no bundle-shared volume")
    else:
        if lib:
            bad.append("loader mentions %s" % LIB)
        if env(proj, "PYTHONPATH") != ["/proto:/app/src"]:
            bad.append("PYTHONPATH is %s" % env(proj, "PYTHONPATH"))
        if mounts:
            bad.append("mount at /contracts-lib present")
    return bad


def check_shape(label, docs, on, need_kinds, gap=False):
    pj = projectors(docs)
    counts = " ".join("%s=%d" % (k, len(pj[k])) for k in ("hq", "edge", "tier"))
    bad = []
    for k in need_kinds:
        if len(pj[k]) < 1:
            bad.append("no %s projector found" % k)
    for k in pj:
        for n, _, ps in pj[k]:
            bad += ["%s: %s" % (n, b) for b in shape(ps, on)]
    say(not bad, "%s (%s) %s" % (label, counts, "; ".join(bad[:4])), gap=gap)


TIER = ["--set", "tierNode.enabled=true"]
ON = ["--set", "projector.contractsLib.enabled=true"]

# ---- A
rc, off, err = helm()
rc2, off_t, err2 = helm(*TIER)
if rc or rc2:
    say(False, "A. default renders failed: " + (err or err2))
    sys.exit(1)
check_shape("A. off, default render: loader/PYTHONPATH/mount as before", off, False, ["hq", "edge"])
check_shape("A. off, tier nodes: loader/PYTHONPATH/mount as before", off_t, False, ["hq", "tier"])

# ---- B, C
rc, on, err = helm(*ON)
rc2, on_t, err2 = helm(*ON, *TIER)
if rc or rc2:
    say(False, "B/C. switch-on renders failed: " + (err or err2))
    sys.exit(1)
check_shape("B. on, default render: both paths, PYTHONPATH, mount, volume", on, True, ["hq", "edge"])
check_shape("C. on, tier nodes: both paths, PYTHONPATH, mount, volume", on_t, True, ["hq", "tier"])

# ---- D
for label, a, b in (("default", off, on), ("tier nodes", off_t, on_t)):
    pn = {n for k in projectors(a).values() for n, _, _ in k}
    da = {key(d): d for d in a if d["metadata"]["name"] not in pn}
    db = {key(d): d for d in b if d["metadata"]["name"] not in pn}
    diff = sorted(k for k in set(da) | set(db) if da.get(k) != db.get(k))
    say(not diff, "D. on changes nothing else, %s: %d documents compared %s" % (label, len(da), diff[:3]))

# ---- E
for label, docs in (("default", on), ("tier nodes", on_t)):
    pn = {n for k in projectors(docs).values() for n, _, _ in k}
    looked, bad = 0, []
    for d in docs:
        if d["metadata"]["name"] in pn:
            continue
        for ps in pod_specs(d):
            for c in ps["containers"] + ps.get("initContainers", []):
                looked += 1
                if any("/contracts-lib" in (v or "") for v in env(c, "PYTHONPATH")) or \
                   any(m["mountPath"] == "/contracts-lib" for m in c.get("volumeMounts", [])):
                    bad.append("%s/%s" % (key(d), c["name"]))
    say(looked > 0 and not bad, "E. other workloads untouched, %s: %d containers looked at %s" % (label, looked, bad[:3]))

# ---- F
for v in ("false", "true"):
    rc, _, err = helm("--set-string", "projector.contractsLib.enabled=" + v)
    say(rc != 0 and "projector.contractsLib.enabled" in err, 'F. string "%s" fails, naming the key' % v)
rc, _, err = helm("--set", "projector.contractsLib.enabled=1")
say(rc != 0 and "projector.contractsLib.enabled" in err, "F. the number 1 fails, naming the key")

# ---- G
vf = os.path.join(TMP, "noproj.yaml")
open(vf, "w").write("projector:\n  port: 8084\n")
rc, docs, err = helm("-f", vf)
if rc:
    say(False, "G. projector block without the key fails: " + err)
else:
    check_shape("G. projector block without contractsLib reads as off", docs, False, ["hq", "edge"])
rc, docs, err = helm("--set", "projector.contractsLib=null")
if rc:
    say(False, "G. contractsLib=null fails: " + err)
else:
    check_shape("G. contractsLib=null reads as off", docs, False, ["hq", "edge"])
vn = os.path.join(TMP, "enabled-null.yaml")
open(vn, "w").write("projector:\n  contractsLib:\n    enabled: null\n")
rc, docs, err = helm("-f", vn)
if rc:
    say(False, "G. enabled: null in a values file fails: " + err)
else:
    check_shape("G. enabled: null in a values file reads as off", docs, False, ["hq", "edge"])

# ---- H, I
srcs = set()
for f in sorted(pathlib.Path(CHART, "templates").rglob("*")):
    if f.suffix in (".yaml", ".tpl") and f.is_file():
        srcs.update(re.findall(r'"src"\s+"([^"]+)"', f.read_text(encoding="utf-8")))
srcs.add(LIB)
# One bundle path is built by the template and so is not a "src" literal: the
# policy corpus, demo/policy/<releasability.policyVariant>.yaml, which the tier
# node render reads in pinned mode. It is added here from the chart's own
# default, so the pinned cases can run with tier nodes on as well.
VARIANT = (yaml.safe_load(open(os.path.join(CHART, "values.yaml"), encoding="utf-8")).get("releasability") or {}).get("policyVariant")
if VARIANT:
    srcs.add("demo/policy/%s.yaml" % VARIANT)
BD = "sha256:" + "d" * 64
LD = "sha256:" + "e" * 64


def pinned_values(path, include_lib):
    paths = {s: "%064x" % (i + 1) for i, s in enumerate(sorted(srcs)) if include_lib or s != LIB}
    yaml.safe_dump({"bundle": {"image": {"digest": BD},
                               "contentDigests": {"bundleDigest": BD, "paths": paths}}}, open(path, "w"))


vh = os.path.join(TMP, "pinned-missing.yaml")
vi = os.path.join(TMP, "pinned-listed.yaml")
pinned_values(vh, False)
pinned_values(vi, True)
# Cases H and I run on the default render and with tier nodes on, so each of
# the three kinds of projector workload is rendered in pinned mode once.
for extra, label, kinds in (([], "default", ("hq", "edge")), (TIER, "tier nodes", ("hq", "tier"))):
    rc, _, err = helm("-f", vh, *ON, *extra)
    say(rc != 0 and LIB in err and "projector.contractsLib.enabled" in err,
        "H. pinned, %s not listed, on (%s): refused naming path and switch" % (LIB, label))
    rc, docs, err = helm("-f", vh, *extra)
    say(rc == 0, "H. same values file, switch off (%s): renders %s" % (label, err if rc else ""))
    rc, docs, err = helm("-f", vi, *ON, *extra)
    if rc:
        say(False, "I. pinned, path listed (%s): render failed: %s" % (label, err))
        continue
    pj = projectors(docs)
    bad = ["no %s projector rendered" % k for k in kinds if not pj.get(k)]
    for k in pj:
        for n, _, ps in pj[k]:
            bad += ["%s: %s" % (n, b) for b in shape(ps, True)]
            ld = loaders(ps)
            if not (ld and ld[0]["image"].endswith("@" + BD)):
                bad.append("%s: loader image %s" % (n, ld[0]["image"] if ld else None))
    say(not bad and sum(len(v) for v in pj.values()) > 0,
        "I. pinned, path listed (%s): renders; loaders carry the digest (%d projectors) %s" % (label, sum(len(v) for v in pj.values()), bad[:3]))

# ---- K
# The pin names another bundle, so the chart reads no path list: the switch on
# renders whatever that list holds. Nothing is checked in this shape; with a
# bundle that lacks the path the pods would stay in Init.
OTHER = "sha256:" + "a" * 64
vk = os.path.join(TMP, "pinned-other.yaml")
yaml.safe_dump({"bundle": {"image": {"digest": BD},
                           "contentDigests": {"bundleDigest": OTHER,
                                              "paths": {s: "%064x" % (i + 1) for i, s in enumerate(sorted(srcs)) if s != LIB}}}},
               open(vk, "w"))
for extra, label, kinds in (([], "default", ["hq", "edge"]), (TIER, "tier nodes", ["hq", "tier"])):
    rc, docs, err = helm("-f", vk, *ON, *extra)
    if rc:
        say(False, "K. on, path list of another bundle (%s): render failed: %s" % (label, err))
    else:
        check_shape("K. on, path list of another bundle, path not listed (%s): renders, NOTHING CHECKED" % label,
                    docs, True, kinds, gap=True)

# ---- J
p = subprocess.run([sys.executable, CHECK], capture_output=True, text=True)
say(p.returncode == 0, "J. check_bundle_sources.py passes on the Dockerfile (rc=%d)" % p.returncode)
# The one src built from a value (the policy corpus) is declared with its
# counts: one format, in two places. A second format or a third place changes
# a count and turns this case red, so adding an unchecked path is a decision
# and not a drift.
declared = [l for l in p.stdout.splitlines() if l.startswith("NOT CHECKED: ")]
say(len(declared) == 1
    and declared[0].startswith("NOT CHECKED: 1 src path(s) built from a value, in 2 place(s): 'demo/policy/%s.yaml'"),
    "J. the check declares the 1 src it does not check as a path, in 2 places: %s"
    % (declared[0][:66] if declared else p.stdout.strip()[-80:]))
tdir = os.path.join(TMP, "tpl-built")
os.makedirs(tdir)
open(os.path.join(tdir, "t.yaml"), "w").write(
    '(dict "src" "%s" "dst" "x")\n(dict "src" (printf "nowhere/%%s.yaml" $v))\n' % LIB)
p2 = subprocess.run([sys.executable, CHECK, "--templates", tdir], capture_output=True, text=True)
say(p2.returncode != 0 and "MISSING" in p2.stdout and "/bundle/nowhere/" in p2.stdout,
    "J. a built src whose folder the Dockerfile does not copy fails, naming the folder (rc=%d)" % p2.returncode)
tdir = os.path.join(TMP, "tpl-unread")
os.makedirs(tdir)
open(os.path.join(tdir, "t.yaml"), "w").write('(dict "src" "%s" "dst" "x")\n(dict "src" $somewhere)\n' % LIB)
p3 = subprocess.run([sys.executable, CHECK, "--templates", tdir], capture_output=True, text=True)
say(p3.returncode != 0 and "UNREADABLE" in p3.stdout and "t.yaml:2" in p3.stdout,
    "J. a src in a form the check cannot read fails, naming the place (rc=%d)" % p3.returncode)
# Blanks between the key and its value: two spaces before a literal is still
# a literal; a value on the next line is read, built or unreadable, and an
# unreadable one is named by the line its key is on.
tdir = os.path.join(TMP, "tpl-two-blanks")
os.makedirs(tdir)
open(os.path.join(tdir, "t.yaml"), "w").write('(dict "src"  "%s" "dst" "x")\n' % LIB)
p4 = subprocess.run([sys.executable, CHECK, "--templates", tdir], capture_output=True, text=True)
say(p4.returncode == 0 and "UNREADABLE" not in p4.stdout,
    "J. a literal src after two blanks passes (rc=%d)" % p4.returncode)
tdir = os.path.join(TMP, "tpl-split-built")
os.makedirs(tdir)
open(os.path.join(tdir, "t.yaml"), "w").write(
    '(dict "src" "%s" "dst" "x")\n(dict "src"\n      (printf "nowhere/%%s.yaml" $v))\n' % LIB)
p5 = subprocess.run([sys.executable, CHECK, "--templates", tdir], capture_output=True, text=True)
say(p5.returncode != 0 and "MISSING" in p5.stdout and "/bundle/nowhere/" in p5.stdout,
    "J. a built src whose value is on the next line is read: its folder fails (rc=%d)" % p5.returncode)
tdir = os.path.join(TMP, "tpl-split-unread")
os.makedirs(tdir)
open(os.path.join(tdir, "t.yaml"), "w").write(
    '(dict "src" "%s" "dst" "x")\n(dict "src"\n      $somewhere)\n' % LIB)
p6 = subprocess.run([sys.executable, CHECK, "--templates", tdir], capture_output=True, text=True)
say(p6.returncode != 0 and "UNREADABLE" in p6.stdout and "t.yaml:2" in p6.stdout,
    "J. an unreadable src whose value is on the next line fails, naming the line of its key (rc=%d)" % p6.returncode)
planted = os.path.join(TMP, "Dockerfile.planted")
lines = open(DOCKERFILE).read().splitlines(True)
kept = [l for l in lines if not re.match(r"\s*COPY\s+\S*lib/python\s+/bundle/contracts/lib/python", l)]
p = subprocess.run([sys.executable, CHECK, "--dockerfile", planted], capture_output=True, text=True) \
    if open(planted, "w").write("".join(kept)) is not None else None
say(len(kept) < len(lines) and p.returncode != 0 and LIB in p.stdout + p.stderr,
    "J. a Dockerfile without the COPY fails the check, naming %s (rc=%d)" % (LIB, p.returncode))

print("TOTAL: %d PASS, %d FAIL, %d GAP (a GAP line records a shape in which nothing is checked)" % (passes, fails, gaps))
sys.exit(1 if fails else 0)
PYEOF
