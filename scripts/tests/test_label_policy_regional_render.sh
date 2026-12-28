#!/usr/bin/env bash
# ===========================================================================
# test_label_policy_regional_render.sh -- offline render proof for
# labelPolicy.regionalAggregator.
#
# Renders are piped into an inline python filter and never written to disk (a
# render carries Secrets). Secret objects are skipped in every comparison, and
# a failure prints object kinds and names only, never data.
#
# Cases:
#   1. default render: no faust-regional Deployment carries the env var, a
#      /labels mount or a label-policy volume; at least one is present.
#   2. policy set on, switch off: still none on any faust-regional.
#      2n. policy set on, switch null: the same as off.
#   3. switch on with the set: every faust-regional Deployment has the env var,
#      the read-only /labels mount and the volume of the rendered ConfigMap.
#   4. switch on: every object other than the faust-regional Deployments is
#      identical to the render with the switch off.
#   5. refusals: no index; the string "yes"; the string "true", by
#      --set-string and quoted in a values file; the key filter off at a tier
#      that serves region reads: hq (unset, or off by its own override), and a
#      tier node with children.
#   5p. the key filter off only at a leaf tier node: renders.
#   6. a failed or empty render fails each case with a short reason.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

FAIL=0
ERRF="$(mktemp)"; trap 'rm -f "$ERRF"' EXIT

SET_ON='labelPolicy:
  policySet:
    index: index.json
    files:
      index.json: "{}"
      nation.yaml: "a: 1"
  keyFilter: true'
SW_ON="$SET_ON
  regionalAggregator: true"
SW_NULL="$SET_ON
  regionalAggregator: null"
SW_QUOTED="$SET_ON
  regionalAggregator: \"true\""

# helm_render VALUES-DOC [helm args] -> render on stdout; the error tail goes to $ERRF.
# Prints nothing and returns helm's exit code when the render failed.
helm_render() {
  local vals="$1"; shift
  if [ -n "$vals" ]; then helm template t "$CHART" "$@" -f - <<<"$vals" 2>"$ERRF"
  else helm template t "$CHART" "$@" 2>"$ERRF"; fi
}

# The filter reads a render on stdin and prints one JSON summary: the faust-regional
# Deployments (env value, mount, volume) and a hash of the canonical JSON per other non-Secret object.
SUMM='
import sys, json, yaml, hashlib
out = {"regional": {}, "others": {}, "cms": []}
for d in yaml.safe_load_all(sys.stdin):
    if not d or d.get("kind") == "Secret":
        continue
    name = d.get("metadata", {}).get("name", "")
    obj = "%s/%s" % (d.get("kind"), name)
    if d.get("kind") == "ConfigMap" and "-label-policy-" in name:
        out["cms"].append(name)
    if d.get("kind") == "Deployment" and "-faust-regional-" in name:
        sp = d["spec"]["template"]["spec"]
        ctrs = [c for c in sp["containers"] if c["name"] == "faust-regional"]
        c = ctrs[0] if ctrs else {}
        env = [e.get("value") for e in c.get("env", []) if e["name"] == "OPENDDIL_LABEL_POLICY_SET"]
        mounts = [m for m in c.get("volumeMounts", []) if m.get("mountPath") == "/labels"]
        vols = [v for v in sp.get("volumes", []) if v["name"] == "label-policy"]
        out["regional"][obj] = {"env": env, "mounts": mounts, "vols": vols,
                                "anyVolMount": [m for m in c.get("volumeMounts", []) if m.get("name") == "label-policy"]}
    else:
        out["others"][obj] = hashlib.sha256(json.dumps(d, sort_keys=True).encode()).hexdigest()
print(json.dumps(out))
'

JUDGE='
import sys, os, json
case = sys.argv[1]
s1 = json.loads(os.environ["S1"]); s2 = json.loads(os.environ["S2"]) if os.environ.get("S2") else None
res = []
def ok(label, cond, detail=""):
    res.append("%s %s%s" % ("PASS" if cond else "FAIL", label, "" if cond else (": " + detail)))
reg = s1["regional"]
ok(case + " a faust-regional Deployment is present", len(reg) > 0, "none rendered")
if case in ("1", "2", "2n"):
    bad = sorted(o for o, r in reg.items() if r["env"] or r["mounts"] or r["vols"] or r["anyVolMount"])
    ok("%s no faust-regional carries the env, the mount or the volume" % case, not bad, ", ".join(bad))
elif case == "3":
    ok("3 the render has one label-policy ConfigMap", len(s1["cms"]) == 1, "found %d" % len(s1["cms"]))
    cm = s1["cms"][0] if len(s1["cms"]) == 1 else None
    ok("3 at least two regions", len(reg) >= 2, "found %d" % len(reg))
    bad = sorted(o for o, r in reg.items() if r["env"] != ["/labels/index.json"])
    ok("3 every faust-regional has OPENDDIL_LABEL_POLICY_SET=/labels/index.json", not bad, ", ".join(bad))
    bad = sorted(o for o, r in reg.items() if not (len(r["mounts"]) == 1 and r["mounts"][0].get("name") == "label-policy" and r["mounts"][0].get("readOnly") is True))
    ok("3 every faust-regional has the read-only /labels mount", not bad, ", ".join(bad))
    bad = sorted(o for o, r in reg.items() if not (len(r["vols"]) == 1 and (r["vols"][0].get("configMap") or {}).get("name") == cm and cm))
    ok("3 every faust-regional volume names the rendered ConfigMap", not bad, ", ".join(bad))
elif case == "4":
    a, b = s1["others"], s2["others"]
    ok("4 there are other objects", len(a) > 0, "none")
    only = sorted(set(a) ^ set(b))
    diff = sorted(o for o in set(a) & set(b) if a[o] != b[o])
    ok("4 same set of other objects", not only, ", ".join(only))
    ok("4 other objects identical", not diff, ", ".join(diff))
print("\n".join(res))
'

# summarise CASE VALUES-DOC [helm args] : renders; on a failed or empty render prints FAIL and a short reason.
summarise() { # sets SUMMARY, returns 1 on a bad render
  local case="$1" vals="$2"; shift 2
  local r rc
  r="$(helm_render "$vals" "$@"; echo "rc=$?")"; rc="${r##*rc=}"; r="${r%rc=*}"; r="$(printf %s "$r" | tr -d '\r')"
  if [ "$rc" -ne 0 ] || [ -z "$r" ]; then
    echo "FAIL $case helm render failed or empty (exit $rc): $(tail -n 3 "$ERRF" | tr '\n' ' ' | cut -c1-300)"; FAIL=1; SUMMARY=""; return 1
  fi
  SUMMARY="$("$PY" -c "$SUMM" <<<"$r")"
  if [ -z "$SUMMARY" ]; then echo "FAIL $case summary produced nothing"; FAIL=1; return 1; fi
}
judge() { # $1 case ; env S1 S2
  local out; out="$("$PY" -c "$JUDGE" "$1" | tr -d '\r')"
  [ -n "$out" ] || out="FAIL $1 judge produced nothing"
  echo "$out"
  case "$out" in *FAIL*) FAIL=1 ;; esac
  return 0
}

# 1
summarise 1 "" && S1="$SUMMARY" judge 1
# 2
summarise 2 "$SET_ON" && S1="$SUMMARY" judge 2
# 2n
summarise 2n "$SW_NULL" && S1="$SUMMARY" judge 2n
# 3
summarise 3 "$SW_ON" && S1="$SUMMARY" judge 3
# 4
if summarise 4-on "$SW_ON"; then
  ON="$SUMMARY"
  if summarise 4-off "$SET_ON"; then S1="$ON" S2="$SUMMARY" judge 4; fi
fi

# 5 refusals
refuse() { # $1 label, $2 expected text, then helm args (values doc on stdin via $VALS)
  local label="$1" want="$2" rc; shift 2
  helm template t "$CHART" "$@" ${VALS:+-f -} <<<"${VALS:-}" >/dev/null 2>"$ERRF"; rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$want" "$ERRF"; then echo "PASS 5 $label"
  else echo "FAIL 5 $label: exit $rc, expected text '$want'; error tail: $(tail -n 2 "$ERRF" | tr '\n' ' ' | cut -c1-200)"; FAIL=1; fi
}
VALS='labelPolicy: {regionalAggregator: true}' refuse "switch on without an index" "labelPolicy.regionalAggregator needs the policy set"
VALS= refuse 'the string "yes" by --set-string' 'labelPolicy.regionalAggregator must be true or false, got the string "yes"' --set-string labelPolicy.regionalAggregator=yes
VALS="$SET_ON" refuse 'the string "true" by --set-string' 'labelPolicy.regionalAggregator must be true or false, got the string "true"' --set-string labelPolicy.regionalAggregator=true
VALS="$SW_QUOTED" refuse 'the string "true" quoted in a values file' 'labelPolicy.regionalAggregator must be true or false, got the string "true"'
SW_NO_FILTER="$(printf %s "$SW_ON" | grep -v '^  keyFilter: true$')"
VALS="$SW_NO_FILTER" refuse "key filter unset" 'labelPolicy.regionalAggregator needs the key filter at tier "hq", which serves region reads'
VALS="$SW_ON
  tiers: {hq: {keyFilter: false}}" refuse "key filter off at hq by its override" 'labelPolicy.regionalAggregator needs the key filter at tier "hq", which serves region reads'
VALS="$SW_ON
  tiers: {region-east: {keyFilter: false}}" refuse "key filter off at a tier node with children" 'labelPolicy.regionalAggregator needs the key filter at tier "region-east", which serves region reads' --set tierNode.enabled=true
# 5p: a leaf serves no region reads, so its key filter may be off
VALS="$SW_ON
  tiers: {edge-01: {keyFilter: false}}"
if summarise 5p "$VALS" --set tierNode.enabled=true; then echo "PASS 5p the key filter off only at a leaf tier node renders"; fi
# 5n: the same tier override with tier nodes off refers to no rendered tier node
VALS="$SW_ON
  tiers: {region-east: {keyFilter: false}}"
if summarise 5n "$VALS"; then echo "PASS 5n with tier nodes off a region override is not a reader"; fi

if [ "$FAIL" -ne 0 ]; then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: all PASS"
