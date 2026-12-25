#!/usr/bin/env bash
# ===========================================================================
# test_bundle_mounts_read_only.sh -- every container that only reads its copy
# of the runtime bundle mounts it read-only, init containers included.
#
# An init container copies files from the bundle image into the emptyDir
# volume `bundle-shared`. A container that only reads its copy, init or main,
# mounts it readOnly: true, so a fault in that container cannot change files
# other code trusts. The containers that write into the volume are on the
# allow list below, each with its reason.
#
# Cases (each render is piped straight into the checker; nothing rendered is
# written to disk -- the only files are the values sets, a marked copy of the
# chart's templates and the list of its mount sites, none of which is a render):
#   1. default values.
#   2. every component the defaults leave off: tiers, the hub read path
#      (topaz, pep, policy-sync), exercise control and its stub adapter, the
#      failure-episodes backfill Job, and the CM intakes (cmReports).
#   3. the hub read path without tiers, with the CM reports on: the only way
#      the hub's own declaration-intake and topaz-hq render (with tiers on,
#      every edge is tier-managed, so the hub intake has no edge to serve).
#   4. one tier with an identity replica (identity.replica, with its
#      publicOrigin, keycloak and OIDC on): the only way tier-identity.yaml
#      renders.
#   5. default values with sensorIngest.bundleMountsReadOnly=false: the
#      sensor-ingest containers' /proto and /ontology mounts are writable,
#      and nothing else changes.
#   6. the same for logisticsSim.bundleMountsReadOnly and the simulator.
#   7, 8. either value set to something that is not true or false: the render
#      is refused and the message names the value.
#   9. the hub's Keycloak with a deployment-layer users overlay: the only way
#      the merge-realm-users init container renders.
#
# For every Deployment, StatefulSet, DaemonSet, Job and CronJob, every
# bundle-shared mount of every init and main container must be readOnly: true
# unless it is on the allow list below. An allow-list entry names init or main
# and covers only that kind. The two values of cases 5 and 6 reach main
# containers only. Also failing: an allow-list entry that matches no
# mount in any case, and a case that renders no bundle-shared mount at all.
# The test also fails on a template that names bundle-shared and that no case
# renders; a template that gets its bundle mount only through an included
# helper (a .tpl file) is not on the required list.
#
# Mount sites. The cases render a copy of the chart in which every
# bundle-shared mount written in a template or helper file has a comment line
# before it, naming the file and line, the container and the mount path. A
# mount site is one such line. The test fails when:
#   - a line names the volume and cannot be read as a mount or as the volume;
#   - the marked copy's render, comments removed, differs from the chart's
#     (Secret documents are left out of this comparison: the chart generates
#     values in some, which differ from one render to the next);
#   - a workload's mounts and its site comments differ, in number, container
#     or path, so a mount the marking missed or misread is not passed over;
#   - a site comment renders in a kind of document this test does not read;
#   - a site renders in no case, unless UNREACHED names it with its reason
#     (an UNREACHED entry that names no such site fails too).
# An allow-list entry also names the file its mount is written in, and covers
# no mount written anywhere else: a container of the same name in another
# template is not on the list.
#
# Plants. The test then runs itself on two copies of the chart with one fault
# planted in each: a mount site that no case renders, and a writable mount by
# a container with an allow-listed name in another template. Each copy must
# fail with its own line, so a check that can no longer fail fails the test.
# Override the chart with CHART=<dir>.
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

cat > "$TMP/mark.py" <<'PYEOF'
# Mark every bundle-shared mount in a copy of the chart's templates.
# argv: source templates dir, destination templates dir. Prints one line per
# site, "<file>:<line> <container> <mountPath>". Exits 3, naming the line, if
# a line that names the volume cannot be read as a mount or as the volume.
# Lines in a "#" comment or a template comment are passed over.
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
COMMENT = re.compile(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", re.S)
bad, sites = [], []
files = sorted(os.path.relpath(os.path.join(d, n), src)
               for d, _, names in os.walk(src) for n in names)
for f in files:
    if not f.endswith((".yaml", ".yml", ".tpl")):
        continue
    text = open(os.path.join(src, f)).read()
    spans = [(m.start(), m.end()) for m in COMMENT.finditer(text)]
    lines = text.split("\n")
    out, pos = [], 0
    for i, line in enumerate(lines):
        start = pos; pos += len(line) + 1
        st = line.strip()
        if "bundle-shared" not in line or st.startswith("#") or any(a <= start < b for a, b in spans):
            out.append(line); continue
        ind = line[:len(line) - len(line.lstrip())]
        nxt = lines[i + 1].strip() if i + 1 < len(lines) else ""
        path = None
        if st == "- name: bundle-shared":
            if nxt.startswith("emptyDir:"):
                out.append(line); continue
            m = re.fullmatch(r"mountPath: (\S+)", nxt)
            path = m.group(1) if m else None
        else:
            m = re.fullmatch(r"- \{ name: bundle-shared, (.*) \}", st)
            if m and re.fullmatch(r"emptyDir: \{\}", m.group(1)):
                out.append(line); continue
            m = m and re.match(r"mountPath: ([^,\s]+)(,|$)", m.group(1))
            path = m.group(1) if m else None
        # The container: the nearest line above, indented less, that opens
        # a list item with a name.
        name = None
        for j in range(i - 1, -1, -1):
            u = lines[j]
            if u.strip() and len(u) - len(u.lstrip()) < len(ind):
                m = re.fullmatch(r"- name: (\S+)", u.strip())
                if m:
                    name = m.group(1); break
        site = "%s:%d" % (f, i + 1)
        if path is None or name is None or "{{" in path or "{{" in name:
            bad.append(site); out.append(line); continue
        sites.append("%s %s %s" % (site, name, path))
        out.append('%s{{- "\\n%s# bundle-mount: %s %s %s" }}' % (ind, ind, site, name, path))
        out.append(line)
    open(os.path.join(dst, f), "w").write("\n".join(out))
print("\n".join(sites))
if bad:
    sys.stderr.write("cannot read as a mount or as the volume: %s\n" % ", ".join(bad)); sys.exit(3)
PYEOF
MARKED="$TMP/marked"
mkdir -p "$MARKED"
cp -R "$CHART/." "$MARKED/"
if ! "$PY" "$TMP/mark.py" "$CHART/templates" "$MARKED/templates" > "$TMP/sites.txt" 2> "$TMP/mark.err"; then
  echo "FAIL marking: $(tail -n 2 "$TMP/mark.err")"; echo "FAILED"; exit 1
fi

# Values for case 2. Holds no secret and no render.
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
  usageMeters:
    enabled: true
cmReports:
  enabled: true
YAML

# Values for case 3. Holds no secret and no render.
cat > "$TMP/hub-read-path.yaml" <<'YAML'
releasability:
  enabled: true
cmReports:
  enabled: true
YAML

# Values for case 4. Holds no secret and no render.
cat > "$TMP/tier-identity.yaml" <<'YAML'
tierNode:
  enabled: true
edges:
  - id: edge-01
    region: region-east
    udpPort: 62040
    publicOrigin: http://edge-01.example.test
    identity:
      replica: true
releasability:
  enabled: true
  keycloak:
    enabled: true
  oidc:
    enabled: true
YAML

# Values for case 9. Holds no secret and no render: the one overlay user has
# an id and a name, and nothing else.
cat > "$TMP/users-overlay.yaml" <<'YAML'
releasability:
  enabled: true
  keycloak:
    enabled: true
  oidc:
    enabled: true
  deploymentLayer:
    realmUsersJson: '[{"id": "u-1", "username": "user-one"}]'
YAML

READER='
import sys, re, yaml
case = sys.argv[1]
# Cases 5 and 6 name one main container whose /proto and /ontology mounts
# must be writable: every such mount, and no other mount off the allow list.
OFF = sys.argv[2] if len(sys.argv) > 2 else None
OFF_PATHS = ("/proto", "/ontology")
off_seen = set()
# (init or main, file the mount is written in, container name pattern,
# mountPath, reason). A pattern must match the whole name, and an entry covers
# only the kind it names and only a mount written in the file it names.
ALLOW = [
    ("main", "releasability.yaml", r"policy-sync",       "/shared",       "writes policy data into the volume"),
    ("main", "tier-node.yaml",     r"policy-sync",       "/shared",       "writes policy data into the volume"),
    ("init", "_helpers.tpl",       r"bundle-loader",     "/shared",       "copies the bundle into the volume"),
    ("init", "releasability.yaml", r"policy-loader",     "/shared",       "writes policy data into the volume"),
    ("init", "tier-node.yaml",     r"policy-loader",     "/shared",       "writes policy data into the volume"),
    ("init", "releasability.yaml", r"merge-realm-users", "/bundle-realm", "replaces the staged realm copy with the merged one"),
]
MARK = re.compile(r"(?m)^\s*# bundle-mount: (\S+) (\S+) (\S+)$")
# Split the text into documents ourselves: safe_load_all drops the
# "# Source:" comment that says which template a document came from.
docs = []
cur, src = [], None
def flush():
    if "".join(cur).strip():
        d = yaml.safe_load("".join(cur))
        if d:
            docs.append((src, d, "".join(cur)))
for line in sys.stdin.read().splitlines(True):
    if line.rstrip("\r\n") == "---":
        flush(); cur, src = [], None
        continue
    m = re.match(r"# Source: (.*)", line)
    if m and src is None:
        src = m.group(1).strip()
    cur.append(line)
flush()
total = ro = bad = 0
for src, d, text in docs:
    kind = d.get("kind")
    spec = d.get("spec") or {}
    marks = MARK.findall(text)
    label = "%s/%s" % (kind, (d.get("metadata") or {}).get("name"))
    if kind in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        pod = spec["template"]["spec"]
    elif kind == "CronJob":
        pod = spec["jobTemplate"]["spec"]["template"]["spec"]
    else:
        if marks:
            bad += 1
            print("FAIL %s: a mount site renders in %s, a kind this test does not read: %s"
                  % (case, label, ", ".join(sorted(set(m[0] for m in marks)))))
        continue
    # Each mount of the workload against its site comments: the same
    # containers and paths, the same number of times.
    want = sorted((c["name"], m["mountPath"])
                  for key in ("initContainers", "containers") for c in pod.get(key) or []
                  for m in c.get("volumeMounts") or [] if m.get("name") == "bundle-shared")
    if want != sorted((n, mp) for _, n, mp in marks):
        bad += 1
        print("FAIL %s: %s has %d bundle-shared mount(s) and %d site comment(s), or they name different containers or paths"
              % (case, label, len(want), len(marks)))
    for site, _, _ in marks:
        print("SITE %s" % site)
    # The files each (container, path) of this workload is written in.
    written = {}
    for site, n, mp in marks:
        written.setdefault((n, mp), set()).add(site.rsplit(":", 1)[0])
    if any(v.get("name") == "bundle-shared" for v in pod.get("volumes") or []):
        print("SRC %s" % (src or "").split("/templates/", 1)[-1])
    for role, key in (("init", "initContainers"), ("main", "containers")):
        for c in pod.get(key) or []:
            for m in c.get("volumeMounts") or []:
                if m.get("name") != "bundle-shared":
                    continue
                total += 1
                if OFF and role == "main" and c["name"] == OFF and m["mountPath"] in OFF_PATHS:
                    if m.get("readOnly") is False:
                        off_seen.add(m["mountPath"])
                    else:
                        bad += 1
                        print("FAIL %s: %s/%s container %s still mounts bundle-shared at %s read-only"
                              % (case, kind, d["metadata"]["name"], c["name"], m["mountPath"]))
                    continue
                if m.get("readOnly") is True:
                    ro += 1
                    continue
                hit = [i for i, (r, tpl, pat, mp, _) in enumerate(ALLOW)
                       if r == role and re.fullmatch(pat, c["name"]) and mp == m["mountPath"]
                       and written.get((c["name"], mp)) == {tpl}]
                if hit:
                    for i in hit:
                        print("USED %d" % i)
                else:
                    bad += 1
                    print("FAIL %s: %s/%s %s container %s mounts bundle-shared at %s writable"
                          % (case, kind, d["metadata"]["name"], role, c["name"], m["mountPath"]))
if total == 0:
    print("FAIL %s: renders no bundle-shared mount" % case); bad += 1
if OFF:
    for p in OFF_PATHS:
        if p not in off_seen:
            print("FAIL %s: no container %s mounts bundle-shared at %s writable" % (case, OFF, p)); bad += 1
if bad == 0 and OFF:
    print("PASS %s: %s mounts %s writable; %d other bundle-shared mounts read-only, rest on the allow list"
          % (case, OFF, " and ".join(OFF_PATHS), ro))
elif bad == 0:
    print("PASS %s: %d bundle-shared mounts, %d read-only, rest on the allow list" % (case, total, ro))
print("ALLOWN %d" % len(ALLOW))
'

HASH='
import sys, re, hashlib
docs = re.split(r"(?m)^---[ \t]*$", sys.stdin.read())
keep = [re.sub(r"(?m)^[ \t]*# bundle-mount: .*\n", "", d) for d in docs
        if not re.search(r"(?m)^kind:[ \t]*Secret[ \t]*$", d)]
print("%d %s" % (len(keep), hashlib.sha256("\n---\n".join(keep).encode()).hexdigest()))
'
USED=""; ALLOWN=0; SEEN=""; SITES=""; OFF_NAME=""
run_case() {  # $1 = case name, rest = helm flags
  local name="$1"; shift
  local out plain marked
  out="$(helm template t "$MARKED" "$@" 2>"$TMP/err" | "$PY" -c "$READER" "$name" $OFF_NAME 2>"$TMP/pyerr")" || true
  if [ -s "$TMP/pyerr" ] || [ -z "$out" ]; then
    echo "FAIL $name: render or checker error"; tail -n 3 "$TMP/err" "$TMP/pyerr"; FAIL=1; return
  fi
  # The marked copy must render what the chart renders, comments apart.
  plain="$(helm template t "$CHART" "$@" 2>/dev/null | "$PY" -c "$HASH")"
  marked="$(helm template t "$MARKED" "$@" 2>/dev/null | "$PY" -c "$HASH")"
  if [ -z "$plain" ] || [ "${plain%% *}" -lt 2 ] || [ "$plain" != "$marked" ]; then
    echo "FAIL $name: the marked copy renders differently from the chart"; FAIL=1
  fi
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL) '
  printf '%s\n' "$out" | grep -q '^FAIL ' && FAIL=1
  USED="$USED
$(printf '%s\n' "$out" | sed -n 's/^USED //p')"
  SEEN="$SEEN
$(printf '%s\n' "$out" | sed -n 's/^SRC //p')"
  SITES="$SITES
$(printf '%s\n' "$out" | sed -n 's/^SITE //p')"
  ALLOWN="$(printf '%s\n' "$out" | sed -n 's/^ALLOWN //p')"
}

run_case "1 default"
run_case "2 all components on" -f "$TMP/all-on.yaml"
run_case "3 hub read path, no tiers" -f "$TMP/hub-read-path.yaml"
run_case "4 tier identity replica" -f "$TMP/tier-identity.yaml"
OFF_NAME="sensor-ingest"
run_case "5 sensor-ingest value off" --set sensorIngest.bundleMountsReadOnly=false
OFF_NAME="logistics-sim"
run_case "6 simulator value off" --set logisticsSim.bundleMountsReadOnly=false
OFF_NAME=""

run_refused() {  # $1 = case name, $2 = value path, rest = helm flags
  local name="$1" key="$2"; shift 2
  if helm template t "$CHART" "$@" >/dev/null 2>"$TMP/err"; then
    echo "FAIL $name: the render was not refused"; FAIL=1
  elif grep -qF "$key must be true or false" "$TMP/err"; then
    echo "PASS $name: the render is refused and names $key"
  else
    echo "FAIL $name: refused, but the message does not name $key"; tail -n 2 "$TMP/err"; FAIL=1
  fi
}
run_refused "7 sensor-ingest value not a boolean" sensorIngest.bundleMountsReadOnly --set-string sensorIngest.bundleMountsReadOnly=false
run_refused "8 simulator value not a boolean" logisticsSim.bundleMountsReadOnly --set logisticsSim.bundleMountsReadOnly=sometimes
run_case "9 hub Keycloak with a users overlay" -f "$TMP/users-overlay.yaml"

i=0
while [ "$i" -lt "${ALLOWN:-0}" ]; do
  if ! printf '%s\n' "$USED" | grep -qx "$i"; then
    echo "FAIL across cases: allow-list entry $i matched no mount in any case"; FAIL=1
  fi
  i=$((i + 1))
done
for f in "$CHART"/templates/*.yaml; do
  b="$(basename "$f")"
  case "$b" in _*) continue ;; esac
  grep -q 'bundle-shared' "$f" || continue
  printf '%s\n' "$SEEN" | grep -qxF "$b" || { echo "FAIL across cases: template $b mounts bundle-shared and no case renders it"; FAIL=1; }
done
[ "${ALLOWN:-0}" -gt 0 ] || { echo "FAIL across cases: allow list not read"; FAIL=1; }

TALLY='
import sys
# (file, container, mountPath, reason): a mount site that no case can render.
UNREACHED = [
]
sites = [l.split() for l in open(sys.argv[1]).read().splitlines() if l.strip()]
seen = set(sys.stdin.read().split())
bad, excused = 0, set()
for site, name, path in sites:
    if site in seen:
        continue
    f = site.rsplit(":", 1)[0]
    hit = [i for i, (uf, un, up, _) in enumerate(UNREACHED) if (uf, un, up) == (f, name, path)]
    if hit:
        excused.update(hit)
        print("NOTE across cases: mount site %s (container %s at %s) renders in no case: %s"
              % (site, name, path, UNREACHED[hit[0]][3]))
    else:
        bad += 1
        print("FAIL across cases: mount site no case renders: %s (container %s at %s)" % (site, name, path))
for i, (uf, un, up, _) in enumerate(UNREACHED):
    if i not in excused:
        bad += 1
        print("FAIL across cases: UNREACHED names %s container %s at %s, which is no unrendered mount site; remove it"
              % (uf, un, up))
if not sites:
    bad += 1
    print("FAIL across cases: no mount site found")
if not bad:
    print("PASS across cases: each of the %d mount sites renders in some case, %d by a listed exception"
          % (len(sites), len(excused)))
'
out="$(printf '%s\n' "$SITES" | "$PY" -c "$TALLY" "$TMP/sites.txt" 2>"$TMP/pyerr")" || true
if [ -s "$TMP/pyerr" ] || [ -z "$out" ]; then
  echo "FAIL across cases: the mount sites could not be tallied"; tail -n 3 "$TMP/pyerr"; FAIL=1
else
  printf '%s\n' "$out"
  printf '%s\n' "$out" | grep -q '^FAIL ' && FAIL=1
fi

# Plants: the test on two copies of the chart, one fault in each. Each copy
# must fail with its own line. BUNDLE_MOUNTS_NO_PLANTS stops a planted run
# from planting again.
plant() {  # $1 = label, $2 = line the run must print, stdin = text for regional.yaml
  local dir="$TMP/plant$((PLANTS += 1))"
  mkdir -p "$dir"
  cp -R "$CHART/." "$dir/"
  cat >> "$dir/templates/regional.yaml"
  if BUNDLE_MOUNTS_NO_PLANTS=1 CHART="$dir" bash "${BASH_SOURCE[0]}" > "$dir.log" 2>&1; then
    echo "FAIL plant ($1): the planted copy passed"; FAIL=1
  elif grep -qE -- "$2" "$dir.log"; then
    echo "PASS plant ($1): caught"
  else
    echo "FAIL plant ($1): failed, but without its line"; grep '^FAIL ' "$dir.log" | head -n 3; FAIL=1
  fi
}
PLANTS=0
if [ -z "${BUNDLE_MOUNTS_NO_PLANTS:-}" ]; then
  plant "a mount site no case renders" \
    '^FAIL across cases: mount site no case renders: regional\.yaml:[0-9]+ \(container planted at /proto\)$' <<'YAML'

{{- if .Values.plantedNeverSet }}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: planted
spec:
  template:
    spec:
      containers:
        - name: planted
          image: none
          volumeMounts:
            - name: bundle-shared
              mountPath: /proto
              readOnly: true
{{- end }}
YAML
  plant "an allow-listed name in another template" \
    '^FAIL 1 default: Deployment/planted main container policy-sync mounts bundle-shared at /shared writable$' <<'YAML'

---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: planted
spec:
  template:
    spec:
      containers:
        - name: policy-sync
          image: none
          volumeMounts:
            - name: bundle-shared
              mountPath: /shared
      volumes:
        - name: bundle-shared
          emptyDir: {}
YAML
fi

if [ "$FAIL" = 0 ]; then echo "ALL PASS"; else echo "FAILED"; fi
exit "$FAIL"
