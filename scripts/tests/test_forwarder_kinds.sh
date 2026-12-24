#!/usr/bin/env bash
# ===========================================================================
# test_forwarder_kinds.sh -- offline render proof that the egress forwarder
# loads the kind declarations the way the gate and the assembler do, and that
# all three take them only when egress.kinds is set.
#
# forwarder.py stamps the ledger's episode columns from the kinds'
# x-openddil declarations, read from OPENDDIL_EGRESS_KINDS_DIR. Without the
# env and mount the fallback is silent and every stamp is NULL.
#
# The base is built from the chart under test: a copy with the blocks on
# `.Values.egress.kinds` taken out of three Deployments in
# templates/egress.yaml: the gate, the assembler and the forwarder. Each is
# read from its name line to the next top-level section, and each name line
# must occur once. Within that window the template actions are read as a
# tree, and every `if` whose condition names `.Values.egress.kinds` is one of:
#   - a kinds block: its condition is `.Values.egress.kinds` alone, it
#     holds no other action (`if`, `else`, `range`, `with`) and it ends on a
#     line holding only `{{- end }}`. It is taken out whole. A block whose
#     condition joins the path with another key would take that key's
#     effect out too, and no case sets another key, so it fails instead.
#   - a wrapper: it holds other actions, has no `else`, and its condition is
#     an `or` of `.Values` paths, one of them `.Values.egress.kinds`. It
#     stays, with that path taken out of its condition, and the kinds blocks
#     inside it are taken out.
# Anything else fails the test before any render, naming the Deployment, the
# line in templates/egress.yaml and what it found there. Each Deployment has
# an exact count of both (WANT below), and a count that differs fails the
# test, so it never compares the chart with itself.
#
# There is no defaults case. The default render leaves the whole egress file
# off (releasability.enabled), and with a Deployment off its cut lies inside
# that Deployment's own gate, so neither render could differ from the base's.
#
# Cases:
#   B. egress.kinds set, the assembler and forwarder enabled: each of the
#      three Deployments has the env, a mount at that path, a volume naming
#      <release>-egress-kinds and the checksum/kinds annotation, and that
#      ConfigMap is in the render.
#   C. same values as B: the three are the only Deployments whose rendered
#      spec differs from the base's: the blocks reach them and nothing else.
#      A change outside the blocks is in the base too, so C does not see it.
#   D. the assembler and forwarder enabled, egress.kinds unset: each of the
#      three Deployments renders as the base's does, and so does every other
#      document, so every block is gated on egress.kinds. One line each.
# The intake is off in every case (egress.intake.enabled defaults to false),
# so its kinds blocks are neither cut nor compared.
# Renders are held in memory and never written to disk. One temporary folder
# (mktemp -d) holds a copy of the chart, the cut templates/egress.yaml in that
# copy, and the values files b.yaml and d.yaml. It is removed on exit, and on
# INT (exit 130) or TERM (exit 143). A signal sent to this shell alone takes
# effect when the running step ends, so the folder is never removed under it.
# Exit 2 = SKIP (no helm / python+PyYAML).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$TMP/b.yaml" <<'YEOF'
releasability:
  enabled: true
egress:
  kinds:
    FaultReport:
      $schema: "https://json-schema.org/draft/2020-12/schema"
      type: object
      properties:
        asset_id: {type: string}
  assembler:
    enabled: true
  forwarder:
    enabled: true
    config:
      - name: fault-out
        source_topic: egress-sink-faults
        destination: https://sink.example.invalid/ingest
YEOF

cat > "$TMP/d.yaml" <<'YEOF'
releasability:
  enabled: true
egress:
  assembler:
    enabled: true
  forwarder:
    enabled: true
    config:
      - name: fault-out
        source_topic: egress-sink-faults
        destination: https://sink.example.invalid/ingest
YEOF

"$PY" - "$CHART" "$TMP" "$TMP/b.yaml" "$TMP/d.yaml" <<'PYEOF'
import os, re, shutil, subprocess, sys, yaml
chart, tmp, bvals, dvals = sys.argv[1:5]
MOUNT, CMNAME = "/etc/openddil/egress-kinds", "t-egress-kinds"
KINDS = ".Values.egress.kinds"

# Deployment: (rendered name, container, name line, the next top-level
# section, kinds blocks wanted, wrappers wanted).
WANT = [
    ("gate", "t-egress-gate-c2", "gate",
     "  name: {{ .Release.Name }}-egress-gate-c2\n", "{{- if .Values.egress.routes }}\n", 4, 2),
    ("assembler", "t-egress-assembler", "assembler",
     "  name: {{ .Release.Name }}-egress-assembler\n", "{{- if .Values.picture.enabled }}\n", 4, 0),
    ("forwarder", "t-egress-forwarder", "forwarder",
     "  name: {{ .Release.Name }}-egress-forwarder\n", "{{- if .Values.egress.stubSink.enabled }}", 4, 0),
]

base = os.path.join(tmp, "base")
shutil.copytree(chart, base)
egress = os.path.join(base, "templates", "egress.yaml")
text = open(egress, encoding="utf-8").read()

action = re.compile(r"\{\{-? *(if|else|range|with|end)\b([^}]*?) *-?\}\}")
plain_end = re.compile(r" *\{\{- end \}\}\n")
names_kinds = re.compile(r"\.Values\.egress\.kinds(?![\w.])")
or_paths = re.compile(r"or((?: +\.Values(?:\.\w+)+)+)")
def line_of(pos):
    return text.count("\n", 0, pos) + 1
def whole_line(pos):
    bol = text.rfind("\n", 0, pos) + 1
    eol = text.find("\n", pos)
    return bol, (len(text) if eol < 0 else eol + 1)

def tree(start, stop):
    """The template actions between start and stop as a tree. An `end` or
    `else` with nothing open belongs to a block around the window."""
    roots, stack, unclosed = [], [], []
    for a in action.finditer(text, start, stop):
        word = a.group(1)
        if word in ("if", "range", "with"):
            node = {"word": word, "cond": a.group(2).strip(), "open": a, "kids": [], "elses": [], "end": None}
            (stack[-1]["kids"] if stack else roots).append(node)
            stack.append(node)
        elif word == "else":
            if stack:
                stack[-1]["elses"].append(a)
        elif stack:
            stack.pop()["end"] = a
    unclosed.extend(stack)
    return roots, unclosed

edits, bad = [], []
for dep, _, _, name_line, next_section, want_blocks, want_wrappers in WANT:
    if text.count(name_line) != 1:
        bad.append("%s: its name line `%s` occurs %d times in templates/egress.yaml, want 1"
                   % (dep, name_line.strip(), text.count(name_line)))
        continue
    start = text.find(name_line)
    stop = text.find("\n" + next_section, start)
    if stop < 0:
        bad.append("%s: no `%s` after its name line in templates/egress.yaml" % (dep, next_section.strip()))
        continue
    roots, unclosed = tree(start, stop + 1)
    named = len(bad)
    for n in unclosed:
        if names_kinds.search(n["cond"]):
            bad.append("%s: the kinds block at templates/egress.yaml:%d has no end before the next section"
                       % (dep, line_of(n["open"].start())))
    blocks = wrappers = 0
    def walk(nodes):
        global blocks, wrappers
        for n in nodes:
            if n["end"] is None:
                continue
            if n["word"] != "if" or not names_kinds.search(n["cond"]):
                walk(n["kids"])
                continue
            at = line_of(n["open"].start())
            inner = sorted([k["open"] for k in n["kids"]] + n["elses"], key=lambda a: a.start())
            obol, oeol = whole_line(n["open"].start())
            if text[obol:oeol].strip() != n["open"].group(0):
                bad.append("%s: the kinds block at templates/egress.yaml:%d shares its line with other text, and this test cuts only whole lines" % (dep, at))
                continue
            if not inner:
                if n["cond"] != KINDS:
                    bad.append("%s: the kinds block at templates/egress.yaml:%d has the condition `%s`, and this test cuts only a block whose condition is %s alone"
                               % (dep, at, n["cond"], KINDS))
                    continue
                ebol, eeol = whole_line(n["end"].start())
                if not plain_end.fullmatch(text[ebol:eeol]):
                    bad.append("%s: the kinds block at templates/egress.yaml:%d ends at :%d with `%s`, and this test cuts only a block ending on a line holding `{{- end }}`"
                               % (dep, at, line_of(n["end"].start()), text[ebol:eeol].strip()))
                    continue
                edits.append((obol, eeol, ""))
                blocks += 1
                continue
            m = or_paths.fullmatch(n["cond"])
            paths = m.group(1).split() if m else []
            rest = [p for p in paths if p != KINDS]
            if n["cond"] == KINDS:
                bad.append("%s: the kinds block at templates/egress.yaml:%d holds `%s` at :%d, and this test cuts only a block with no other action inside"
                           % (dep, at, inner[0].group(1), line_of(inner[0].start())))
                continue
            if not m or not rest or len(rest) != len(paths) - 1:
                bad.append("%s: the wrapper at templates/egress.yaml:%d has the condition `%s`, and this test keeps only a wrapper whose condition is an `or` of .Values paths, one of them %s once"
                           % (dep, at, n["cond"], KINDS))
                continue
            if n["elses"]:
                bad.append("%s: the wrapper at templates/egress.yaml:%d holds `else` at :%d, and this test keeps only a wrapper with no `else`"
                           % (dep, at, line_of(n["elses"][0].start())))
                continue
            cond = ("or " + " ".join(rest)) if len(rest) > 1 else rest[0]
            o = n["open"]
            edits.append((o.start(), o.end(), o.group(0).replace(n["cond"], cond, 1)))
            wrappers += 1
            walk(n["kids"])
    walk(roots)
    if len(bad) > named:
        continue  # a named failure here; its count would only repeat it
    if blocks != want_blocks:
        bad.append("%s: %d kinds blocks, want %d" % (dep, blocks, want_blocks))
    if wrappers != want_wrappers:
        bad.append("%s: %d wrappers, want %d" % (dep, wrappers, want_wrappers))
if bad:
    for b in bad:
        print("FAIL base: " + b)
    sys.exit(1)
for a, b, new_text in sorted(edits, reverse=True):
    text = text[:a] + new_text + text[b:]
open(egress, "w", encoding="utf-8").write(text)

def render(c, *args):
    p = subprocess.run(["helm", "template", "t", c] + list(args),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if p.returncode != 0:
        print("FAIL render: %s" % (p.stderr.strip().splitlines() or ["(no message)"])[-1])
        sys.exit(1)
    return p.stdout

def load(t):
    return [d for d in yaml.safe_load_all(t) if d]

fail = 0

b_base, new = load(render(base, "-f", bvals)), load(render(chart, "-f", bvals))

for dep, name, container, *_ in WANT:
    d = next((d for d in new if d["kind"] == "Deployment" and d["metadata"]["name"] == name), None)
    missing = []
    if d is None:
        missing.append("the Deployment %s" % name)
    else:
        pod = d["spec"]["template"]
        spec = pod["spec"]
        c = next((c for c in spec["containers"] if c["name"] == container), None)
        if c is None:
            missing.append("container %s" % container)
            c = {}
        env = {e["name"]: e.get("value") for e in c.get("env") or []}
        if env.get("OPENDDIL_EGRESS_KINDS_DIR") != MOUNT:
            missing.append("env OPENDDIL_EGRESS_KINDS_DIR=%s" % MOUNT)
        if not any(m["mountPath"] == MOUNT and m["name"] == "egress-kinds" and m.get("readOnly")
                   for m in c.get("volumeMounts") or []):
            missing.append("readOnly volumeMount egress-kinds at %s" % MOUNT)
        if not any(v["name"] == "egress-kinds" and (v.get("configMap") or {}).get("name") == CMNAME
                   for v in spec.get("volumes") or []):
            missing.append("volume egress-kinds from configMap %s" % CMNAME)
        if "checksum/kinds" not in (pod["metadata"].get("annotations") or {}):
            missing.append("annotation checksum/kinds")
    if missing:
        print("FAIL B %s: missing: %s" % (dep, "; ".join(missing))); fail = 1
    else:
        print("PASS B %s: env, mount, volume %s, checksum/kinds" % (dep, CMNAME))
if any(d["kind"] == "ConfigMap" and d["metadata"]["name"] == CMNAME for d in new):
    print("PASS B ConfigMap %s in the render" % CMNAME)
else:
    print("FAIL B ConfigMap %s not in the render" % CMNAME); fail = 1

def deps(docs):
    return {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "Deployment"}
bd, nd = deps(b_base), deps(new)
changed = sorted(n for n in set(bd) | set(nd) if bd.get(n) != nd.get(n))
want = sorted(w[1] for w in WANT)
if changed == want:
    print("PASS C scope: only %s changed against the base (%d Deployments compared)" % (", ".join(want), len(nd)))
else:
    print("FAIL C scope: changed Deployments = %s, want %s" % (changed, want)); fail = 1

# D: kinds unset. Each document's rendered text, keyed by kind and name.
def docs_by_key(t):
    out = {}
    for raw in re.split(r"(?m)^---\n", t):
        d = yaml.safe_load(raw)
        if d:
            out.setdefault((d["kind"], d["metadata"]["name"]), []).append(raw)
    return out
db, dn = docs_by_key(render(base, "-f", dvals)), docs_by_key(render(chart, "-f", dvals))
for dep, name, *_ in WANT:
    k = ("Deployment", name)
    if k not in dn:
        print("FAIL D %s, kinds unset: the Deployment %s is not in the render" % (dep, name)); fail = 1
    elif db.get(k) == dn[k]:
        print("PASS D %s, kinds unset: renders as the base's" % dep)
    else:
        print("FAIL D %s, kinds unset: differs from the base's" % dep); fail = 1
dkeys = {("Deployment", w[1]) for w in WANT}
others = sorted("%s/%s" % k for k in (set(db) | set(dn)) - dkeys if db.get(k) != dn.get(k))
if others:
    print("FAIL D others, kinds unset: differ from the base's: %s" % ", ".join(others)); fail = 1
else:
    print("PASS D others, kinds unset: %d other documents render as the base's" % len(set(dn) - dkeys))
sys.exit(fail)
PYEOF
exit $?
