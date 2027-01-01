#!/usr/bin/env bash
# test_exercise_link_identity.sh -- offline proof for exerciseControl.linkControl
# (the exercise's own link-control identity). Renders are piped into the checks
# and never written to disk; values come from the dicts below (no secret: the
# Secret name and key are placeholders). Needs helm, python3 with PyYAML and git.
#
#   A. off: byte-identical to the parent branch's chart, same values.
#   B. on, hub PEP: realm client once, pinned user, PEP env, exercise env,
#      volume, mount and egress; audience env only when it differs.
#   C. on, a tier PEP, with and without an identity replica.
#   D. every validation failure fails the render and names the field.
#   E. the client secret is in no env value: only a secretKeyRef and a volume.
#
# PARENT=<branch> names the chart to compare against (default
# feat/realm-user-passwords). PARENT set but empty prints A as UNCHECKED: A is a
# claim about one branch's own change, so the chart checks workflow, which runs
# on every later change too, sets it empty. TEST_SCRATCH holds the extracted
# parent copy, deleted at the end. Exit 0 all pass, 1 a failure, 2 NOT RUN.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CHART="${CHART:-$HERE/../../openddil-demo}"
export REPO="$(cd "$HERE/../.." && pwd)"
export PARENT="${PARENT-feat/realm-user-passwords}"
export TEST_SCRATCH="${TEST_SCRATCH:-$(mktemp -d)}"
command -v helm >/dev/null 2>&1 || { echo "NOT RUN: no helm"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "NOT RUN: no PyYAML"; exit 2; }
mkdir -p "$TEST_SCRATCH"
exec python3 -I - <<'PY'
import copy, hashlib, json, os, re, shutil, subprocess, sys
import yaml

CHART, REPO, PARENT, SCR = (os.environ[k] for k in ("CHART", "REPO", "PARENT", "TEST_SCRATCH"))
fails = []


def check(name, ok, detail=""):
    print("  %s %s%s" % ("PASS" if ok else "FAIL", name, "" if ok else "  :: " + str(detail)[:300]))
    if not ok:
        fails.append(name)


def stable(text):
    """The render with its Secret documents set aside (their data is random per render):
    the rest byte for byte, plus the sorted names of the Secrets."""
    keep, names = [], []
    for part in text.split("\n---\n"):
        m = re.search(r"^kind: Secret$", part, re.M)
        if m:
            names.append(re.search(r"^  name: (.*)$", part, re.M).group(1))
        else:
            keep.append(part)
    return "\n---\n".join(keep) + "\nSECRETS " + " ".join(sorted(names))


def render(vals, chart=CHART, raw=False):
    p = subprocess.run(["helm", "template", "t", chart, "-f", "-"], input=yaml.safe_dump(vals),
                       capture_output=True, text=True)
    if raw:
        return p.returncode, p.stdout, p.stderr
    docs = list(filter(None, yaml.safe_load_all(p.stdout))) if p.returncode == 0 else None
    return p.returncode, docs, p.stderr


BASE = yaml.safe_load("""
tierNode: {enabled: true}
linkControl: {enabled: true}
exerciseControl:
  enabled: true
  adapter: {name: x, endpoint: "http://x.invalid:1", operations: {pause: {method: POST, path: /p}}}
releasability:
  enabled: true
  publicOrigin: http://lab.invalid
  keycloak: {enabled: true}
  oidc: {enabled: true}
edges:
  - {id: edge-01, region: region-east, publicOrigin: "http://e1.invalid", identity: {replica: true}}
  - {id: edge-02, region: region-east, publicOrigin: "http://e2.invalid"}
  - {id: edge-03, region: region-east}
""")
SAID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
CID = "openddil-exercise-link-control"
SECNAME, SECKEY = "placeholder-link-secret", "placeholder-key"


def on(**over):
    v = copy.deepcopy(BASE)
    v["exerciseControl"]["linkControl"] = dict(enabled=True, serviceAccountUserId=SAID,
                                               existingSecret={"name": SECNAME, "key": SECKEY})
    v["exerciseControl"]["linkControl"].update(over)
    return v


def by(docs, kind, name):
    return next((d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name), None)


def envs(dep, cname=None):
    out = {}
    for c in dep["spec"]["template"]["spec"]["containers"] + dep["spec"]["template"]["spec"].get("initContainers", []):
        if cname and c["name"] != cname:
            continue
        for e in c.get("env", []):
            out[e["name"]] = e
    return out


def realm_users(cm):
    return json.loads(cm["data"]["realm-users-overlay.json"])


# ---- A. off ---------------------------------------------------------------
print("A. off")
parent_dir = os.path.join(SCR, "parent")
shutil.rmtree(parent_dir, ignore_errors=True)
os.makedirs(parent_dir)
ar = subprocess.run(["git", "-C", REPO, "archive", PARENT, "openddil-demo"], capture_output=True) if PARENT else None
if ar is None:
    print("  UNCHECKED: A (PARENT is empty: the off render is compared on a run that names the parent)")
elif ar.returncode:
    check("A the parent chart is extractable", False, ar.stderr.decode())
else:
    subprocess.run(["tar", "-x", "-C", parent_dir], input=ar.stdout, check=True)
    pchart = os.path.join(parent_dir, "openddil-demo")
    NOREP = copy.deepcopy(BASE)
    for e in NOREP["edges"]:
        e.pop("identity", None)
    WITHLC = dict(NOREP, exerciseControl=dict(NOREP["exerciseControl"], linkControl={"enabled": False}))
    for label, vals in (("defaults", {}), ("every stack on, no identity replica", NOREP),
                        ("same, linkControl block present but off", WITHLC)):
        rc1, o1, e1 = render(vals, CHART, raw=True)
        rc2, o2, e2 = render(vals, pchart, raw=True)
        check("A %s: both render" % label, rc1 == 0 and rc2 == 0, e1 + e2)
        # Secret documents carry randAlphaNum values that differ on every render of either chart.
        check("A %s: byte-identical to the parent (sha256; Secret documents compared by name)" % label,
              rc1 == 0 and hashlib.sha256(stable(o1).encode()).hexdigest() == hashlib.sha256(stable(o2).encode()).hexdigest())
    # With an identity replica the tier-realm-import.py text (it gained the second-client and
    # orphan-user handling) is in the tier ConfigMap and in that pod's checksum: both move on any
    # upgrade. Everything else must be identical.
    def scrub(docs):
        out = []
        for d in docs:
            if d["kind"] == "Secret":
                d = {"kind": "Secret", "name": d["metadata"]["name"]}
            elif d["kind"] == "ConfigMap" and "tier-realm-import.py" in (d.get("data") or {}):
                d = copy.deepcopy(d)
                d["data"].pop("tier-realm-import.py")
            elif d["kind"] == "Deployment" and d["metadata"]["name"].startswith("t-tier-keycloak-"):
                d = copy.deepcopy(d)
                d["spec"]["template"]["metadata"]["annotations"].pop("checksum/policy", None)
            out.append(d)
        return json.dumps(out, sort_keys=True)
    rc1, d1, e1 = render(BASE, CHART)
    rc2, d2, e2 = render(BASE, pchart)
    check("A with an identity replica: identical but the tier import script text and that pod's checksum",
          d1 is not None and d2 is not None and scrub(d1) == scrub(d2), e1 + e2)
    shutil.rmtree(parent_dir, ignore_errors=True)

# ---- B. on, hub PEP --------------------------------------------------------
print("B. on, hub PEP")
rc, docs, err = render(on())
check("B renders", docs is not None, err)
if docs:
    cm = by(docs, "ConfigMap", "t-keycloak-realm")
    frag = cm["data"]["tier-clients.json"]
    check("B the realm client is there once", frag.count('"clientId": "%s"' % CID) == 1)
    cl = json.loads("[" + frag.strip().rstrip(",") + "]")
    c = next(x for x in cl if x["clientId"] == CID)
    check("B client: confidential, service account, no interactive flows",
          c["publicClient"] is False and c["clientAuthenticatorType"] == "client-secret" and
          c["serviceAccountsEnabled"] is True and not c["standardFlowEnabled"] and
          not c["implicitFlowEnabled"] and not c["directAccessGrantsEnabled"])
    check("B client: the placeholder, no secret value", c["secret"] == "__LINK_CONTROL_CLIENT_SECRET__")
    pm = c["protocolMappers"]
    check("B client: one audience mapper, access token claim",
          len(pm) == 1 and pm[0]["protocolMapper"] == "oidc-audience-mapper" and
          pm[0]["config"]["included.custom.audience"] == "openddil-link-control" and
          pm[0]["config"]["access.token.claim"] == "true")
    us = [u for u in realm_users(cm) if u["id"] == SAID]
    check("B the pinned user: id, username, serviceAccountClientId",
          len(us) == 1 and us[0]["username"] == "service-account-" + CID and us[0]["serviceAccountClientId"] == CID, us)
    kc = by(docs, "Deployment", "t-keycloak")
    kenv = envs(kc, "prepare-realm")
    check("B prepare-realm: secret from a secretKeyRef to existingSecret",
          kenv.get("OPENDDIL_LINK_CONTROL_CLIENT_SECRET", {}).get("valueFrom", {}).get("secretKeyRef") ==
          {"name": SECNAME, "key": SECKEY}, kenv.get("OPENDDIL_LINK_CONTROL_CLIENT_SECRET"))
    sub = cm["data"]["substitutions.sh"]
    check("B prepare-realm: the substitution, the character refusal and the placeholder guard",
          "__LINK_CONTROL_CLIENT_SECRET__|${OPENDDIL_LINK_CONTROL_CLIENT_SECRET}" in sub and
          'case "${OPENDDIL_LINK_CONTROL_CLIENT_SECRET}"' in sub and "a placeholder survived" in sub)
    pep = envs(by(docs, "Deployment", "t-pep"))
    check("B hub PEP: OPENDDIL_WAN_CONTROL_CLIENTS", pep.get("OPENDDIL_WAN_CONTROL_CLIENTS", {}).get("value") == CID)
    check("B hub PEP: no audience env at the default audience", "OPENDDIL_WAN_CONTROL_AUDIENCE" not in pep)
    for n in ("t-tier-pep-edge-01", "t-tier-pep-edge-02", "t-tier-pep-edge-03"):
        te = envs(by(docs, "Deployment", n))
        check("B %s: OPENDDIL_WAN_CONTROL_CLIENTS (it sets the WAN control URL)" % n,
              "OPENDDIL_WAN_CONTROL_URL" not in te or te.get("OPENDDIL_WAN_CONTROL_CLIENTS", {}).get("value") == CID)
    ex = by(docs, "Deployment", "t-exercise-control")
    xe = envs(ex)
    check("B exercise env: PEP URL is the hub PEP's Service", xe["EXERCISE_LINK_CONTROL_PEP_URL"]["value"] == "http://t-pep:8080",
          xe["EXERCISE_LINK_CONTROL_PEP_URL"])
    check("B exercise env: token URL is the root Keycloak's internal issuer",
          xe["EXERCISE_LINK_CONTROL_TOKEN_URL"]["value"] == pep["OPENDDIL_OIDC_INTERNAL_ISSUER"]["value"] + "/protocol/openid-connect/token",
          xe["EXERCISE_LINK_CONTROL_TOKEN_URL"])
    check("B exercise env: client id and secret file",
          xe["EXERCISE_LINK_CONTROL_CLIENT_ID"]["value"] == CID and
          xe["EXERCISE_LINK_CONTROL_CLIENT_SECRET_FILE"]["value"] == "/etc/openddil/link-control/client-secret")
    spec = ex["spec"]["template"]["spec"]
    vol = next((v for v in spec["volumes"] if v["name"] == "link-control-secret"), {})
    check("B exercise volume: the Secret, one item, 0400",
          vol.get("secret", {}).get("secretName") == SECNAME and
          vol["secret"]["items"] == [{"key": SECKEY, "path": "client-secret"}] and vol["secret"]["defaultMode"] == 0o400, vol)
    mnt = next((m for m in spec["containers"][0]["volumeMounts"] if m["name"] == "link-control-secret"), {})
    check("B exercise mount: read-only at /etc/openddil/link-control",
          mnt.get("mountPath") == "/etc/openddil/link-control" and mnt.get("readOnly") is True, mnt)
    np = by(docs, "NetworkPolicy", "t-exercise-control-only")
    comps = lambda: [[r["podSelector"]["matchLabels"]["app.kubernetes.io/component"] for r in e["to"] if "podSelector" in r]
                     for e in np["spec"]["egress"] if any(p.get("port") == 8080 for p in e.get("ports", []))]
    check("B egress: the hub PEP and the root Keycloak on 8080", ["pep"] in comps() and ["keycloak"] in comps(), comps())
    # who else selects those pods with an ingress rule?
    sel = []
    for d in docs:
        if d["kind"] == "NetworkPolicy" and "Ingress" in d["spec"].get("policyTypes", []):
            c0 = d["spec"]["podSelector"].get("matchLabels", {}).get("app.kubernetes.io/component", "")
            if c0 in ("pep", "keycloak") or c0.startswith(("tier-pep-", "tier-keycloak-")):
                sel.append(d["metadata"]["name"])
    check("B no NetworkPolicy restricts ingress to a PEP or Keycloak pod", sel == [], sel)
    rc, docs2, err = render(on(audience="other-audience"))
    check("B another audience: WAN_CONTROL_AUDIENCE on every PEP that sets the URL, and in the mapper",
          docs2 is not None and
          envs(by(docs2, "Deployment", "t-pep")).get("OPENDDIL_WAN_CONTROL_AUDIENCE", {}).get("value") == "other-audience" and
          '"included.custom.audience": "other-audience"' in by(docs2, "ConfigMap", "t-keycloak-realm")["data"]["tier-clients.json"], err)

# ---- C. on, a tier PEP -----------------------------------------------------
print("C. on, a tier PEP")
for tier, replica in (("edge-01", True), ("edge-02", False)):
    rc, docs, err = render(on(pepTier=tier))
    check("C %s renders" % tier, docs is not None, err)
    if not docs:
        continue
    xe = envs(by(docs, "Deployment", "t-exercise-control"))
    tp = envs(by(docs, "Deployment", "t-tier-pep-" + tier))
    check("C %s: PEP URL names the tier PEP's Service" % tier,
          xe["EXERCISE_LINK_CONTROL_PEP_URL"]["value"] == "http://t-tier-pep-%s:8080" % tier, xe["EXERCISE_LINK_CONTROL_PEP_URL"])
    check("C %s: token URL is the issuer that PEP trusts" % tier,
          xe["EXERCISE_LINK_CONTROL_TOKEN_URL"]["value"] == tp["OPENDDIL_OIDC_INTERNAL_ISSUER"]["value"] + "/protocol/openid-connect/token" and
          (("tier-keycloak-" + tier) in xe["EXERCISE_LINK_CONTROL_TOKEN_URL"]["value"]) == replica, xe["EXERCISE_LINK_CONTROL_TOKEN_URL"])
    check("C %s: that PEP has OPENDDIL_WAN_CONTROL_CLIENTS" % tier, tp.get("OPENDDIL_WAN_CONTROL_CLIENTS", {}).get("value") == CID)
    np = by(docs, "NetworkPolicy", "t-exercise-control-only")
    got = [[r["podSelector"]["matchLabels"]["app.kubernetes.io/component"] for r in e["to"] if "podSelector" in r]
           for e in np["spec"]["egress"] if any(p.get("port") == 8080 for p in e.get("ports", []))]
    check("C %s: egress to that PEP and that Keycloak" % tier,
          ["tier-pep-" + tier] in got and [("tier-keycloak-" + tier) if replica else "keycloak"] in got, got)
    root = by(docs, "ConfigMap", "t-keycloak-realm")
    check("C %s: the root realm keeps client and user" % tier,
          root["data"]["tier-clients.json"].count('"clientId": "%s"' % CID) == 1 and
          any(u["id"] == SAID for u in realm_users(root)))
    for t2 in ("edge-01", "edge-02"):
        tcm = by(docs, "ConfigMap", "t-tier-keycloak-" + t2)
        if tcm is None:
            continue
        has = tcm["data"]["tier-client.json"].count('"clientId": "%s"' % CID)
        check("C %s: tier realm of %s holds the client %s" % (tier, t2, "once" if t2 == tier else "not"),
              has == (1 if t2 == tier else 0), has)
        kcd = by(docs, "Deployment", "t-tier-keycloak-" + t2)
        ie = envs(kcd, "import-realm")
        check("C %s: %s import env %s the link-control secretKeyRef" % (tier, t2, "has" if t2 == tier else "lacks"),
              ("OPENDDIL_LINK_CONTROL_CLIENT_SECRET" in ie) == (t2 == tier))
        check("C %s: %s realm users carry the pinned user" % (tier, t2), any(u["id"] == SAID for u in realm_users(tcm)))

# the import step, run on the rendered pieces: the client goes in only where it is
rc, docs, err = render(on(pepTier="edge-01"))
if docs:
    realm_p = os.environ.get("REALM", os.path.abspath(os.path.join(REPO, "../../openddil-demo/policy/realm-openddil.json")))
    if os.path.exists(realm_p):
        for t2 in ("edge-01",):
            tcm = by(docs, "ConfigMap", "t-tier-keycloak-" + t2)
            d = os.path.join(SCR, "imp")
            os.makedirs(d, exist_ok=True)
            for k, fn in (("tier-client.json", "client.json"), ("known-tiers.json", "known.json"), ("realm-users-overlay.json", "ov.json")):
                open(os.path.join(d, fn), "w").write(tcm["data"][k])
            env = dict(os.environ, OPENDDIL_TIER_ID=t2, OPENDDIL_PEP_CLIENT_SECRET="pepsecret",
                       OPENDDIL_LINK_CONTROL_CLIENT_SECRET="linksecret", OPENDDIL_SSO_TTL_SECONDS="60")
            p = subprocess.run([sys.executable, "-I", os.path.join(CHART, "files", "tier-realm-import.py"), realm_p,
                                os.path.join(d, "client.json"), os.path.join(d, "known.json"), os.path.join(d, "ov.json"),
                                os.path.join(d, "out.json")], capture_output=True, text=True, env=env)
            out = json.load(open(os.path.join(d, "out.json"))) if p.returncode == 0 else {}
            check("C import: the tier realm holds both clients and the service-account user",
                  p.returncode == 0 and [c["clientId"] for c in out["clients"]][-1] == CID and
                  any(u.get("serviceAccountClientId") == CID for u in out["users"]), p.stderr)
            check("C import: the secret is substituted", '"secret": "linksecret"' in json.dumps(out).replace('": "', '": "'), "")
            env.pop("OPENDDIL_LINK_CONTROL_CLIENT_SECRET")
            p = subprocess.run([sys.executable, "-I", os.path.join(CHART, "files", "tier-realm-import.py"), realm_p,
                                os.path.join(d, "client.json"), os.path.join(d, "known.json"), os.path.join(d, "ov.json"),
                                os.path.join(d, "out2.json")], capture_output=True, text=True, env=env)
            check("C import: no link-control secret is a refusal", p.returncode == 1 and "link-control client secret" in p.stderr, p.stderr)
            # another tier's realm: only its own client, the user left out
            two = json.loads("[" + tcm["data"]["tier-client.json"].strip().rstrip(",") + "]")
            open(os.path.join(d, "client.json"), "w").write(json.dumps(two[0]))
            env2 = dict(env)
            p = subprocess.run([sys.executable, "-I", os.path.join(CHART, "files", "tier-realm-import.py"), realm_p,
                                os.path.join(d, "client.json"), os.path.join(d, "known.json"), os.path.join(d, "ov.json"),
                                os.path.join(d, "out3.json")], capture_output=True, text=True, env=env2)
            out3 = json.load(open(os.path.join(d, "out3.json"))) if p.returncode == 0 else {}
            check("C import: a realm without the client drops the service-account user",
                  p.returncode == 0 and not any(u.get("serviceAccountClientId") for u in out3["users"]) and "left out" in p.stdout, p.stderr[-300:])
            shutil.rmtree(d, ignore_errors=True)
    else:
        print("  UNCHECKED: the import step (no realm template at %s)" % realm_p)

# ---- D. validation ---------------------------------------------------------
print("D. validation failures")
oidcid = yaml.safe_load(open(os.path.join(CHART, "values.yaml")))["releasability"]["oidc"]["clientId"]


def bad(name, vals, field):
    rc, _, err = render(vals, raw=True)
    check("D %s: fails, names %s" % (name, field), rc != 0 and field in err, err.strip()[-200:])


v = on(); v["releasability"]["oidc"]["enabled"] = False; bad("oidc off", v, "releasability.oidc.enabled")
v = on(); v["linkControl"]["enabled"] = False; bad("linkControl off", v, "linkControl.enabled")
v = on(); v["exerciseControl"]["enabled"] = False; bad("exercise control not rendered", v, "exerciseControl.enabled")
bad("clientId empty", on(clientId=""), "linkControl.clientId")
bad("clientId = the PEP client", on(clientId="openddil-pep"), "clientId")
bad("clientId = the oidc client", on(clientId=oidcid), "clientId")
bad("clientId = a tier client", on(clientId=oidcid + "-edge-01"), "clientId")
v = on(clientId="pic-client"); v["picture"] = {"enabled": True, "serviceClients": [{"clientId": "pic-client", "destination": "d", "existingSecret": {"name": "n", "key": "k"}}]}
bad("clientId = a picture client", v, "clientId")
v = on(clientId="ext-client"); v["releasability"]["keycloak"]["externalClients"] = [{"clientId": "ext-client", "redirectUris": ["https://x.invalid/cb"], "existingSecret": {"name": "n", "key": "k"}}]
bad("clientId = an external client", v, "clientId")
for label, val in (("empty", ""), ("not a uuid", "nope"), ("upper case", SAID.upper()), ("too short", SAID[:-1])):
    bad("serviceAccountUserId %s" % label, on(serviceAccountUserId=val), "serviceAccountUserId")
bad("existingSecret.name empty", on(existingSecret={"name": "", "key": SECKEY}), "existingSecret")
bad("existingSecret.key empty", on(existingSecret={"name": SECNAME, "key": ""}), "existingSecret")
bad("pepTier is no tier", on(pepTier="no-such-tier"), "pepTier")
bad("pepTier has no publicOrigin", on(pepTier="edge-03"), "pepTier")
v = on(pepTier="edge-02"); v["tierNode"]["tiers"] = ["edge-01"]; bad("pepTier not rendered by tier-node", v, "pepTier")

# ---- E. the secret is never an env value ----------------------------------
print("E. the secret stays out of env values")
for label, vals in (("hub", on()), ("tier with replica", on(pepTier="edge-01")), ("tier without", on(pepTier="edge-02"))):
    rc, docs, err = render(vals)
    if not docs:
        check("E %s renders" % label, False, err)
        continue
    bad_env, refs, vols = [], 0, 0
    for d in docs:
        if d["kind"] not in ("Deployment", "StatefulSet", "Job"):
            continue
        spec = d["spec"]["template"]["spec"]
        for c in spec["containers"] + spec.get("initContainers", []):
            for e in c.get("env", []):
                val = e.get("value")
                if val is not None and (SECNAME in val or SECKEY in val):
                    bad_env.append((d["metadata"]["name"], e["name"]))
                if e.get("valueFrom", {}).get("secretKeyRef", {}).get("name") == SECNAME:
                    refs += 1
        vols += sum(1 for v in spec.get("volumes", []) if v.get("secret", {}).get("secretName") == SECNAME)
    check("E %s: no env value holds it" % label, not bad_env, bad_env)
    check("E %s: it is a secretKeyRef (%d) and a volume (%d)" % (label, refs, vols), refs >= 1 and vols == 1)
    check("E %s: no Secret of the chart carries the name" % label,
          not any(d["kind"] == "Secret" and d["metadata"]["name"] == SECNAME for d in docs))

print("%s: %d failed" % ("FAIL" if fails else "PASS", len(fails)))
sys.exit(1 if fails else 0)
PY
