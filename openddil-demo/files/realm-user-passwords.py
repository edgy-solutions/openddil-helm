#!/usr/bin/env python3
"""realm-user-passwords.py <realm-template> <passwords-dir> [tier-id]

Puts each realm user's password in from a mounted Kubernetes Secret, in
place, after the deployment-layer users are merged. Rendered only when
releasability.deploymentLayer.realmUserPasswords.existingSecret is set.

The Secret holds one key per user: the key is the user's pinned `id`, the
value is the password. EVERY credential already in the realm file is removed
first, the bundle's shipped demo passwords included, so no password outside
the Secret can sign in.

With no tier id (the root Keycloak) every enabled user needs a key. With a
tier id, only an enabled user whose `home_tiers` names that tier does, and
no other user's key is read: a tier holds no visitor's credential (ADR-0045
§2).

WHAT IT REFUSES, each with the reason printed and Keycloak not started:
  1. a user with no pinned id: there is no key to look up;
  2. an enabled user with no key. Set `enabled: false` on a user who must
     not sign in; a disabled user needs no key and gets no credential;
  3. a key that names no realm user: a typo, or a password left behind;
  4. a key that names a service-account user (one with a non-empty
     `serviceAccountClientId`): "a service-account user takes no password".
     Such a user is skipped, never asked for a key and given no credential:
     it signs in by its client's secret;
  5. a password that is empty, holds a control character (a trailing newline
     from `--from-file` is the usual one), is not UTF-8, or holds a
     __NAME__ placeholder, which the next step would substitute or print.

A refusal names the user or the key. It never prints a password.

Stdlib only, run by the same stock python image as the PEP. Running it twice
gives the same realm.
"""
import json
import os
import re
import runpy
import sys

MARKER = "__TIER_CLIENTS__"


def read_password(path):
    """The password, or (None, reason). The reason never quotes the value."""
    try:
        with open(path, "rb") as f:
            value = f.read().decode("utf-8")
    except UnicodeDecodeError:
        return None, "is not UTF-8"
    if not value:
        return None, "is empty"
    if re.search(r"[\x00-\x1f\x7f]", value):
        return None, "holds a control character (a trailing newline?)"
    if re.search(r"__[A-Z0-9_]*__", value):
        return None, "holds a __NAME__ placeholder"
    return value, None


def main(argv):
    if len(argv) not in (3, 4):
        raise SystemExit("usage: realm-user-passwords.py <realm-template> <passwords-dir> [tier-id]")
    realm_path, pw_dir = argv[1:3]
    tier = argv[3] if len(argv) == 4 else None
    if tier == "":
        raise SystemExit("FATAL: the tier id is empty")
    merge = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                        "merge-realm-users.py"))["merge"]

    with open(realm_path, encoding="utf-8") as f:
        text = f.read()
    users = json.loads(text.replace(MARKER, "{},")).get("users")
    if not isinstance(users, list):
        raise SystemExit("FATAL: the realm has no top-level \"users\" array")
    # A Secret volume also holds ..data and a ..<timestamp> directory.
    keys = {k for k in os.listdir(pw_dir) if not k.startswith("..")}

    refusals, given, without, ids, svc_ids = [], [], [], set(), set()
    for i, u in enumerate(users):
        name = u.get("username") or "[%d]" % i
        uid = u.get("id")
        if not (isinstance(uid, str) and uid):
            refusals.append("user %r has no pinned id" % name)
            continue
        u.pop("credentials", None)
        if u.get("serviceAccountClientId"):
            svc_ids.add(uid)
            without.append(name)
            continue
        ids.add(uid)
        homes = (u.get("attributes") or {}).get("home_tiers", [])
        if isinstance(homes, str):
            homes = [homes]
        if u.get("enabled") is False or (tier is not None and tier not in homes):
            without.append(name)
            continue
        if uid not in keys:
            refusals.append("user %r (id %s) has no key in the passwords Secret" % (name, uid))
            continue
        value, why = read_password(os.path.join(pw_dir, uid))
        if why:
            refusals.append("the password of user %r (id %s) %s" % (name, uid, why))
            continue
        u["credentials"] = [{"type": "password", "value": value, "temporary": False}]
        given.append(name)
    for k in sorted(keys - ids):
        if k in svc_ids:
            refusals.append("the passwords Secret's key %r names a service-account user: "
                            "a service-account user takes no password" % k)
        else:
            refusals.append("the passwords Secret's key %r names no realm user" % k)

    if refusals:
        for r in refusals:
            print("REFUSED: %s" % r, file=sys.stderr)
        print("realm user passwords refused %d time(s); this Keycloak does not start"
              % len(refusals), file=sys.stderr)
        sys.exit(1)

    out = merge(text, users)[0]
    tmp = realm_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(out)
    os.replace(tmp, realm_path)
    print("realm user passwords from the Secret: %s" % (", ".join(given) or "none"))
    print("no credential (disabled, a service account, or homed at another tier): %s" % (", ".join(without) or "none"))


if __name__ == "__main__":
    main(sys.argv)
