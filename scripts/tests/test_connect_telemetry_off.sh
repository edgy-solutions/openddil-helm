#!/usr/bin/env bash
# ===========================================================================
# test_connect_telemetry_off.sh -- offline proof that every Redpanda Connect
# container the chart renders starts with --disable-telemetry, in a place
# where Connect reads it.
#
# WHERE THE FLAG GOES MATTERS. Connect defines it twice: on the root command
# and on `run`. `run` reads its own copy, so
#     --chilled --disable-telemetry run /connect.yaml
# parses, exits 0 and leaves telemetry ON. With `run` in the args the flag
# must come after it; without `run` (the tier uplinks) it is a root flag.
# (Connect 4.91.0 internal/cli/enterprise.go, benthos 4.73.0
# internal/cli/app.go, run.go and common/run_flags.go.)
#
# Cases:
#   A. default render and B. everything that starts Connect turned on: every
#      container on either Connect image carries the flag, once, in place. The
#      images are found by a marker repository set here, so a renamed
#      container is still seen. The image pull check runs its own probe, never
#      Connect, and is counted apart.
#   C. relay gate off: the same, for relays started without the wrapper.
#   D. every image line in the templates that names a Connect image has a
#      matching flag, so a container no render above reaches is not missed.
#   E. the judge itself refuses a missing, doubled and misplaced flag.
#   F. every Redpanda broker starts with its own usage reporter off. Connect's
#      flag does not reach it.
#
# The renders are piped, never saved.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python3 python "py -3"; do
  if $c -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

$PY - <<'PYEOF'
import glob, os, re, subprocess, sys, yaml

CHART = os.environ["CHART"]
FLAG = "--disable-telemetry"
MARK = "marker.example/connect-under-test"
fails = 0

def report(ok, text):
    global fails
    fails += not ok
    print(("PASS " if ok else "FAIL ") + text)

def problem(args):
    """What is wrong with one container's args, or None."""
    n = args.count(FLAG)
    if n != 1:
        return "flag given %d times" % n
    if "run" in args and args.index(FLAG) < args.index("run"):
        return "flag before `run`, where `run` does not read it"
    return None

def containers(*extra):
    cmd = ["helm", "template", "t", CHART,
           "--set", "redpandaConnect.image.repository=" + MARK,
           "--set", "edgeHqBridge.image.repository=" + MARK]
    for e in extra:
        cmd += ["--set", e]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit("FAIL render: " + r.stderr.strip().splitlines()[-1])
    out, other = [], []
    for d in yaml.safe_load_all(r.stdout):
        tpl = ((d or {}).get("spec") or {}).get("template") or {}
        pod = tpl.get("spec") or {}
        for c in (pod.get("initContainers") or []) + (pod.get("containers") or []):
            if not c.get("image", "").startswith(MARK):
                continue
            # A container with its own command starts Connect only if the command says so.
            if c.get("command") and "/redpanda-connect" not in " ".join(c["command"]):
                other.append(d["metadata"]["name"] + "/" + c["name"])
            else:
                out.append((d["metadata"]["name"] + "/" + c["name"], c.get("args") or []))
    return out, other

ALL = ["tierNode.enabled=true", "releasability.enabled=true", "cmReports.enabled=true"]
# The least each render must hold; a render that loses its Connect containers fails.
for label, least, extra in (
        ("A default", 6, []),
        ("B everything on", 17, ALL),
        ("C relay gate off", 17, ALL + ["relayGate.enabled=false"])):
    found, other = containers(*extra)
    bad = ["%s: %s: %r" % (n, problem(a), a) for n, a in found if problem(a)]
    report(not bad and len(found) >= least,
           "%s: %d containers start Connect, %d wrong (least expected %d); not Connect: %s"
           % (label, len(found), len(bad), least, " ".join(other) or "none"))
    for line in bad[:4] or ([n for n, _ in found] if len(found) < least else []):
        print("    " + line)

images = flags = 0
for f in glob.glob(CHART + "/templates/**/*", recursive=True):
    if not os.path.isfile(f):
        continue
    with open(f, encoding="utf-8") as fh:
        for line in fh:
            images += bool(re.match(r'\s*image:.*\.(redpandaConnect|edgeHqBridge)\.image\b', line))
            flags += bool(re.match(r'\s*args:.*"%s"' % FLAG, line))
report(images == flags and images > 0, "D templates: %d Connect image lines, %d args lines with the flag" % (images, flags))

for text, args in (("missing", ["--chilled", "run", "/c"]),
                   ("doubled", ["run", FLAG, FLAG, "/c"]),
                   ("before run", ["--chilled", FLAG, "run", "/c"])):
    report(problem(args) is not None, "E judge refuses the flag %s" % text)
report(problem([FLAG, "-c", "/c"]) is None, "E judge accepts the form without `run`")

SETTING = "redpanda.enable_metrics_reporter=false"
r = subprocess.run(["helm", "template", "t", CHART, "--set", "tierNode.enabled=true"],
                   capture_output=True, text=True)
brokers = [(d["metadata"]["name"], c.get("args") or [])
           for d in yaml.safe_load_all(r.stdout) if d and d.get("kind") == "StatefulSet"
           for c in d["spec"]["template"]["spec"]["containers"]
           if (c.get("args") or [])[:2] == ["redpanda", "start"]]
bad = [n for n, a in brokers if a.count(SETTING) != 1 or a[a.index(SETTING) - 1] != "--set"]
report(not bad and len(brokers) >= 6, "F %d brokers, usage reporter off on all; wrong: %s"
       % (len(brokers), " ".join(bad) or "none"))
sys.exit(1 if fails else 0)
PYEOF
