#!/usr/bin/env bash
# ===========================================================================
# test_broker_uplink_tls.sh -- offline render proof of mutual TLS on the broker
# uplink listeners (brokerSecurity.uplinkTls), off by default.
#
# Topology: region-a runs a tier node with edge-a1 and edge-a2 under it;
# edge-d is attached directly to HQ. Parent brokers: region-a and hq. Relays:
# the edge bridges of edge-a1, edge-a2, edge-d and the tier uplink of region-a.
#
# Cases (release name "t"):
#   A. default values: no kafka_api_tls, no uplink-tls volume, no Certificate,
#      and every relay still dials its parent's plaintext Service.
#   B. on, link control off: each parent broker carries the uplink_tls
#      listener and one kafka_api_tls entry with require_client_auth, exposes
#      the port on its container and Service, mounts its server Secret; each
#      relay has tls enabled, dials <parent service>:<port> and mounts its
#      client Secret by the fixed name.
#   C. on, link control on: every uplink_<n> listener has an entry, no
#      uplink_tls listener exists, relays dial toxiproxy.
#   D. certManager on: one Certificate per server and client Secret; SANs,
#      common names, usages and durations as specified.
#   E. certManager on with an empty issuer name: the render fails with the
#      message.
#   F. on with persistence.redpandaUseEmptyDir: one volumes list per parent
#      broker holding data and uplink-tls; a broker with no children, data only.
#
#   G. relay pods mount the client Secret readable by a non-root process: on,
#      each edge bridge and tier uplink Deployment has pod fsGroup 2000 (3000
#      with relayFsGroup=3000) and the Secret volume keeps defaultMode 0440;
#      off, none has a pod securityContext.
#
#   H. start record: switch on, all four relay Deployments (three edge
#      bridges, one tier uplink) have a command whose script records the
#      mounted client certificate, stops with exit 1 if the record is not
#      there afterwards, and only then execs the relay (after the gate loop
#      when the gate is on, with the record emptied first; alone when
#      relayGate.enabled=false). Each has the uplink-cert-record scratch
#      volume with a size limit, mounted writable, and no other object has
#      it. With restartRelayOnRenewal=false: no record step, no such volume,
#      and no command at all when the gate is off. Switch off: no such
#      volume anywhere.
#   I. liveness term: switch on, every relay has an exec liveness probe that
#      compares the mounted certificate with the record, then runs the stall
#      probe script (stall probe on) or exits 0 (stall probe off, the probe
#      block and its timing fields still rendered). Switch off, or
#      restartRelayOnRenewal=false: the probe is exactly as before.
#   J. the scripts run: the rendered liveness and start scripts of one edge
#      bridge and one tier uplink, with the fixed paths pointed at a temp
#      folder, run under sh and bash against made-up certificate text. A
#      record that cannot be written, a record cut short, and an empty or
#      missing mounted certificate each end the start script with exit 1 and
#      its message, and the relay is NOT started. Under the gate, a record
#      left by an earlier start is empty while the gate waits. With or
#      without the gate, a record left by an earlier start that cannot be
#      overwritten (a read-only file) stops the start with the message, the
#      relay NOT started and the old record unchanged: without the gate
#      nothing empties it first, so the comparison is the only stop. (Root
#      writes through a read-only file, so as root this one is not run: J's
#      one line is then NOT RUN, and the run ends with exit 2.)
#   K. relayFsGroup rule: 0, empty, negative and a word fail the render with
#      the message; 2000 and 3000 render. With the switch on, every Deployment
#      has the uplink-tls volume if and only if its pod fsGroup equals the
#      value, and has no pod securityContext with the switch off.
#
# Renders are held in memory (a shell variable and a pipe), never written to a
# file: a render may hold Secret documents. Exit 0 = ALL PASS, 1 = FAILED,
# 2 = skipped (no python with PyYAML, or no helm) or, as root, every case run
# passed but one J case was not run.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

# Values only (no Secrets): safe on disk.
cat > "$TMP/values.yaml" <<'YAML'
tierNode:
  enabled: true
  tiers: [region-a, edge-a1, edge-a2]
linkStatus:
  enabled: true
releasability:
  enabled: true
regions:
  - id: region-a
edges:
  - id: edge-a1
    region: region-a
    udpPort: 62040
  - id: edge-a2
    region: region-a
    udpPort: 62041
  - id: edge-d
    udpPort: 62042
tiers:
  - {id: region-a, kind: region, parent: root, hasChildren: true, label: region-a, publicOrigin: "", directIngest: false, region: region-a}
  - {id: edge-a1, kind: edge, parent: region-a, hasChildren: false, label: edge-a1, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-a2, kind: edge, parent: region-a, hasChildren: false, label: edge-a2, publicOrigin: "", directIngest: true, region: region-a}
  - {id: edge-d, kind: edge, parent: "", hasChildren: false, label: edge-d, publicOrigin: "", directIngest: true, region: ""}
YAML

# render <var-name> [helm flags]: the render goes into the named variable;
# stderr is kept in ERR. Returns helm's exit status.
ERR=""
render() {
  local __var="$1"; shift
  local __out
  __out="$(helm template t "$CHART" -f "$TMP/values.yaml" "$@" 2>"$TMP/err.txt")"
  local rc=$?
  ERR="$(cat "$TMP/err.txt")"
  printf -v "$__var" '%s' "$__out"
  return $rc
}

# check <case> <mode> <render>: the python checks for one case read the render
# on stdin and print FAIL lines for each miss. Prints PASS or FAIL for the case.
check() {
  local name="$1" mode="$2" r="$3" out
  out="$(printf '%s\n' "$r" | "$PY" -c '
import sys, yaml, json
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
miss = []
def need(cond, msg):
    if not cond: miss.append(msg)

sts = {d["metadata"]["name"]: d for d in docs if d["kind"] == "StatefulSet"}
svc = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Service"}
dep = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Deployment"}
cms = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ConfigMap"}
certs = [d for d in docs if d["kind"] == "Certificate"]

for d in docs:
    need("apiVersion" in d, "%s/%s: no apiVersion" % (d.get("kind"), d.get("metadata", {}).get("name")))

def args_of(name):
    return sts[name]["spec"]["template"]["spec"]["containers"][0]["args"]
def tls_entries(name):
    out = []
    a = args_of(name)
    for i, x in enumerate(a):
        if isinstance(x, str) and x.startswith("redpanda.kafka_api_tls="):
            need(a[i-1] == "--set", name + ": kafka_api_tls not preceded by --set")
            out.append(yaml.safe_load(x.split("=", 1)[1]))
    return out
def vols(name):
    return {v["name"]: v for v in sts[name]["spec"]["template"]["spec"].get("volumes", [])}
def mounts(d):
    return {m["name"]: m for m in d["spec"]["template"]["spec"]["containers"][0].get("volumeMounts", [])}
def dvols(d):
    return {v["name"]: v for v in d["spec"]["template"]["spec"].get("volumes", [])}
def relay_cfg(tier):
    for n in ("t-edge-hq-bridge-config-" + tier, "t-tier-uplink-config-" + tier):
        if n in cms:
            return n, yaml.safe_load(cms[n]["data"]["connect.yaml"])
    return None, None
def relay_dep(tier):
    for n in ("t-edge-hq-bridge-" + tier, "t-tier-uplink-" + tier):
        if n in dep:
            return dep[n]
    return None

PLAIN = {"edge-a1": "t-redpanda-region-a:9092", "edge-a2": "t-redpanda-region-a:9092",
         "edge-d": "t-redpanda-hq:19092", "region-a": "t-redpanda-hq:19092"}
TLSP = {"edge-a1": "t-redpanda-region-a:9094", "edge-a2": "t-redpanda-region-a:9094",
        "edge-d": "t-redpanda-hq:19094", "region-a": "t-redpanda-hq:19094"}
PARENTS = ["t-redpanda-region-a", "t-redpanda-hq"]
LEAVES = ["t-redpanda-edge-a1", "t-redpanda-edge-a2", "t-redpanda-edge-d"]
RELAYS = ["edge-a1", "edge-a2", "edge-d", "region-a"]

if mode == "default":
    for n in list(sts):
        need(not tls_entries(n), n + ": kafka_api_tls present")
        need("uplink-tls" not in vols(n), n + ": uplink-tls volume present")
        need("uplink-tls" not in mounts(sts[n]), n + ": uplink-tls mount present")
    need(not certs, "Certificate rendered")
    for t in RELAYS:
        nm, c = relay_cfg(t)
        need(c is not None, t + ": no relay config")
        if c is None: continue
        k = c["output"]["kafka"]
        need(k["addresses"] == [PLAIN[t]], "%s: dials %s, want %s" % (t, k["addresses"], PLAIN[t]))
        need("tls" not in k, t + ": tls block present")
        d = relay_dep(t)
        need(d is not None and "uplink-tls" not in dvols(d), t + ": uplink-tls volume present")
    need("uplink_tls" not in json.dumps(docs), "uplink_tls rendered")

if mode == "on-nolc":
    need(not certs, "Certificate rendered with certManager off")
    for n, port, secret in (("t-redpanda-region-a", 9094, "t-broker-uplink-tls-region-a"), ("t-redpanda-hq", 19094, "t-broker-uplink-tls-hq")):
        e = tls_entries(n)
        need(len(e) == 1 and len(e[0]) == 1, "%s: want one kafka_api_tls entry, got %s" % (n, e))
        if e and e[0]:
            x = e[0][0]
            need(x["name"] == "uplink_tls" and x["enabled"] is True and x["require_client_auth"] is True, n + ": entry " + str(x))
            need(x["cert_file"] == "/etc/redpanda/uplink-tls/tls.crt" and x["key_file"] == "/etc/redpanda/uplink-tls/tls.key" and x["truststore_file"] == "/etc/redpanda/uplink-tls/ca.crt", n + ": paths " + str(x))
        a = args_of(n)
        ka = a[a.index("--kafka-addr") + 1]
        aa = a[a.index("--advertise-kafka-addr") + 1]
        need("uplink_tls://0.0.0.0:%d" % port in ka.split(","), n + ": listener missing in " + ka)
        need("uplink_tls://%s:%d" % (n, port) in aa.split(","), n + ": advertise missing in " + aa)
        need("PLAINTEXT" in ka and "OUTSIDE" in ka, n + ": plaintext listeners changed")
        c = sts[n]["spec"]["template"]["spec"]["containers"][0]
        need(any(p["containerPort"] == port for p in c["ports"]), n + ": container port missing")
        need(any(p["port"] == port for p in svc[n]["spec"]["ports"]), n + ": service port missing")
        v = vols(n).get("uplink-tls")
        need(v is not None and v["secret"]["secretName"] == secret, n + ": server secret volume " + str(v))
        m = mounts(sts[n]).get("uplink-tls")
        need(m is not None and m["mountPath"] == "/etc/redpanda/uplink-tls" and m.get("readOnly") is True, n + ": mount " + str(m))
    for n in LEAVES:
        need(not tls_entries(n), n + ": leaf broker has kafka_api_tls")
        need("uplink-tls" not in vols(n), n + ": leaf broker has uplink-tls volume")
    for t in RELAYS:
        nm, c = relay_cfg(t)
        need(c is not None, t + ": no relay config")
        if c is None: continue
        k = c["output"]["kafka"]
        need(k["addresses"] == [TLSP[t]], "%s: dials %s, want %s" % (t, k["addresses"], TLSP[t]))
        need(k.get("tls") == {"enabled": True, "root_cas_file": "/etc/uplink-tls/ca.crt", "client_certs": [{"cert_file": "/etc/uplink-tls/tls.crt", "key_file": "/etc/uplink-tls/tls.key"}]}, "%s: tls block %s" % (t, k.get("tls")))
        need("tls" not in c["input"]["kafka"], t + ": input kafka gained tls")
        d = relay_dep(t)
        v = dvols(d).get("uplink-tls") if d else None
        need(v is not None and v["secret"]["secretName"] == "t-uplink-client-tls-" + t, "%s: client secret volume %s" % (t, v))
        m = mounts(d).get("uplink-tls") if d else None
        need(m is not None and m["mountPath"] == "/etc/uplink-tls" and m.get("readOnly") is True, "%s: mount %s" % (t, m))
        env = {e["name"]: e.get("value") for e in d["spec"]["template"]["spec"]["containers"][0].get("env", [])}
        need(env.get("DEST_HOST") + ":" + env.get("DEST_PORT") == TLSP[t], "%s: DEST env %s" % (t, env))

if mode == "on-lc":
    need("uplink_tls" not in json.dumps(docs), "uplink_tls listener rendered with link control on")
    for n in PARENTS:
        a = args_of(n)
        ka = a[a.index("--kafka-addr") + 1]
        names = [x.split("://")[0] for x in ka.split(",") if x.startswith("uplink_")]
        e = tls_entries(n)
        need(len(e) == 1, n + ": want one kafka_api_tls argument")
        got = [x["name"] for x in e[0]] if e else []
        need(names and got == names, "%s: tls entries %s vs listeners %s" % (n, got, names))
        need(all(x["require_client_auth"] is True and x["enabled"] is True for x in (e[0] if e else [])), n + ": client auth not required")
    for t in RELAYS:
        nm, c = relay_cfg(t)
        k = c["output"]["kafka"]
        need(len(k["addresses"]) == 1 and k["addresses"][0].startswith("t-toxiproxy:"), "%s: dials %s" % (t, k["addresses"]))
        need(k.get("tls", {}).get("enabled") is True, t + ": tls not enabled")
        d = relay_dep(t)
        need("uplink-tls" in dvols(d), t + ": client volume missing")

if mode == "emptydir":
    for n in PARENTS + LEAVES:
        vl = sts[n]["spec"]["template"]["spec"].get("volumes")
        names = sorted(v["name"] for v in vl) if isinstance(vl, list) else None
        want = ["data", "uplink-tls"] if n in PARENTS else ["data"]
        need(names == want, "%s: volumes %s, want %s" % (n, names, want))

if mode == "certs":
    got = {c["metadata"]["name"]: c for c in certs}
    want_servers = {"t-broker-uplink-tls-region-a": ("t-redpanda-region-a", "2160h"), "t-broker-uplink-tls-hq": ("t-redpanda-hq", "2160h")}
    want_clients = {"t-uplink-client-tls-edge-a1": "336h", "t-uplink-client-tls-edge-a2": "336h", "t-uplink-client-tls-edge-d": "336h", "t-uplink-client-tls-region-a": "2160h"}
    need(sorted(got) == sorted(list(want_servers) + list(want_clients)), "certificate set " + str(sorted(got)))
    for n, (svcname, dur) in want_servers.items():
        c = got.get(n)
        if not c: continue
        s = c["spec"]
        need(s["secretName"] == n and s["duration"] == dur and s["renewBefore"] == "72h", n + ": " + str(s))
        need(sorted(s["dnsNames"]) == sorted([svcname, svcname + ".ns.svc", "t-toxiproxy", "t-toxiproxy.ns.svc"]), n + ": SANs " + str(s["dnsNames"]))
        need(s["issuerRef"] == {"name": "test-issuer", "kind": "Issuer", "group": "cert-manager.io"}, n + ": issuerRef " + str(s["issuerRef"]))
        need("server auth" in s["usages"] and "client auth" not in s["usages"], n + ": usages")
    for n, dur in want_clients.items():
        c = got.get(n)
        if not c: continue
        s = c["spec"]
        tier = n[len("t-uplink-client-tls-"):]
        need(s["secretName"] == n and s["duration"] == dur and s["renewBefore"] == "72h", n + ": " + str(s))
        need(s["commonName"] == "uplink-" + tier, n + ": commonName " + str(s.get("commonName")))
        need("client auth" in s["usages"] and "server auth" not in s["usages"], n + ": usages")

if mode.startswith("fsgroup:"):
    want = mode.split(":", 1)[1]
    seen = {"edge-hq-bridge": 0, "tier-uplink": 0}
    for n, d in dep.items():
        kind = [k for k in seen if n.startswith("t-" + k + "-")]
        if not kind: continue
        pod = d["spec"]["template"]["spec"]
        if "uplink-tls" not in dvols(d):
            continue
        seen[kind[0]] += 1
        sc = pod.get("securityContext")
        if want == "none":
            need(sc is None, n + ": pod securityContext present with the switch off: " + str(sc))
        else:
            need(sc is not None and sc.get("fsGroup") == int(want), n + ": fsGroup " + str((sc or {}).get("fsGroup")) + ", want " + want)
            need(dvols(d)["uplink-tls"]["secret"].get("defaultMode") == 288, n + ": defaultMode " + str(dvols(d)["uplink-tls"]["secret"].get("defaultMode")))
    if want == "none":
        # With the switch off no relay mounts uplink-tls, so count the relays
        # by name instead: the check must still have looked at both kinds.
        for n in dep:
            for k in seen:
                if n.startswith("t-" + k + "-"): seen[k] += 1
                if n.startswith("t-" + k + "-"):
                    need(dep[n]["spec"]["template"]["spec"].get("securityContext") is None, n + ": pod securityContext present with the switch off")
    for k, c in seen.items():
        need(c > 0, "no " + k + " Deployment examined")

print("\n".join(miss))
' "$mode" 2>&1)"
  if [ -z "$out" ]; then echo "PASS $name"; else echo "FAIL $name:"; echo "$out" | sed 's/^/    /'; FAIL=1; fi
}

ON=(--set brokerSecurity.uplinkTls.enabled=true)

# ---- A -------------------------------------------------------------------
render R_A || { echo "render A failed:"; echo "$ERR" | tail -5; exit 1; }
check "A default values render no uplink TLS" default "$R_A"

# ---- B -------------------------------------------------------------------
render R_B "${ON[@]}" || { echo "render B failed:"; echo "$ERR" | tail -5; exit 1; }
check "B on, link control off" on-nolc "$R_B"

# ---- C -------------------------------------------------------------------
render R_C "${ON[@]}" --set linkControl.enabled=true || { echo "render C failed:"; echo "$ERR" | tail -5; exit 1; }
check "C on, link control on" on-lc "$R_C"

# ---- D -------------------------------------------------------------------
render R_D "${ON[@]}" --set brokerSecurity.uplinkTls.certManager.enabled=true \
  --set brokerSecurity.uplinkTls.certManager.issuerRef.name=test-issuer \
  --set global.clusterDomain=.ns.svc || { echo "render D failed:"; echo "$ERR" | tail -5; exit 1; }
check "D certManager on" certs "$R_D"

# ---- F -------------------------------------------------------------------
render R_F "${ON[@]}" --set persistence.redpandaUseEmptyDir=true || { echo "render F failed:"; echo "$ERR" | tail -5; exit 1; }
check "F on with emptyDir data volumes" emptydir "$R_F"

# ---- G -------------------------------------------------------------------
render R_G1 "${ON[@]}" || { echo "render G1 failed:"; echo "$ERR" | tail -5; exit 1; }
check "G relay pods carry fsGroup 2000 and the secret mode stays 0440" fsgroup:2000 "$R_G1"
render R_G2 "${ON[@]}" --set brokerSecurity.uplinkTls.relayFsGroup=3000 || { echo "render G2 failed:"; echo "$ERR" | tail -5; exit 1; }
check "G relayFsGroup=3000 reaches the relay pods" fsgroup:3000 "$R_G2"
check "G switch off leaves the relay pods without a securityContext" fsgroup:none "$R_A"

# ---- H, I, J, K: relay restart on a renewed client certificate -----------
# One python program for these cases. Stdin holds one render, or two split by
# a #####SPLIT line; argv: mode, then the mode's arguments.
PYREL="$(cat <<'PYEOF'
import sys, yaml
mode = sys.argv[1]
arg = sys.argv[2] if len(sys.argv) > 2 else ""
parts = sys.stdin.read().split("\n#####SPLIT\n")
renders = [[d for d in yaml.safe_load_all(p) if d] for p in parts]
miss = []
def need(cond, msg):
    if not cond: miss.append(msg)

RECPATH = "/uplink-cert-record/tls.crt.at-start"
NOSTART = "not starting, because a relay without its record is never restarted on a renewal"
RECORD = ['r=' + RECPATH,
          'cat /etc/uplink-tls/tls.crt > "$r"',
          'if [ ! -f "$r" ] || [ ! -s "$r" ] || [ "$(cat "$r")" != "$(cat /etc/uplink-tls/tls.crt)" ]; then',
          '  echo "relay start: the client certificate could not be recorded at $r; ' + NOSTART + '"',
          '  exit 1',
          'fi']
CLEAR = ('cat /dev/null > ' + RECPATH + ' || { echo "relay start: the certificate record at ' + RECPATH
         + ' cannot be written; ' + NOSTART + '"; exit 1; }')
VOL = "uplink-cert-record"

def record_volume(d, c):
    vols = [v for v in d["spec"]["template"]["spec"].get("volumes") or [] if v["name"] == VOL]
    mnts = [m for m in c.get("volumeMounts") or [] if m["name"] == VOL]
    return vols, mnts

def holders(docs):
    out = []
    for d in docs:
        spec = ((d.get("spec") or {}).get("template") or {}).get("spec") or {}
        if any(v.get("name") == VOL for v in spec.get("volumes") or []):
            out.append(d["metadata"]["name"])
    return sorted(out)
EXEC = 'exec /redpanda-connect "$@"'
STALL = "exec /bin/sh /probe/relay-stall-probe.sh"

def relays(docs):
    out = {}
    for d in docs:
        if d["kind"] != "Deployment": continue
        n = d["metadata"]["name"]
        if n.startswith("t-edge-hq-bridge-") or n.startswith("t-tier-uplink-"):
            cs = [x for x in d["spec"]["template"]["spec"]["containers"] if x["name"] in ("bridge", "uplink")]
            if cs: out[n] = (d, cs[0])
    return out

def four(rl):
    need(sorted(rl) == ["t-edge-hq-bridge-edge-a1", "t-edge-hq-bridge-edge-a2", "t-edge-hq-bridge-edge-d", "t-tier-uplink-region-a"],
         "relay Deployments: " + str(sorted(rl)))

def script_of(n, c):
    cmd = c.get("command")
    need(cmd is not None and len(cmd) == 4 and cmd[:2] == ["/bin/sh", "-c"], n + ": command " + str(cmd))
    return cmd[2] if cmd and len(cmd) == 4 else ""

if mode == "start":
    gate = arg.startswith("gate:")
    rec = arg.endswith(":rec")
    rl = relays(renders[0]); four(rl)
    for n, (d, c) in sorted(rl.items()):
        if rec:
            sc = script_of(n, c)
            lines = sc.splitlines()
            need(lines.count(EXEC) == 1, n + ": exec line count " + str(lines.count(EXEC)))
            need(lines[-len(RECORD) - 1:] == RECORD + [EXEC], n + ": the script does not end with the record step and then the exec: " + str(lines[-len(RECORD) - 1:]))
            need(lines.count(RECORD[1]) == 1 and lines.count("  exit 1") == 1, n + ": record step count")
            vols, mnts = record_volume(d, c)
            need(len(vols) == 1 and vols[0].get("emptyDir") == {"sizeLimit": "1Mi"}, n + ": record volume " + str(vols))
            need(len(mnts) == 1 and mnts[0].get("mountPath") == "/uplink-cert-record" and not mnts[0].get("readOnly"), n + ": record mount " + str(mnts))
            need(c["command"][3] == ("relay-gate" if gate else "relay-start"), n + ": name argument " + str(c["command"][3:]))
            if gate:
                need("while ! nc -z" in sc, n + ": gate loop missing")
                need(lines[:1] == [CLEAR] and lines.count(CLEAR) == 1, n + ": the gate script does not empty the record first: " + str(lines[:1]))
            else:
                need(lines == RECORD + [EXEC], n + ": script is not only the record step and the exec: " + str(lines))
            need(c.get("args"), n + ": args missing")
        else:
            vols, mnts = record_volume(d, c)
            need(not vols and not mnts, n + ": record volume or mount present with restart off")
            if gate:
                need("tls.crt" not in script_of(n, c), n + ": record line present with restart off")
            else:
                need("command" not in c, n + ": command present: " + str(c.get("command")))
    need(holders(renders[0]) == (sorted(rl) if rec else []), "objects holding the record volume: " + str(holders(renders[0])))

if mode == "novol":
    need(holders(renders[0]) == [], "objects holding the record volume: " + str(holders(renders[0])))
    need(VOL not in parts[0], "the render names " + VOL)

if mode == "live":
    stall = arg.startswith("stall:")
    on = arg.endswith(":on")
    rl = relays(renders[0]); four(rl)
    for n, (d, c) in sorted(rl.items()):
        lp = c.get("livenessProbe")
        if on:
            need(lp is not None, n + ": no livenessProbe");
            if lp is None: continue
            cmd = lp["exec"]["command"]
            need(len(cmd) == 3 and cmd[:2] == ["/bin/sh", "-c"], n + ": probe command " + str(cmd[:2]))
            sc = cmd[2] if len(cmd) == 3 else ""
            need('[ "$now" != "$(cat "$s")" ]' in sc and "exit 1" in sc and "/etc/uplink-tls/tls.crt" in sc and sc.splitlines()[:1] == ["s=" + RECPATH], n + ": comparison missing")
            last = sc.splitlines()[-1] if sc else ""
            need(last == (STALL if stall else "exit 0"), n + ": last line " + last)
            need(lp.get("initialDelaySeconds") == 180 and lp.get("periodSeconds") == 60 and lp.get("failureThreshold") == 3 and lp.get("timeoutSeconds") == 10, n + ": timing fields " + str(lp))
        elif stall:
            need(lp is not None and lp["exec"]["command"] == ["/bin/sh", "/probe/relay-stall-probe.sh"], n + ": probe command " + str(lp))
        else:
            need(lp is None, n + ": livenessProbe present")

if mode == "extract":
    # argv: extract <dir> <tag> <jpath>
    outdir, tag, jp = sys.argv[2], sys.argv[3], sys.argv[4]
    subs = [("/uplink-cert-record", jp + "/recdir"), ("/etc/uplink-tls", jp + "/mnt"),
            ("/probe/relay-stall-probe.sh", jp + "/stall.sh"), ("/redpanda-connect", jp + "/relay")]
    rl = relays(renders[0])
    for kind, n in (("edge", "t-edge-hq-bridge-edge-a1"), ("tier", "t-tier-uplink-region-a")):
        d, c = rl[n]
        for what, sc in (("live", (c.get("livenessProbe") or {}).get("exec", {}).get("command", [None] * 3)[2:3]),
                         ("start", (c.get("command") or [None] * 3)[2:3])):
            if not sc or sc[0] is None:
                continue
            t = rest = sc[0]
            for a, b in subs: t = t.replace(a, b); rest = rest.replace(a, "")
            # A script that still names a path outside the temp folder is not written, so it is never run here.
            if "/tmp/" in rest or "/etc/" in rest or "/var/" in rest:
                print("not extracted, a path outside the temp folder is left in it: %s.%s.%s" % (tag, kind, what))
                continue
            open("%s/%s.%s.%s.sh" % (outdir, tag, kind, what), "w").write(t)

if mode == "fsk":
    want = int(arg)
    on = relays(renders[0]); off = {}
    docs_on, docs_off = renders[0], renders[1]
    def deps(docs): return {d["metadata"]["name"]: d for d in docs if d["kind"] == "Deployment"}
    don, doff = deps(docs_on), deps(docs_off)
    withvol = 0
    need(sorted(don) == sorted(doff), "Deployment sets differ between the renders")
    for n, d in sorted(don.items()):
        pod = d["spec"]["template"]["spec"]
        has = any(v["name"] == "uplink-tls" for v in pod.get("volumes", []))
        sc = pod.get("securityContext")
        fs = (sc or {}).get("fsGroup")
        need(has == (fs == want), "%s: uplink-tls volume %s but fsGroup %s (want %d)" % (n, has, fs, want))
        if has: withvol += 1
        if n in doff:
            need(doff[n]["spec"]["template"]["spec"].get("securityContext") is None, n + ": securityContext in the switch-off render")
    need(withvol == 4, "Deployments with the uplink-tls volume: %d, want 4" % withvol)
    need(len(don) > 4, "only %d Deployments examined" % len(don))

if miss: print("\n".join(miss))
PYEOF
)"

# pycheck <name> <renders...> -- <mode> [args]: renders joined by #####SPLIT.
pycheck() {
  local name="$1"; shift
  local joined="" first=1
  while [ "$1" != "--" ]; do
    if [ "$first" = 1 ]; then joined="$1"; first=0; else joined="$joined"$'\n#####SPLIT\n'"$1"; fi
    shift
  done
  shift
  local out
  out="$(printf '%s\n' "$joined" | "$PY" -c "$PYREL" "$@" 2>&1)"
  if [ -z "$out" ]; then echo "PASS $name"; else echo "FAIL $name:"; echo "$out" | sed 's/^/    /'; FAIL=1; fi
}

render R_NOGATE "${ON[@]}" --set relayGate.enabled=false || { echo "render H nogate failed:"; echo "$ERR" | tail -5; exit 1; }
render R_NORS "${ON[@]}" --set brokerSecurity.uplinkTls.restartRelayOnRenewal=false || { echo "render H norestart failed:"; echo "$ERR" | tail -5; exit 1; }
render R_NORS_NOGATE "${ON[@]}" --set brokerSecurity.uplinkTls.restartRelayOnRenewal=false --set relayGate.enabled=false || { echo "render H norestart nogate failed:"; echo "$ERR" | tail -5; exit 1; }
render R_NOSTALL "${ON[@]}" --set relayStallProbe.enabled=false || { echo "render I nostall failed:"; echo "$ERR" | tail -5; exit 1; }
render R_NORS_NOSTALL "${ON[@]}" --set brokerSecurity.uplinkTls.restartRelayOnRenewal=false --set relayStallProbe.enabled=false || { echo "render I norestart nostall failed:"; echo "$ERR" | tail -5; exit 1; }
render R_OFF_NOSTALL --set relayStallProbe.enabled=false || { echo "render I off nostall failed:"; echo "$ERR" | tail -5; exit 1; }

# ---- H -------------------------------------------------------------------
pycheck "H start record, gate on" "$R_G1" -- start gate:rec
pycheck "H start record, gate off" "$R_NOGATE" -- start nogate:rec
pycheck "H restartRelayOnRenewal=false, gate on: no record line" "$R_NORS" -- start gate:norec
pycheck "H restartRelayOnRenewal=false, gate off: no command" "$R_NORS_NOGATE" -- start nogate:norec
pycheck "H switch off: no record volume anywhere" "$R_A" -- novol

# ---- I -------------------------------------------------------------------
pycheck "I liveness term, stall probe on" "$R_G1" -- live stall:on
pycheck "I liveness term, stall probe off" "$R_NOSTALL" -- live nostall:on
pycheck "I restartRelayOnRenewal=false, stall probe on: probe unchanged" "$R_NORS" -- live stall:off
pycheck "I restartRelayOnRenewal=false, stall probe off: no probe" "$R_NORS_NOSTALL" -- live nostall:off
pycheck "I switch off, stall probe on: probe unchanged" "$R_A" -- live stall:off
pycheck "I switch off, stall probe off: no probe" "$R_OFF_NOSTALL" -- live nostall:off

# ---- J -------------------------------------------------------------------
J="$TMP/j"; mkdir -p "$J/mnt" "$J/bin" "$J/bin2" "$J/scripts" "$J/recdir"
REC="$J/recdir/tls.crt.at-start"
# nc stand-in: the destination answers at once; it notes whether the record held anything at that moment.
printf '#!/bin/sh\nif [ -s "%s" ]; then echo held > "%s/nc-saw"; else echo empty > "%s/nc-saw"; fi\nexit 0\n' "$REC" "$J" "$J" > "$J/bin/nc"
printf '#!/bin/sh\necho ran > "%s/relay-ran"\n[ -f "%s" ] && cmp -s "%s" "%s/mnt/tls.crt"\n' "$J" "$REC" "$REC" "$J" > "$J/relay"
# cat stand-in, used by one case only: its first read of the mounted certificate gives the first line only.
REALCAT="$(command -v cat)"
printf '#!/bin/sh\nif [ "$1" = "%s/mnt/tls.crt" ] && [ ! -e "%s/cat-cut" ]; then : > "%s/cat-cut"; exec head -n 1 "$1"; fi\nexec "%s" "$@"\n' "$J" "$J" "$J" "$REALCAT" > "$J/bin2/cat"
chmod +x "$J/bin2/cat"
printf '#!/bin/sh\necho ran > "%s/stall-ran"\n' "$J" > "$J/stall.sh"
chmod +x "$J/bin/nc" "$J/relay" "$J/stall.sh"
extract() { printf '%s\n' "$2" | "$PY" -c "$PYREL" extract "$J/scripts" "$1" "$J" | sed 's/^/    /'; }
extract gate "$R_G1"
extract nogate "$R_NOGATE"
extract nostall "$R_NOSTALL"

# jrun <shell> <script file>: runs the script with sh -c, as the container does.
JOUT=""; JRC=0
jrun() {
  rm -f "$J/stall-ran"
  JOUT="$(env PATH="${JPRE:+$JPRE:}$J/bin:$PATH" DEST_HOST=dest DEST_PORT=1 "$1" -c "$(cat "$2")" relay-start 2>&1)"; JRC=$?
}
JPRE=""
# refused <label> <what>: the last jrun ended non-zero with the message and the relay was not started.
refused() {
  [ "$JRC" != 0 ] || jfail "$1: $2: exit 0"
  case "$JOUT" in *"$NOSTART_MSG"*) ;; *) jfail "$1: $2: message missing";; esac
  [ ! -f "$J/relay-ran" ] || jfail "$1: $2: the relay was started"
}
jfail() { echo "FAIL J $1"; FAIL=1; JBAD=1; }
JBAD=0
CHANGED_MSG="uplink client certificate changed since this relay started"
NOSTART_MSG="not starting, because a relay without its record is never restarted on a renewal"
for sh_ in sh bash; do
  for tag in gate nostall; do
    for kind in edge tier; do
      f="$J/scripts/$tag.$kind.live.sh"
      lbl="$sh_ $tag $kind liveness"
      [ -s "$f" ] || { jfail "$lbl: script not extracted"; continue; }
      # same certificate
      printf '%s\n' fake-cert-one > "$J/mnt/tls.crt"; printf '%s\n' fake-cert-one > "$REC"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: same certificate exit $JRC"
      if [ "$tag" = gate ]; then [ -f "$J/stall-ran" ] || jfail "$lbl: stall probe not run"; else [ ! -f "$J/stall-ran" ] || jfail "$lbl: stall probe run with it off"; fi
      # changed certificate
      printf '%s\n' fake-cert-two > "$J/mnt/tls.crt"
      jrun "$sh_" "$f"
      [ "$JRC" = 1 ] || jfail "$lbl: changed certificate exit $JRC"
      case "$JOUT" in *"$CHANGED_MSG"*) ;; *) jfail "$lbl: changed certificate message missing";; esac
      [ ! -f "$J/stall-ran" ] || jfail "$lbl: stall probe run after a change"
      # no record file, and an empty one (the gate still waiting): not judged
      rm -f "$REC"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: no record exit $JRC"
      : > "$REC"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: empty record exit $JRC"
      # mounted certificate missing
      printf '%s\n' fake-cert-one > "$REC"; rm -f "$J/mnt/tls.crt"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: mounted certificate missing exit $JRC"
      # mounted certificate empty
      : > "$J/mnt/tls.crt"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: mounted certificate empty exit $JRC"
    done
  done
  for tag in gate nogate; do
    for kind in edge tier; do
      f="$J/scripts/$tag.$kind.start.sh"
      lbl="$sh_ $tag $kind start"
      [ -s "$f" ] || { jfail "$lbl: script not extracted"; continue; }
      # a record left by an earlier start, and a two-line certificate
      printf '%s\n' fake-cert-one line-two > "$J/mnt/tls.crt"; printf '%s\n' fake-cert-old > "$REC"; rm -f "$J/relay-ran" "$J/nc-saw"
      jrun "$sh_" "$f"
      [ "$JRC" = 0 ] || jfail "$lbl: relay did not find the record equal to the mounted certificate (exit $JRC)"
      [ -f "$J/relay-ran" ] || jfail "$lbl: relay not started"
      cmp -s "$REC" "$J/mnt/tls.crt" || jfail "$lbl: record differs from the mounted certificate"
      if [ "$tag" = gate ]; then
        [ "$(cat "$J/nc-saw" 2>/dev/null)" = empty ] || jfail "$lbl: the old record was not emptied before the gate waited (nc saw: $(cat "$J/nc-saw" 2>/dev/null))"
      fi
      # a record left by an earlier start that cannot be overwritten
      if [ "$(id -u)" != 0 ]; then
        printf '%s\n' fake-cert-one line-two > "$J/mnt/tls.crt"; rm -f "$REC" "$J/relay-ran"
        printf '%s\n' fake-cert-old > "$REC"; chmod 444 "$REC"
        jrun "$sh_" "$f"
        refused "$lbl" "an old record that cannot be overwritten"
        [ "$(cat "$REC")" = fake-cert-old ] || jfail "$lbl: the read-only old record changed"
        chmod 644 "$REC"; rm -f "$REC"
      else
        JROOT=1
      fi
      # the record cannot be written: a folder sits at its path
      rm -f "$REC" "$J/relay-ran"; mkdir "$REC"
      jrun "$sh_" "$f"
      refused "$lbl" "a folder at the record path"
      rmdir "$REC"
      # the record cannot be written: its folder is not a folder
      rm -f "$J/relay-ran"; rmdir "$J/recdir"; : > "$J/recdir"
      jrun "$sh_" "$f"
      refused "$lbl" "no record folder"
      rm -f "$J/recdir"; mkdir "$J/recdir"
      # the record is cut short: the first read of the certificate gives one line of two
      rm -f "$J/relay-ran" "$J/cat-cut"
      JPRE="$J/bin2"; jrun "$sh_" "$f"; JPRE=""
      [ -e "$J/cat-cut" ] || jfail "$lbl: the cut-short stand-in was not used"
      refused "$lbl" "a record cut short"
      # the mounted certificate is empty, then missing
      rm -f "$REC" "$J/relay-ran"; : > "$J/mnt/tls.crt"
      jrun "$sh_" "$f"
      refused "$lbl" "mounted certificate empty"
      rm -f "$REC" "$J/relay-ran" "$J/mnt/tls.crt"
      jrun "$sh_" "$f"
      refused "$lbl" "mounted certificate missing"
      rm -f "$REC"
    done
  done
done
if [ "${JROOT:-0}" = 1 ]; then
  echo "NOT RUN J an old record that cannot be overwritten: running as root, which writes through a read-only file; the other J cases $([ "$JBAD" = 0 ] && echo passed || echo 'have FAIL lines above')"
elif [ "$JBAD" = 0 ]; then
  echo "PASS J the rendered liveness and start scripts run under sh and bash"
fi

# ---- K -------------------------------------------------------------------
for bad in 0 "" -3 abc; do
  if render R_K "${ON[@]}" --set "brokerSecurity.uplinkTls.relayFsGroup=$bad"; then
    echo "FAIL K relayFsGroup='$bad': render succeeded"; FAIL=1
  elif echo "$ERR" | grep -qF "brokerSecurity.uplinkTls.relayFsGroup must be a whole number, 1 or greater, got \"$bad\""; then
    echo "PASS K relayFsGroup='$bad' fails with the message"
  else
    echo "FAIL K relayFsGroup='$bad': message missing"; FAIL=1
  fi
done
printf 'brokerSecurity:\n  uplinkTls:\n    enabled: true\n    relayFsGroup: 4000\n' > "$TMP/fsg.yaml"
if render R_K4 -f "$TMP/fsg.yaml" && printf '%s\n' "$R_K4" | grep -q 'fsGroup: 4000'; then
  echo "PASS K relayFsGroup from a values file renders"
else
  echo "FAIL K relayFsGroup from a values file"; FAIL=1
fi
render R_K2 "${ON[@]}" --set brokerSecurity.uplinkTls.relayFsGroup=2000 || { echo "render K2 failed"; exit 1; }
render R_K3 "${ON[@]}" --set brokerSecurity.uplinkTls.relayFsGroup=3000 || { echo "render K3 failed"; exit 1; }
pycheck "K every Deployment: volume iff fsGroup 2000, none when off" "$R_K2" "$R_A" -- fsk 2000
pycheck "K every Deployment: volume iff fsGroup 3000, none when off" "$R_K3" "$R_A" -- fsk 3000

# ---- E -------------------------------------------------------------------
if render R_E "${ON[@]}" --set brokerSecurity.uplinkTls.certManager.enabled=true; then
  echo "FAIL E empty issuer name: render succeeded"; FAIL=1
elif echo "$ERR" | grep -qF 'brokerSecurity.uplinkTls.certManager.enabled requires brokerSecurity.uplinkTls.certManager.issuerRef.name'; then
  echo "PASS E empty issuer name fails with the message"
else
  echo "FAIL E empty issuer name: message missing"; FAIL=1
fi

if [ "$FAIL" != 0 ]; then echo "FAILED"; exit 1; fi
if [ "${JROOT:-0}" = 1 ]; then echo "NOT ALL RUN: one J case not run as root, every case run passed"; exit 2; fi
echo "ALL PASS"
exit 0
