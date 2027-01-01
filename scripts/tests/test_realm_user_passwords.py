#!/usr/bin/env python3
"""test_realm_user_passwords.py -- offline proof for
releasability.deploymentLayer.realmUserPasswords.

  R0. unset: the render equals, byte for byte, the render of a copy of this
      chart in which the feature cannot turn on (its one helper returns "",
      its script is gone), with and without a users overlay. Every spelling
      of unset renders the same, and the copy renders the same with the
      values set. Exactly the two per-tier admin credentials differ between
      two renders of the same chart, and only their generated key is blanked
      to compare. R0 compares this chart with itself, never with another
      commit, so it holds on a branch that changes the render elsewhere.
  R0B. only when R0_BASE names a commit: the unset render equals that
      commit's, byte for byte (the base takes the head's chart version).
      For a hand run on this change alone: it fails, by design, once another
      render change sits between the two.
  R1. unset: no password init container, volume or script anywhere, with and
      without a users overlay.
  R2. set: the root and every tier identity replica run merge (when there is
      an overlay), then passwords, then the realm step; the Secret is mounted
      into the passwords step alone; the tier id is passed at a tier only.
  R3. set: no ConfigMap holds a credential the overlay supplied, because an
      overlay with `credentials` fails the render.
  R4. `version` rolls every Keycloak and moves the realm version everywhere;
      `version` without a Secret fails the render.
  S1. the script, on the shipped realm template: shipped passwords gone, the
      Secret's in, root and tier, twice the same, and the tier import step
      accepts the result.
  S2. each refusal, and no refusal prints a password.
  S3. a service-account user (serviceAccountClientId set) is skipped: no key
      needed, no credential given; a key naming it is refused.

Renders stay in memory. Needs helm, PyYAML and the demo checkout
(REALM=<path to realm-openddil.json>). Exit 0 pass, 1 fail, 2 NOT RUN.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.environ.get("CHART", os.path.join(HERE, "../../openddil-demo"))
REALM = os.environ.get("REALM", os.path.join(HERE, "../../../openddil-demo/policy/realm-openddil.json"))
FILES = os.path.join(CHART, "files")
try:
    import yaml
except ImportError:
    print("NOT RUN: no PyYAML")
    sys.exit(2)
if not shutil.which("helm") or not os.path.exists(REALM):
    print("NOT RUN: helm or the realm template is missing (REALM=%s)" % REALM)
    sys.exit(2)

fails = []


def check(name, ok, detail=""):
    print("  %s %s%s" % ("ok  :" if ok else "FAIL:", name, "" if ok else "  " + str(detail)[:300]))
    if not ok:
        fails.append(name)


# ---------------------------------------------------------------- the render
TIERS = """
tierNode: {enabled: true}
releasability:
  enabled: true
  publicOrigin: http://lab.invalid
  keycloak: {enabled: true}
  oidc: {enabled: true}
edges:
  - {id: edge-01, region: region-east, publicOrigin: "http://e1.invalid", identity: {replica: true}}
  - {id: edge-02, region: region-east, publicOrigin: "http://e2.invalid", identity: {replica: true}}
"""
OVERLAY = [{"id": "11111111-1111-4111-8111-111111111111", "username": "operator.renamed", "enabled": True,
            "attributes": {"home_tiers": ["edge-01"]}},
           {"id": "66666666-6666-4666-8666-666666666666", "username": "steward.new", "enabled": True,
            "attributes": {"home_tiers": ["edge-01", "edge-02"]}}]


def render(layer):
    vals = yaml.safe_load(TIERS)
    vals["releasability"]["deploymentLayer"] = layer
    p = subprocess.run(["helm", "template", "t", CHART, "-f", "-"], input=yaml.safe_dump(vals),
                       capture_output=True, text=True)
    return (list(filter(None, yaml.safe_load_all(p.stdout))) if p.returncode == 0 else None), p.stderr


def keycloaks(docs):
    return {d["metadata"]["name"]: d for d in docs if d["kind"] == "Deployment"
            and d["metadata"]["name"].startswith(("t-keycloak", "t-tier-keycloak"))}


def inits(d):
    return [c["name"] for c in d["spec"]["template"]["spec"]["initContainers"]]


def notes(docs):
    return {n: d["spec"]["template"]["metadata"]["annotations"] for n, d in keycloaks(docs).items()}


OV = json.dumps(OVERLAY)
ON = {"existingSecret": "realm-passwords", "version": "1"}
NAMES = {"t-keycloak", "t-tier-keycloak-edge-01", "t-tier-keycloak-edge-02"}

# ---------------------------------------------------------------- R0
# R1 finds the feature's name absent; R0 finds that unset values change nothing: the
# unset render is what a copy of this chart with the feature shut off renders. R0
# compares this chart with itself, so a branch that changes the render for another
# reason does not fail it. R0B, the comparison with an earlier commit, is by hand.
REPO = os.environ.get("R0_REPO", os.path.join(HERE, "..", ".."))
# Every use of the feature goes through this helper: it returns the Secret's name, or "".
GATE = '{{- define "openddil.realmUserPasswordsSecret" -}}'
SCRIPT = os.path.join("files", "realm-user-passwords.py")
ABSENT = object()
UNSET = (("the key absent", ABSENT), ("an empty map", {}), ("null", None),
         ("both fields empty", {"existingSecret": "", "version": ""}))


def git(*args):
    p = subprocess.run(["git", "-C", REPO] + list(args), capture_output=True)
    return p.returncode, p.stdout


def raw(chart, layer):
    vals = yaml.safe_load(TIERS)
    vals["releasability"]["deploymentLayer"] = layer
    p = subprocess.run(["helm", "template", "t", chart, "-f", "-"], input=yaml.safe_dump(vals),
                       capture_output=True, text=True)
    return p.returncode, p.stdout


def with_pw(layer, value):
    return dict(layer) if value is ABSENT else dict(layer, realmUserPasswords=value)


def by_source(out):
    """The render's documents, keyed by their Source path and their place under it."""
    docs, seen = {}, {}
    for part in out.split("\n---\n"):
        src = next((l for l in part.splitlines() if l.startswith("# Source:")), "# Source: ?")
        seen[src] = seen.get(src, 0) + 1
        docs["%s #%d" % (src[len("# Source: "):], seen[src])] = part
    return docs


# The documents that differ between two renders of the same chart, under TIERS: one
# generated admin credential per identity replica (templates/tier-identity.yaml), and
# within each only the key the chart generates. A third, or none, fails R0.
with open(os.path.join(CHART, "values.yaml"), encoding="utf-8") as f:
    ADMIN_KEY = yaml.safe_load(f)["releasability"]["keycloak"]["adminPasswordKey"]
GENERATED = {("Secret", "t-tier-keycloak-admin-edge-01"), ("Secret", "t-tier-keycloak-admin-edge-02")}


def kind_name(part):
    d = yaml.safe_load(part) or {}
    return d.get("kind"), (d.get("metadata") or {}).get("name")


def blank_generated(part):
    """The document with the generated key's value emptied, for comparison only."""
    d = yaml.safe_load(part)
    if ADMIN_KEY in (d.get("data") or {}):
        d["data"][ADMIN_KEY] = ""
    return yaml.safe_dump(d, sort_keys=True)


def generated(a, a2):
    """The documents that differ between two renders of one chart with one set of values."""
    da, da2 = by_source(a), by_source(a2)
    return sorted(k for k in set(da) | set(da2) if da.get(k) != da2.get(k))


def differing(a, b, gen):
    """The documents that differ between two renders. One in gen is compared with its generated key blanked."""
    da, db = by_source(a), by_source(b)
    return [k for k in sorted(set(da) | set(db))
            if (blank_generated(da[k]) != blank_generated(db[k]) if k in gen and k in da and k in db
                else da.get(k) != db.get(k))]


def off_copy(tmp):
    """A copy of the chart in which the feature cannot turn on: the helper returns ""
    whatever the values say, and the feature's script is gone. "" when the helper or
    the script is not where this test expects it, so that R0 would compare nothing."""
    dst = os.path.join(tmp, "off")
    shutil.copytree(CHART, dst)
    path = os.path.join(dst, "templates", "_helpers.tpl")
    with open(path, encoding="utf-8") as f:
        lines = f.read().split("\n")
    script = os.path.join(dst, SCRIPT)
    if lines.count(GATE) != 1 or not os.path.exists(script):
        return ""
    start = lines.index(GATE)
    ends = [i for i in range(start + 1, len(lines)) if lines[i] == "{{- end }}"]
    if not ends:
        return ""
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines[:start + 1] + lines[ends[0]:]))
    os.remove(script)
    return dst


tmp = tempfile.mkdtemp()
try:
    off = off_copy(tmp)
    check("R0 the off copy: the feature's helper is emptied and its script removed", bool(off),
          "the helper or the script was not found under %s" % CHART)
    for label, layer in ((("no overlay", {}), ("overlay", {"realmUsersJson": OV})) if off else ()):
        on = dict(layer, realmUserPasswords=ON)
        runs = {"unset": raw(CHART, layer), "unset again": raw(CHART, layer), "set": raw(CHART, on),
                "off copy": raw(off, layer), "off copy set": raw(off, on)}
        runs.update((name, raw(CHART, with_pw(layer, value))) for name, value in UNSET)
        if any(rc for rc, _ in runs.values()):
            check("R0 %s: every render succeeds" % label, False,
                  ", ".join("%s rc %d" % (n, rc) for n, (rc, _) in sorted(runs.items()) if rc))
            continue
        a = runs["unset"][1]
        # Documents that differ between two renders of the same chart are generated
        # values: exactly GENERATED, compared with the generated key blanked.
        gen = generated(a, runs["unset again"][1])
        got = sorted(kind_name(by_source(a)[k]) for k in gen)
        check("R0 %s: exactly the %d admin credentials differ between two renders"
              % (label, len(GENERATED)), got == sorted(GENERATED),
              "differ: %s" % ", ".join("%s/%s" % g for g in got) if got else "differ: none")
        bad = ["%s: %s" % (name, ", ".join(d)) for name, d in
               ((name, differing(a, runs[name][1], gen)) for name, _ in UNSET) if d]
        check("R0 %s: every spelling of unset renders the same (%d spellings)" % (label, len(UNSET)),
              not bad, "; ".join(bad))
        diff = differing(a, runs["off copy"][1], gen)
        check("R0 %s: the unset render equals the off copy's, byte for byte (%d documents, %d with the generated key blanked)"
              % (label, len(by_source(a)), len(gen)), not diff, "differs: %s" % ", ".join(diff))
        diff = differing(runs["off copy"][1], runs["off copy set"][1], gen)
        check("R0 %s: the off copy renders the same with the values set, so the helper is the only way in" % label,
              not diff, "differs: %s" % ", ".join(diff))
        diff = differing(runs["set"][1], runs["off copy"][1], gen)
        check("R0 %s: with the values set the chart differs from the off copy, so the comparison sees the feature"
              % label, bool(diff), "no document differs")

    # ------------------------------------------------------------ R0B
    base = os.environ.get("R0_BASE", "")
    if not base:
        print("  SKIP: R0B compares with an earlier commit only when R0_BASE names one")
    elif git("rev-parse", "--verify", "-q", base + "^{commit}")[0] != 0:
        check("R0B R0_BASE names a commit", False, base)
    else:
        os.mkdir(os.path.join(tmp, "base"))
        arc = subprocess.run(["git", "-C", REPO, "archive", base, "openddil-demo"], capture_output=True)
        untar = subprocess.run(["tar", "-x", "-C", os.path.join(tmp, "base")], input=arc.stdout, capture_output=True)
        bchart = os.path.join(tmp, "base", "openddil-demo")
        check("R0B the base chart is unpacked (%s)" % base[:7], arc.returncode == 0 and untar.returncode == 0,
              arc.stderr.decode("utf-8", "replace") + untar.stderr.decode("utf-8", "replace"))
        with open(os.path.join(CHART, "Chart.yaml"), encoding="utf-8") as f:
            hc = f.read()
        with open(os.path.join(bchart, "Chart.yaml"), encoding="utf-8") as f:
            bc = f.read()
        strip = lambda t: [l for l in t.splitlines() if not l.startswith("version:")]
        check("R0B Chart.yaml differs from the base in version only", strip(hc) == strip(bc))
        # The chart version is in every helm.sh/chart label, so the base takes the head's.
        with open(os.path.join(bchart, "Chart.yaml"), "w", encoding="utf-8") as f:
            f.write(hc)
        for label, layer in (("no overlay", {}), ("overlay", {"realmUsersJson": OV})):
            rc_a, a = raw(CHART, layer)
            rc_a2, a2 = raw(CHART, layer)
            rc_b, b = raw(bchart, layer)
            if rc_a or rc_a2 or rc_b:
                check("R0B %s: the head and base render" % label, False, "rc %d %d %d" % (rc_a, rc_a2, rc_b))
                continue
            gen = generated(a, a2)
            diff = differing(a, b, gen)
            check("R0B %s: the render equals the base's, byte for byte (%d documents, %d with the generated key blanked)"
                  % (label, len(by_source(a)), len(gen)), not diff, "differs: %s" % ", ".join(diff))
finally:
    shutil.rmtree(tmp, ignore_errors=True)

for label, layer in (("no overlay", {}), ("overlay", {"realmUsersJson": OV})):
    docs, err = render(layer)
    check("R1 %s: renders" % label, docs is not None, err)
    if docs is None:
        continue
    check("R1 %s: the three Keycloaks are there" % label, set(keycloaks(docs)) == NAMES, set(keycloaks(docs)))
    check("R1 %s: nothing of the feature" % label, "realm-user-passwords" not in json.dumps(docs))

for label, layer, has in (("no overlay", {}, False), ("overlay", {"realmUsersJson": OV}, True)):
    docs, err = render(dict(layer, realmUserPasswords=ON))
    check("R2 %s: renders" % label, docs is not None, err)
    if docs is None:
        continue
    kcs = keycloaks(docs)
    cms = {d["metadata"]["name"]: d["data"] for d in docs if d["kind"] == "ConfigMap"}
    check("R2 %s: the three Keycloaks are there" % label, set(kcs) == NAMES, set(kcs))
    for n, d in sorted(kcs.items()):
        tier = n.split("t-tier-keycloak-")[1] if "tier" in n else None
        spec = d["spec"]["template"]["spec"]
        got = [c for c in inits(d) if c not in ("bundle-loader", "theme")]
        last = "import-realm" if tier else "prepare-realm"
        want = (["merge-realm-users"] if has else []) + ["realm-user-passwords", last]
        check("R2 %s %s: steps in order" % (label, n), got == want, got)
        step = [c for c in spec["initContainers"] if c["name"] == "realm-user-passwords"][0]
        check("R2 %s %s: tier id" % (label, n), step["command"][5:] == ([tier] if tier else []), step["command"])
        users = [c["name"] for c in spec["initContainers"] + spec["containers"]
                 if any(m["name"] == "realm-user-passwords" for m in c.get("volumeMounts", []))]
        check("R2 %s %s: only that step mounts the Secret" % (label, n), users == ["realm-user-passwords"], users)
        vol = [v for v in spec["volumes"] if v["name"] == "realm-user-passwords"]
        check("R2 %s %s: the volume is the named Secret, not optional" % (label, n),
              len(vol) == 1 and vol[0].get("secret") == {"secretName": "realm-passwords"}, vol)
        subst = [v for v in spec["volumes"] if v["name"] == "subst"][0]["configMap"]["name"]
        need = {"merge-realm-users.py", "realm-user-passwords.py"} | ({"realm-users-overlay.json"} if has else set())
        check("R2 %s %s: scripts shipped" % (label, n), need <= set(cms[subst]), sorted(cms[subst]))
        if tier:
            imp = [c for c in spec["initContainers"] if c["name"] == "import-realm"][0]["command"]
            check("R2 %s %s: the import step takes no overlay" % (label, n), imp[6] == "-", imp)

pw = [dict(OVERLAY[0], credentials=[{"type": "password", "value": "x", "temporary": False}])]
docs, err = render({"realmUsersJson": json.dumps(pw), "realmUserPasswords": ON})
check("R3 an overlay with credentials fails the render", docs is None and "carries credentials" in err, err)
docs, err = render({"realmUsersJson": json.dumps(pw)})
check("R3 without a Secret it still renders", docs is not None, err)

off, one, two = (render(dict({"realmUsersJson": OV}, **x))[0] for x in (
    {}, {"realmUserPasswords": ON}, {"realmUserPasswords": dict(ON, version="2")}))
for n in sorted(NAMES):
    for k in ("checksum/policy", "openddil.io/realm-version"):
        v = [notes(d)[n][k] for d in (off, one, two)]
        check("R4 %s %s moves with the Secret and its version" % (n, k), len(set(v)) == 3, v)
check("R4 one realm version across the Keycloaks",
      len({a["openddil.io/realm-version"] for a in notes(two).values()}) == 1)
docs, err = render({"realmUserPasswords": {"version": "1"}})
check("R4 version without a Secret fails the render", docs is None and "without existingSecret" in err, err)

# ---------------------------------------------------------------- the script
realm_text = open(REALM, encoding="utf-8").read()


def users_of(text):
    return json.loads(text.replace("__TIER_CLIENTS__", "{},"))["users"]


shipped = users_of(realm_text)
SHIPPED_PW = {c["value"] for u in shipped for c in u.get("credentials", [])}
merged_ids = [u["id"] for u in shipped] + [OVERLAY[1]["id"]]
PW = {i: 'pw-%d-"q"\\|&é' % n for n, i in enumerate(merged_ids)}
check("S0 the shipped realm holds passwords to remove", bool(SHIPPED_PW))


def run(secret, tier=None, overlay=OVERLAY, times=1, text=realm_text):
    """(rc, realm text after, output)."""
    with tempfile.TemporaryDirectory() as t:
        realm, ov, pwd = (os.path.join(t, x) for x in ("realm.json", "ov.json", "pw"))
        open(realm, "w", encoding="utf-8").write(text)
        json.dump(overlay, open(ov, "w", encoding="utf-8"))
        # The layout of a mounted Secret: keys are links through ..data.
        os.makedirs(os.path.join(pwd, "..2026"))
        os.symlink("..2026", os.path.join(pwd, "..data"))
        for k, v in secret.items():
            with open(os.path.join(pwd, "..2026", k), "wb") as f:
                f.write(v if isinstance(v, bytes) else v.encode("utf-8"))
            os.symlink(os.path.join("..data", k), os.path.join(pwd, k))
        out = ""
        for _ in range(times):
            steps = [["merge-realm-users.py", realm, ov]] if overlay else []
            for a in steps + [["realm-user-passwords.py", realm, pwd] + ([tier] if tier else [])]:
                p = subprocess.run([sys.executable, "-I", os.path.join(FILES, a[0])] + a[1:],
                                   capture_output=True, text=True)
                out += p.stdout + p.stderr
                if p.returncode:
                    return p.returncode, open(realm, encoding="utf-8").read(), out
        after = open(realm, encoding="utf-8").read()
        if tier:
            client, known, res = (os.path.join(t, x) for x in ("client.json", "known.json", "out.json"))
            json.dump({"clientId": "c", "secret": "__PEP_CLIENT_SECRET__"}, open(client, "w"))
            json.dump(["hub", "region-east", "edge-01", "edge-02", "edge-03"], open(known, "w"))
            env = dict(OPENDDIL_TIER_ID=tier, OPENDDIL_PEP_CLIENT_SECRET="s", OPENDDIL_SSO_TTL_SECONDS="60")
            p = subprocess.run([sys.executable, "-I", os.path.join(FILES, "tier-realm-import.py"), realm, client,
                                known, "-", res], capture_output=True, text=True, env=env)
            out += p.stdout + p.stderr
            return p.returncode, open(res, encoding="utf-8").read() if p.returncode == 0 else "", out
        return 0, after, out


def creds(text):
    return {u["id"]: [(c["type"], c["value"], c["temporary"]) for c in u["credentials"]]
            for u in users_of(text) if "credentials" in u}


rc, after, out = run(PW)
check("S1 root: every user has the Secret's password", rc == 0 and
      creds(after) == {i: [("password", PW[i], False)] for i in merged_ids}, out)
check("S1 root: no shipped password left", not [p for p in SHIPPED_PW if json.dumps(p) in after])
check("S1 root: marker and realm name intact",
      after.count("__TIER_CLIENTS__") == 1 and after.count('"realm": "openddil",') == 1)
check("S1 root: twice gives the same realm", run(PW, times=2)[1] == after)
check("S1 no password printed", not [p for p in list(PW.values()) + list(SHIPPED_PW) if p in out], out)
for tier in ("edge-01", "edge-02"):
    homed = {u["id"] for u in [x for x in shipped if x["id"] != OVERLAY[0]["id"]] + OVERLAY
             if tier in (u.get("attributes") or {}).get("home_tiers", [])}
    rc, after, out = run({i: PW[i] for i in homed}, tier=tier)
    check("S1 %s: only its own users' keys are needed, and the import accepts it" % tier,
          rc == 0 and homed and creds(after) == {i: [("password", PW[i], False)] for i in homed}, out)
    rc, after, out = run(PW, tier=tier)
    check("S1 %s: another tier's user gets no credential" % tier, rc == 0 and set(creds(after)) == homed, out)
gone = OVERLAY + [dict(shipped[-1], enabled=False)]  # still carrying its shipped credential
rc, after, out = run({k: v for k, v in PW.items() if k != shipped[-1]["id"]}, overlay=gone)
check("S1 a disabled user needs no key and gets no credential", rc == 0 and shipped[-1]["id"] not in creds(after), out)

uid = OVERLAY[1]["id"]
SECRETISH = "hunter2secret"
for name, secret, frag in (
        ("a missing key", {k: v for k, v in PW.items() if k != uid}, "has no key"),
        ("a key naming nobody", dict(PW, **{"99999999-9999": SECRETISH}), "names no realm user"),
        ("an empty password", dict(PW, **{uid: ""}), "is empty"),
        ("a trailing newline", dict(PW, **{uid: SECRETISH + "\n"}), "control character"),
        ("a placeholder", dict(PW, **{uid: SECRETISH + "__PEP_CLIENT_SECRET__"}), "placeholder"),
        ("bytes that are not UTF-8", dict(PW, **{uid: SECRETISH.encode() + b"\xff"}), "not UTF-8")):
    rc, after, out = run(secret)
    check("S2 %s is refused" % name, rc == 1 and frag in out, out)
    check("S2 %s: no password printed" % name, not [p for p in list(PW.values()) + [SECRETISH] if p in out])
    check("S2 %s: the realm got no Secret password" % name, not [p for p in PW.values() if json.dumps(p)[1:-1] in after])
noid = realm_text.replace('"id": "%s"' % shipped[1]["id"], '"x": ""')
check("S2 fixture: the id was taken out", noid != realm_text)
rc, after, out = run(PW, overlay=[], text=noid)
check("S2 a user with no pinned id is refused", rc == 1 and "no pinned id" in out, out)

SA = {"id": "77777777-7777-4777-8777-777777777777", "username": "service-account-x", "enabled": True,
      "serviceAccountClientId": "x"}
rc, after, out = run(PW, overlay=OVERLAY + [SA])
check("S3 a service-account user needs no key and gets no credential",
      rc == 0 and SA["id"] in after and SA["id"] not in creds(after), out)
check("S3 the others still get theirs", creds(after) == {i: [("password", PW[i], False)] for i in merged_ids}, out)
rc, after, out = run(PW, overlay=OVERLAY + [dict(SA, credentials=[{"type": "password", "value": "x"}])])
check("S3 a credential it carried is removed", rc == 0 and SA["id"] not in creds(after), out)
rc, after, out = run(dict(PW, **{SA["id"]: SECRETISH}), overlay=OVERLAY + [SA])
check("S3 a key naming it is refused with its own reason",
      rc == 1 and "takes no password" in out and "names no realm user" not in out, out)
check("S3 the refusal prints no password", SECRETISH not in out)

print("%s: %d failed" % ("FAIL" if fails else "PASS", len(fails)))
sys.exit(1 if fails else 0)
