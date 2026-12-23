"""Offline self-test for oidc_login.py.

No sockets, no ports. `login()` is driven with a fake opener that serves canned
pages. The pages follow the documented Keycloak sign-in page structure; nothing
here ran against a real identity provider.
"""
from __future__ import annotations

import http.client
import http.cookiejar
import io
import sys
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import oidc_login  # noqa: E402

BASE = "http://tier.example"
TIER_LOGIN = BASE + "/realms/r/protocol/openid-connect/auth?x=1"
TIER_POST = BASE + "/realms/r/login-actions/authenticate?s=1"
PARENT = "http://parent.example"
PARENT_FORM = PARENT + "/realms/p/protocol/openid-connect/auth?y=2"
PARENT_POST = PARENT + "/realms/p/login-actions/authenticate?s=2"
CALLBACK = BASE + "/auth/callback?code=abc"


def refused():
    """The reason a refused connection carries: an exception, as the system
    gives it. A cannot-reach line prints its class name."""
    return ConnectionRefusedError(111, "Connection refused")


def parser_refuses(url):
    """Whether this Python's URL parser refuses the address. Brackets around
    something that is not an IP address are refused only by newer parsers
    (and by older ones that carry the fix), so the cases that use such a
    value ask the parser and do not go by a version number."""
    try:
        urllib.parse.urlsplit(url)
    except ValueError:
        return True
    return False


def form(action):
    return f'<form id="kc-form-login" method="post" action="{action}"></form>'


class Resp:
    def __init__(self, url, body=""):
        self._url, self._body = url, body.encode()

    def read(self):
        return self._body

    def geturl(self):
        return self._url

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class ReadFails:
    """A route value: the request opens, then read() raises `exc`."""

    def __init__(self, exc):
        self.exc = exc


class _BrokenResp(Resp):
    def __init__(self, url, exc):
        super().__init__(url)
        self._exc = exc

    def read(self):
        raise self._exc


class FakeOpener:
    """`routes` maps a URL to a page body, an HTTPError code (int), or, for a
    POST, a callable that returns the response. Records every request."""

    def __init__(self, routes, cookie_on_post=None):
        self.jar = http.cookiejar.CookieJar()
        self.handlers = [urllib.request.HTTPCookieProcessor(self.jar)]
        self.routes = routes
        self.cookie_on_post = cookie_on_post
        self.calls = []

    def open(self, url, data=None, timeout=None):
        self.calls.append((url, data))
        hit = self.routes[url]
        if isinstance(hit, int):
            raise urllib.error.HTTPError(url, hit, "err", {}, io.BytesIO(b""))
        if isinstance(hit, Exception):
            raise hit
        if isinstance(hit, ReadFails):
            return _BrokenResp(url, hit.exc)
        if data is not None and self.cookie_on_post == url:
            self.jar.set_cookie(http.cookiejar.Cookie(
                0, oidc_login.COOKIE, "SESSVAL", None, False, "tier.example",
                True, False, "/", True, False, None, False, None, None, {}))
            return Resp(BASE + "/", "app")
        return Resp(hit[0], hit[1]) if isinstance(hit, tuple) else Resp(url, hit)


def run(opener, **kw):
    try:
        return oidc_login.login(BASE, "u", "pw", opener=opener, **kw)
    except SystemExit as e:
        return str(e.code)


def tier_page(link):
    return form(TIER_POST) + link


class LocalPath(unittest.TestCase):
    def test_form_post_cookie(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: ""}, cookie_on_post=TIER_POST)
        self.assertEqual(run(o), "SESSVAL")
        self.assertEqual(o.calls[1][0], TIER_POST)
        self.assertIn(b"username=u", o.calls[1][1])

    def test_ignores_broker_link_without_flag(self):
        link = '<a id="social-parent" href="/go">Parent</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
                        TIER_POST: ""}, cookie_on_post=TIER_POST)
        self.assertEqual(run(o), "SESSVAL")
        self.assertEqual(len(o.calls), 2)

    def test_no_form_message(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, "nothing")})
        self.assertEqual(run(o), f"step 1: no login form at {BASE}")


class Brokered(unittest.TestCase):
    def routes(self, link, target=None, target_body=None, post_cookie=True):
        r = {BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
             PARENT_POST: ""}
        if target is not None:
            r[target] = target_body
        return FakeOpener(r, cookie_on_post=PARENT_POST if post_cookie else None)

    def test_happy_path(self):
        link = '<a id="social-parent" href="/broker/parent/login?a=1">P</a>'
        url = BASE + "/broker/parent/login?a=1"
        o = self.routes(link, url, (PARENT_FORM, form("/realms/p/login-actions/authenticate?s=2")))
        self.assertEqual(run(o, broker="parent"), "SESSVAL")
        self.assertEqual([c[0] for c in o.calls],
                         [BASE + "/auth/login", url, PARENT_POST])
        self.assertIsNone(o.calls[1][1])
        self.assertIn(b"username=u", o.calls[2][1])

    def test_href_before_id_and_amp(self):
        link = '<a class="x" href="/b/login?a=1&amp;b=2" id="social-parent">P</a>'
        url = BASE + "/b/login?a=1&b=2"
        o = self.routes(link, url, (PARENT_FORM, form(PARENT_POST)))
        self.assertEqual(run(o, broker="parent"), "SESSVAL")
        self.assertEqual(o.calls[1][0], url)

    def test_no_link_for_alias(self):
        link = '<a id="social-other" href="/b">P</a>'
        o = self.routes(link)
        self.assertEqual(run(o, broker="parent"),
                         f'step 1b: no "parent" sign-in link at {BASE}')

    def test_http_error_at_broker_step(self):
        link = '<a id="social-parent" href="/b">P</a>'
        o = self.routes(link, BASE + "/b", 502)
        self.assertEqual(run(o, broker="parent"),
                         f"step 1b: HTTP 502 at {BASE}")

    def test_parent_unreachable_at_broker_step(self):
        link = BASE + "/realms/r/broker/parent/login?c=1"
        page = form(TIER_POST) + f'<a id="social-parent" href="{link}">parent</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, page),
                        link: urllib.error.URLError(refused())})
        out = run(o, broker="parent")
        self.assertIn("step 1b: cannot reach the parent's sign-in page", out)
        self.assertIn(": ConnectionRefusedError", out)

    def test_no_form_at_parent(self):
        link = '<a id="social-parent" href="/b">P</a>'
        o = self.routes(link, BASE + "/b", (PARENT_FORM, "<html>error</html>"))
        self.assertEqual(run(o, broker="parent"),
                         f"step 1b: no parent sign-in form at {PARENT}")

    def test_wrong_password_at_parent(self):
        link = '<a id="social-parent" href="/b">P</a>'
        o = self.routes(link, BASE + "/b", (PARENT_FORM, form(PARENT_POST)),
                        post_cookie=False)
        o.routes[PARENT_POST] = form(PARENT_POST)
        self.assertEqual(
            run(o, broker="parent"),
            f"step 2: no {oidc_login.COOKIE} cookie; "
            "the login form came back (wrong password?)")

    def test_landed_elsewhere_without_cookie(self):
        link = '<a id="social-parent" href="/b">P</a>'
        o = self.routes(link, BASE + "/b", (PARENT_FORM, form(PARENT_POST)),
                        post_cookie=False)
        o.routes[PARENT_POST] = (PARENT + "/elsewhere", "<p>hi</p>")
        self.assertEqual(run(o, broker="parent"),
                         f"step 2: no {oidc_login.COOKIE} cookie; "
                         f"landed at {PARENT}")

    def test_alias_with_regex_character_is_literal(self):
        link = '<a id="social-parXnt" href="/b">P</a>'
        o = self.routes(link)
        self.assertIn('no "par.nt" sign-in link',
                      run(o, broker="par.nt"))
        link = '<a id="social-par.nt" href="/b">P</a>'
        o = self.routes(link, BASE + "/b", (PARENT_FORM, form(PARENT_POST)))
        self.assertEqual(run(o, broker="par.nt"), "SESSVAL")

    def test_alias_is_matched_exactly(self):
        link = '<a id="social-parent-2" href="/b">P</a>'
        o = self.routes(link)
        self.assertIn('no "parent" sign-in link', run(o, broker="parent"))


class NetworkErrors(unittest.TestCase):
    def check(self, out, where):
        self.assertTrue(out.startswith(where), out)
        self.assertNotIn("\n", out)
        for bad in ("s=1", "s=2", "x=1", "?", "pw"):
            self.assertNotIn(bad, out)
        self.assertIn(": ConnectionRefusedError", out)

    def test_step1_unreachable(self):
        o = FakeOpener({BASE + "/auth/login": urllib.error.URLError(refused())})
        out = run(o)
        self.assertEqual(
            out, f"step 1 /auth/login: cannot reach {BASE}: ConnectionRefusedError")
        self.check(out, "step 1 /auth/login: cannot reach")

    def test_step2_unreachable_local(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: urllib.error.URLError(refused())})
        out = run(o)
        self.assertEqual(out, "step 2 credentials/callback: cannot reach "
                              f"{BASE}: ConnectionRefusedError")
        self.check(out, "step 2 credentials/callback: cannot reach")

    def test_step2_unreachable_brokered(self):
        link = '<a id="social-parent" href="/b">P</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
                        BASE + "/b": (PARENT_FORM, form(PARENT_POST)),
                        PARENT_POST: urllib.error.URLError(refused())})
        out = run(o, broker="parent")
        self.assertEqual(out, "step 2 credentials/callback: cannot reach "
                              f"{PARENT}: ConnectionRefusedError")
        self.check(out, "step 2 credentials/callback: cannot reach")


class NoAddressDetail(unittest.TestCase):
    """Error lines name an address by scheme and host (and port) only: a
    callback address can carry one-time sign-in values in its path or query."""
    LINK = '<a id="social-parent" href="/b">P</a>'

    def assert_origin_only(self, out, origin):
        self.assertIn(origin, out)
        self.assertNotIn("?", out)
        self.assertNotIn("MARKER", out)
        self.assertNotIn("/cb/", out)
        self.assertNotIn("session_state", out)

    def test_step1b_http_error_with_query(self):
        url = BASE + "/cb/step1b?code=MARKER-1b&session_state=x"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": 502})
        o.routes[BASE + "/b"] = urllib.error.HTTPError(
            url, 502, "err", {}, io.BytesIO(b""))
        out = run(o, broker="parent")
        self.assertEqual(out, f"step 1b: HTTP 502 at {BASE}")
        self.assert_origin_only(out, BASE)

    def test_step1b_unreachable_with_query_link(self):
        link = BASE + "/cb/link?code=MARKER-1b-link"
        page = form(TIER_POST) + f'<a id="social-parent" href="{link}">p</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, page),
                        link: urllib.error.URLError(refused())})
        out = run(o, broker="parent")
        self.assertIn(": ConnectionRefusedError", out)
        self.assert_origin_only(out, f"from {BASE}:")

    def test_step2_http_error_with_query(self):
        url = BASE + "/cb/step2?code=MARKER-2&session_state=x"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: urllib.error.HTTPError(
                            url, 500, "err", {}, io.BytesIO(b""))})
        out = run(o)
        self.assertEqual(out, f"step 2 credentials/callback: HTTP 500 at {BASE}")
        self.assert_origin_only(out, BASE)

    def test_step2_http_error_at_callback_brokered(self):
        url = BASE + "/cb/callback?code=MARKER-2b&state=y"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": (PARENT_FORM, form(PARENT_POST)),
                        PARENT_POST: urllib.error.HTTPError(
                            url, 400, "err", {}, io.BytesIO(b""))})
        out = run(o, broker="parent")
        self.assertEqual(out, f"step 2 credentials/callback: HTTP 400 at {BASE}")
        self.assert_origin_only(out, BASE)

    def test_no_cookie_landed_with_query(self):
        landed = PARENT + "/cb/landed?code=MARKER-nc&session_state=x"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": (PARENT_FORM, form(PARENT_POST)),
                        PARENT_POST: (landed, "<p>hi</p>")})
        out = run(o, broker="parent")
        self.assertEqual(
            out, f"step 2: no {oidc_login.COOKIE} cookie; landed at {PARENT}")
        self.assert_origin_only(out, PARENT)

    def test_no_form_step1_with_query(self):
        page_url = BASE + "/cb/form?code=MARKER-f1&session_state=x"
        o = FakeOpener({BASE + "/auth/login": (page_url, "nothing")})
        out = run(o)
        self.assertEqual(out, f"step 1: no login form at {BASE}")
        self.assert_origin_only(out, BASE)

    def test_no_form_step1b_with_query(self):
        page_url = PARENT + "/cb/form?code=MARKER-f1b&session_state=x"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": (page_url, "<html>error</html>")})
        out = run(o, broker="parent")
        self.assertEqual(out, f"step 1b: no parent sign-in form at {PARENT}")
        self.assert_origin_only(out, PARENT)

    def test_no_link_page_with_query(self):
        page_url = BASE + "/cb/page?code=MARKER-nl"
        o = FakeOpener({BASE + "/auth/login": (page_url, tier_page(
            '<a id="social-other" href="/b">P</a>'))})
        out = run(o, broker="parent")
        self.assertEqual(out, f'step 1b: no "parent" sign-in link at {BASE}')
        self.assert_origin_only(out, BASE)

    def test_step1_unreachable_base_with_path_and_query(self):
        base = BASE + "/cb/base?code=MARKER-b"
        o = FakeOpener({base + "/auth/login": urllib.error.URLError(refused())})
        with self.assertRaises(SystemExit, msg="login() did not exit") as cm:
            oidc_login.login(base, "u", "pw", opener=o)
        out = str(cm.exception.code)
        self.assertEqual(out, f"step 1 /auth/login: cannot reach {BASE}: ConnectionRefusedError")
        self.assert_origin_only(out, BASE)

    def test_every_message_is_origin_only(self):
        """Walk each SystemExit message the cases above can produce."""
        err = urllib.error.HTTPError
        q = "?code=MARKER-all&session_state=x"
        u = BASE + "/cb/all" + q
        pu = PARENT + "/cb/all" + q
        login_url = BASE + "/auth/login"
        cases = [
            ({login_url: (u, "nothing")}, {}),
            ({login_url: (u, tier_page(self.LINK))}, {"broker": "other"}),
            ({login_url: (TIER_LOGIN, tier_page(self.LINK)),
              BASE + "/b": err(u, 502, "e", {}, io.BytesIO(b""))},
             {"broker": "parent"}),
            ({login_url: (TIER_LOGIN, tier_page(self.LINK)),
              BASE + "/b": urllib.error.URLError(refused())},
             {"broker": "parent"}),
            ({login_url: (TIER_LOGIN, tier_page(self.LINK)),
              BASE + "/b": (pu, "<html>error</html>")}, {"broker": "parent"}),
            ({login_url: (TIER_LOGIN, form(TIER_POST)),
              TIER_POST: err(u, 500, "e", {}, io.BytesIO(b""))}, {}),
            ({login_url: (TIER_LOGIN, form(TIER_POST)),
              TIER_POST: (u, "<p>hi</p>")}, {}),
            ({login_url: (TIER_LOGIN, tier_page(self.LINK)),
              BASE + "/b": (PARENT_FORM, form(PARENT_POST)),
              PARENT_POST: (pu, "<p>hi</p>")}, {"broker": "parent"}),
        ]
        for routes, kw in cases:
            out = run(FakeOpener(routes), **kw)
            self.assertTrue(out.startswith("step "), out)
            for bad in ("?", "MARKER", "/cb/", "/realms/", "session_state"):
                self.assertNotIn(bad, out)


class ReadErrors(unittest.TestCase):
    def check(self, out, step, origin, name):
        self.assertEqual(
            out, f"{step}: the answer from {origin} could not be read: {name}")
        self.assertNotIn("\n", out)
        for bad in ("s=1", "s=2", "x=1", "?", "pw", "timed out"):
            self.assertNotIn(bad, out)

    def test_step1_read_timeout(self):
        o = FakeOpener({BASE + "/auth/login": ReadFails(TimeoutError("timed out"))})
        self.check(run(o), "step 1 /auth/login", BASE, "TimeoutError")

    def test_step1b_incomplete_read(self):
        link = '<a id="social-parent" href="/b?q=1">P</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
                        BASE + "/b?q=1": ReadFails(
                            http.client.IncompleteRead(b"x"))})
        self.check(run(o, broker="parent"), "step 1b", BASE, "IncompleteRead")

    def test_step2_read_timeout(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: ReadFails(TimeoutError("timed out"))})
        self.check(run(o), "step 2 credentials/callback", BASE, "TimeoutError")


class BaseScheme(unittest.TestCase):
    def test_no_scheme_or_other_scheme(self):
        for base in ("host.example/", "ftp://host.example"):
            o = FakeOpener({})
            with self.assertRaises(SystemExit) as cm:
                oidc_login.login(base, "u", "pw", opener=o)
            self.assertEqual(
                cm.exception.code, "step 1 /auth/login: the base address "
                "must start with http:// or https://")
            self.assertNotIn("host.example", cm.exception.code)
            self.assertEqual(o.calls, [], base)


class ExpectScheme(unittest.TestCase):
    def opener(self, post):
        link = '<a id="social-parent" href="/b">P</a>'
        return FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
                           BASE + "/b": (PARENT_FORM, form(post)),
                           post: ""}, cookie_on_post=post)

    def test_https_expected_matches_https(self):
        o = self.opener("https://idp.example/p?s=2")
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="https://idp.example"),
                         "SESSVAL")

    def test_https_expected_refuses_http(self):
        o = self.opener("http://idp.example/p?s=2")
        out = run(o, broker="parent", expect_parent_host="https://idp.example")
        self.assertEqual(
            out, "step 1b: the parent's sign-in form posts to "
                 "http://idp.example, not the expected https://idp.example; "
                 "nothing was posted")
        self.assertTrue(all(c[1] is None for c in o.calls))

    def test_no_scheme_expected_passes_http(self):
        o = self.opener("http://idp.example/p?s=2")
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="idp.example"), "SESSVAL")

    def test_scheme_and_port(self):
        o = self.opener("https://idp.example:8443/p")
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="https://idp.example:8443"),
                         "SESSVAL")
        o = self.opener("https://idp.example:9443/p")
        out = run(o, broker="parent",
                  expect_parent_host="https://idp.example:8443")
        self.assertIn("https://idp.example:9443, not the expected", out)
        self.assertTrue(all(c[1] is None for c in o.calls))

    def test_path_query_userinfo_refused_with_usage(self):
        for bad in ("https://idp.example/path", "https://idp.example/",
                    "idp.example/x", "https://idp.example?a=1",
                    "https://u:p@idp.example"):
            o = self.opener("https://idp.example/p")
            self.assertEqual(run(o, broker="parent", expect_parent_host=bad),
                             oidc_login.__doc__, bad)
            self.assertTrue(all(c[1] is None for c in o.calls), bad)


class ExpectParentHost(unittest.TestCase):
    def opener(self, post=PARENT_POST):
        link = '<a id="social-parent" href="/b">P</a>'
        return FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link)),
                           BASE + "/b": (PARENT_FORM, form(post)),
                           post: ""}, cookie_on_post=post)

    def test_match_host_only(self):
        o = self.opener()
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="parent.example"), "SESSVAL")

    def test_match_host_with_port_and_case(self):
        post = "http://Parent.Example:8443/p/post?s=2"
        o = self.opener(post)
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="PARENT.example:8443"),
                         "SESSVAL")

    def test_host_only_ignores_actual_port(self):
        o = self.opener("http://parent.example:8443/p")
        self.assertEqual(run(o, broker="parent",
                             expect_parent_host="parent.example"), "SESSVAL")

    def test_mismatch_posts_nothing(self):
        o = self.opener()
        out = run(o, broker="parent", expect_parent_host="other.example")
        self.assertEqual(
            out, "step 1b: the parent's sign-in form posts to parent.example, "
                 "not the expected other.example; nothing was posted")
        self.assertTrue(all(c[1] is None for c in o.calls))

    def test_port_mismatch(self):
        o = self.opener()
        out = run(o, broker="parent", expect_parent_host="parent.example:8443")
        self.assertIn("nothing was posted", out)
        self.assertTrue(all(c[1] is None for c in o.calls))


class CommandLine(unittest.TestCase):
    def parse(self, argv):
        with mock.patch.object(sys, "argv", ["oidc_login.py"] + argv), \
                mock.patch.object(oidc_login, "login",
                                  return_value="V") as lg, \
                mock.patch("builtins.print"):
            oidc_login.main()
        return lg.call_args

    def test_broker_in_each_position(self):
        for argv in (["--broker", "parent", "http://h", "u", "pw"],
                     ["http://h", "--broker", "parent", "u", "pw"],
                     ["http://h", "u", "--broker", "parent", "pw"],
                     ["http://h", "u", "pw", "--broker", "parent"]):
            c = self.parse(argv)
            self.assertEqual(c.args, ("http://h", "u", "pw"), argv)
            self.assertEqual(c.kwargs, {"broker": "parent"}, argv)

    def test_defaults_without_broker(self):
        c = self.parse(["http://h", "u"])
        self.assertEqual(c.args, ("http://h", "u", "demo"))
        self.assertEqual(c.kwargs, {"broker": None})

    def test_broker_without_value_is_usage(self):
        with self.assertRaises(SystemExit):
            self.parse(["http://h", "u", "--broker"])

    def test_broker_equals_form(self):
        c = self.parse(["--broker=parent", "http://h", "u", "pw"])
        self.assertEqual(c.args, ("http://h", "u", "pw"))
        self.assertEqual(c.kwargs, {"broker": "parent"})

    def test_broker_empty_value_is_usage(self):
        with self.assertRaises(SystemExit) as cm:
            self.parse(["--broker=", "http://h", "u"])
        self.assertEqual(cm.exception.code, oidc_login.__doc__)

    def test_broker_as_last_argument_is_usage(self):
        with self.assertRaises(SystemExit):
            self.parse(["http://h", "u", "pw", "--broker"])

    def test_unknown_option_is_usage(self):
        for argv in (["--brokr", "parent", "http://h", "u"],
                     ["http://h", "u", "--verbose"],
                     ["--bogus=1", "http://h", "u"]):
            with self.assertRaises(SystemExit) as cm:
                self.parse(argv)
            self.assertEqual(cm.exception.code, oidc_login.__doc__, argv)

    def test_expect_parent_host_both_forms(self):
        for argv in (["--broker", "p", "--expect-parent-host", "h.x",
                      "http://h", "u", "pw"],
                     ["--broker=p", "--expect-parent-host=h.x",
                      "http://h", "u", "pw"]):
            c = self.parse(argv)
            self.assertEqual(c.args, ("http://h", "u", "pw"), argv)
            self.assertEqual(c.kwargs, {"broker": "p",
                                        "expect_parent_host": "h.x"}, argv)

    def test_expect_parent_host_without_broker_is_usage(self):
        for argv in (["--expect-parent-host", "h.x", "http://h", "u"],
                     ["--expect-parent-host=h.x", "http://h", "u"]):
            with self.assertRaises(SystemExit):
                self.parse(argv)

    def test_expect_parent_host_empty_or_last_is_usage(self):
        for argv in (["--broker=p", "--expect-parent-host=", "http://h", "u"],
                     ["--broker=p", "http://h", "u", "--expect-parent-host"]):
            with self.assertRaises(SystemExit):
                self.parse(argv)

    def test_option_name_as_value_is_usage(self):
        for argv in (["--broker", "--expect-parent-host", "h", "http://h", "u"],
                     ["--broker=--x", "http://h", "u"],
                     ["--broker=p", "http://h", "u", "--expect-parent-host",
                      "--broker"],
                     ["--broker=p", "--expect-parent-host=--x", "http://h", "u"]):
            with mock.patch.object(sys, "argv", ["oidc_login.py"] + argv), \
                    mock.patch.object(oidc_login, "login") as lg, \
                    self.assertRaises(SystemExit) as cm:
                oidc_login.main()
            self.assertEqual(cm.exception.code, oidc_login.__doc__, argv)
            lg.assert_not_called()


class UserInfoAndIPv6(unittest.TestCase):
    LINK = '<a id="social-parent" href="/b">P</a>'
    UI = "https://user:secretpw@tier.example/p/q?x=1"
    UI_ORIGIN = "https://tier.example"

    def assert_no_userinfo(self, out):
        self.assertNotIn("secretpw", out)
        self.assertNotIn("user:", out)
        self.assertNotIn("user@", out)
        self.assertNotIn("@", out)

    def test_userinfo_step1b_http_error(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": urllib.error.HTTPError(
                            self.UI, 502, "err", {}, io.BytesIO(b""))})
        out = run(o, broker="parent")
        self.assertEqual(out, f"step 1b: HTTP 502 at {self.UI_ORIGIN}")
        self.assert_no_userinfo(out)

    def test_userinfo_step2_http_error(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: urllib.error.HTTPError(
                            self.UI, 500, "err", {}, io.BytesIO(b""))})
        out = run(o)
        self.assertEqual(
            out, f"step 2 credentials/callback: HTTP 500 at {self.UI_ORIGIN}")
        self.assert_no_userinfo(out)

    def test_userinfo_no_cookie_landed_at(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: (self.UI, "<p>hi</p>")})
        out = run(o)
        self.assertEqual(out, f"step 2: no {oidc_login.COOKIE} cookie; "
                              f"landed at {self.UI_ORIGIN}")
        self.assert_no_userinfo(out)

    def test_origin_userinfo_and_ipv6(self):
        self.assertEqual(oidc_login._origin(self.UI), self.UI_ORIGIN)
        self.assertEqual(oidc_login._origin("https://[::1]:8443/x?y=1"),
                         "https://[::1]:8443")
        self.assertEqual(oidc_login._origin("https://[::1]/x"),
                         "https://[::1]")
        self.assertEqual(oidc_login._origin("http://u:p@[2001:DB8::1]:80/x"),
                         "http://[2001:db8::1]:80")
        self.assertEqual(oidc_login._origin("http://Host.Example:81/x"),
                         "http://host.example:81")

    def test_ipv6_in_error_line(self):
        url = "https://[::1]:8443/cb?code=MARKER"
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: urllib.error.HTTPError(
                            url, 500, "err", {}, io.BytesIO(b""))})
        self.assertEqual(
            run(o), "step 2 credentials/callback: HTTP 500 at https://[::1]:8443")

    def test_hostport_stays_unbracketed(self):
        self.assertEqual(oidc_login._hostport("https://[::1]:8443/x"),
                         ("::1", 8443))
        self.assertEqual(oidc_login._hostport("https://[::1]/x"), ("::1", None))

    def test_ipv6_expected_host_still_matches_form_action(self):
        # The comparison uses the unbracketed host on both sides.
        action = "https://[::1]:8443/realms/p/login-actions/authenticate?s=2"
        page = (PARENT_FORM, form(action))
        for exp in ("[::1]", "[::1]:8443", "https://[::1]:8443"):
            o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                            BASE + "/b": page, action: ""}, cookie_on_post=action)
            self.assertEqual(run(o, broker="parent", expect_parent_host=exp),
                             "SESSVAL", exp)
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": page})
        out = run(o, broker="parent", expect_parent_host="[::2]")
        self.assertIn("nothing was posted", out)
        self.assertEqual(len(o.calls), 2)


class UnparsedAddress(unittest.TestCase):
    """An address the URL parser refuses (a bracket host that is not closed,
    or brackets around something that is not an IP address) never raises out
    of an error line, and no part of it is printed."""
    BAD = "https://[::1/cb?code=MARKER"
    BAD2 = "https://[zz]/cb?code=MARKER"
    PHRASE = "an address that could not be parsed"
    LINK = '<a id="social-parent" href="/b">P</a>'

    def test_origin_and_hostport_do_not_raise(self):
        for bad in (self.BAD, None, b"https://h/x"):
            self.assertEqual(oidc_login._origin(bad), self.PHRASE, bad)
            self.assertEqual(oidc_login._hostport(bad), ("", None), bad)
        self.assertEqual(oidc_login._UNPARSED, self.PHRASE)
        self.assertTrue(parser_refuses(self.BAD))

    def test_brackets_round_a_name_never_print_path_or_query(self):
        """BAD2 is refused only where the parser checks what the brackets
        hold. Where it does, the fixed phrase is printed. Where it does not,
        the value parses, and the line still holds scheme and host only."""
        shown = oidc_login._origin(self.BAD2)
        if parser_refuses(self.BAD2):
            self.assertEqual(shown, self.PHRASE)
            self.assertEqual(oidc_login._hostport(self.BAD2), ("", None))
        else:
            self.assertEqual(shown, "https://zz")
        for part in ("MARKER", "/cb", "?"):
            self.assertNotIn(part, shown)

    def test_http_error_at_unparsed_address(self):
        for bad in (self.BAD, self.BAD2):
            o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                            TIER_POST: urllib.error.HTTPError(
                                bad, 500, "err", {}, io.BytesIO(b""))})
            out = run(o)
            at = self.PHRASE if parser_refuses(bad) else "https://zz"
            self.assertEqual(
                out, f"step 2 credentials/callback: HTTP 500 at {at}")
            self.assertNotIn("MARKER", out)

    def test_landed_at_unparsed_address(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                        TIER_POST: (self.BAD, "<p>hi</p>")})
        out = run(o)
        self.assertEqual(out, f"step 2: no {oidc_login.COOKIE} cookie; "
                              f"landed at {self.PHRASE}")

    def test_unreachable_unparsed_base(self):
        base = "https://[::1"
        o = FakeOpener({base + "/auth/login": urllib.error.URLError("down")})
        with self.assertRaises(SystemExit) as cm:
            oidc_login.login(base, "u", "pw", opener=o)
        self.assertEqual(str(cm.exception.code),
                         f"step 1 /auth/login: cannot reach {self.PHRASE}: URLError")

    def test_broker_link_unparsed(self):
        link = f'<a id="social-parent" href="{self.BAD}">P</a>'
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(link))})
        out = run(o, broker="parent")
        self.assertEqual(out, f'step 1b: the "parent" sign-in link at {BASE} '
                              f"is {self.PHRASE}")
        self.assertEqual(len(o.calls), 1)

    def test_form_action_unparsed(self):
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(self.BAD))})
        out = run(o)
        self.assertEqual(out, f"step 1: the sign-in form at {BASE} posts to "
                              f"{self.PHRASE}; nothing was posted")
        self.assertEqual(len(o.calls), 1)
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": (PARENT_FORM, form(self.BAD))})
        out = run(o, broker="parent", expect_parent_host="parent.example")
        self.assertEqual(out, f"step 1b: the sign-in form at {PARENT} posts to "
                              f"{self.PHRASE}; nothing was posted")
        self.assertNotIn("MARKER", out)
        self.assertEqual(len(o.calls), 2)

    def test_expected_host_check_refuses_unparsed_action(self):
        with self.assertRaises(SystemExit) as cm:
            oidc_login._check_parent_host(self.BAD, "parent.example")
        self.assertEqual(
            str(cm.exception.code),
            f"step 1b: the parent's sign-in form posts to {self.PHRASE}, "
            "not the expected parent.example; nothing was posted")

    def test_expected_host_refusal_prints_ipv6_in_brackets(self):
        action = "https://[::1]:8443/realms/p/login-actions/authenticate?s=2"
        for exp, shown in (("[::2]", "[::1]:8443"),
                           ("[::1]:9443", "[::1]:8443"),
                           ("https://[::2]:8443", "https://[::1]:8443")):
            o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                            BASE + "/b": (PARENT_FORM, form(action))})
            self.assertEqual(
                run(o, broker="parent", expect_parent_host=exp),
                f"step 1b: the parent's sign-in form posts to {shown}, "
                f"not the expected {exp}; nothing was posted")
            self.assertEqual(len(o.calls), 2)
        o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                        BASE + "/b": (PARENT_FORM, form(
                            "https://[::1]/realms/p/x"))})
        self.assertEqual(
            run(o, broker="parent", expect_parent_host="[::2]"),
            "step 1b: the parent's sign-in form posts to [::1], "
            "not the expected [::2]; nothing was posted")


class CannotReachReason(unittest.TestCase):
    """A cannot-reach line prints the class name of the reason and never its
    text. The text is not ours: it can quote the address it was given."""
    QUOTED = "https://u:PW-MARKER@h.example/p/ath?code=Q-MARKER"
    LINK = '<a id="social-parent" href="/b">P</a>'

    def reasons(self):
        import ssl
        return (
            (ssl.SSLCertVerificationError(
                1, f"certificate is not valid for {self.QUOTED}"),
             "SSLCertVerificationError"),
            (OSError(f"cannot connect to {self.QUOTED}"), "OSError"),
            (f"unknown url type: {self.QUOTED}", "URLError"),
        )

    def check(self, out, expected):
        self.assertEqual(out, expected)
        for part in ("MARKER", "h.example", "/p/ath", "@", "?", "\n"):
            self.assertNotIn(part, out)

    def test_step1(self):
        for reason, name in self.reasons():
            o = FakeOpener({BASE + "/auth/login": urllib.error.URLError(reason)})
            self.check(run(o),
                       f"step 1 /auth/login: cannot reach {BASE}: {name}")

    def test_step1b(self):
        for reason, name in self.reasons():
            o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, tier_page(self.LINK)),
                            BASE + "/b": urllib.error.URLError(reason)})
            self.check(run(o, broker="parent"),
                       "step 1b: cannot reach the parent's sign-in page "
                       f"from {BASE}: {name}")

    def test_step2(self):
        for reason, name in self.reasons():
            o = FakeOpener({BASE + "/auth/login": (TIER_LOGIN, form(TIER_POST)),
                            TIER_POST: urllib.error.URLError(reason)})
            self.check(run(o),
                       "step 2 credentials/callback: cannot reach "
                       f"{BASE}: {name}")


if __name__ == "__main__":
    unittest.main()
