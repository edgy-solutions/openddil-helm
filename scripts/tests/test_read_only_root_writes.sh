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
#   reasonless   an allow-list entry with no reason, or only blanks, must be refused;
#                so must an entry that normalises to / (it would cover every path).
#   volumes      a secret, configMap, projected and downwardAPI volume mounted
#                readOnly: false must still be reported as read-only, and so must a
#                persistentVolumeClaim or csi volume whose source says readOnly: true;
#                an emptyDir control and a plain claim control must report no write.
#   climb        a write to /shared/../outside/x must be judged as /outside/x.
#   unrendered   a chart copy whose helper has a line that will not parse must be
#                refused as "did not render", never counted as caught; the plants
#                and empty-render checks refuse an unrendered copy the same way,
#                and the form controls need the reader's READ line.
#   ampersand    &> and &>> redirects must be caught; 2>&1 >&2 must not be.
#   dup-redirect >& and >| redirects, and a write after a single & (background),
#                must be caught.
#   glued        a separator glued to a redirect target (2>&1;mkdir, >/a&&mkdir, ||, |, &)
#                must not hide the next command: each form's write must be caught.
#   controls     each control is read in the main shell so a failure fails the run;
#                the self-checks prove the helper fails the run both when a write is
#                reported and when no READ line is printed, and the malformed-document
#                check proves the reader ran (a stand-in reader must not pass it).
#
# Written paths are the target of: a redirect (> >> >& >| &> &>>), tee, mkdir, touch, install,
# ln -s, tar -C, --directory, and the last argument of cp, mv and rsync.
# Whole-line shell comments are ignored. The allow list holds paths the image
# provides writable, each with its reason, and must be empty unless a case
# needs it; an entry no case used fails.
#
# Renders are piped and never written to disk. The chart copies the red
# checks need live under this test's temp folder, removed on exit.
# Override the chart with CHART=<dir>.
#
# Limits: not read: sed -i, dd of=, curl -o and curl --output, wget -O, truncate,
# hard links (ln without -s), cp -t, brace groups, and a script
# given to sh -c with arguments after it. A wrapper command (env, xargs, timeout,
# nice, su -c, find -exec) is not looked through: its inner command is not read.
# A mount with a subPath is taken to cover its whole folder. A path that holds a
# variable is not judged; writes under /dev and /proc are skipped.
# A path built at run time, or written inside a mounted script file,
# is not read; a relative path is not judged; only the three values sets
# above are rendered. Commands are split on ; | && || a single & ( ) and backticks
# even inside quotes, so a quoted string that looks like a write (echo
# "a; mkdir /x") is reported as one: a false failure. A separator glued to a
# redirect target starts the next command. A quoted path is cut where that split
# falls inside it, and a redirect target is also cut at whitespace, < or >; the
# path is judged as the part before the cut. When that part is exactly a writable
# mount's path, the real write lands beside the mount and is missed: with /data/a
# mounted, mkdir "/data/a;b" and echo x > "/data/a b" both pass. Otherwise the cut
# gives a false failure or the right verdict on a shortened path (a mount path
# that itself holds one of these characters aside).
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

validate_allow() {  # args = allow entries; prints a FAIL line per root entry and per entry with no reason
  local e p r
  for e in "$@"; do
    p="${e%%|*}"; r=""
    case "$e" in *'|'*) r="${e#*|}" ;; esac
    case "$p" in
      /*) [ "$("$PY" -I -B -c 'import posixpath, sys; print(posixpath.normpath(sys.argv[1]).lstrip("/") == "")' "$p")" = True ] \
            && echo "FAIL allow list: entry $p would cover every path" ;;
    esac
    r="${r//[[:space:]]/}"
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
import sys, re, os, shlex, yaml, posixpath
case = sys.argv[1]
def norm(p):
    """Normalise an absolute path: collapse . .. // and a leading //. Others pass through."""
    if not p.startswith("/"):
        return p
    n = posixpath.normpath(p)
    if n.startswith("//"):
        n = "/" + n.lstrip("/")
    return n

ALLOW = [(norm(p), p) for p in os.environ.get("ALLOW_PATHS", "").split("\n") if p]
used = set()
RO_VOLUME_KEYS = ("secret", "configMap", "projected", "downwardAPI")
WORKLOADS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob")
nobj = 0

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
    base = norm(base).rstrip("/")
    return path == base or path.startswith(base + "/")

def covering(path, mounts):
    best = None
    for mp, ro in mounts:
        if mp and under(path, mp) and (best is None or len(mp.rstrip("/")) > len(best[0].rstrip("/"))):
            best = (mp, ro)
    return best

SHELLS = ("sh", "bash", "ash", "dash", "zsh")
PREFIX = ("sudo", "exec", "then", "do", "else", "if", "!", "time", "command", "nohup")
REDIR = re.compile(r"(?:(?<![-=>&])\d*|&)(?:>>|>[&|]?)[ \t]*[\"\x27]?(/[^\s\"\x27|;&)<>]*)")
REDIR_STRIP = re.compile(r"(?:(?<![-=>&])\d*|&)(?:>>|>[&|]?)[ \t]*[^\s;|&()`<>]+")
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
        for seg in re.split(r"&&|\|\||(?<![&<>])&(?![&>])|[;|()`]", line):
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
    if kind in WORKLOADS:
        nobj += 1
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
        # A secret, configMap, projected or downwardAPI volume is read-only whatever the
        # mount flag says; any other type, or a volume not found, follows the flag.
        vols = {v.get("name"): v for v in pod.get("volumes") or [] if isinstance(v, dict)}
        def src_ro(v):
            # the volume source: its one non-name key, when its value is a mapping with readOnly: true
            for k, val in (v or {}).items():
                if k != "name" and isinstance(val, dict) and val.get("readOnly") is True:
                    return True
            return False
        mounts = [(norm(m.get("mountPath", "")),
                   m.get("readOnly") is True or any(k in (vols.get(m.get("name")) or {}) for k in RO_VOLUME_KEYS)
                   or src_ro(vols.get(m.get("name"))))
                  for m in c.get("volumeMounts") or []]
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
            cv = covering(norm(tdir), mounts)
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
        rawof = {}
        for p in sorted(writes):
            rawof.setdefault(norm(p), p)
        for p in sorted(rawof):
            raw = rawof[p]
            wr = p if raw == p else "%s (written %s)" % (p, raw)
            if p == "/dev" or p.startswith("/dev/") or p == "/proc" or p.startswith("/proc/"):
                continue
            al = [(a, o) for a, o in ALLOW if under(p, a)]
            if al:
                used.update(o for a, o in al)
                continue
            nwrit += 1
            cv = covering(p, mounts)
            if cv is None:
                out.append("FAIL %s: %s container %s writes %s, which no mount covers (read-only root)" % (case, obj, c["name"], wr))
            elif cv[1]:
                out.append("FAIL %s: %s container %s writes %s under read-only mount %s" % (case, obj, c["name"], wr, cv[0]))
        for w in sorted(set(temp)):
            out.append("FAIL %s: %s container %s uses a temp folder no mount covers (%s)" % (case, obj, c["name"], w))
        bad += len(out)
        for line in out:
            print(line)
print("READ %s: %d workload objects" % (case, nobj))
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
read_n() {  # stdin = reader output: print the n of its READ line, if any
  sed -n 's/^READ [^:]*: \([0-9][0-9]*\) workload objects$/\1/p' | head -n 1
}

reader_on() {  # $1 = chart dir, $2 = case name: render default values, print the reader's output.
  # The render is piped; only helm's exit code and stderr (no render) go to files. A copy that
  # exits non-zero, or renders no workload object, prints NOT RENDERED and the last 3 stderr lines.
  local out rc n
  rm -f "$TMP/hrc"
  out="$({ helm template t "$1" 2>"$TMP/herr"; echo $? >"$TMP/hrc"; } | "$PY" -c "$READER" "$2" 2>&1)"
  rc="$(cat "$TMP/hrc" 2>/dev/null)"
  n="$(printf '%s\n' "$out" | read_n)"
  if [ "$rc" != 0 ] || [ -z "$n" ] || [ "$n" = 0 ]; then
    printf 'NOT RENDERED %s: ' "$2"; tail -n 3 "$TMP/herr"
  else
    printf '%s\n' "$out"
  fi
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
  if printf '%s\n' "$POUT" | grep -q '^NOT RENDERED '; then
    echo "FAIL red plants: copy did not render"; FAIL=1
  else
    for pl in /var/cache/plant-a /etc/plant-b /opt/plant-c /srv/plant-d; do
      printf '%s\n' "$POUT" | grep -F "writes $pl," | grep -q '^FAIL '
      red_result "plant $pl" $?
    done
    PN="$(printf '%s\n' "$POUT" | read_n)"
    if [ "${PN:-0}" -ge 1 ] && ! printf '%s\n' "$POUT" | grep -qF '/shared/plant-e'; then
      echo "PASS red plant /shared/plant-e: caught"   # rendered, and a covered write stays silent
    else
      echo "FAIL red plant /shared/plant-e: not caught"; FAIL=1
    fi
    printf '%s\n' "$POUT" | grep -q '^FAIL .*uses a temp folder no mount covers (mktemp)'
    red_result "plant mktemp" $?
  fi
fi

# empty-render
cp -R "$CHART" "$TMP/empty"
for f in "$TMP"/empty/templates/*.yaml "$TMP"/empty/templates/*.tpl; do
  sed -i 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/g' "$f"
done
empty_render_result() {  # $1 = chart copy, $2 = label: the copy must render, with workloads and no read-only-root container
  local out n
  out="$(reader_on "$1" empty)"
  if printf '%s\n' "$out" | grep -q '^NOT RENDERED '; then
    echo "FAIL red $2: copy did not render"; return 1
  fi
  n="$(printf '%s\n' "$out" | read_n)"
  if [ "${n:-0}" -ge 1 ] && printf '%s\n' "$out" | grep -q 'renders no read-only-root container'; then
    echo "PASS red $2: caught"
  else
    echo "FAIL red $2: not caught"; return 1
  fi
}
r="$(empty_render_result "$TMP/empty" empty-render)" || FAIL=1
echo "$r"

# unrendered copy: a template line that will not parse; the empty-render logic must refuse it
cp -R "$CHART" "$TMP/unrendered"
printf '%s\n' '{{ if }}' >> "$TMP/unrendered/templates/_helpers.tpl"
r="$(empty_render_result "$TMP/unrendered" unrendered)"
if printf '%s\n' "$r" | grep -q 'copy did not render'; then
  echo "PASS red unrendered copy: refused"
else
  echo "FAIL red unrendered copy: not refused"; FAIL=1
fi

# forms: one Deployment each, built here with no helm
form_doc() {  # $1 = command, $2 = read-only root (true|false), $3 = mount path, $4 = mount readOnly,
              # $5 (optional) = the pod volume "v" as one flow-style line, e.g. "secret: {secretName: x}"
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
  if [ -n "${5:-}" ]; then
    printf '      volumes:\n        - name: v\n          %s\n' "$5"
  fi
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
  'amp-redirect|echo x &> /outside/amp-redirect'
  'amp-append|echo x &>> /outside/amp-append'
  'dup-redirect|echo x >& /outside/dup-redirect'
  'clobber|echo x >| /outside/clobber'
  'background|cp /shared/a /outside/background & mkdir /shared/b'
  'glued-semicolon|echo x 2>&1;mkdir /outside/glued-semicolon'
  'glued-and|echo x >/shared/a&&mkdir /outside/glued-and'
  'glued-or|echo x >/shared/a||mkdir /outside/glued-or'
  'glued-pipe|echo x 2>&1|tee /outside/glued-pipe'
  'glued-background|echo x >/shared/a&mkdir /outside/glued-background'
)
for f in "${FORMS[@]}"; do
  n="${f%%|*}"; cmd="${f#*|}"
  form_doc "$cmd" true /shared false | "$PY" -c "$READER" "form-$n" 2>&1 | grep -qF "writes /outside/$n, which no mount covers (read-only root)"
  red_result "form $n" $?
done
form_doc 'echo x > /ro/f' true /ro true | "$PY" -c "$READER" form-ro 2>&1 | grep -q '^FAIL .* writes /ro/f under read-only mount /ro$'
red_result "form read-only mount" $?
# a control passes only when the reader says it parsed the workload (READ n >= 1) and no write is reported:
# a document the reader cannot parse crashes before it prints READ, and so is never a pass
control_result() {  # $1 = label, $2 = READ case name, stdin = reader output (2>&1) for one workload
  local out n
  out="$(cat)"; n="$(printf '%s\n' "$out" | read_n)"
  if [ "${n:-0}" -lt 1 ]; then
    echo "FAIL red $1: reader printed no READ line"; FAIL=1
  elif printf '%s\n' "$out" | grep -q ' writes '; then
    echo "FAIL red $1: reported a write"; FAIL=1
  else
    echo "PASS red $1: caught"
  fi
}
# each control is fed by a process substitution, so the helper runs in the main shell and its FAIL=1 survives
control_result "form control" < <(form_doc 'echo x > /outside/x' false /shared false | "$PY" -c "$READER" form-control 2>&1)
control_result "form stderr-dup control" < <(form_doc 'echo x 2>&1 >&2' true /shared false | "$PY" -c "$READER" form-stderr-dup 2>&1)
# the helper must be able to fail the run: feed it a read workload that reports a write, and see FAIL set
SAVED_FAIL="$FAIL"; FAIL=0
control_result "control self-check" <<< $'READ x: 1 workload objects\nFAIL x: c writes /p, which no mount covers' >/dev/null
[ "$FAIL" = 1 ]; r=$?
FAIL="$SAVED_FAIL"
red_result "control self-check" "$r"
# and it must fail the run when the reader printed no READ line and reported no write
SAVED_FAIL="$FAIL"; FAIL=0
control_result "control self-check without a READ line" <<< $'FAIL x: render or checker error' >/dev/null
[ "$FAIL" = 1 ]; r=$?
FAIL="$SAVED_FAIL"
red_result "control self-check without a READ line" "$r"
# a malformed document passes only when the reader ran: non-zero exit, a YAML parse error, no READ line
malformed_result() {  # $1 = label, rest = the reader command
  local label="$1" out rc; shift
  out="$(printf 'kind: [unclosed\n' | "$@" 2>&1)"; rc=$?
  if [ "$rc" != 0 ] && printf '%s\n' "$out" | grep -qE 'yaml\.(scanner|parser)|ScannerError|ParserError' \
     && [ -z "$(printf '%s\n' "$out" | read_n)" ]; then
    echo "PASS red $label: refused"
  else
    echo "FAIL red $label: not refused"; FAIL=1
  fi
}
malformed_result "malformed form document" "$PY" -c "$READER" form-malformed
SAVED_FAIL="$FAIL"; FAIL=0
malformed_result "malformed stand-in" "$PY" -c 'pass' >/dev/null
[ "$FAIL" = 1 ]; r=$?
FAIL="$SAVED_FAIL"
red_result "malformed check needs the reader" "$r"

# volume types: a secret, configMap, projected or downwardAPI volume is read-only whatever the mount's flag says
for vf in 'secret|secret: {secretName: x}' 'configMap|configMap: {name: x}' \
          'projected|projected: {sources: [{configMap: {name: x}}]}' \
          'downwardAPI|downwardAPI: {items: [{path: n, fieldRef: {fieldPath: metadata.name}}]}'; do
  vn="${vf%%|*}"
  form_doc 'echo x > /cfg/f' true /cfg false "${vf#*|}" | "$PY" -c "$READER" "form-vol-$vn" 2>&1 | grep -qF 'writes /cfg/f under read-only mount /cfg'
  red_result "form volume $vn" $?
done
for vf in 'claim|persistentVolumeClaim: {claimName: x, readOnly: true}' 'csi|csi: {driver: x.example.invalid, readOnly: true}'; do
  vn="${vf%%|*}"
  form_doc 'echo x > /cfg/f' true /cfg false "${vf#*|}" | "$PY" -c "$READER" "form-vol-$vn" 2>&1 | grep -qF 'writes /cfg/f under read-only mount /cfg'
  red_result "form volume $vn" $?
done
control_result "form volume emptyDir control" < <(form_doc 'echo x > /cfg/f' true /cfg false 'emptyDir: {}' | "$PY" -c "$READER" form-vol-emptyDir 2>&1)
control_result "form volume claim control" < <(form_doc 'echo x > /cfg/f' true /cfg false 'persistentVolumeClaim: {claimName: x}' | "$PY" -c "$READER" form-vol-claim-control 2>&1)

# normalised paths: a climb out of a writable mount is judged where it lands
form_doc 'echo x > /shared/../outside/climb' true /shared false | "$PY" -c "$READER" form-climb 2>&1 | grep -qE 'writes /outside/climb .*which no mount covers'
red_result "form climb" $?

# reasonless allow entry
validate_allow "/opt/x|" | grep -qF 'FAIL allow list: entry /opt/x carries no reason'
red_result "reasonless allow entry" $?
validate_allow "/opt/x|   " | grep -qF 'FAIL allow list: entry /opt/x carries no reason'
red_result "blank-reason allow entry" $?
validate_allow "/|image root" | grep -qF 'FAIL allow list: entry / would cover every path'
red_result "root allow entry" $?

if [ "$FAIL" = 0 ]; then echo "ALL PASS"; else echo "FAILED"; fi
exit "$FAIL"
