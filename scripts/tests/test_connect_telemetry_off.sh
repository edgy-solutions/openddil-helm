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
#      flag does not reach it. Each also carries the two balancing args that
#      stay off without a licence.
#   F2. every broker starts with fsync on (--unsafe-bypass-fsync=false, once),
#      overriding the image's developer-mode default; with fsync=false on both
#      broker kinds the flag is gone and every broker's args are otherwise the same.
#   F3. fsync is true, false or unset. A string or a number, on either broker
#      kind, fails the render with a message naming the value and what it got;
#      unset (null) renders the flag. No template reads the value except
#      through the one helper that checks it.
#   G. the auto-create hook Job passes exactly the five cluster settings.
#   H. (no cluster) the hook's script, run against a fake rpk: every setting is
#      set then read on every broker, a wrong read-back fails, ASSERT_ONLY sets
#      nothing, and an unset SETTINGS touches only auto_create_topics_enabled.
#      A string property read back quoted, as rpk prints it, still matches.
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
import glob, os, re, subprocess, sys, tempfile, yaml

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
WANT_ARGS = [SETTING, "redpanda.partition_autobalancing_mode=node_add",
             "redpanda.core_balancing_continuous=false"]
bad = [n for n, a in brokers
       if any(a.count(w) != 1 or a[a.index(w) - 1] != "--set" for w in WANT_ARGS)]
report(not bad and len(brokers) >= 6, "F %d brokers, usage reporter off and balancing args on all; wrong: %s"
       % (len(brokers), " ".join(bad) or "none"))

# F2: fsync on. rpk adds --unsafe-bypass-fsync=true in developer mode only to a flag not given.
FS = "--unsafe-bypass-fsync=false"
bad = [n for n, a in brokers if a.count(FS) != 1 or any(x.startswith("--unsafe-bypass-fsync") and x != FS for x in a)]
r0 = subprocess.run(["helm", "template", "t", CHART, "--set", "tierNode.enabled=true",
                     "--set", "redpandaEdge.fsync=false", "--set", "redpandaHq.fsync=false"], capture_output=True, text=True)
off = {d["metadata"]["name"]: c.get("args") or []
       for d in yaml.safe_load_all(r0.stdout) if d and d.get("kind") == "StatefulSet"
       for c in d["spec"]["template"]["spec"]["containers"]
       if (c.get("args") or [])[:2] == ["redpanda", "start"]}
same = all(n in off and off[n] == [x for x in a if x != FS] for n, a in brokers) and len(off) == len(brokers)
report(not bad and same and len(brokers) >= 6,
       "F2 %d brokers with fsync on once; wrong: %s; fsync=false drops only that flag: %s"
       % (len(brokers), " ".join(bad) or "none", same))

# F3: true, false or unset. Measured before the check existed: a string or a number failed
# with "error calling ne: incompatible types for comparison", which says nothing of what to write.
def fsync_render(*sets):
    cmd = ["helm", "template", "t", CHART, "--set", "tierNode.enabled=true"]
    for flag, kv in sets:
        cmd += [flag, kv]
    return subprocess.run(cmd, capture_output=True, text=True)

for key in ("redpandaEdge.fsync", "redpandaHq.fsync"):
    for flag, raw, kind, shown in (("--set-string", "false", "string", '"false"'), ("--set-string", "true", "string", '"true"'),
                                   ("--set-string", "", "string", '""'), ("--set", "0", "int64", "0")):
        r3 = fsync_render((flag, "%s=%s" % (key, raw)))
        want = "%s must be true or false, got the %s %s" % (key, kind, shown)
        report(r3.returncode != 0 and want in r3.stderr,
               "F3 %s %s %r refused by name: rc=%d, message %s" % (key, kind, raw, r3.returncode, "found" if want in r3.stderr else "missing"))
r3 = fsync_render(("--set", "redpandaEdge.fsync=null"), ("--set", "redpandaHq.fsync=null"))
unset = [a for d in yaml.safe_load_all(r3.stdout) if d and d.get("kind") == "StatefulSet"
         for c in d["spec"]["template"]["spec"]["containers"]
         for a in [c.get("args") or []] if a[:2] == ["redpanda", "start"]] if r3.returncode == 0 else []
report(len(unset) == len(brokers) and all(a.count(FS) == 1 for a in unset),
       "F3 unset renders the flag: rc=%d, %d of %d brokers" % (r3.returncode, sum(a.count(FS) == 1 for a in unset), len(brokers)))
raw_reads, calls = [], 0
tdir = os.path.join(CHART, "templates")
for fn in sorted(glob.glob(os.path.join(tdir, "**", "*"), recursive=True)):
    if not os.path.isfile(fn):
        continue
    with open(fn) as fh:
        for no, line in enumerate(fh, 1):
            calls += line.count('include "openddil.brokerFsync"')
            if re.search(r"\.Values\.[A-Za-z]+\.fsync\b", line) and "openddil.brokerFsync" not in line:
                raw_reads.append("%s:%d" % (os.path.relpath(fn, tdir), no))
report(not raw_reads and calls == 2, "F3 fsync read only through the helper: %d calls, raw reads: %s" % (calls, " ".join(raw_reads) or "none"))

# G: the hook Job's SETTINGS env.
WANT_SET = ("auto_create_topics_enabled=false core_balancing_continuous=false "
            "enable_metrics_reporter=false partition_autobalancing_mode=node_add "
            "write_caching_default=false")
got = [e.get("value") for d in yaml.safe_load_all(r.stdout)
       if d and d.get("kind") == "Job" and d["metadata"]["name"].endswith("-redpanda-auto-create-off")
       for c in d["spec"]["template"]["spec"]["containers"] for e in (c.get("env") or [])
       if e["name"] == "SETTINGS"]
report(got == [WANT_SET], "G hook SETTINGS env: %r" % got)

# H: the script against a fake rpk. The stub dir is outside the repo.
SCRIPT = os.path.join(CHART, "scripts", "redpanda-auto-create-off.sh")
STUB = r"""#!/bin/sh
echo "$*" >> "$RPK_LOG"
host=""
for a in "$@"; do case "$a" in admin.hosts=*) host=${a#admin.hosts=};; esac; done
[ "$1 $2" = "cluster health" ] && exit 0
if [ "$1 $2 $3" = "cluster config get" ]; then
  v=$(grep "^$host $4 " "$RPK_TABLE" | head -1 | cut -d' ' -f3-)
  echo "  $v "; exit 0
fi
exit 0
"""
tmp = tempfile.mkdtemp(prefix="rpk-stub-", dir=os.environ.get("TEST_SCRATCH") or None)
with open(os.path.join(tmp, "rpk"), "w") as fh:
    fh.write(STUB)
os.chmod(os.path.join(tmp, "rpk"), 0o755)
log, table = os.path.join(tmp, "log"), os.path.join(tmp, "table")
PAIRS = {"auto_create_topics_enabled": "false", "enable_metrics_reporter": "false",
         "partition_autobalancing_mode": "node_add"}

def run_h(rows, assert_only=False, settings=None):
    open(log, "w").close()
    with open(table, "w") as fh:
        fh.write("".join("%s %s %s\n" % row for row in rows))
    env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], BROKERS="a:1 b:2",
               RPK_LOG=log, RPK_TABLE=table, ASSERT_ONLY="1" if assert_only else "0")
    env.pop("SETTINGS", None)
    if settings is not None:
        env["SETTINGS"] = settings
    p = subprocess.run(["sh", SCRIPT], capture_output=True, text=True, env=env)
    with open(log) as fh:
        calls = [l.strip() for l in fh]
    return p, calls

def idx(calls, kind, host, name):
    pre = "cluster config %s %s" % (kind, name)
    for i, c in enumerate(calls):
        if c.startswith(pre) and ("admin.hosts=" + host) in c:
            return i
    return -1

good = [(h, n, v) for h in ("a:1", "b:2") for n, v in PAIRS.items()]
S3 = " ".join("%s=%s" % kv for kv in PAIRS.items())
p, calls = run_h(good, settings=S3)
order = all(0 <= idx(calls, "set", h, n) < idx(calls, "get", h, n) for h in ("a:1", "b:2") for n in PAIRS)
sums = all(("%s: 2/2 brokers %s" % kv) in p.stdout for kv in PAIRS.items())
report(p.returncode == 0 and order and sums and p.stdout.count("OK:") == 6,
       "H all read back: rc=%d, set before get on every broker and property=%s, summaries=%s" % (p.returncode, order, sums))

bad_rows = [(h, n, "true" if (h, n) == ("b:2", "enable_metrics_reporter") else v) for h, n, v in good]
p, calls = run_h(bad_rows, settings=S3)
report(p.returncode == 1 and p.stdout.count("FAIL:") == 1 and "enable_metrics_reporter: 1/2 brokers false" in p.stdout
       and "FAIL: b:2 enable_metrics_reporter='true'" in p.stdout,
       "H one wrong read-back: rc=%d, FAIL lines=%d" % (p.returncode, p.stdout.count("FAIL:")))

p, calls = run_h(good, assert_only=True, settings=S3)
report(p.returncode == 0 and not any(c.startswith("cluster config set") for c in calls)
       and any(c.startswith("cluster config get") for c in calls),
       "H ASSERT_ONLY: rc=%d, set calls=%d" % (p.returncode, sum(c.startswith("cluster config set") for c in calls)))

# rpk prints a string-typed property quoted: `rpk cluster config get write_caching_default` gave "true"
# on all ten live brokers of both labs (read 2026-12-20). A quoted read-back matches; a quoted wrong one fails.
q = [(h, "write_caching_default", '"false"') for h in ("a:1", "b:2")]
p, calls = run_h(q, settings="write_caching_default=false")
report(p.returncode == 0 and p.stdout.count("OK:") == 2, "H quoted read-back matches: rc=%d" % p.returncode)
p, calls = run_h([(h, n, '"true"' if h == "b:2" else v) for h, n, v in q], settings="write_caching_default=false")
report(p.returncode == 1 and p.stdout.count("FAIL:") == 1, "H quoted wrong read-back fails: rc=%d" % p.returncode)

p, calls = run_h(good)
touched = {c.split()[3] for c in calls if c.startswith("cluster config set") or c.startswith("cluster config get")}
report(p.returncode == 0 and touched == {"auto_create_topics_enabled"},
       "H SETTINGS unset: rc=%d, touched=%s" % (p.returncode, sorted(touched)))
import shutil; shutil.rmtree(tmp, ignore_errors=True)
sys.exit(1 if fails else 0)
PYEOF
