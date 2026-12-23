#!/usr/bin/env bash
# ===========================================================================
# test_postgres_tls.sh -- offline render proof for postgresHq.tls and
# tierNode.postgres.tls (Postgres TLS with libpq verify-full, off by default).
#
# The render is piped into an inline python filter and never written to disk
# (a render carries Secrets). Only stderr of a failed render is kept. The test
# names Secrets and ConfigMaps only; it holds no certificate, key or password.
#
# Cases:
#   A. default values: no PGSSLROOTCERT, ELECTRIC_DATABASE_CA_CERTIFICATE_FILE or
#      PGSSLMODE_ELECTRIC, no pg-ca-* volume, no ssl=on arg, no pg-tls-files
#      initContainer, no *-hba ConfigMap.
#   B. HQ and tiers enabled: every container with PGHOST has PGSSLMODE
#      verify-full and a PGSSLROOTCERT under a mount of a pg-ca-* volume of its
#      pod; both Postgres StatefulSets carry the ssl args, hba_file, the
#      initContainer and the emptyDir.
#   C. Electric in B: sslmode=$(PGSSLMODE_ELECTRIC), require, CA file mounted.
#   D. ca.configMap instead of ca.secret: a configMap volume.
#   E. require false: no hba ConfigMap, no hba_file arg, ssl args present.
#   F. guards 1-8 each fail the render naming their values path. F8: verify-ca
#      is refused, with TLS on and with TLS off; TLS on takes verify-full only.
#      F1's message names only the modes the guards take (disable, allow or
#      prefer with TLS off, verify-full with TLS on), never require or verify-ca.
#      F9: an empty mode and a null mode are refused, each naming the path.
#   G. HQ enabled, tiers off: tier consumers as default, HQ consumers enabled.
#   H. tiers enabled, HQ off: HQ consumers as default, tier consumers enabled.
#
# Cases A, B, G and H also cover the three containers that run pg_isready or psql
# without the full PG env: the helm test pod (container psql), the HQ
# schema-init wait-postgres and each tier schema-init wait-postgres. Found by
# kind, name and container name. Default: no PGSSLMODE, PGSSLROOTCERT or pg-ca-*
# volume. TLS on for their store: PGSSLMODE verify-full and PGSSLROOTCERT under a
# mount of that store's pg-ca-* volume of their own pod.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

# filter MODE: reads a render on stdin, prints one result line per finding.
filter() {
  "$PY" -c '
import sys, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
WL = ("Deployment", "StatefulSet", "Job", "DaemonSet")
def pods():
    for d in docs:
        if d.get("kind") in WL:
            yield d["kind"], d["metadata"]["name"], d["spec"]["template"]["spec"]
def ctrs(spec):
    for c in spec.get("initContainers", []) or []: yield c
    for c in spec.get("containers", []) or []: yield c
def env(c): return {e["name"]: e.get("value", "") for e in c.get("env", []) or []}
def store(h): return "tier" if "-tier-pg-" in h else "hq"
if mode == "absent":
    bad = []
    for k, n, sp in pods():
        for v in sp.get("volumes", []) or []:
            if v["name"].startswith("pg-ca-") or v["name"].startswith("pg-tls"): bad.append("volume %s in %s" % (v["name"], n))
        if any(c["name"] == "pg-tls-files" for c in sp.get("initContainers", []) or []): bad.append("pg-tls-files in " + n)
        for c in ctrs(sp):
            e = env(c)
            for k2 in ("PGSSLROOTCERT", "ELECTRIC_DATABASE_CA_CERTIFICATE_FILE", "PGSSLMODE_ELECTRIC"):
                if k2 in e: bad.append("%s in %s/%s" % (k2, n, c["name"]))
            if any("ssl=on" in a or "hba_file" in a for a in (c.get("args") or [])): bad.append("ssl arg in " + n)
    for d in docs:
        if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-hba"): bad.append("hba ConfigMap " + d["metadata"]["name"])
    print("bad", len(bad)); [print(" ", b) for b in bad]
elif mode.startswith("consumers"):
    # consumers:<hq|tier|all>: per PGHOST container, one line: store ok/bad
    want = mode.split(":")[1]
    for k, n, sp in pods():
        vols = {v["name"]: v for v in sp.get("volumes", []) or []}
        for c in ctrs(sp):
            e = env(c)
            if "PGHOST" not in e: continue
            st = store(e["PGHOST"])
            mounts = {m["name"]: m["mountPath"] for m in c.get("volumeMounts", []) or []}
            root = e.get("PGSSLROOTCERT", "")
            ok = e.get("PGSSLMODE") == "verify-full" and bool(root) and any(
                nm.startswith("pg-ca-") and nm in vols and root.startswith(mp + "/") and nm == "pg-ca-" + st
                for nm, mp in mounts.items())
            plain = e.get("PGSSLMODE") == "disable" and not root and not any(nm.startswith("pg-ca-") for nm in mounts)
            print(st, "tls" if ok else ("plain" if plain else "BAD"), n, c["name"])
elif mode == "clients":
    # the psql test pod and every wait-postgres initContainer, one line each:
    # store state kind/name container; state tls | none | BAD
    for d in docs:
        k = d.get("kind"); n = d["metadata"]["name"]
        if k == "Pod" and n.endswith("-test-postgres-hq"): sp, st = d["spec"], "hq"
        elif k == "Job" and n.endswith("-postgres-schema-init"): sp, st = d["spec"]["template"]["spec"], "hq"
        elif k == "Job" and "-tier-schema-init-" in n: sp, st = d["spec"]["template"]["spec"], "tier"
        else: continue
        vols = {v["name"]: v for v in sp.get("volumes", []) or []}
        for c in ctrs(sp):
            if c["name"] not in ("psql", "wait-postgres"): continue
            e = env(c)
            mounts = {m["name"]: m for m in c.get("volumeMounts", []) or []}
            root = e.get("PGSSLROOTCERT", "")
            ok = e.get("PGSSLMODE") == "verify-full" and any(
                nm == "pg-ca-" + st and nm in vols and m.get("readOnly") and root == m["mountPath"] + "/ca.crt"
                for nm, m in mounts.items())
            none = "PGSSLMODE" not in e and not root and not any(nm.startswith("pg-ca-") for nm in mounts) \
                and not any(v["name"].startswith("pg-ca-") for v in vols.values())
            print(st, "tls" if ok else ("none" if none else "BAD"), k + "/" + n, c["name"])
elif mode == "postgres":
    for k, n, sp in pods():
        for c in sp.get("containers", []):
            if c["name"] != "postgres" or k != "StatefulSet": continue
            a = " ".join(c.get("args") or [])
            vols = {v["name"]: v for v in sp.get("volumes", []) or []}
            ini = [i for i in sp.get("initContainers", []) or [] if i["name"] == "pg-tls-files"]
            mp = {m["name"]: m["mountPath"] for m in c.get("volumeMounts", []) or []}
            ok = all(x in a for x in ("ssl=on", "ssl_cert_file=/etc/openddil/pg-tls/tls.crt", "ssl_key_file=/etc/openddil/pg-tls/tls.key", "ssl_min_protocol_version=TLSv1.2"))
            hba = "hba_file=/etc/openddil/pg-hba/pg_hba.conf" in a
            em = vols.get("pg-tls", {}).get("emptyDir") == {"medium": "Memory"}
            print(n, "ssl" if ok else "nossl", "hba" if hba else "nohba", "init" if ini else "noinit",
                  "emptydir" if em else "noemptydir", "mount" if mp.get("pg-tls") == "/etc/openddil/pg-tls" else "nomount")
elif mode == "electric":
    for k, n, sp in pods():
        for c in sp.get("containers", []):
            if "DATABASE_URL" not in env(c): continue
            e = env(c)
            if "-electric-" not in n and "electric-sync" not in n: continue
            st = "tier" if "tier-electric" in n else "hq"
            mp = {m["name"]: m["mountPath"] for m in c.get("volumeMounts", []) or []}
            ca = e.get("ELECTRIC_DATABASE_CA_CERTIFICATE_FILE", "")
            print(st, "url=" + e["DATABASE_URL"].split("?")[-1], "mode=" + e.get("PGSSLMODE_ELECTRIC", ""),
                  "ca-mounted" if ca == mp.get("pg-ca-" + st, "?") + "/ca.crt" else "ca-BAD:" + ca)
elif mode == "cavol":
    for k, n, sp in pods():
        for v in sp.get("volumes", []) or []:
            if v["name"].startswith("pg-ca-"): print(v["name"], "configMap" if "configMap" in v else ("secret" if "secret" in v else "other"))
elif mode == "hba":
    print(sorted(d["metadata"]["name"] for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-hba")))
' "$1" | tr -d '\r'
}

# render FILTERMODE ERRFILE [helm args]; render failure -> exit 1, stderr in ERRFILE
render() {
  local mode="$1" err="$2"; shift 2
  helm template t "$CHART" --set tierNode.enabled=true "$@" 2> "$err" | filter "$mode"
  return "${PIPESTATUS[0]}"
}

check() {  # $1 = case, $2 = got, $3 = want
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1:"; echo "  got:  $(echo "$2" | tr '\n' ' ')"; echo "  want: $(echo "$3" | tr '\n' ' ')"; FAIL=1; fi
}

HQ_ON=(--set postgresHq.sslmode=verify-full --set postgresHq.tls.enabled=true
       --set postgresHq.tls.serverSecret=hq-server-tls --set postgresHq.tls.ca.secret=hq-ca)
TIER_ON=(--set tierNode.postgres.sslmode=verify-full --set tierNode.postgres.tls.enabled=true
         --set tierNode.postgres.tls.serverSecret=tier-server-tls --set tierNode.postgres.tls.ca.secret=tier-ca)

# A
got="$(render absent "$TMP/a.err")" || { echo "FAIL A: render failed"; cat "$TMP/a.err"; exit 1; }
check "A default: nothing of the TLS path is rendered" "$got" "bad 0"

# A, clients
got="$(render clients "$TMP/a2.err")" || { echo "FAIL A: render failed"; cat "$TMP/a2.err"; exit 1; }
n_a="$(printf '%s\n' "$got" | grep -c .)"
[ "$n_a" -ge 3 ] || { echo "FAIL A: only $n_a psql/wait-postgres clients found"; FAIL=1; }
check "A default: test pod and wait-postgres carry no TLS env or pg-ca-* volume ($n_a found)" "$(printf '%s\n' "$got" | awk '{print $2}' | sort -u)" "none"
check "A default: test pod, HQ and tier waiters all present" "$(printf '%s\n' "$got" | awk '{print $1, $3}' | sed 's/-tier-schema-init-.*/-tier-schema-init-X/;s/^\(.*\)\/[^/]*-\(test-postgres-hq\|postgres-schema-init\)$/\1\/\2/' | sort -u | tr '\n' ' ')" "hq Job/postgres-schema-init hq Pod/test-postgres-hq tier Job/t-tier-schema-init-X "

# B
got="$(render consumers:all "$TMP/b.err" "${HQ_ON[@]}" "${TIER_ON[@]}")" || { echo "FAIL B: render failed"; cat "$TMP/b.err"; exit 1; }
n_b="$(printf '%s\n' "$got" | grep -c .)"
[ "$n_b" -ge 17 ] || { echo "FAIL B: only $n_b PGHOST consumers found"; FAIL=1; }
check "B all $n_b PGHOST containers verify-full with a mounted CA" "$(printf '%s\n' "$got" | awk '{print $2}' | sort -u)" "tls"
check "B both stores have consumers" "$(printf '%s\n' "$got" | awk '{print $1}' | sort -u)" "$(printf 'hq\ntier')"
got="$(render postgres "$TMP/b2.err" "${HQ_ON[@]}" "${TIER_ON[@]}")"
check "B both Postgres StatefulSets: ssl args, hba_file, initContainer, emptyDir, mount" "$(printf '%s\n' "$got" | awk '{$1=""; print}' | sort -u)" " ssl hba init emptydir mount"
check "B two Postgres StatefulSet kinds seen" "$(printf '%s\n' "$got" | sed 's/-tier-pg-.*/-tier-pg-X/;s/^t-postgres-hq.*/hq/' | awk '{print $1}' | sort -u | tr '\n' ' ')" "hq t-tier-pg-X "
got="$(render clients "$TMP/b4.err" "${HQ_ON[@]}" "${TIER_ON[@]}")"
check "B test pod and every wait-postgres verify-full with its own pod's CA mount" "$(printf '%s\n' "$got" | awk '{print $1, $2}' | sort -u)" "hq tls
tier tls"
check "B test pod and HQ wait-postgres in the render" "$(printf '%s\n' "$got" | awk '$1=="hq"{print $3, $4}' | sed 's#/t-#/#' | sort | tr '\n' ' ')" "Job/postgres-schema-init wait-postgres Pod/test-postgres-hq psql "
check "B hba ConfigMaps named" "$(render hba "$TMP/b3.err" "${HQ_ON[@]}" "${TIER_ON[@]}")" "['t-postgres-hq-hba', 't-tier-pg-hba']"

# C
got="$(render electric "$TMP/c.err" "${HQ_ON[@]}" "${TIER_ON[@]}")"
check "C Electric (hq and tier): require plus a mounted CA file, URL from PGSSLMODE_ELECTRIC" "$(printf '%s\n' "$got" | awk '{print $1, $2, $3, $4}' | sort -u)" "hq url=sslmode=\$(PGSSLMODE_ELECTRIC) mode=require ca-mounted
tier url=sslmode=\$(PGSSLMODE_ELECTRIC) mode=require ca-mounted"

# D
got="$(render cavol "$TMP/d.err" "${HQ_ON[@]}" "${TIER_ON[@]}" --set postgresHq.tls.ca.secret= --set postgresHq.tls.ca.configMap=hq-ca-cm \
  --set tierNode.postgres.tls.ca.secret= --set tierNode.postgres.tls.ca.configMap=tier-ca-cm)" || { echo "FAIL D: render failed"; cat "$TMP/d.err"; FAIL=1; }
check "D ca.configMap: every pg-ca-* volume is a configMap volume" "$(printf '%s\n' "$got" | sort -u)" "pg-ca-hq configMap
pg-ca-tier configMap"

# E
got="$(render hba "$TMP/e.err" "${HQ_ON[@]}" "${TIER_ON[@]}" --set postgresHq.tls.require=false --set tierNode.postgres.tls.require=false)"
check "E require false: no hba ConfigMap" "$got" "[]"
got="$(render postgres "$TMP/e2.err" "${HQ_ON[@]}" "${TIER_ON[@]}" --set postgresHq.tls.require=false --set tierNode.postgres.tls.require=false)"
check "E require false: ssl args, no hba_file arg" "$(printf '%s\n' "$got" | awk '{$1=""; print}' | sort -u)" " ssl nohba init emptydir mount"

# F: one helm call per guard
failcase() {  # $1 label, $2 text stderr must contain, then helm args
  local label="$1" want="$2"; shift 2
  if render absent "$TMP/f.err" "$@" >/dev/null; then echo "FAIL $label: the render succeeded"; FAIL=1
  elif grep -qF "$want" "$TMP/f.err"; then echo "PASS $label: fails naming $want"
  else echo "FAIL $label: failed without naming $want:"; grep -i 'error' "$TMP/f.err" | head -3; FAIL=1; fi
}
for P in postgresHq tierNode.postgres; do
  ON=(--set $P.sslmode=verify-full --set $P.tls.enabled=true --set $P.tls.serverSecret=s --set $P.tls.ca.secret=c)
  failcase "F1 $P bad sslmode"        "$P.sslmode"                --set $P.sslmode=bogus
  if grep -qF "takes disable, allow or prefer; with $P.tls.enabled=true, verify-full only" "$TMP/f.err" \
     && ! grep -E "sslmode=.*: .*(require|verify-ca)" "$TMP/f.err" >/dev/null; then
    echo "PASS F1 $P message: names only disable, allow, prefer and verify-full"
  else echo "FAIL F1 $P message:"; grep -i "sslmode" "$TMP/f.err" | head -2; FAIL=1; fi
  failcase "F2 $P enabled, weak mode" "$P.tls.enabled needs"      "${ON[@]}" --set $P.sslmode=require
  failcase "F3 $P verify-full, off"   "$P.tls.enabled=true"       --set $P.sslmode=verify-full
  failcase "F4 $P require, off"       "$P.sslmode=require"        --set $P.sslmode=require
  failcase "F5 $P no serverSecret"    "$P.tls.serverSecret"       "${ON[@]}" --set $P.tls.serverSecret=
  failcase "F6 $P no CA source"       "$P.tls.ca"                 "${ON[@]}" --set $P.tls.ca.secret=
  failcase "F6 $P both CA sources"    "$P.tls.ca"                 "${ON[@]}" --set $P.tls.ca.configMap=cm
  failcase "F7 $P bad min version"    "$P.tls.minProtocolVersion" --set $P.tls.minProtocolVersion=TLSv1.1
  failcase "F8 $P verify-ca, TLS on"  "$P.sslmode=verify-ca is not taken" "${ON[@]}" --set $P.sslmode=verify-ca
  failcase "F8 $P verify-ca, TLS off" "$P.sslmode=verify-ca is not taken" --set $P.sslmode=verify-ca
  failcase "F9 $P empty sslmode"      "$P.sslmode=\"\": not a mode" --set $P.sslmode=
  failcase "F9 $P null sslmode"       "$P.sslmode=null: not a mode"   --set $P.sslmode=null
done

# G
got="$(render consumers:all "$TMP/g.err" "${HQ_ON[@]}")" || { echo "FAIL G: render failed"; cat "$TMP/g.err"; exit 1; }
check "G HQ enabled, tiers off: HQ consumers tls, tier consumers plain" "$(printf '%s\n' "$got" | awk '{print $1, $2}' | sort -u)" "hq tls
tier plain"
got="$(render clients "$TMP/g2.err" "${HQ_ON[@]}")" || { echo "FAIL G: clients render failed"; cat "$TMP/g2.err"; exit 1; }
check "G test pod and HQ wait-postgres verified, tier wait-postgres as default" "$(printf '%s\n' "$got" | awk '{print $1, $2}' | sort -u)" "hq tls
tier none"

# H
got="$(render consumers:all "$TMP/h.err" "${TIER_ON[@]}")" || { echo "FAIL H: render failed"; cat "$TMP/h.err"; exit 1; }
check "H tiers enabled, HQ off: tier consumers tls, HQ consumers plain" "$(printf '%s\n' "$got" | awk '{print $1, $2}' | sort -u)" "hq plain
tier tls"
got="$(render clients "$TMP/h2.err" "${TIER_ON[@]}")" || { echo "FAIL H: clients render failed"; cat "$TMP/h2.err"; exit 1; }
check "H tier wait-postgres verified, test pod and HQ wait-postgres as default" "$(printf '%s\n' "$got" | awk '{print $1, $2}' | sort -u)" "hq none
tier tls"
check "H no HQ hba ConfigMap, the tier one present" "$(render hba "$TMP/h3.err" "${TIER_ON[@]}")" "['t-tier-pg-hba']"

exit "$FAIL"
