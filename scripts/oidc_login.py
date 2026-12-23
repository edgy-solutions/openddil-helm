#!/usr/bin/env python3
"""Sign in to an OpenDDIL frontend host the way a browser does, and print the
session cookie.

    python oidc_login.py http://<ingress host> operator.atlantia [password]
    python oidc_login.py [--broker <alias> [--expect-parent-host <host[:port]>]]
                         http://<ingress host> <user> [password]

(--broker=<alias> and --expect-parent-host=<host> also work. Any other option
starting with -- is refused.)

With --broker, follows the sign-in page's "sign in through the parent tier"
link (the anchor with id `social-<alias>`) to the parent's own sign-in form and
posts the credentials there. With the tier cut from its parent, the sign-in
stops at step 1b when this script cannot reach the parent either, and at step 2
(an HTTP error from the tier's identity provider, which cannot redeem the
parent's answer) when it can.

WHERE THE PASSWORD GOES. With --broker, the user name and password are posted to
whatever host the tier's sign-in page links to; the script does not otherwise
check that host. --expect-parent-host <host[:port]> (only with --broker) makes
the script compare that host with the one the parent's form posts to, and post
nothing on a mismatch. Over http:// the password crosses the network in clear.
The script prints the session cookie. It is for test realms only.

Walks /auth/login -> the identity provider's login form -> /auth/callback, and
prints `openddil_session=<value>` on success. Exit 1 when the sign-in did not
yield a session, with the step it stopped at. Standard library only.

WHY A SCRIPTED LOGIN. "Four-profile login before any cut" was confirmed by hand
and by reading the PEP log. A check that needs a person at a browser does not
run at 03:00, and one that reads a log accepts whatever the log last said. This
does the round trip and reports what came back: a cookie, or where it stopped.

The demo realm's passwords are published (policy/realm-openddil.json). Any
other realm: pass the password as the third argument, never commit it.
"""
from __future__ import annotations

import html
import http.cookiejar
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

COOKIE = "openddil_session"


def _follow_broker(opener, alias: str, page_url: str, page: str):
    """Find the `social-<alias>` anchor on the sign-in page, open it, and
    return (url, body) of the page it leads to."""
    link = None
    for tag in re.finditer(r"<a\b[^>]*>", page):
        t = tag.group(0)
        if re.search(r'\sid=(["\'])social-' + re.escape(alias) + r'\1', t):
            h = re.search(r'\shref=(["\'])(.*?)\1', t)
            if h:
                link = h.group(2)
                break
    if link is None:
        raise SystemExit(f'step 1b: no "{alias}" sign-in link at {page_url}')
    url = urllib.parse.urljoin(page_url, html.unescape(link))
    try:
        with opener.open(url, timeout=20) as r:
            return r.geturl(), r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise SystemExit(f"step 1b: HTTP {e.code} at {e.url or url}")
    except urllib.error.URLError as e:
        # The link redirects to the parent's own origin. From a place that
        # cannot reach the parent, the sign-in ends here.
        raise SystemExit(f"step 1b: cannot reach the parent's sign-in page "
                         f"from {url}: {e.reason}")


def _hostport(url: str) -> tuple[str, int | None]:
    p = urllib.parse.urlsplit(url)
    try:
        port = p.port
    except ValueError:
        port = None
    return (p.hostname or "").lower(), port


def _origin(url: str) -> str:
    """scheme://host[:port] only: no user info, path or query."""
    host, port = _hostport(url)
    scheme = urllib.parse.urlsplit(url).scheme
    return f"{scheme}://{host}" + (f":{port}" if port else "")


def _check_parent_host(action: str, expected: str) -> None:
    host, port = _hostport(action)
    actual = host + (f":{port}" if port else "")
    want = expected.lower()
    ok = actual == want if ":" in want else host == want
    if not ok:
        raise SystemExit(f"step 1b: the parent's sign-in form posts to "
                         f"{actual}, not the expected {expected}; "
                         "nothing was posted")


def login(base: str, user: str, password: str, opener=None,
          broker: str | None = None,
          expect_parent_host: str | None = None) -> str:
    """Return the session cookie value. Pass `opener` to keep the identity
    provider's cookies across calls, the way one browser does. Pass `broker`
    (an identity-provider alias) to sign in through that brokered provider. With `expect_parent_host` (host or
    host:port), refuse to post unless the parent's form posts there."""
    jar = http.cookiejar.CookieJar()
    if opener is None:
        opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(jar))
    else:
        jar = next(h.cookiejar for h in opener.handlers
                   if isinstance(h, urllib.request.HTTPCookieProcessor))
    base = base.rstrip("/")

    # 1. /auth/login redirects (followed) to the identity provider's form.
    try:
        with opener.open(f"{base}/auth/login", timeout=20) as r:
            page = r.read().decode("utf-8", "replace")
            form_url = r.geturl()
    except urllib.error.HTTPError as e:
        raise SystemExit(f"step 1 /auth/login: HTTP {e.code}")
    except urllib.error.URLError as e:
        raise SystemExit(f"step 1 /auth/login: cannot reach {base}: {e.reason}")
    if broker is not None:
        form_url, page = _follow_broker(opener, broker, form_url, page)
    m = re.search(r'<form[^>]*id="kc-form-login"[^>]*action="([^"]+)"', page) \
        or re.search(r'<form[^>]*action="([^"]+)"', page)
    if not m:
        if broker is not None:
            raise SystemExit(f"step 1b: no parent sign-in form at {form_url}")
        raise SystemExit(f"step 1: no login form at {form_url}")
    action = urllib.parse.urljoin(form_url, html.unescape(m.group(1)))

    if broker is not None and expect_parent_host is not None:
        _check_parent_host(action, expect_parent_host)

    # 2. Post the credentials; the provider redirects to /auth/callback, which
    #    sets the session cookie and redirects on to the app.
    body = urllib.parse.urlencode(
        {"username": user, "password": password, "credentialId": ""}).encode()
    try:
        with opener.open(action, data=body, timeout=20) as r:
            landed = r.geturl()
            after = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise SystemExit(f"step 2 credentials/callback: HTTP {e.code} at {e.url}")
    except urllib.error.URLError as e:
        raise SystemExit("step 2 credentials/callback: cannot reach "
                         f"{_origin(action)}: {e.reason}")

    for c in jar:
        if c.name == COOKIE and c.value:
            return c.value
    hint = "the login form came back (wrong password?)" \
        if 'id="kc-form-login"' in after else f"landed at {landed}"
    raise SystemExit(f"step 2: no {COOKIE} cookie; {hint}")


def _take_option(args: list, name: str):
    """Remove `name <value>` or `name=<value>` from args and return the value
    (None when absent). A missing or empty value prints the usage."""
    value = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == name:
            if i + 1 >= len(args) or not args[i + 1]:
                raise SystemExit(__doc__)
            value = args[i + 1]
            del args[i:i + 2]
        elif a.startswith(name + "="):
            value = a[len(name) + 1:]
            if not value:
                raise SystemExit(__doc__)
            del args[i]
        else:
            i += 1
    return value


def main() -> None:
    args = sys.argv[1:]
    broker = _take_option(args, "--broker")
    expect = _take_option(args, "--expect-parent-host")
    if expect is not None and broker is None:
        raise SystemExit(__doc__)
    if any(a.startswith("--") for a in args) or len(args) < 2:
        raise SystemExit(__doc__)
    base, user = args[0], args[1]
    password = args[2] if len(args) > 2 else "demo"
    kw = {"broker": broker}
    if expect is not None:
        kw["expect_parent_host"] = expect
    print(f"{COOKIE}={login(base, user, password, **kw)}")


if __name__ == "__main__":
    main()
