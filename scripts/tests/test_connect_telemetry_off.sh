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
#   G. the auto-create hook Job passes exactly the four cluster settings.
#   H. (no cluster) the hook's script, run against a fake rpk: every setting is
#      set then read on every broker, a wrong read-back fails, ASSERT_ONLY sets
#      nothing, and an unset SETTINGS touches only auto_create_topics_enabled.
#   I. enforceOff=false renders no hook Job.
#   J. a null redpandaClusterSettings fails the render, naming it.
#   K. one value overridden keeps the other three defaults.
#   L. a one-key map (the other keys nulled) passes exactly that one setting.
#   M. a null on a key with no default fails the render, naming the key.
#   N. a list value fails the render, naming the key; so does a list holding
#      a null, and a map.
#   O. false, 0 and an empty string still render as their text.
#   P. a whole number read from a values file (a float to Helm) renders as an
#      integer, 1000000 and not 1e+06; so does one from --set-json and --set;
#      a fraction keeps its text.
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

# G: the hook Job's SETTINGS env.
WANT_SET = ("auto_create_topics_enabled=false core_balancing_continuous=false "
            "enable_metrics_reporter=false partition_autobalancing_mode=node_add")
got = [e.get("value") for d in yaml.safe_load_all(r.stdout)
       if d and d.get("kind") == "Job" and d["metadata"]["name"].endswith("-redpanda-auto-create-off")
       for c in d["spec"]["template"]["spec"]["containers"] for e in (c.get("env") or [])
       if e["name"] == "SETTINGS"]
report(got == [WANT_SET], "G hook SETTINGS env: %r" % got)

def hook_settings(*sets, json=(), files=()):
    """Render with these --set (--set-json, -f) values: (rc, helm's Error line, SETTINGS of each hook Job)."""
    cmd = ["helm", "template", "t", CHART]
    for e in sets:
        cmd += ["--set", e]
    for e in json:
        cmd += ["--set-json", e]
    for f in files:
        cmd += ["-f", f]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        errs = [l for l in r.stderr.splitlines() if l.startswith("Error:")]
        return r.returncode, (errs or [""])[0], []
    vals = [e.get("value") for d in yaml.safe_load_all(r.stdout)
            if d and d.get("kind") == "Job" and d["metadata"]["name"].endswith("-redpanda-auto-create-off")
            for c in d["spec"]["template"]["spec"]["containers"] for e in (c.get("env") or [])
            if e["name"] == "SETTINGS"]
    return 0, "", vals

# I: the switch off renders no hook Job.
rc, err, got = hook_settings("redpandaAutoCreateTopics.enforceOff=false")
report(rc == 0 and got == [], "I enforceOff=false: rc=%d, hook Jobs=%d" % (rc, len(got)))

# J: a null map is refused, by name, rather than rendering a Job that sets nothing.
rc, err, got = hook_settings("redpandaClusterSettings=null")
report(rc != 0 and "<.Values.redpandaClusterSettings>" in err, "J null map refused, naming it: rc=%d, %s" % (rc, err[:120]))

# K: one value overridden; Helm merges the map, so the other defaults stay.
rc, err, got = hook_settings("redpandaClusterSettings.partition_autobalancing_mode=off")
report(rc == 0 and got == [WANT_SET.replace("partition_autobalancing_mode=node_add", "partition_autobalancing_mode=off")],
       "K one value overridden: %r" % got)

# L: a one-key map, the other keys nulled.
rc, err, got = hook_settings("redpandaClusterSettings.auto_create_topics_enabled=null",
                             "redpandaClusterSettings.core_balancing_continuous=null",
                             "redpandaClusterSettings.partition_autobalancing_mode=null")
report(rc == 0 and got == ["enable_metrics_reporter=false"], "L one-key map: %r" % got)

# M: a null on a key the chart does not default stays in the map (Helm drops a null only where
# there is a default to drop). It is refused, naming the key, rather than reaching the hook as text.
rc, err, got = hook_settings("redpandaClusterSettings.key_with_no_default=null")
report(rc != 0 and "redpandaClusterSettings.key_with_no_default" in err and got == [],
       "M null value refused, naming the key: rc=%d, %s %r" % (rc, err[:160], got))

# N: a list or a map is not a cluster setting. toString would write it out as Go text, and a
# null inside it would reach the hook too. Each is refused, naming the key and its kind.
for label, args, kw, kind in (
        ("list", ("redpandaClusterSettings.key_with_a_list={a,b}",), {}, "slice"),
        ("list holding a null", (), {"json": ('redpandaClusterSettings.key_with_a_list=[null]',)}, "slice"),
        ("map", ("redpandaClusterSettings.key_with_a_map.inner=1",), {}, "map"),
        ("map holding a null", (), {"json": ('redpandaClusterSettings.key_with_a_map={"inner":null}',)}, "map")):
    rc, err, got = hook_settings(*args, **kw)
    key = "redpandaClusterSettings." + ("key_with_a_list" if kind == "slice" else "key_with_a_map")
    report(rc != 0 and key + " is a " + kind in err,
           "N %s refused, naming the key: rc=%d, %s" % (label, rc, err[:160]))

# O: the rule keeps the falsy scalars. false, 0 and an empty string each render as their text.
rc, err, got = hook_settings("redpandaClusterSettings.key_false=false", "redpandaClusterSettings.key_zero=0",
                             json=('redpandaClusterSettings.key_empty=""',))
want = [WANT_SET + " key_empty= key_false=false key_zero=0"]
report(rc == 0 and len(got) == 1 and sorted(got[0].split(" ")) == sorted(want[0].split(" ")),
       "O false, 0 and an empty string render: rc=%d %r" % (rc, got))

# P: a whole number from a values file reaches the template as a float64, which toString writes
# as 1e+06. It renders as an integer, as openddil.hookJobDeadline prints its whole number; a
# fraction keeps its text. The values file is outside the repo and holds no render.
vdir = tempfile.mkdtemp(prefix="cs-values-", dir=os.environ.get("TEST_SCRATCH") or None)
vf = os.path.join(vdir, "numbers.yaml")
with open(vf, "w") as fh:
    fh.write("redpandaClusterSettings:\n  key_big: 1000000\n  key_half: 0.5\n  key_neg: -3\n")
for label, kw in (("values file", {"files": (vf,)}),
                  ("--set-json", {"json": ("redpandaClusterSettings.key_big=1000000", "redpandaClusterSettings.key_half=0.5",
                                           "redpandaClusterSettings.key_neg=-3")})):
    rc, err, got = hook_settings(**kw)
    want = sorted((WANT_SET + " key_big=1000000 key_half=0.5 key_neg=-3").split(" "))
    report(rc == 0 and len(got) == 1 and sorted(got[0].split(" ")) == want,
           "P whole numbers from a %s render as integers: rc=%d %r" % (label, rc, got))
rc, err, got = hook_settings("redpandaClusterSettings.key_big=1000000")
report(rc == 0 and len(got) == 1 and "key_big=1000000" in got[0].split(" "),
       "P a whole number from --set renders as an integer: rc=%d %r" % (rc, got))
import shutil as _sh; _sh.rmtree(vdir, ignore_errors=True)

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

p, calls = run_h(good)
touched = {c.split()[3] for c in calls if c.startswith("cluster config set") or c.startswith("cluster config get")}
report(p.returncode == 0 and touched == {"auto_create_topics_enabled"},
       "H SETTINGS unset: rc=%d, touched=%s" % (p.returncode, sorted(touched)))
import shutil; shutil.rmtree(tmp, ignore_errors=True)
sys.exit(1 if fails else 0)
PYEOF
