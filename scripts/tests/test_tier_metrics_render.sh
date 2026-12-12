#!/usr/bin/env bash
# Offline render proof for tierMetrics (templates/tier-metrics.yaml). Renders
# are piped into python, never saved.
#   A. off (the default): no tier-metrics or metrics-hub object, no
#      ELECTRIC_PROMETHEUS_PORT.
#   B. on for one tier: what off renders is unchanged except that tier's
#      Electric (new env) and the image pre-flight Job.
#   C. the collector's targets are its own tier's projector, Electric and PEP,
#      each headless Service selects the real pod template of its name, the
#      listed PEP port is the PEP's, and it writes to the hub receiver, whose
#      out-of-order window equals the collector's buffer.
#   D. NetworkPolicies: the hub receiver always has one; the Electric one
#      renders with the Electric lockdown only.
#   E. remoteWrite.url: that url, and no receiver.
#   F. refusals: no tiers; an unknown tier; a tier that is not a tier node.
#   G. followLink: refused without linkControl and with an own url; off, it
#      renders as linkControl + tierMetrics alone; on, the collector writes
#      through toxiproxy proxy metrics-<id>, a follower container keeps it on
#      only while the uplinks are, the receiver admits toxiproxy only; a port
#      clash is refused.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
CHART="$CHART" "$PY" - <<'PYEOF'
import os, subprocess, sys, yaml
CHART = os.environ["CHART"]
BASE = ["--set", "tierNode.enabled=true", "--set", "releasability.enabled=true"]
ON = BASE + ["--set", "tierMetrics.enabled=true", "--set", "tierMetrics.tiers={edge-01}"]
bad = 0

def helm(*a):
    return subprocess.run(["helm", "template", "t", CHART, *a], capture_output=True, text=True, encoding="utf-8")

def render(*a):
    r = helm(*a)
    if r.returncode:
        print("FAIL render", a[-2:], r.stderr.strip()[-300:]); sys.exit(1)
    return {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(r.stdout) if d}

def ok(name, cond, got=""):
    global bad
    bad += not cond
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  got: %s" % (got,)))

def env(dep):
    return {e["name"]: e.get("value") for e in dep["spec"]["template"]["spec"]["containers"][0].get("env", [])}

off, on = render(*BASE), render(*ON)
mine = lambda n: "tier-metrics-" in n or "metrics-hub" in n
ok("A off renders no collector and no receiver", not [k for k in off if mine(k[1])], [k for k in off if mine(k[1])])
ok("A off sets no Electric metrics port", not [k for k, d in off.items() if k[0] == "Deployment" and "ELECTRIC_PROMETHEUS_PORT" in env(d)])

changed = sorted(k[1] for k in off if off[k] != on.get(k))
ok("B only the listed tier's Electric and the image pre-flight change",
   [c for c in changed if "images-pullable" not in c] == ["t-tier-electric-edge-01"], changed)
ok("B every new object is this feature's", all(mine(k[1]) for k in on if k not in off), [k for k in on if k not in off])

el = on[("Deployment", "t-tier-electric-edge-01")]
pep = on[("Deployment", "t-tier-pep-edge-01")]
conf = yaml.safe_load(on[("ConfigMap", "t-tier-metrics-edge-01")]["data"]["prometheus.yml"])
targets = {s["job_name"]: s["static_configs"][0]["targets"] for s in conf["scrape_configs"]}
ports = {"projector": "8084", "electric": env(el)["ELECTRIC_PROMETHEUS_PORT"], "pep": env(pep)["OPENDDIL_PEP_METRICS_PORT"]}
ok("C targets are this tier's three components, on their own ports",
   targets == {j: ["t-tier-metrics-edge-01-%s:%s" % (j, p)] for j, p in ports.items()}, targets)
ok("C the tier projector keeps its default metrics port", "METRICS_PORT" not in env(on[("Deployment", "t-tier-projector-edge-01")]))
for j, p in ports.items():
    svc = on[("Service", "t-tier-metrics-edge-01-" + j)]["spec"]
    lab = on[("Deployment", "t-tier-%s-edge-01" % j)]["spec"]["template"]["metadata"]["labels"]
    ok("C the %s Service is headless and selects the %s pod" % (j, j),
       svc["clusterIP"] == "None" and svc["selector"].items() <= lab.items() and str(svc["ports"][0]["port"]) == p, svc)
url = conf["remote_write"][0]["url"]
hub = on[("Service", "t-metrics-hub")]["spec"]
ok("C writes to the hub receiver", url == "http://t-metrics-hub:%d/api/v1/write" % hub["ports"][0]["port"], url)
ok("C series carry the tier", conf["global"]["external_labels"] == {"tier": "edge-01"})
hargs = on[("Deployment", "t-metrics-hub")]["spec"]["template"]["spec"]["containers"][0]["args"]
ok("C the receiver accepts remote write", "--web.enable-remote-write-receiver" in hargs, hargs)
hconf = yaml.safe_load(on[("ConfigMap", "t-metrics-hub")]["data"]["prometheus.yml"])
args = on[("Deployment", "t-tier-metrics-edge-01")]["spec"]["template"]["spec"]["containers"][0]["args"]
ok("C the receiver's out-of-order window is the collector's buffer",
   "--storage.agent.retention.max-time=" + hconf["storage"]["tsdb"]["out_of_order_time_window"] in args, args)

POL = ("NetworkPolicy", "t-tier-metrics-edge-01-electric")
ok("D the receiver admits collectors only", ("NetworkPolicy", "t-metrics-hub-collectors-only") in on)
ok("D no Electric policy without the lockdown", POL not in on)
lock = render(*ON, "--set", "releasability.lockDownElectric=true")
ok("D with the lockdown the collector reaches Electric's metrics port only",
   POL in lock and [p["port"] for r in lock[POL]["spec"]["ingress"] for p in r["ports"]] == [int(ports["electric"])]
   and ("NetworkPolicy", "t-tier-electric-pep-only-edge-01") in lock)

own = render(*ON, "--set", "tierMetrics.remoteWrite.url=https://example.invalid/w")
c2 = yaml.safe_load(own[("ConfigMap", "t-tier-metrics-edge-01")]["data"]["prometheus.yml"])
ok("E an own url is used and no receiver renders",
   c2["remote_write"][0]["url"] == "https://example.invalid/w" and not [k for k in own if "metrics-hub" in k[1]])

for name, a, want in (
    ("no tiers", BASE + ["--set", "tierMetrics.enabled=true"], "tierMetrics.tiers is empty"),
    ("an unknown tier", BASE + ["--set", "tierMetrics.enabled=true", "--set", "tierMetrics.tiers={edge-99}"], 'names "edge-99"'),
    ("a tier that is not a tier node", ["--set", "tierNode.enabled=true", "--set", "tierNode.tiers={edge-02}",
     "--set", "tierMetrics.enabled=true", "--set", "tierMetrics.tiers={edge-01}"], 'names "edge-01"')):
    r = helm(*a)
    ok("F refused: " + name, r.returncode != 0 and want in r.stderr, r.stderr.strip()[-200:])
nopep = render("--set", "tierNode.enabled=true", "--set", "tierMetrics.enabled=true", "--set", "tierMetrics.tiers={edge-01}")
c3 = yaml.safe_load(nopep[("ConfigMap", "t-tier-metrics-edge-01")]["data"]["prometheus.yml"])
ok("F without releasability there is no PEP target", [s["job_name"] for s in c3["scrape_configs"]] == ["projector", "electric"])

# --- G. followLink -----------------------------------------------------------
import json, re
LC = BASE + ["--set", "linkControl.enabled=true"]
FL = ["--set", "tierMetrics.enabled=true", "--set", "tierMetrics.tiers={edge-01}"]
ON_FL = ["--set", "tierMetrics.followLink.enabled=true"]
r = helm(*BASE, *FL, *ON_FL)
ok("G1 followLink without linkControl is refused", r.returncode != 0 and "needs linkControl.enabled" in r.stderr, r.stderr.strip()[-200:])
r = helm(*LC, *FL, *ON_FL, "--set", "tierMetrics.remoteWrite.url=http://x:9/api/v1/write")
ok("G2 followLink with an own url is refused", r.returncode != 0 and "in-chart receiver only" in r.stderr, r.stderr.strip()[-200:])

g3 = render(*LC, *FL)
g3json = json.loads(g3[("ConfigMap", "t-toxiproxy-config")]["data"]["toxiproxy.json"])
g3dep = g3[("Deployment", "t-toxiproxy")]
g3url = yaml.safe_load(g3[("ConfigMap", "t-tier-metrics-edge-01")]["data"]["prometheus.yml"])["remote_write"][0]["url"]
dom = re.match(r"http://t-metrics-hub(.*):9090/api/v1/write$", g3url)
ok("G3 followLink off: the collector writes to the hub", dom is not None, g3url)
dom = dom.group(1) if dom else ""
ok("G3 followLink off: no metrics proxy in toxiproxy.json", not [p for p in g3json if p["name"].startswith("metrics-")], g3json)
ok("G3 followLink off: one toxiproxy container, no follow checksum, no follow keys",
   len(g3dep["spec"]["template"]["spec"]["containers"]) == 1
   and "checksum/metrics-follow" not in g3dep["spec"]["template"]["metadata"]["annotations"]
   and set(g3[("ConfigMap", "t-toxiproxy-config")]["data"]) == {"toxiproxy.json"})

g4 = render(*LC, *FL, *ON_FL)
g4json = json.loads(g4[("ConfigMap", "t-toxiproxy-config")]["data"]["toxiproxy.json"])
mp = [p for p in g4json if p["name"] == "metrics-edge-01"]
ok("G4 metrics-edge-01 proxy fronts the receiver",
   mp == [{"name": "metrics-edge-01", "listen": "0.0.0.0:18500", "upstream": "t-metrics-hub%s:9090" % dom, "enabled": True}], mp)
ok("G4 the uplink proxies are unchanged", [p for p in g4json if p["name"].startswith("uplink-")] == g3json)
ok("G4 metrics-links follows edge-01 then region-east",
   g4[("ConfigMap", "t-toxiproxy-config")]["data"]["metrics-links"] == "metrics-edge-01 uplink-edge-01 uplink-region-east" + chr(10),
   g4[("ConfigMap", "t-toxiproxy-config")]["data"].get("metrics-links"))
dep = g4[("Deployment", "t-toxiproxy")]
cs = {c["name"]: c for c in dep["spec"]["template"]["spec"]["containers"]}
col = g4[("Deployment", "t-tier-metrics-edge-01")]["spec"]["template"]["spec"]["containers"][0]
ok("G4 the follower runs the collector's image", "metrics-follow" in cs and cs["metrics-follow"]["image"] == col["image"], list(cs))
ok("G4 the toxiproxy container carries port 18500", 18500 in [p["containerPort"] for p in cs["toxiproxy"]["ports"]])
ok("G4 the Service carries port 18500", 18500 in [p["port"] for p in g4[("Service", "t-toxiproxy")]["spec"]["ports"]])
gurl = yaml.safe_load(g4[("ConfigMap", "t-tier-metrics-edge-01")]["data"]["prometheus.yml"])["remote_write"][0]["url"]
ok("G4 the collector writes through the proxy", gurl == "http://t-toxiproxy%s:18500/api/v1/write" % dom, gurl)
frm = [s["matchLabels"] for r in g4[("NetworkPolicy", "t-metrics-hub-collectors-only")]["spec"]["ingress"] for f in r["from"] for s in [f["podSelector"]]]
ok("G4 the receiver admits toxiproxy and metrics readers, not collectors",
   len(frm) == 2 and any(m.get("openddil.io/metrics-reader") == "true" for m in frm)
   and any(m.get("app.kubernetes.io/component") == "toxiproxy" or "toxiproxy" in m.values() for m in frm)
   and not any("tier-metrics-edge-01" in m.values() for m in frm), frm)
ann = dep["spec"]["template"]["metadata"]["annotations"]
ok("G4 checksum/config changed and checksum/metrics-follow is present",
   ann["checksum/config"] != g3dep["spec"]["template"]["metadata"]["annotations"]["checksum/config"] and "checksum/metrics-follow" in ann, ann)

r = helm(*LC, *FL, *ON_FL, "--set", "toxiproxy.metricsPortBase=18400")
ok("G5 a metrics port equal to an uplink port is refused", r.returncode != 0 and "port 18400" in r.stderr, r.stderr.strip()[-200:])
print("%d failed" % bad)
sys.exit(1 if bad else 0)
PYEOF
