#!/usr/bin/env bash
# ===========================================================================
# test_toxiproxy_admin_policy.sh -- offline render proof that only PEP pods
# reach Toxiproxy's admin port (toxiproxy.adminPepOnly).
#
#   A  policy renders once: podSelector toxiproxy; rule a on the admin port
#      from exactly the hub PEP + tier-pep-<id> per rendered tier; rule b
#      lists exactly the Service's other ports, with no `from`
#   B  adminPepOnly=false: no policy; a direct admin-port step renders
#   C  link control off: no policy, no Toxiproxy Deployment
#   D  a sequence step calling the admin port directly fails the render
#   E  a wait-only step and a step on another host and port render
#   F  no `from: []`, and no admin-port rule without `from`
#   G  link control on, releasability off: the policy renders with no rule on
#      the admin port (no PEP to admit) and the other ports open; the Toxiproxy
#      Deployment renders
# Renders are piped straight into the checks; none is written to disk.
# ===========================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=$(command -v python3 || command -v python || echo py)
# The folder is removed on exit only when this run made it, and only once the
# named files are gone (rmdir): a folder given in TEST_SCRATCH stays, and an
# unexpected file keeps the folder, where it can be seen.
SCR_MADE=0
if [ -n "${TEST_SCRATCH:-}" ]; then SCR="$TEST_SCRATCH"; mkdir -p "$SCR"
else SCR=$(mktemp -d) || { echo "FAIL no temp folder"; exit 1; }; SCR_MADE=1; fi
VALS="$SCR/toxiproxy-admin-seq-values.yaml"
FAIL=0

LINK=(--set linkControl.enabled=true --set releasability.enabled=true
      --set tierNode.enabled=true --set 'tierNode.tiers={edge-01,region-east}')
cleanup() {
  rm -f "$VALS" "$VALS.d" "$VALS.e" "$VALS.b"
  if [ "$SCR_MADE" = 1 ]; then rmdir -- "$SCR"; fi
}
trap cleanup EXIT

# Checker: reads the render on stdin, prints PASS/FAIL lines for MODE.
# It returns non-zero on a FAIL. Each call sets FAIL itself: a check at the end
# of a pipe runs in a subshell, where an assignment to FAIL would be lost.
check() {
  "$PY" -c '
import sys, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
pols = [d for d in docs if d.get("kind") == "NetworkPolicy" and d["metadata"]["name"].endswith("-toxiproxy-admin-pep-only")]
deps = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"].endswith("-toxiproxy")]
svcs = [d for d in docs if d.get("kind") == "Service" and d["metadata"]["name"].endswith("-toxiproxy")]
bad = 0
def res(ok, msg):
    global bad
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: bad = 1
comp = lambda p: p["podSelector"]["matchLabels"]["app.kubernetes.io/component"]
if mode == "A":
    res(len(pols) == 1, "A policy renders once (%d)" % len(pols))
    p = pols[0]
    res(comp(p["spec"]) == "toxiproxy", "A podSelector is component toxiproxy")
    res(p["spec"]["policyTypes"] == ["Ingress"], "A policyTypes is [Ingress]")
    rules = p["spec"]["ingress"]
    res(len(rules) == 2, "A two ingress rules (%d)" % len(rules))
    ra = [r for r in rules if "from" in r]
    rb = [r for r in rules if "from" not in r]
    res(len(ra) == 1 and [x["port"] for x in ra[0]["ports"]] == [8475] and all(x["protocol"] == "TCP" for x in ra[0]["ports"]), "A rule a is TCP 8475")
    got = sorted(comp(f) for f in ra[0]["from"])
    res(got == sorted(["pep", "tier-pep-edge-01", "tier-pep-region-east"]), "A from holds exactly hub pep + two tier peps: %s" % got)
    ports = sorted(pt["port"] for pt in svcs[0]["spec"]["ports"] if pt["port"] != 8475)
    res(len(rb) == 1 and sorted(x["port"] for x in rb[0]["ports"]) == ports and len(ports) > 0, "A rule b ports equal the Service ports other than 8475 (%s), no from" % ports)
elif mode == "B":
    res(len(pols) == 0, "B no policy when adminPepOnly=false")
    res(len(deps) == 1, "B Toxiproxy Deployment still renders")
elif mode == "C":
    res(len(pols) == 0, "C no policy with link control off")
    res(len(deps) == 0, "C no Toxiproxy Deployment")
elif mode == "E":
    res(len(pols) == 1, "E render succeeds, policy present")
elif mode == "F":
    p = pols[0]
    ok = True
    for r in p["spec"]["ingress"]:
        if "from" in r and not r["from"]: ok = False
        if any(x["port"] == 8475 for x in r["ports"]) and "from" not in r: ok = False
    res(ok, "F no empty from, no admin-port rule without from")
elif mode == "G":
    res(len(pols) == 1, "G policy renders once (%d)" % len(pols))
    res(len(deps) == 1, "G Toxiproxy Deployment renders")
    rules = pols[0]["spec"]["ingress"] if pols else []
    admin = [r for r in rules if any(x["port"] == 8475 for x in r.get("ports") or [])]
    res(not admin, "G no rule on the admin port (%d)" % len(admin))
    res(all("from" not in r or r["from"] for r in rules), "G no rule with a null or empty from")
    ports = sorted(pt["port"] for pt in svcs[0]["spec"]["ports"] if pt["port"] != 8475) if svcs else []
    res(len(rules) == 1 and "from" not in rules[0] and sorted(x["port"] for x in rules[0]["ports"]) == ports and len(ports) > 0, "G one rule, the Service ports other than 8475 (%s), no from" % ports)
sys.exit(bad)
' "$1"
}

# Sequence values files hold only non-secret settings.
write_seq() { # $1 file, $2 yaml body
  printf 'exerciseControl:\n  sequences:\n%s' "$2" > "$1"
}
SEQ_ADMIN='    cut:
      label: Cut
      steps:
        - {name: sever, method: POST, url: "http://openddil-toxiproxy:8475/proxies/uplink-edge-01", body: {}}
'
SEQ_OK='    mixed:
      label: Mixed
      steps:
        - {wait_s: 5}
        - {name: other, method: POST, url: "http://other-svc:8097/start", body: {}}
'

# A, F
helm template t "$CHART" "${LINK[@]}" 2>/dev/null | check A || FAIL=1
helm template t "$CHART" "${LINK[@]}" 2>/dev/null | check F || FAIL=1

# B
write_seq "$VALS.b" "$(printf '    cut:\n      label: Cut\n      steps:\n        - {method: POST, url: "http://t-toxiproxy:8475/proxies/x", body: {}}\n')
"
helm template t "$CHART" "${LINK[@]}" --set toxiproxy.adminPepOnly=false -f "$VALS.b" 2>/dev/null | check B || FAIL=1

# C
helm template t "$CHART" --set toxiproxy.adminPepOnly=true 2>/dev/null | check C || FAIL=1

# D
write_seq "$VALS.d" "$SEQ_ADMIN"
if err=$(helm template t "$CHART" "${LINK[@]}" -f "$VALS.d" 2>&1 >/dev/null); then
  echo "FAIL D render succeeded"; FAIL=1
elif grep -q "exerciseControl sequence cut step sever calls Toxiproxy's admin port directly" <<<"$err"; then
  echo "PASS D render refused, message names sequence and step"
else
  echo "FAIL D failed for another reason: $(tail -1 <<<"$err" | cut -c1-200)"; FAIL=1
fi

# E
write_seq "$VALS.e" "$SEQ_OK"
helm template t "$CHART" "${LINK[@]}" -f "$VALS.e" 2>/dev/null | check E || FAIL=1

# G: the same values with releasability off (a later --set wins).
helm template t "$CHART" "${LINK[@]}" --set releasability.enabled=false 2>/dev/null | check G || FAIL=1

[ "$FAIL" = 0 ] && echo "ALL PASS" || echo "FAILED"
exit "$FAIL"
