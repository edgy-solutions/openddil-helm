#!/usr/bin/env bash
# Behaviour test for openddil-demo/files/metrics-link-follow.sh against a stub
# of toxiproxy's admin API. Writes no render and no Secret. Without wget on
# PATH, a small stand-in is put first on PATH (removed on exit).
#   a. all uplinks on, metrics off -> metrics on, one POST
#   b. the tier's own uplink off, metrics on -> metrics off
#   c. a parent's uplink off (own on), metrics on -> metrics off
#   d. an uplink missing (404), metrics on -> metrics off (fail closed)
#   e. all on, metrics on -> no POST, no log line
#   f. metrics proxy missing -> no POST, exit 0
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOLLOW_SCRIPT="${FOLLOW_SCRIPT:-$HERE/../../openddil-demo/files/metrics-link-follow.sh}"
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python"; exit 2; }
[ "$PY" = py ] && PY="py -3"
[ -f "$FOLLOW_SCRIPT" ] || { echo "no follower script at $FOLLOW_SCRIPT"; exit 1; }

TMP="$(mktemp -d)"
STUB_PID=""
cleanup() { [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/stub.py" <<'PYEOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
proxies, posts = {}, [0]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
    def do_GET(self):
        if self.path == "/_posts": return self.send(200, {"posts": posts[0]})
        name = self.path.rsplit("/", 1)[-1]
        if name in proxies: self.send(200, {"name": name, "enabled": proxies[name]})
        else: self.send(404, {"error": "not found"})
    def do_POST(self):
        b = self.body()
        if self.path == "/_set":
            proxies.clear(); proxies.update(json.loads(b)); posts[0] = 0; return self.send(200, {})
        name = self.path.rsplit("/", 1)[-1]
        if name not in proxies: return self.send(404, {})
        proxies[name] = bool(json.loads(b)["enabled"]); posts[0] += 1
        self.send(200, {"name": name, "enabled": proxies[name]})
srv = HTTPServer(("127.0.0.1", 0), H)
print(srv.server_port, flush=True)
srv.serve_forever()
PYEOF

if ! command -v wget >/dev/null 2>&1; then
  echo "NOTE: wget stand-in"
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/wget.py" <<'PYEOF'
import sys, urllib.request, urllib.error
a, hdr, data, url = sys.argv[1:], {}, None, None
i = 0
while i < len(a):
    if a[i] in ("-q", "-O"):
        i += 2 if a[i] == "-O" else 1
    elif a[i] == "--header":
        k, v = a[i + 1].split(":", 1); hdr[k.strip()] = v.strip(); i += 2
    elif a[i] == "--post-data":
        data = a[i + 1].encode(); i += 2
    else:
        url = a[i]; i += 1
try:
    sys.stdout.write(urllib.request.urlopen(urllib.request.Request(url, data=data, headers=hdr)).read().decode())
except (urllib.error.URLError, OSError):
    sys.exit(1)
PYEOF
  printf '#!/bin/sh\nexec %s "%s" "$@"\n' "$PY" "$TMP/bin/wget.py" > "$TMP/bin/wget"
  chmod +x "$TMP/bin/wget"
  PATH="$TMP/bin:$PATH"
fi

$PY "$TMP/stub.py" > "$TMP/port" &
STUB_PID=$!
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
PORT="$(head -n 1 "$TMP/port")"
[ -n "$PORT" ] || { echo "stub did not start"; exit 1; }
URL="http://127.0.0.1:$PORT"
echo "metrics-edge-01 uplink-edge-01 uplink-region-east" > "$TMP/links"

bad=0
# run_case NAME STATE_JSON -> sets OUT, RC, POSTS
run_case() {
  $PY -c 'import sys,urllib.request as u; u.urlopen(u.Request(sys.argv[1]+"/_set", data=sys.argv[2].encode()))' "$URL" "$2"
  OUT="$(TOXI_URL="$URL" LINKS_FILE="$TMP/links" FOLLOW_INTERVAL=1 ONCE=1 sh "$FOLLOW_SCRIPT" 2>&1)"; RC=$?
  POSTS="$($PY -c 'import sys,json,urllib.request as u; print(json.load(u.urlopen(sys.argv[1]+"/_posts"))["posts"])' "$URL")"
}
state() { $PY -c 'import sys,json,urllib.request as u; print(json.load(u.urlopen(sys.argv[1]+"/proxies/metrics-edge-01"))["enabled"])' "$URL"; }
check() { # NAME COND(0=pass)
  if [ "$2" = 0 ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  rc=$RC posts=$POSTS out=$OUT"; bad=1; fi
}

run_case a '{"uplink-edge-01":true,"uplink-region-east":true,"metrics-edge-01":false}'
[ "$RC" = 0 ] && [ "$POSTS" = 1 ] && [ "$(state)" = True ]; check "a all uplinks on, metrics off -> on, one POST" $?

run_case b '{"uplink-edge-01":false,"uplink-region-east":true,"metrics-edge-01":true}'
[ "$RC" = 0 ] && [ "$(state)" = False ] && case "$OUT" in *"uplink-edge-01 off"*) true;; *) false;; esac; check "b own uplink off -> metrics off, names it" $?

run_case c '{"uplink-edge-01":true,"uplink-region-east":false,"metrics-edge-01":true}'
[ "$RC" = 0 ] && [ "$(state)" = False ] && case "$OUT" in *"uplink-region-east off"*) true;; *) false;; esac; check "c parent uplink off -> metrics off, names it" $?

run_case d '{"uplink-edge-01":true,"metrics-edge-01":true}'
[ "$RC" = 0 ] && [ "$(state)" = False ] && case "$OUT" in *unreadable*) true;; *) false;; esac; check "d uplink missing -> metrics off (fail closed)" $?

run_case e '{"uplink-edge-01":true,"uplink-region-east":true,"metrics-edge-01":true}'
[ "$RC" = 0 ] && [ "$POSTS" = 0 ] && [ -z "$OUT" ]; check "e all on, metrics on -> no POST, no log" $?

run_case f '{"uplink-edge-01":true,"uplink-region-east":true}'
[ "$RC" = 0 ] && [ "$POSTS" = 0 ]; check "f metrics proxy missing -> no POST, exit 0" $?

[ "$bad" = 0 ] && echo "all passed" || echo "FAILED"
exit "$bad"
