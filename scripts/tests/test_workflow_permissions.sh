#!/usr/bin/env bash
# What each workflow's token may do.
#
# A workflow that declares no permissions block gets the repository's default token, which may be a
# writing one. This test holds every workflow under .github/workflows to a declared block, and holds
# the declared grants to the table below, so a new workflow with no block, or a new write, shows here
# as a failed line and is added on purpose.
#
#   W1  every workflow file parses and declares a top-level permissions mapping
#   W2  no workflow or job declares write-all or read-all by name
#   W3  each workflow's top-level grants equal the table
#   W4  no job widens its workflow's grants (a job-level block may only narrow)
#   W5  every workflow file is in the table, and the table names no file that is gone
#
# Needs python3 with PyYAML. No cluster, no network.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export WORKFLOWS="${WORKFLOWS:-$HERE/../../.github/workflows}"

python3 - <<'EOF'
import glob, os, sys, yaml

WF = os.environ["WORKFLOWS"]

# The grants each workflow declares today, and why it needs each write.
WANT = {
    # reads this repository and public sibling repositories; writes nothing
    "chart-checks.yml": {"contents": "read"},
    # calls the shared asset_id check, which reads two repositories; writes nothing
    "asset-id-opaque.yml": {"contents": "read"},
    # pulls images to start them; writes nothing
    "image-start.yml": {"contents": "read", "packages": "read"},
    # pushes the bundle image
    "build-bundle.yml": {"contents": "read", "packages": "write"},
    # pushes the reset runner image
    "build-reset-runner.yml": {"contents": "read", "packages": "write"},
    # pushes the chart
    "publish-chart.yml": {"contents": "read", "packages": "write"},
    # makes the release and retags its images
    "release.yml": {"contents": "write", "packages": "write"},
    "release-retag.yml": {"contents": "write", "packages": "write"},
}
RANK = {"none": 0, "read": 1, "write": 2}

fails = 0


def out(ok, case, text):
    global fails
    if not ok:
        fails += 1
    print(("PASS " if ok else "FAIL ") + case + ": " + text)


files = sorted(glob.glob(os.path.join(WF, "*.yml")) + glob.glob(os.path.join(WF, "*.yaml")))
if not files:
    print("NOT RUN: no workflow file under " + WF)
    sys.exit(2)

seen = set()
for path in files:
    name = os.path.basename(path)
    seen.add(name)
    try:
        doc = yaml.safe_load(open(path, encoding="utf-8"))
    except Exception as e:
        out(False, "W1 " + name, "does not parse: " + str(e)[:120])
        continue
    if not isinstance(doc, dict):
        out(False, "W1 " + name, "is not a mapping")
        continue
    top = doc.get("permissions")
    if not isinstance(top, dict):
        why = "no permissions block" if top is None else "permissions is %r, not a mapping" % (top,)
        out(False, "W1 " + name, why)
    else:
        out(True, "W1 " + name, "declares " + ", ".join("%s: %s" % kv for kv in sorted(top.items())))

    jobs = doc.get("jobs") or {}
    named = [("top", top)] + [(j, (b or {}).get("permissions")) for j, b in sorted(jobs.items())]
    bad = ["%s: %s" % (where, p) for where, p in named if isinstance(p, str)]
    out(not bad, "W2 " + name, "; ".join(bad) if bad else "no write-all or read-all")

    if name in WANT and isinstance(top, dict):
        out(top == WANT[name], "W3 " + name,
            "grants as the table has them" if top == WANT[name] else "declares %s, the table has %s" % (top, WANT[name]))

    wide = []
    for j, b in sorted(jobs.items()):
        p = (b or {}).get("permissions")
        if not isinstance(p, dict):
            continue
        base = top if isinstance(top, dict) else {}
        for scope, level in sorted(p.items()):
            if RANK.get(str(level), 3) > RANK.get(str(base.get(scope, "none")), 0):
                wide.append("%s grants %s: %s above the workflow's %s" % (j, scope, level, base.get(scope, "none")))
    out(not wide, "W4 " + name, "; ".join(wide) if wide else "no job widens the grants")

extra = sorted(seen - set(WANT))
gone = sorted(set(WANT) - seen)
out(not extra and not gone, "W5 table",
    "; ".join((["not in the table: " + ", ".join(extra)] if extra else []) + (["in the table but gone: " + ", ".join(gone)] if gone else []))
    or "%d workflow files, all in the table" % len(seen))

print("test_workflow_permissions.sh: " + ("ALL PASS" if not fails else "%d FAILED" % fails))
sys.exit(1 if fails else 0)
EOF
