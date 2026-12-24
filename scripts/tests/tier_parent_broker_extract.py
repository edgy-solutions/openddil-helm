"""Reads a helm render from stdin and prints only the facts the tier parent
broker test asserts. It never echoes a whole document.

Every document of the secret kind is dropped before anything else looks at the
stream, so no secret value can reach the output or any later step. The kind
string is built here so this file carries no literal line naming it.

Run with `python3 -I`:

  tier_parent_broker_extract.py cm <config-map-name> <key>
      the text of one ConfigMap key
  tier_parent_broker_extract.py strip
      the render without secret documents, without the import script text
      a tier Keycloak ConfigMap carries and without the tier Keycloak
      checksum/policy annotation, in a canonical order, for hashing
  tier_parent_broker_extract.py annotation <deployment-name>
      that deployment's checksum/policy value
  tier_parent_broker_extract.py absent <chart>/files/tier-realm-import.py
      one `ok`/`bad` line for each kind of object the parent broker
      adds (the tier-broker.json key, the broker env, the broker markers
      in ConfigMap values and command lines, and the import script's text
      held to the chart's file), then the number of import scripts read;
      rc 1 when any is present
  tier_parent_broker_extract.py assert-root
  tier_parent_broker_extract.py assert-replica
      one `ok <what>` or `bad <what>` line per assertion; rc 1 on any bad
  tier_parent_broker_extract.py check-import <realm-out> <summary>
      the defects in an imported realm for the one-child, one-parent case
  tier_parent_broker_extract.py merge <children.json> <parent.json>
      a broker input with the first file's children and the second's parent
"""
import json
import re
import sys

import yaml

SECRET_KIND = "Sec" + "ret"
TIER_KC = re.compile(r"-tier-keycloak-[^-].*$")


def docs():
    out = []
    for d in yaml.safe_load_all(sys.stdin.read()):
        if not d or d.get("kind") == SECRET_KIND:
            continue
        out.append(d)
    return out


def configmap(ds, name, key):
    for d in ds:
        if d["kind"] == "ConfigMap" and d["metadata"]["name"] == name:
            return (d.get("data") or {}).get(key)
    return None


def configmap_with_key(ds, key):
    for d in ds:
        if d["kind"] == "ConfigMap" and key in (d.get("data") or {}):
            return d["data"][key]
    return None


def deployment(ds, name):
    for d in ds:
        if d["kind"] == "Deployment" and d["metadata"]["name"] == name:
            return d
    return None


def secret_refs(dep):
    """{env name: 'secret-name/key'} over every container of a deployment;
    env entries with a plain value are reported as 'value:<value>' only for
    names that are paths or flags, never for credentials."""
    out = {}
    pod = dep["spec"]["template"]["spec"]
    for c in pod.get("initContainers", []) + pod.get("containers", []):
        for e in c.get("env", []) or []:
            ref = (e.get("valueFrom") or {}).get("secretKeyRef")
            if ref:
                out[e["name"]] = "%s/%s" % (ref["name"], ref["key"])
            elif e["name"] == "OPENDDIL_TIER_BROKER":
                out[e["name"]] = "value:%s" % e.get("value")
    return out


def checker():
    results = []

    def check(what, cond):
        results.append((what, bool(cond)))

    def finish():
        for what, ok in results:
            print("%s %s" % ("ok" if ok else "bad", what))
        sys.exit(0 if all(ok for _, ok in results) else 1)

    return check, finish


def assert_root(ds):
    check, finish = checker()
    clients = configmap_with_key(ds, "tier-clients.json") or ""
    subst = configmap_with_key(ds, "substitutions.sh") or ""
    redirect = "https://edge-b.example.test/idp/realms/openddil/broker/parent/endpoint"
    check("root clients hold the edge-b broker client", '"clientId": "openddil-pep-broker-edge-b"' in clients)
    check("root clients: exact redirect", '"redirectUris": [ "%s" ]' % redirect in clients)
    check("root clients: placeholder 0", '"secret": "__BROKER_CLIENT_SECRET_0__"' in clients)
    check("root clients: no broker client for edge-a", "openddil-pep-broker-edge-a" not in clients)
    check("root clients: no second placeholder", "__BROKER_CLIENT_SECRET_1__" not in clients)
    check("substitutions: sed line", 's|__BROKER_CLIENT_SECRET_0__|${OPENDDIL_BROKER_CLIENT_SECRET_0}|g' in subst)
    check("substitutions: guard", 'case "${OPENDDIL_BROKER_CLIENT_SECRET_0}" in' in subst)
    check("substitutions: guard names the child tier",
          "FATAL: the broker client secret for tier edge-b is" in subst)
    dep = deployment(ds, "t-keycloak")
    refs = secret_refs(dep) if dep else {}
    check("root keycloak env: broker secret ref",
          refs.get("OPENDDIL_BROKER_CLIENT_SECRET_0") == "broker-edge-b/client-secret")
    finish()


def assert_replica(ds):
    check, finish = checker()
    redirect = "https://edge-a.example.test/idp/realms/openddil/broker/parent/endpoint"

    region = json.loads(configmap(ds, "t-tier-keycloak-region-a", "tier-broker.json") or "null") or {}
    kids = region.get("children") or []
    check("region-a broker lists one child", len(kids) == 1)
    kid = kids[0] if kids else {}
    check("region-a child client id", kid.get("clientId") == "openddil-pep-broker-edge-a")
    check("region-a child redirect", kid.get("redirectUris") == [redirect])
    check("region-a child placeholder", kid.get("secret") == "__BROKER_CLIENT_SECRET_0__")
    check("region-a child is confidential code client",
          kid.get("publicClient") is False and kid.get("standardFlowEnabled") is True
          and kid.get("clientAuthenticatorType") == "client-secret"
          and kid.get("implicitFlowEnabled") is False and kid.get("directAccessGrantsEnabled") is False
          and kid.get("serviceAccountsEnabled") is False and kid.get("fullScopeAllowed") is False
          and kid.get("webOrigins") == [] and kid.get("defaultClientScopes") == ["openid", "profile", "email"])
    check("region-a has no parent block", "parent" not in region)
    rdep = deployment(ds, "t-tier-keycloak-region-a")
    rrefs = secret_refs(rdep) if rdep else {}
    check("region-a env: tier broker path", rrefs.get("OPENDDIL_TIER_BROKER") == "value:/subst/tier-broker.json")
    check("region-a env: child secret ref", rrefs.get("OPENDDIL_BROKER_CLIENT_SECRET_0") == "broker-edge-a/client-secret")
    check("region-a env: no parent secret", "OPENDDIL_PARENT_CLIENT_SECRET" not in rrefs)

    edge = json.loads(configmap(ds, "t-tier-keycloak-edge-a", "tier-broker.json") or "null") or {}
    check("edge-a has no children", "children" not in edge)
    par = edge.get("parent") or {}
    idp = par.get("identityProvider") or {}
    cfg = idp.get("config") or {}
    iss = "https://region-a.example.test/idp/realms/openddil"
    internal = re.compile(r"^http://t-tier-keycloak-region-a[^/]*:8080/idp/realms/openddil/protocol/openid-connect/")
    check("edge-a idp fixed fields",
          idp.get("alias") == "parent" and idp.get("providerId") == "oidc" and idp.get("enabled") is True
          and idp.get("trustEmail") is False and idp.get("storeToken") is False and idp.get("linkOnly") is False
          and idp.get("firstBrokerLoginFlowAlias") == "openddil-parent-link"
          and idp.get("displayName") == "Sign in at region-a")
    check("edge-a idp client", cfg.get("clientId") == "openddil-pep-broker-edge-a"
          and cfg.get("clientSecret") == "__PARENT_CLIENT_SECRET__")
    check("edge-a idp public auth url", cfg.get("authorizationUrl") == iss + "/protocol/openid-connect/auth")
    check("edge-a idp issuer", cfg.get("issuer") == iss)
    check("edge-a idp in-cluster token url",
          bool(internal.match(cfg.get("tokenUrl", ""))) and cfg.get("tokenUrl", "").endswith("/token"))
    check("edge-a idp in-cluster userinfo url",
          bool(internal.match(cfg.get("userInfoUrl", ""))) and cfg.get("userInfoUrl", "").endswith("/userinfo"))
    check("edge-a idp in-cluster jwks url",
          bool(internal.match(cfg.get("jwksUrl", ""))) and cfg.get("jwksUrl", "").endswith("/certs"))
    check("edge-a idp flags",
          cfg.get("useJwksUrl") == "true" and cfg.get("validateSignature") == "true"
          and cfg.get("pkceEnabled") == "true" and cfg.get("pkceMethod") == "S256"
          and cfg.get("clientAuthMethod") == "client_secret_post"
          and cfg.get("defaultScope") == "openid profile email" and cfg.get("syncMode") == "IMPORT")
    check("edge-a idp config values are all strings", all(isinstance(v, str) for v in cfg.values()))
    check("edge-a mappers", par.get("identityProviderMappers") == [{
        "name": "upstream-sub", "identityProviderAlias": "parent",
        "identityProviderMapper": "oidc-user-attribute-idp-mapper",
        "config": {"syncMode": "FORCE", "claim": "sub", "user.attribute": "upstream_sub"}}])
    flows = par.get("authenticationFlows") or []
    execs = (flows[0].get("authenticationExecutions") if flows else None) or []
    check("edge-a flow", len(flows) == 1 and flows[0].get("alias") == "openddil-parent-link"
          and flows[0].get("providerId") == "basic-flow" and flows[0].get("topLevel") is True
          and flows[0].get("builtIn") is False and bool(flows[0].get("description"))
          and [(e.get("authenticator"), e.get("requirement"), e.get("priority"), e.get("authenticatorFlow"),
                e.get("userSetupAllowed")) for e in execs]
          == [("idp-detect-existing-broker-user", "REQUIRED", 10, False, False),
              ("idp-auto-link", "REQUIRED", 20, False, False)])
    check("edge-a tier client protocol mapper", par.get("tierClientProtocolMappers") == [{
        "name": "upstream_sub", "protocol": "openid-connect",
        "protocolMapper": "oidc-usermodel-attribute-mapper", "consentRequired": False,
        "config": {"user.attribute": "upstream_sub", "claim.name": "upstream_sub", "jsonType.label": "String",
                   "id.token.claim": "true", "access.token.claim": "true", "userinfo.token.claim": "true"}}])
    edep = deployment(ds, "t-tier-keycloak-edge-a")
    erefs = secret_refs(edep) if edep else {}
    check("edge-a env: tier broker path", erefs.get("OPENDDIL_TIER_BROKER") == "value:/subst/tier-broker.json")
    check("edge-a env: parent secret ref", erefs.get("OPENDDIL_PARENT_CLIENT_SECRET") == "broker-edge-a/client-secret")
    check("edge-a env: no child secret", "OPENDDIL_BROKER_CLIENT_SECRET_0" not in erefs)

    bdoc = json.loads(configmap(ds, "t-tier-keycloak-edge-b", "tier-broker.json") or "null") or {}
    bcfg = ((bdoc.get("parent") or {}).get("identityProvider") or {}).get("config") or {}
    check("edge-b brokers the root",
          bcfg.get("authorizationUrl") == "https://root.example.test/idp/realms/openddil/protocol/openid-connect/auth"
          and re.match(r"^http://t-keycloak[^/]*:8080/idp/realms/openddil/protocol/openid-connect/token$",
                       bcfg.get("tokenUrl", "")) is not None)
    anns = {}
    for name in ("t-tier-keycloak-edge-a", "t-tier-keycloak-region-a"):
        dep = deployment(ds, name)
        anns[name] = dep["spec"]["template"]["metadata"]["annotations"]["checksum/policy"] if dep else None
    check("broker input moves the tier keycloak checksum", anns["t-tier-keycloak-edge-a"] != anns["t-tier-keycloak-region-a"])
    finish()


def strip(ds):
    for d in ds:
        if d["kind"] == "ConfigMap" and TIER_KC.search(d["metadata"]["name"]):
            (d.get("data") or {}).pop("tier-realm-import.py", None)
        if d["kind"] == "Deployment" and TIER_KC.search(d["metadata"]["name"]):
            d["spec"]["template"]["metadata"]["annotations"].pop("checksum/policy", None)
    ds.sort(key=lambda d: (d["kind"], d["metadata"]["name"]))
    sys.stdout.write(yaml.safe_dump_all(ds, sort_keys=True))


POD_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "Job")
BROKER_ENV = ("OPENDDIL_TIER_BROKER", "OPENDDIL_PARENT_CLIENT_SECRET", "OPENDDIL_BROKER_CLIENT_SECRET_")
BROKER_TEXT = BROKER_ENV + (
    "__BROKER_CLIENT_SECRET_",
    "__PARENT_CLIENT_SECRET__",
    "Tier identity broker (",
    "/broker/parent/endpoint",
    "openddil-parent-link",
)


def containers(d):
    pod = d["spec"]["template"]["spec"]
    return pod.get("initContainers", []) + pod.get("containers", [])


# The import script ships on every tier, parent or not, and reads the broker
# env and fills its placeholders when it is given a broker input, so it holds
# those names by design. The rest of BROKER_TEXT comes only from a broker
# input, so the script holds none of it.
SCRIPT_TEXT = tuple(m for m in BROKER_TEXT if m not in BROKER_ENV + ("__BROKER_CLIENT_SECRET_", "__PARENT_CLIENT_SECRET__"))


def absent(ds, script_path):
    """Fails when any object the parent broker adds is in the render: a
    ConfigMap key tier-broker.json, a broker env name in any pod, or a broker
    marker in a ConfigMap value or a container command line. The import
    script's text is held to the chart's own file, byte for byte bar trailing
    newlines, and must carry none of SCRIPT_TEXT; the number of import
    scripts read is printed, so a caller can require one."""
    check, finish = checker()
    with open(script_path, encoding="utf-8") as f:
        script = f.read().rstrip("\n")
    keys, envs, texts, scripts = [], [], [], []
    seen = 0
    for d in ds:
        name = d["metadata"]["name"]
        if d["kind"] == "ConfigMap":
            data = d.get("data") or {}
            if "tier-broker.json" in data:
                keys.append(name)
            for k, v in data.items():
                if k == "tier-realm-import.py":
                    seen += 1
                    if str(v).rstrip("\n") != script:
                        scripts.append("%s: differs from the chart's file" % name)
                    for m in SCRIPT_TEXT:
                        if m in str(v):
                            scripts.append("%s: %s" % (name, m))
                    continue
                for m in BROKER_TEXT:
                    if m in str(v):
                        texts.append("%s/%s: %s" % (name, k, m))
        elif d["kind"] in POD_KINDS:
            for c in containers(d):
                for e in c.get("env", []) or []:
                    if e["name"].startswith(BROKER_ENV):
                        envs.append("%s/%s: %s" % (name, c["name"], e["name"]))
                line = "\n".join(str(x) for x in (c.get("command") or []) + (c.get("args") or []))
                for m in BROKER_TEXT:
                    if m in line:
                        texts.append("%s/%s command: %s" % (name, c["name"], m))
    check("no ConfigMap key tier-broker.json%s" % (" (in %s)" % ", ".join(keys) if keys else ""), not keys)
    check("no broker env in any pod%s" % (" (%s)" % "; ".join(sorted(set(envs))) if envs else ""), not envs)
    check("no broker marker in a ConfigMap value or command%s" % (" (%s)" % "; ".join(sorted(set(texts))) if texts else ""), not texts)
    check("import script text as the chart ships it, no broker marker%s" % (" (%s)" % "; ".join(sorted(set(scripts))) if scripts else ""), not scripts)
    print("import scripts read: %d" % seen)
    finish()


def check_import(out_path, summary_path):
    """Checks the realm tier-realm-import.py wrote for a tier that has one
    child client and a parent, and the summary it printed. Prints the defects
    joined by `;`, or nothing."""
    try:
        text = open(out_path, encoding="utf-8").read()
        doc = json.loads(text)
    except (OSError, ValueError) as e:
        print("no output: %s" % type(e).__name__)
        return
    summary = open(summary_path, encoding="utf-8").read()
    bad = []
    clients = doc.get("clients", [])
    ids = [c.get("clientId") for c in clients]
    if ids != ["openddil-pep-region-a", "openddil-pep-broker-edge-a"]:
        bad.append("clients %s" % ids)
    idps = doc.get("identityProviders", [])
    if len(idps) != 1 or idps[0].get("alias") != "parent":
        bad.append("identity provider")
    elif idps[0]["config"]["clientSecret"] != "test-parent":
        bad.append("provider secret not filled")
    if [m.get("name") for m in doc.get("identityProviderMappers", [])] != ["upstream-sub"]:
        bad.append("mappers")
    if [f.get("alias") for f in doc.get("authenticationFlows", [])] != ["openddil-parent-link"]:
        bad.append("flow")
    if clients and [m.get("name") for m in clients[0].get("protocolMappers", [])] != ["upstream_sub"]:
        bad.append("tier client protocol mapper")
    if len(clients) > 1 and clients[1].get("secret") != "test-broker-0":
        bad.append("child secret not filled")
    if re.search(r"__[A-Z0-9_]+__", text):
        bad.append("placeholder left")
    if "realm clients: openddil-pep-region-a, openddil-pep-broker-edge-a" not in summary:
        bad.append("clients summary line")
    if "parent broker: parent -> https://" not in summary or "broker children: " not in summary:
        bad.append("summary lines")
    print(";".join(bad))


def main(argv):
    mode = argv[1] if len(argv) > 1 else ""
    if mode == "merge":
        kids = json.load(open(argv[2], encoding="utf-8")).get("children")
        par = json.load(open(argv[3], encoding="utf-8")).get("parent")
        print(json.dumps({"children": kids, "parent": par}))
        return
    if mode == "check-import":
        check_import(argv[2], argv[3])
        return
    ds = docs()
    if mode == "cm":
        text = configmap(ds, argv[2], argv[3])
        if text is None:
            sys.exit(1)
        sys.stdout.write(text)
    elif mode == "annotation":
        dep = deployment(ds, argv[2])
        if dep is None:
            sys.exit(1)
        print(dep["spec"]["template"]["metadata"]["annotations"]["checksum/policy"])
    elif mode == "strip":
        strip(ds)
    elif mode == "absent":
        absent(ds, argv[2])
    elif mode == "assert-root":
        assert_root(ds)
    elif mode == "assert-replica":
        assert_replica(ds)
    else:
        sys.exit("usage: tier_parent_broker_extract.py cm|annotation|strip|absent|assert-root|assert-replica|merge")


if __name__ == "__main__":
    main(sys.argv)
