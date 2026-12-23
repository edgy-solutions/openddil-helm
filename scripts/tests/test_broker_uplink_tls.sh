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
# Renders are held in memory (a shell variable and a pipe), never written to a
# file: a render may hold Secret documents. Exit 2 = skipped (no python with
# PyYAML, or no helm).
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

# ---- E -------------------------------------------------------------------
if render R_E "${ON[@]}" --set brokerSecurity.uplinkTls.certManager.enabled=true; then
  echo "FAIL E empty issuer name: render succeeded"; FAIL=1
elif echo "$ERR" | grep -qF 'brokerSecurity.uplinkTls.certManager.enabled requires brokerSecurity.uplinkTls.certManager.issuerRef.name'; then
  echo "PASS E empty issuer name fails with the message"
else
  echo "FAIL E empty issuer name: message missing"; FAIL=1
fi

[ "$FAIL" = 0 ] && echo "ALL PASS" || echo "FAILED"
exit "$FAIL"
