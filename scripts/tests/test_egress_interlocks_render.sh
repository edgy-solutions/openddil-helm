#!/usr/bin/env bash
# ===========================================================================
# test_egress_interlocks_render.sh -- offline render proof for
# egress.intake.interlocks (ADR-0052).
#
# The render is piped into an inline python filter and never written to disk
# (a render carries Secrets). Only stderr of a failed render is kept. Small
# values files (no secrets) are written to the temp dir.
#
# Cases:
#   A. defaults: no *-egress-interlocks ConfigMap; no container has the env.
#   B. intake enabled, interlocks empty: the intake renders with no ConfigMap,
#      env, mount, volume or checksum/interlocks annotation.
#   C. two variants (one with two rules, one with rules: []): the ConfigMap
#      has exactly <variant>.yaml for each, each parsing to {variant, rules}
#      as given; the intake has the env, the read-only mount, the volume and
#      the annotation.
#   D. same values as C: the intake is the only workload with the env, the
#      volume or the annotation.
#   E. the annotation differs between C and C with one rule changed.
#   F. refusals: each render exits non-zero with a message starting
#      egress.intake.interlocks and naming the variant.
#   G. intake DISABLED with a bad rule: the render succeeds (the rules are
#      not rendered, so they are not checked).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0

BASE="$TMP/base.yaml"
cat > "$BASE" <<'YEOF'
releasability:
  enabled: true
egress:
  intake:
    enabled: true
    config:
      - onward_topic: topic-x
YEOF

cat > "$TMP/c.yaml" <<'YEOF'
egress:
  intake:
    interlocks:
      variant-a:
        rules:
          - task_ref: task-x
            refuse_while: [emitting, launcher_raised]
          - task_ref: task-y
            refuse_while: [round_in_flight]
      variant-b:
        rules: []
YEOF

cat > "$TMP/c2.yaml" <<'YEOF'
egress:
  intake:
    interlocks:
      variant-a:
        rules:
          - task_ref: task-x
            refuse_while: [emitting, round_unresolved]
          - task_ref: task-y
            refuse_while: [round_in_flight]
      variant-b:
        rules: []
YEOF

# filter MODE: reads a render on stdin, prints facts, one per line.
filter() {
  "$PY" -c '
import sys, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
ENV = "OPENDDIL_EGRESS_INTERLOCKS_DIR"
ANN = "checksum/interlocks"
VOL = "egress-interlocks"
def workloads():
    for d in docs:
        k = d.get("kind")
        if k in ("Deployment", "StatefulSet", "Job", "DaemonSet"):
            yield d["metadata"]["name"], d["spec"]["template"]
        elif k == "CronJob":
            yield d["metadata"]["name"], d["spec"]["jobTemplate"]["spec"]["template"]
def intake():
    for n, t in workloads():
        if n.endswith("-egress-intake"):
            return t
cms = [d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-egress-interlocks")]
if mode == "cm":
    for d in cms:
        for k in sorted(d["data"]):
            print(k, yaml.safe_load(d["data"][k]) and __import__("json").dumps(yaml.safe_load(d["data"][k]), sort_keys=True))
elif mode == "cmcount":
    print(len(cms))
elif mode == "hasintake":
    print(intake() is not None)
elif mode == "intake":
    t = intake()
    spec = t["spec"]
    c = [c for c in spec["containers"] if c["name"] == "intake"][0]
    env = [e["value"] for e in c.get("env", []) if e["name"] == ENV]
    mounts = [(m["mountPath"], m.get("readOnly", False)) for m in c.get("volumeMounts", []) if m["name"] == VOL]
    vols = [v["configMap"]["name"] for v in spec.get("volumes", []) if v["name"] == VOL and "configMap" in v]
    ann = (t["metadata"].get("annotations") or {}).get(ANN)
    print("env", env)
    print("mount", mounts)
    print("volume", vols)
    print("annotation", "yes" if ann else "no")
elif mode == "ann":
    print((intake()["metadata"].get("annotations") or {}).get(ANN))
elif mode == "who":
    for n, t in workloads():
        spec = t["spec"]
        hit = any(e["name"] == ENV for c in spec.get("containers", []) + spec.get("initContainers", []) for e in c.get("env", []))
        hit = hit or any(v["name"] == VOL for v in spec.get("volumes", []))
        hit = hit or ANN in ((t.get("metadata") or {}).get("annotations") or {})
        if hit:
            print(n)
elif mode == "anyenv":
    for n, t in workloads():
        for c in t["spec"].get("containers", []):
            if any(e["name"] == ENV for e in c.get("env", [])):
                print(n)
' "$@" | tr -d '\r'
}

# run ERRFILE MODE -- helm args   (render failure -> non-zero, stderr in ERRFILE)
run() {
  local err="$1" mode="$2"; shift 2; shift
  helm template t "$CHART" "$@" 2> "$err" | filter "$mode"
  return "${PIPESTATUS[0]}"
}

check() {  # $1 = case, $2 = got, $3 = want
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1:"; echo "  got:  $(echo "$2" | tr '\n' ' ')"; echo "  want: $(echo "$3" | tr '\n' ' ')"; FAIL=1; fi
}

MP=/etc/openddil/egress-interlocks

# A
got="$(run "$TMP/a.err" cmcount --)" || { echo "FAIL A: render failed"; cat "$TMP/a.err"; exit 1; }
check "A defaults: no interlocks ConfigMap" "$got" "0"
got="$(run "$TMP/a.err" anyenv --)"
check "A defaults: no container has the env" "$got" ""

# B
got="$(run "$TMP/b.err" hasintake -- -f "$BASE")" || { echo "FAIL B: render failed"; cat "$TMP/b.err"; exit 1; }
check "B intake renders" "$got" "True"
got="$(run "$TMP/b.err" cmcount -- -f "$BASE")"
check "B interlocks empty: no ConfigMap" "$got" "0"
got="$(run "$TMP/b.err" intake -- -f "$BASE")"
check "B interlocks empty: no env, mount, volume or annotation" "$got" "env []
mount []
volume []
annotation no"

# C
got="$(run "$TMP/c.err" cm -- -f "$BASE" -f "$TMP/c.yaml")" || { echo "FAIL C: render failed"; cat "$TMP/c.err"; exit 1; }
want='variant-a.yaml {"rules": [{"refuse_while": ["emitting", "launcher_raised"], "task_ref": "task-x"}, {"refuse_while": ["round_in_flight"], "task_ref": "task-y"}], "variant": "variant-a"}
variant-b.yaml {"rules": [], "variant": "variant-b"}'
check "C ConfigMap has exactly the two variant files, values as given" "$got" "$want"
got="$(run "$TMP/c.err" intake -- -f "$BASE" -f "$TMP/c.yaml")"
check "C intake has env, read-only mount, volume and annotation" "$got" "env ['$MP']
mount [('$MP', True)]
volume ['t-egress-interlocks']
annotation yes"

# D
got="$(run "$TMP/d.err" who -- -f "$BASE" -f "$TMP/c.yaml")"
check "D only the intake carries the env, volume or annotation" "$got" "t-egress-intake"

# E
ann1="$(run "$TMP/e.err" ann -- -f "$BASE" -f "$TMP/c.yaml")"
ann2="$(run "$TMP/e.err" ann -- -f "$BASE" -f "$TMP/c2.yaml")"
if [ -n "$ann1" ] && [ "$ann1" != "None" ] && [ "$ann1" != "$ann2" ]; then echo "PASS E annotation changes with a rule"; else echo "FAIL E: annotation '$ann1' vs '$ann2'"; FAIL=1; fi

# F
refuse() {  # $1 = label, $2 = values text, $3 = variant named, $4 = extra text the message must hold
  printf '%s\n' "$2" > "$TMP/f.yaml"
  if run "$TMP/f.err" cmcount -- -f "$BASE" -f "$TMP/f.yaml" >/dev/null; then
    echo "FAIL F $1: the render succeeded"; FAIL=1
  elif grep -F 'egress.intake.interlocks' "$TMP/f.err" | grep -qF "$3" && { [ -z "$4" ] || grep -qF "$4" "$TMP/f.err"; }; then
    echo "PASS F $1: refused, names the variant"
  else echo "FAIL F $1: refused without the expected message:"; grep -i 'error' "$TMP/f.err" | head -3; FAIL=1; fi
}
refuse "unknown state" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: task-x, refuse_while: [emitting, bogus_state]}]}}}}' variant-a bogus_state
refuse "repeated name" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: task-x, refuse_while: [emitting, emitting]}]}}}}' variant-a emitting
refuse "empty refuse_while" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: task-x, refuse_while: []}]}}}}' variant-a ""
refuse "missing refuse_while" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: task-x}]}}}}' variant-a ""
refuse "empty task_ref" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: "", refuse_while: [emitting]}]}}}}' variant-a ""
refuse "rules missing" 'egress: {intake: {interlocks: {variant-a: {}}}}' variant-a ""
refuse "variant value a string" 'egress: {intake: {interlocks: {variant-a: oops}}}' variant-a ""
refuse "unexpected key on a variant" 'egress: {intake: {interlocks: {variant-a: {rules: [], rule: []}}}}' variant-a "unexpected key"
refuse "unexpected key on a rule" 'egress: {intake: {interlocks: {variant-a: {rules: [{task_ref: task-x, refuse_while: [emitting], refuse_whlie: [round_in_flight]}]}}}}' variant-a refuse_whlie
refuse "variant key with a space" 'egress: {intake: {interlocks: {"variant a": {rules: []}}}}' "variant a" ""
refuse "variant key with a slash" 'egress: {intake: {interlocks: {"variant/a": {rules: []}}}}' "variant/a" ""

# G: the rest of the egress renders, the intake is off, and a bad rule is given.
cat > "$TMP/g.yaml" <<'YEOF'
releasability:
  enabled: true
egress:
  intake:
    enabled: false
    interlocks:
      variant-a:
        rules:
          - task_ref: task-x
            refuse_while: [bogus_state]
YEOF
if out="$(run "$TMP/g.err" cmcount -- -f "$TMP/g.yaml")"; then
  if [ "$out" = "0" ]; then echo "PASS G intake disabled: a bad rule is not checked and no ConfigMap renders"
  else echo "FAIL G: intake disabled yet $out interlocks ConfigMap(s) rendered"; FAIL=1; fi
else echo "FAIL G: the render failed"; head -3 "$TMP/g.err"; FAIL=1; fi

exit "$FAIL"
