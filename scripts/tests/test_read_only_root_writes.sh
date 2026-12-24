#!/usr/bin/env bash
# ===========================================================================
# test_read_only_root_writes.sh -- a container with a read-only root
# filesystem writes only where a writable volume mount covers.
#
# A container with securityContext.readOnlyRootFilesystem: true cannot write
# anywhere its own mounts do not reach. A command that does fails at run time
# in the pod, not at render time. This test reads the command, args and env
# values of every such container and fails on a write to a path no writable
# mount covers, a write under a readOnly: true mount, and a temp folder
# (mktemp, $TMPDIR) no writable mount covers. Init containers are checked.
#
# Cases (each render is piped straight into the reader; nothing rendered is
# written to disk -- the only files are the values set, which holds no render):
#   default      default values.
#   all-on       every component the defaults leave off.
#   all-on-tls   all-on plus the egress TAK listener with TLS.
#
# Red checks (run after the cases; each must be caught):
#   plants       a copy of the chart whose bundle-loader helper gains six
#                lines: four writes outside every mount (one each by mkdir,
#                a redirect, cp and tar -C), one write under /shared (must
#                not be reported) and a bare mktemp (must be).
#   empty-render a copy with readOnlyRootFilesystem turned off everywhere:
#                the reader must say it found no read-only-root container.
#   forms        one small Deployment per write form (redirect, append, tee,
#                mkdir, touch, install, ln -s, tar -C, --directory and
#                --directory=, cp, mv, rsync), each of which must be caught;
#                one write under a readOnly mount; and a control with no
#                read-only root, which must report no write.
#   reasonless   an allow-list entry with no reason must be refused.
#
# Written paths are the target of: a redirect, tee, mkdir, touch, install,
# ln -s, tar -C, --directory, and the last argument of cp, mv and rsync.
# Whole-line shell comments are ignored. The allow list holds paths the image
# provides writable, each with its reason, and must be empty unless a case
# needs it; an entry no case used fails.
#
# Renders are piped and never written to disk. The chart copies the red
# checks need live under this test's temp folder, removed on exit.
# Override the chart with CHART=<dir>.
#
# Limits: a path built at run time, or written inside a mounted script file,
# is not read; a relative path is not judged; only the three values sets
# above are rendered. Commands are split on ; | && || ( ) and backticks
# even inside quotes, so a quoted string that looks like a write (echo
# "a; mkdir /x") is reported as one: a false failure, never a missed write.
# Counts are per container in the render stream: an object rendered twice
# under one name is counted twice.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "FAIL: helm not found"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

# Paths the image provides writable even though no volume mount covers them.
# Each entry is "<path>|<reason>"; the reason is required.
ALLOW=()

# Values for the all-on case: the same set as case 2 of the read-only-mounts
# test. Holds no secret and no render.
cat > "$TMP/all-on.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
  - id: region-east
    region: hq
    hasChildren: true
  - id: sector-7
    parent: region-east
    hasChildren: true
releasability:
  enabled: true
exerciseControl:
  enabled: true
  adapter:
    endpoint: https://example.invalid/api
    operations:
      pause: {method: POST, path: /pause}
  stubAdapter:
    enabled: true
    simSourceConfigMap: my-sim-src
cmService:
  failureEpisodesBackfill:
    enabled: true
cmReports:
  enabled: true
YAML

validate_allow() {  # args = allow entries; prints a FAIL line per entry with no reason
  local e p r
  for e in "$@"; do
    p="${e%%|*}"; r=""
    case "$e" in *'|'*) r="${e#*|}" ;; esac
    [ -n "$r" ] || echo "FAIL allow list: entry $p carries no reason"
  done
}

v="$(validate_allow ${ALLOW[@]+"${ALLOW[@]}"})"
if [ -n "$v" ]; then echo "$v"; FAIL=1; fi
ALLOW_PATHS=""
for e in ${ALLOW[@]+"${ALLOW[@]}"}; do ALLOW_PATHS="$ALLOW_PATHS${e%%|*}
"; done
export ALLOW_PATHS

READER='
import sys, re, os, shlex, yaml
case = sys.argv[1]
ALLOW = [p for p in os.environ.get("ALLOW_PATHS", "").split("\n") if p]
used = set()

# Split the text into documents ourselves: safe_load_all drops the
# "# Source:" comment that says which template a document came from.
docs = []
cur, src = [], None
def flush():
    if "".join(cur).strip():
        d = yaml.safe_load("".join(cur))
        if isinstance(d, dict):
            docs.append((src, d))
for line in sys.stdin.read().splitlines(True):
    if line.rstrip("\r\n") == "---":
        flush(); cur, src = [], None
        continue
    m = re.match(r"# Source: (.*)", line)
    if m and src is None:
        src = m.group(1).strip()
    cur.append(line)
flush()

def under(path, base):
    base = base.rstrip("/")
    return path == base or path.startswith(base + "/")

def covering(path, mounts):
    best = None
    for mp, ro in mounts:
        if mp and under(path, mp) and (best is None or len(mp.rstrip("/")) > len(best[0].rstrip("/"))):
            best = (mp, ro)
    return best

SHELLS = ("sh", "bash", "ash", "dash", "zsh")
PREFIX = ("sudo", "exec", "then", "do", "else", "if", "!", "time", "command", "nohup")
REDIR = re.compile(r"(?<![-=>&])\d*>>?[ \t]*[\"\x27]?(/[^\s\"\x27|;&)<>]*)")
REDIR_STRIP = re.compile(r"(?<![-=>&])\d*>>?[ \t]*&?\S+")
DIRFLAG = re.compile(r"--directory(?:=|[ \t]+)[\"\x27]?(/[^\s\"\x27]+)")

def words_of(seg):
    try:
        return shlex.split(seg)
    except ValueError:
        return [w.strip("\"\x27") for w in seg.split()]

def absolute(a):
    return a.startswith("/")

def scan(text, writes, mk):
    """Add each written absolute path to writes; mk collects (dir or None) per mktemp."""
    for m in REDIR.finditer(text):
        writes.add(m.group(1))
    for m in DIRFLAG.finditer(text):
        writes.add(m.group(1))
    for line in text.splitlines():
        line = REDIR_STRIP.sub(" ", line)
        for seg in re.split(r"&&|\|\||[;|()`]", line):
            words = words_of(seg)
            while True:
                while words and (re.match(r"^\w+=", words[0]) or words[0] in PREFIX):
                    words = words[1:]
                if words and os.path.basename(words[0]) in SHELLS:
                    words = words[1:]
                    while words and words[0].startswith("-"):
                        words = words[1:]
                    if len(words) == 1 and " " in words[0]:
                        scan(words[0], writes, mk)
                        words = []
                    continue
                break
            if not words:
                continue
            cmd, args = os.path.basename(words[0]), words[1:]
            flat = [a for a in args if not a.startswith("-")]
            if cmd in ("tee", "mkdir", "touch"):
                writes.update(a for a in flat if absolute(a))
            elif cmd == "install":
                if "-d" in args or "--directory" in args:
                    writes.update(a for a in flat if absolute(a))
                elif "-t" in args and args.index("-t") + 1 < len(args):
                    writes.add(args[args.index("-t") + 1])
                elif len(flat) >= 2 and absolute(flat[-1]):
                    writes.add(flat[-1])
            elif cmd == "ln":
                sym = any((a.startswith("-") and not a.startswith("--") and "s" in a) or a == "--symbolic" for a in args)
                if sym and len(flat) >= 2 and absolute(flat[-1]):
                    writes.add(flat[-1])
            elif cmd == "tar":
                for i, a in enumerate(args):
                    if a == "-C" and i + 1 < len(args) and absolute(args[i + 1]):
                        writes.add(args[i + 1])
                    elif a.startswith("-C") and absolute(a[2:]):
                        writes.add(a[2:])
            elif cmd in ("cp", "mv", "rsync"):
                if len(flat) >= 2 and absolute(flat[-1]):
                    writes.add(flat[-1])
            elif cmd == "mktemp":
                d = None
                for i, a in enumerate(args):
                    if a == "-p" and i + 1 < len(args):
                        d = args[i + 1]
                    elif a.startswith("--tmpdir=") and len(a) > 9:
                        d = a[9:]
                for a in flat:
                    if absolute(a):
                        d = a
                mk.append(d if d and absolute(d) else None)

total = nread = nwrit = bad = 0
for src, d in docs:
    kind = d.get("kind")
    spec = d.get("spec") or {}
    meta = d.get("metadata") or {}
    if kind in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        pod = (spec.get("template") or {}).get("spec") or {}
    elif kind == "CronJob":
        pod = (((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
    else:
        continue
    obj = "%s/%s" % (kind, meta.get("name"))
    if src:
        obj = "%s %s" % (src.split("/templates/", 1)[-1], obj)
    for c in (pod.get("initContainers") or []) + (pod.get("containers") or []):
        if (c.get("securityContext") or {}).get("readOnlyRootFilesystem") is not True:
            continue
        total += 1
        mounts = [(m.get("mountPath", ""), m.get("readOnly") is True) for m in c.get("volumeMounts") or []]
        env = {e["name"]: e.get("value") for e in c.get("env") or [] if "value" in e}
        parts = [" ".join(str(a) for a in (c.get("command") or []) + (c.get("args") or []))]
        parts += [str(v) for v in env.values()]
        text = "\n".join(l for l in "\n".join(parts).splitlines() if not l.lstrip().startswith("#"))
        text = text.replace("\\\n", " ")
        writes, mk = set(), []
        scan(text, writes, mk)
        tdir = env.get("TMPDIR")
        tmp_ok = False
        if tdir and absolute(tdir):
            cv = covering(tdir, mounts)
            tmp_ok = bool(cv) and not cv[1]
        temp = []
        for dd in mk:
            if dd is None:
                if not tmp_ok:
                    temp.append("mktemp")
            else:
                writes.add(dd)
        if re.search(r"\$\{?TMPDIR", text) and not tmp_ok:
            temp.append("TMPDIR")
        out = []
        for p in sorted(writes):
            if p == "/dev" or p.startswith("/dev/") or p == "/proc" or p.startswith("/proc/"):
                continue
            al = [a for a in ALLOW if under(p, a)]
            if al:
                used.update(al)
                continue
            nwrit += 1
            cv = covering(p, mounts)
            if cv is None:
                out.append("FAIL %s: %s container %s writes %s, which no mount covers (read-only root)" % (case, obj, c["name"], p))
            elif cv[1]:
                out.append("FAIL %s: %s container %s writes %s under read-only mount %s" % (case, obj, c["name"], p, cv[0]))
        for w in sorted(set(temp)):
            out.append("FAIL %s: %s container %s uses a temp folder no mount covers (%s)" % (case, obj, c["name"], w))
        bad += len(out)
        for line in out:
            print(line)
if total == 0:
    print("FAIL %s: renders no read-only-root container" % case); bad += 1
if bad == 0:
    print("PASS %s: %d read-only-root containers, %d written paths, all covered by a writable mount" % (case, total, nwrit))
for u in sorted(used):
    print("USED %s" % u)
'

USED=""
run_case() {  # $1 = case name, rest = helm flags
  local name="$1"; shift
  local out
  out="$(helm template t "$CHART" "$@" 2>"$TMP/err" | "$PY" -c "$READER" "$name" 2>"$TMP/pyerr")" || true
  if [ -s "$TMP/pyerr" ] || [ -z "$out" ]; then
    echo "FAIL $name: render or checker error"; tail -n 3 "$TMP/err" "$TMP/pyerr"; FAIL=1; return
  fi
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL) '
  printf '%s\n' "$out" | grep -q '^FAIL ' && FAIL=1
  USED="$USED
$(printf '%s\n' "$out" | sed -n 's/^USED //p')"
}

TLS=(--set egress.tak.enabled=true --set egress.tak.tls.enabled=true --set egress.tak.tls.secretName=tak-tls-x --set 'egress.tak.tls.allowedClientCNs[0]=device-a')
run_case "default"
run_case "all-on" -f "$TMP/all-on.yaml"
run_case "all-on-tls" -f "$TMP/all-on.yaml" "${TLS[@]}"

for p in ${ALLOW[@]+"${ALLOW[@]}"}; do
  p="${p%%|*}"
  printf '%s\n' "$USED" | grep -qxF -- "$p" || { echo "FAIL across cases: allow-list entry $p matched no write in any case"; FAIL=1; }
done

# ---- red checks -----------------------------------------------------------
reader_on() {  # $1 = chart dir, $2 = case name: render default values, print the reader's output
  helm template t "$1" 2>/dev/null | "$PY" -c "$READER" "$2" 2>&1
}

red_result() {  # $1 = name, $2 = 0 when caught
  if [ "$2" = 0 ]; then echo "PASS red $1: caught"; else echo "FAIL red $1: not caught"; FAIL=1; fi
}

# plants
cp -R "$CHART" "$TMP/plant"
ANCHOR='      cp -r "/bundle/{{ .src }}/." "/shared/{{ .dst }}/"'
if [ "$(grep -cxF -- "$ANCHOR" "$TMP/plant/templates/_helpers.tpl")" != 1 ]; then
  echo "FAIL red plants: anchor not found"; FAIL=1
else
  "$PY" -I -B -c '
import sys
p, anchor = sys.argv[1], sys.argv[2]
t = open(p).read()
add = ("      mkdir -p /var/cache/plant-a\n      echo x > /etc/plant-b\n      cp /bundle/plant /opt/plant-c\n"
       "      tar -x -f /bundle/p.tar -C /srv/plant-d\n      echo x > /shared/plant-e\n      t=$(mktemp -d)\n")
open(p, "w").write(t.replace(anchor + "\n", add + anchor + "\n"))
' "$TMP/plant/templates/_helpers.tpl" "$ANCHOR"
  POUT="$(reader_on "$TMP/plant" plant)"
  for pl in /var/cache/plant-a /etc/plant-b /opt/plant-c /srv/plant-d; do
    printf '%s\n' "$POUT" | grep -F "writes $pl," | grep -q '^FAIL '
    red_result "plant $pl" $?
  done
  if printf '%s\n' "$POUT" | grep -qF '/shared/plant-e'; then
    echo "FAIL red plant /shared/plant-e: not caught"; FAIL=1   # reported as a write: a covered write must stay silent
  else
    echo "PASS red plant /shared/plant-e: caught"
  fi
  printf '%s\n' "$POUT" | grep -q '^FAIL .*uses a temp folder no mount covers (mktemp)'
  red_result "plant mktemp" $?
fi

# empty-render
cp -R "$CHART" "$TMP/empty"
for f in "$TMP"/empty/templates/*.yaml "$TMP"/empty/templates/*.tpl; do
  sed -i 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/g' "$f"
done
reader_on "$TMP/empty" empty | grep -q 'renders no read-only-root container'
red_result "empty-render" $?

# forms: one Deployment each, built here with no helm
form_doc() {  # $1 = command, $2 = read-only root (true|false), $3 = mount path, $4 = mount readOnly
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: form
spec:
  template:
    spec:
      containers:
        - name: c
          image: example.invalid/x
          securityContext:
            readOnlyRootFilesystem: $2
          args:
            - |
              $1
          volumeMounts:
            - name: v
              mountPath: $3
              readOnly: $4
YAML
}
FORMS=(
  'redirect|echo x > /outside/redirect'
  'redirect-append|echo x >> /outside/redirect-append'
  'tee|echo x | tee /outside/tee'
  'mkdir|mkdir -p /outside/mkdir'
  'touch|touch /outside/touch'
  'install|install -m 644 /shared/a /outside/install'
  'ln-s|ln -s /shared/a /outside/ln-s'
  'tar-C|tar -x -f /shared/a.tar -C /outside/tar-C'
  'directory-space|unpack --directory /outside/directory-space'
  'directory-eq|unpack --directory=/outside/directory-eq'
  'cp|cp /shared/a /outside/cp'
  'mv|mv /shared/a /outside/mv'
  'rsync|rsync -a /shared/a /outside/rsync'
)
for f in "${FORMS[@]}"; do
  n="${f%%|*}"; cmd="${f#*|}"
  form_doc "$cmd" true /shared false | "$PY" -c "$READER" "form-$n" 2>&1 | grep -qF "writes /outside/$n, which no mount covers (read-only root)"
  red_result "form $n" $?
done
form_doc 'echo x > /ro/f' true /ro true | "$PY" -c "$READER" form-ro 2>&1 | grep -q '^FAIL .* writes /ro/f under read-only mount /ro$'
red_result "form read-only mount" $?
if form_doc 'echo x > /outside/x' false /shared false | "$PY" -c "$READER" form-control 2>&1 | grep -q ' writes '; then
  echo "FAIL red form control: reported a write with no read-only root"; FAIL=1
else
  echo "PASS red form control: caught"
fi

# reasonless allow entry
validate_allow "/opt/x|" | grep -qF 'FAIL allow list: entry /opt/x carries no reason'
red_result "reasonless allow entry" $?

if [ "$FAIL" = 0 ]; then echo "ALL PASS"; else echo "FAILED"; fi
exit "$FAIL"
