#!/usr/bin/env bash
# ===========================================================================
# test_label_policy_render.sh -- offline render proof for the labelPolicy block.
#
# Renders are piped into an inline python filter and never written to disk (a
# render carries Secrets). Secret objects are skipped in every comparison, and
# a failure prints object kinds and names only, never data.
#
# Cases:
#   A. off (default render and BASE): no object carries any of the six variable
#      names or OPENDDIL_LABEL_POLICY_FILE, no /labels mount, no label-policy ConfigMap.
#   B. set on: the ConfigMap exists and is content-named; every PEP and every
#      edge ingest stamp has the set path as an inline value and a read-only
#      /labels mount of that ConfigMap; bridges and projectors have neither;
#      OPENDDIL_LABEL_KEY_FILTER is absent everywhere.
#   C. one file changed: the ConfigMap name changes and every mount follows it.
#   D. per-tier projector switches and the global PEP/projector switches.
#   E. one tier opts out of the set: no env, no mount there; the rest keep both.
#   F. refusals, each naming its problem.
#   G. the inventory switch and projectorAppend on for every tier at once,
#      tier nodes on: every projector carries both and no other container does.
#   H. the same with tier nodes off: the hub's and each edge's own projector
#      carry both and no other container does.
#   L. the inventory switch and projectorAppend on at the hub alone, through
#      labelPolicy.tiers.hq, with tier nodes on and off: the hub's projector(s)
#      carry both, no other container carries either, and the render passes.
#   I. labelPolicy set to null: renders, and matches the off render (case A).
#   J. labelPolicy.policySet set to null: renders, and matches the off render.
#   K. a tier turns the set on while the top-level policySet is null: renders
#      as "no set" (the same as a tier policySet: true with an empty index).
#   N. the bare words: yes and on in a values document are true and off is
#      false, read so before the chart sees them; by --set they are strings
#      and are refused; 0 is refused either way.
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
BASE=(--set tierNode.enabled=true --set releasability.enabled=true)

SUMM='
import sys, json, yaml
NAMES = ["OPENDDIL_LABEL_POLICY_SET", "OPENDDIL_LABEL_KEY_FILTER", "OPENDDIL_ARRIVALS_DIMS",
         "PROJECTOR_LABEL_APPEND", "PROJECTOR_LABEL_STICKY", "PROJECTOR_DECLARATION_DIMS",
         "PROJECTOR_INVENTORY_LABEL_FROM_RECORD"]
WATCH = NAMES + ["OPENDDIL_LABEL_POLICY_FILE"]
out = {"cms": {}, "ctrs": [], "bad": [], "mounts": []}
def spec_of(d):
    k = d.get("kind")
    if k in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
        return d["spec"]["template"]["spec"]
    if k == "CronJob":
        return d["spec"]["jobTemplate"]["spec"]["template"]["spec"]
for d in yaml.safe_load_all(sys.stdin):
    if not d or d.get("kind") == "Secret":
        continue
    name = d.get("metadata", {}).get("name", "")
    obj = "%s/%s" % (d.get("kind"), name)
    if d.get("kind") == "ConfigMap" and "-label-policy-" in name:
        out["cms"][name] = d.get("data")
    text = yaml.dump(d)
    if any(w in text for w in WATCH):
        out["bad"].append(obj)
    sp = spec_of(d)
    if not sp:
        continue
    vols = {v["name"]: (v.get("configMap") or {}).get("name") for v in sp.get("volumes", [])}
    for grp in ("containers", "initContainers"):
        for c in sp.get(grp, []):
            for m in c.get("volumeMounts", []):
                if m.get("mountPath") == "/labels":
                    out["mounts"].append(obj)
            if grp != "containers":
                continue
            argv = (c.get("command") or []) + (c.get("args") or [])
            mp = [m.get("mountPath") for m in c.get("volumeMounts", [])]
            if "/app/pep.py" in argv:
                kind = "pep"
            elif c["name"] == "projector":
                kind = "projector"
            elif "/connect.yaml" in mp:
                kind = "stamp" if "-redpanda-connect-" in name else "bridge"
            else:
                kind = "other"
            env = {}
            for e in c.get("env", []):
                if e["name"] in WATCH:
                    env[e["name"]] = e["value"] if isinstance(e.get("value"), str) else "<valueFrom>"
            lm = [m for m in c.get("volumeMounts", []) if m.get("mountPath") == "/labels"]
            out["ctrs"].append({"obj": obj, "name": name, "kind": kind, "env": env,
                                "ro": [bool(m.get("readOnly")) for m in lm],
                                "cm": [vols.get(m.get("name")) for m in lm]})
print(json.dumps(out))
'

JUDGE='
import sys, os, json, re
case = sys.argv[1]
s1 = json.loads(os.environ["S1"]) if os.environ.get("S1") else None
s2 = json.loads(os.environ["S2"]) if os.environ.get("S2") else None
TIERS = ["edge-01", "edge-02", "edge-03", "region-east", "region-west"]
SETP = "/labels/index.json"
res = []
def ok(label, cond, detail=""):
    res.append("%s %s%s" % ("PASS" if cond else "FAIL", label, "" if cond else (": " + detail)))
def owner(c):
    for t in TIERS:
        if c["name"].endswith("-" + t):
            return t
    return "hq"
def names(cs):
    return ", ".join(sorted(set(c["obj"] for c in cs))) or "none"
def of(s, kind):
    return [c for c in s["ctrs"] if c["kind"] == kind]
if case[0] in "AIJK":
    ok(case + " has pods", len(s1["ctrs"]) > 0, "no containers rendered")
    ok(case + " no variable name anywhere", not s1["bad"], names([{"obj": o} for o in s1["bad"]]))
    ok(case + " no /labels mount", not s1["mounts"], ", ".join(sorted(set(s1["mounts"]))))
    ok(case + " no label-policy ConfigMap", not s1["cms"], ", ".join(s1["cms"]))
elif case == "B":
    ok("B one content-named ConfigMap", len(s1["cms"]) == 1 and all(re.match(r"^t-label-policy-[0-9a-f]{10}$", n) for n in s1["cms"]), ", ".join(s1["cms"]) or "none")
    cmn = next(iter(s1["cms"]), None)
    ok("B ConfigMap data equals files", cmn is not None and s1["cms"][cmn] == {"index.json": "{}", "nation.yaml": "a: 1"}, "data differs")
    peps, stamps = of(s1, "pep"), of(s1, "stamp")
    ok("B PEPs found (hub and tiers)", len(peps) >= 2, "found %d" % len(peps))
    ok("B stamps found", len(stamps) >= 1, "found %d" % len(stamps))
    for c in peps + stamps:
        good = (c["env"].get("OPENDDIL_LABEL_POLICY_SET") == SETP and c["ro"] == [True] and c["cm"] == [cmn])
        ok("B %s" % c["obj"], good, "set env, read-only mount or ConfigMap name wrong")
    for c in of(s1, "bridge") + of(s1, "projector"):
        ok("B %s has neither" % c["obj"], "OPENDDIL_LABEL_POLICY_SET" not in c["env"] and not c["ro"], "carries set env or mount")
    ok("B no KEY_FILTER anywhere", not any("OPENDDIL_LABEL_KEY_FILTER" in c["env"] for c in s1["ctrs"]), names([c for c in s1["ctrs"] if "OPENDDIL_LABEL_KEY_FILTER" in c["env"]]))
    ok("B no POLICY_FILE anywhere", not any("OPENDDIL_LABEL_POLICY_FILE" in c["env"] for c in s1["ctrs"]), "present")
elif case == "C":
    n1, n2 = next(iter(s1["cms"]), None), next(iter(s2["cms"]), None)
    ok("C name changes with content", n1 is not None and n2 is not None and n1 != n2, "%s %s" % (n1, n2))
    for tag, s, n in (("render 1", s1, n1), ("render 2", s2, n2)):
        m = [c for c in s["ctrs"] if c["ro"]]
        ok("C %s: mounts exist" % tag, len(m) >= 3, "found %d" % len(m))
        bad = [c for c in m if c["cm"] != [n]]
        ok("C %s: every mount names the ConfigMap" % tag, not bad, names(bad))
elif case == "D":
    projs = of(s1, "projector")
    ok("D projectors found", len(projs) >= 2, "found %d" % len(projs))
    e1 = [c for c in projs if owner(c) == "edge-01"]
    ok("D edge-01 projector found", len(e1) >= 1, "none")
    for c in projs:
        want = owner(c) == "edge-01"
        got = (c["env"].get("PROJECTOR_LABEL_APPEND") == "1", c["env"].get("PROJECTOR_LABEL_STICKY") == "1")
        ok("D %s append/sticky" % c["obj"], got == (want, want), "got %s want %s" % (got, (want, want)))
        ok("D %s declaration dims" % c["obj"], c["env"].get("PROJECTOR_DECLARATION_DIMS") == "1", "missing")
        inv = c["env"].get("PROJECTOR_INVENTORY_LABEL_FROM_RECORD")
        ok("D %s inventory from record only at edge-01" % c["obj"], inv == ("1" if want else None), "got %s" % inv)
    peps = of(s1, "pep")
    ok("D PEPs found", len(peps) >= 2, "found %d" % len(peps))
    for c in peps:
        ok("D %s key filter and arrivals dims" % c["obj"], c["env"].get("OPENDDIL_LABEL_KEY_FILTER") == "true" and c["env"].get("OPENDDIL_ARRIVALS_DIMS") == "true", "missing")
    ok("D no PEP carries a projector switch", not any(k.startswith("PROJECTOR_") for c in peps for k in c["env"]), "present")
elif case in ("E", "M"):
    # E: a region opts out of the set. M: an edge opts out; an edge id is a tier
    # id, so the opt-out takes the set from the PEP of that edge and from its ingest
    # stamp together.
    tier = "region-west" if case == "E" else "edge-01"
    cmn = next(iter(s1["cms"]), None)
    rw = [c for c in of(s1, "pep") + of(s1, "stamp") if owner(c) == tier]
    ok("%s %s PEP found" % (case, tier), any(c["kind"] == "pep" for c in rw), "none")
    if case == "M":
        ok("M %s ingest stamp found" % tier, any(c["kind"] == "stamp" for c in rw), "none")
    for c in rw:
        ok("%s %s has no set and no mount" % (case, c["obj"]), "OPENDDIL_LABEL_POLICY_SET" not in c["env"] and not c["ro"] and not c["cm"], "carries set env or mount")
    others = [c for c in of(s1, "pep") + of(s1, "stamp") if owner(c) != tier]
    ok("%s others found" % case, len(others) >= 3, "found %d" % len(others))
    if case == "M":
        ok("M the ingest stamp of another edge found", any(c["kind"] == "stamp" for c in others), "none")
    for c in others:
        ok("%s %s keeps both" % (case, c["obj"]), c["env"].get("OPENDDIL_LABEL_POLICY_SET") == SETP and c["ro"] == [True] and c["cm"] == [cmn], "env or mount wrong")
elif case in ("G", "H"):
    V = "PROJECTOR_INVENTORY_LABEL_FROM_RECORD"
    projs = of(s1, "projector")
    least = 6 if case == "G" else 4
    ok("%s projectors found" % case, len(projs) >= least, "found %d, want at least %d" % (len(projs), least))
    for c in projs:
        ok("%s %s inventory from record" % (case, c["obj"]), c["env"].get(V) == "1", "got %s" % c["env"].get(V))
        ok("%s %s append" % (case, c["obj"]), c["env"].get("PROJECTOR_LABEL_APPEND") == "1", "missing")
    rest = [c for c in s1["ctrs"] if c["kind"] != "projector" and (V in c["env"] or "PROJECTOR_LABEL_APPEND" in c["env"])]
    ok("%s no other container carries either" % case, not rest, names(rest))
    ok("%s no other label variable" % case, not any(k not in (V, "PROJECTOR_LABEL_APPEND") and (k.startswith("PROJECTOR_LABEL_") or k.startswith("OPENDDIL_LABEL_") or k in ("PROJECTOR_DECLARATION_DIMS", "OPENDDIL_ARRIVALS_DIMS")) for c in s1["ctrs"] for k in c["env"]), "present")
elif case in ("L-on", "L-off"):
    V = "PROJECTOR_INVENTORY_LABEL_FROM_RECORD"
    projs = of(s1, "projector")
    hub = [c for c in projs if owner(c) == "hq"]
    ok("%s hub projector found" % case, len(hub) >= 1, "none")
    ok("%s other projectors found" % case, len([c for c in projs if owner(c) != "hq"]) >= 1, "none, the check would be empty")
    for c in hub:
        ok("%s %s inventory from record" % (case, c["obj"]), c["env"].get(V) == "1", "got %s" % c["env"].get(V))
        ok("%s %s append" % (case, c["obj"]), c["env"].get("PROJECTOR_LABEL_APPEND") == "1", "missing")
    rest = [c for c in s1["ctrs"] if owner(c) != "hq" or c["kind"] != "projector"]
    rest = [c for c in rest if V in c["env"] or "PROJECTOR_LABEL_APPEND" in c["env"]]
    ok("%s no other container carries either" % case, not rest, names(rest))
print("\n".join(res))
'

# render VALUES-DOC [helm args]  -- a values document on stdin when given
render() {
  local vals="$1"; shift
  if [ -n "$vals" ]; then
    helm template t "$CHART" "$@" -f - <<<"$vals" 2>/dev/null
  else
    helm template t "$CHART" "$@" 2>/dev/null
  fi
}
summ() { "$PY" -c "$SUMM" | tr -d '\r'; }
judge() { # $1 case ; env S1 S2
  local out; out="$("$PY" -c "$JUDGE" "$1" | tr -d '\r')"
  [ -n "$out" ] || out="FAIL $1 judge produced nothing"
  echo "$out"
  grep -q '^FAIL' <<<"$out" && FAIL=1
  return 0
}
note() { # $1 label, $2 cond-rc
  if [ "$2" -eq 0 ]; then echo "PASS $1"; else echo "FAIL $1"; FAIL=1; fi
}

SET_ON='labelPolicy:
  policySet:
    index: index.json
    files:
      index.json: "{}"
      nation.yaml: "a: 1"'
SET_CHANGED='labelPolicy:
  policySet:
    index: index.json
    files:
      index.json: "{}"
      nation.yaml: "a: 2"'

# --- A ---
S1="$(render "" | summ)" judge A-default
S1="$(render "" "${BASE[@]}" | summ)" judge A-base

# --- B ---
S1="$(render "$SET_ON" "${BASE[@]}" | summ)" judge B

# --- C ---
S1="$(render "$SET_ON" "${BASE[@]}" | summ)" S2="$(render "$SET_CHANGED" "${BASE[@]}" | summ)" judge C

# --- D ---
VD="$SET_ON
  keyFilter: true
  arrivalsDims: true
  declarationDims: true
  tiers:
    edge-01: {projectorAppend: true, projectorSticky: true, projectorInventoryFromRecord: true}"
S1="$(render "$VD" "${BASE[@]}" | summ)" judge D

# --- E ---
VE="$SET_ON
  tiers:
    region-west: {policySet: false}"
S1="$(render "$VE" "${BASE[@]}" | summ)" judge E

# --- G, H ---
VG='labelPolicy:
  projectorAppend: true
  projectorInventoryFromRecord: true'
S1="$(render "$VG" "${BASE[@]}" | summ)" judge G
S1="$(render "$VG" | summ)" judge H

# --- I, J, K: null values must not hit a nil pointer; all render as off ---
# A null value cannot come through --set, so each goes in as a values document.
S1="$(render 'labelPolicy: null' "${BASE[@]}" | summ)" judge I-null-labelPolicy
S1="$(render 'labelPolicy: {policySet: null}' "${BASE[@]}" | summ)" judge J-null-policySet
S1="$(render 'labelPolicy: {policySet: null, tiers: {edge-01: {policySet: true}, hq: {policySet: true}}}' "${BASE[@]}" | summ)" judge K-tier-on-set-null
S1="$(render 'labelPolicy: {tiers: {edge-01: {keyFilter: null, policySet: null}}}' "${BASE[@]}" | summ)" judge K-null-tier-switches

# --- M: an edge opts out of the set: its PEP and its ingest stamp lose it together ---
VM="$SET_ON
  tiers:
    edge-01: {policySet: false}"
S1="$(render "$VM" "${BASE[@]}" | summ)" judge M

# --- L: the switch at the hub alone ---
VL='labelPolicy:
  tiers:
    hq: {projectorAppend: true, projectorInventoryFromRecord: true}'
S1="$(render "$VL" "${BASE[@]}" | summ)" judge L-on
S1="$(render "$VL" | summ)" judge L-off

# --- F: each refusal must fail the render and name its problem ---
refuse() { # $1 label, $2 values doc, $3 expected text
  local err rc
  err="$(helm template t "$CHART" "${BASE[@]}" -f - <<<"$2" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$3" <<<"$err"; then
    echo "PASS F $1"
  else
    echo "FAIL F $1: rc=$rc, expected text '$3' not in the error"; FAIL=1
  fi
}
refuse "index not in files" 'labelPolicy: {policySet: {index: x.json, files: {index.json: "{}"}}}' "is not a key of labelPolicy.policySet.files"
refuse "bad file name" 'labelPolicy: {policySet: {index: "a b", files: {"a b": "{}"}}}' "does not match"
refuse "files without index" 'labelPolicy: {policySet: {files: {index.json: "{}"}}}' "non-empty while labelPolicy.policySet.index is empty"
refuse "sticky without append" 'labelPolicy: {tiers: {edge-01: {projectorSticky: true}}}' "projectorSticky needs projectorAppend"
refuse "inventory from record without append, one tier" 'labelPolicy: {tiers: {edge-01: {projectorInventoryFromRecord: true}}}' 'projectorInventoryFromRecord needs projectorAppend at tier "edge-01"'
refuse "inventory from record without append, names both variables" 'labelPolicy: {projectorInventoryFromRecord: true}' "PROJECTOR_INVENTORY_LABEL_FROM_RECORD is refused where PROJECTOR_LABEL_APPEND is off"
refuse "inventory from record on everywhere, append off at one tier" 'labelPolicy: {projectorAppend: true, projectorInventoryFromRecord: true, tiers: {edge-02: {projectorAppend: false}}}' 'projectorInventoryFromRecord needs projectorAppend at tier "edge-02"'
refuse "keyFilter without the set" 'labelPolicy: {keyFilter: true}' "keyFilter needs the policy set"
refuse "unknown tier key" 'labelPolicy: {tiers: {nowhere: {keyFilter: false}}}' "is neither hq nor a tier id"
refuse "unknown switch key" 'labelPolicy: {tiers: {edge-01: {bogus: true}}}' "unknown switch"
# A switch that is not true, false or null is refused by name, set or no set.
refuse "string false, top level" 'labelPolicy: {keyFilter: "false"}' 'labelPolicy.keyFilter must be true or false, got the string "false"'
refuse "string true, top level, with the set" "$SET_ON
  arrivalsDims: \"true\"" 'labelPolicy.arrivalsDims must be true or false, got the string "true"'
refuse "string false, tier policySet" 'labelPolicy: {tiers: {edge-01: {policySet: "false"}}}' 'labelPolicy.tiers.edge-01.policySet must be true or false, got the string "false"'
refuse "string false, tier switch, with the set" "$SET_ON
  tiers:
    hq: {projectorAppend: \"false\"}" 'labelPolicy.tiers.hq.projectorAppend must be true or false, got the string "false"'
refuse "empty string, top level" 'labelPolicy: {declarationDims: ""}' 'labelPolicy.declarationDims must be true or false, got the string ""'
refuse "a number, tier switch" 'labelPolicy: {tiers: {hq: {projectorAppend: 1}}}' 'labelPolicy.tiers.hq.projectorAppend must be true or false, got the'
refuse "string false, inventory switch" 'labelPolicy: {projectorInventoryFromRecord: "false"}' 'labelPolicy.projectorInventoryFromRecord must be true or false, got the string "false"'
refuse "string false, inventory switch at a tier" 'labelPolicy: {tiers: {hq: {projectorInventoryFromRecord: "false"}}}' 'labelPolicy.tiers.hq.projectorInventoryFromRecord must be true or false, got the string "false"'

# --- N: the bare words yes and on, and the number 0 ---
# A values document reads a bare yes or on as true, and a bare no or off as
# false, before the chart sees it; the same word given by --set arrives as a
# string and is refused. 0 is a number either way and is refused.
same_as() { # $1 label, $2 values doc, $3 the same doc with true or false typed
  local a b
  a="$(render "$2" "${BASE[@]}" | sha256sum)"; b="$(render "$3" "${BASE[@]}" | sha256sum)"
  if [ -n "$(render "$3" "${BASE[@]}" | head -c 1)" ] && [ "$a" = "$b" ]; then
    echo "PASS N $1"
  else
    echo "FAIL N $1: the two renders differ, or the typed one is empty"; FAIL=1
  fi
}
same_as "a bare yes in a values document is true" "$SET_ON
  keyFilter: yes" "$SET_ON
  keyFilter: true"
same_as "a bare on in a values document is true" "$SET_ON
  tiers:
    hq: {projectorAppend: on}" "$SET_ON
  tiers:
    hq: {projectorAppend: true}"
same_as "a bare off in a values document is false" "$SET_ON
  keyFilter: off" "$SET_ON
  keyFilter: false"
# The yes render must differ from the off render, or the three lines above prove nothing.
if [ "$(render "$SET_ON
  keyFilter: yes" "${BASE[@]}" | sha256sum)" != "$(render "$SET_ON
  keyFilter: off" "${BASE[@]}" | sha256sum)" ]; then
  echo "PASS N yes and off render differently"
else
  echo "FAIL N yes and off render the same: the comparison cannot tell true from false"; FAIL=1
fi
refuse "a bare 0 in a values document" 'labelPolicy: {keyFilter: 0}' 'labelPolicy.keyFilter must be true or false, got the float64 0'
refuse_set() { # $1 label, $2 a --set argument, $3 expected text
  local err rc
  err="$(helm template t "$CHART" "${BASE[@]}" --set "$2" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$3" <<<"$err"; then
    echo "PASS N $1"
  else
    echo "FAIL N $1: rc=$rc, expected text '$3' not in the error"; FAIL=1
  fi
}
refuse_set "yes by --set is a string" 'labelPolicy.keyFilter=yes' 'labelPolicy.keyFilter must be true or false, got the string "yes"'
refuse_set "on by --set is a string" 'labelPolicy.tiers.hq.projectorAppend=on' 'labelPolicy.tiers.hq.projectorAppend must be true or false, got the string "on"'
refuse_set "0 by --set is a number" 'labelPolicy.keyFilter=0' 'labelPolicy.keyFilter must be true or false, got the int64 0'
# Every other spelling a values document reads as a boolean, at one top-level
# switch: the single letters and the capitalised forms included.
for w in Yes YES on On ON y Y True TRUE; do
  same_as "a bare $w in a values document is true" "$SET_ON
  keyFilter: $w" "$SET_ON
  keyFilter: true"
done
for w in no No NO Off OFF n N False FALSE; do
  same_as "a bare $w in a values document is false" "$SET_ON
  keyFilter: $w" "$SET_ON
  keyFilter: false"
done
# A spelling outside that list stays a string, and is refused.
refuse "a mixed-case yEs in a values document stays a string" "$SET_ON
  keyFilter: yEs" 'labelPolicy.keyFilter must be true or false, got the string "yEs"'
# A quoted word is a string whatever it spells, in double or single quotes, and is refused.
refuse "a quoted yes in a values document is a string" "$SET_ON
  keyFilter: \"yes\"" 'labelPolicy.keyFilter must be true or false, got the string "yes"'
refuse "a single-quoted on at a tier in a values document is a string" "$SET_ON
  tiers: {hq: {projectorAppend: 'on'}}" 'labelPolicy.tiers.hq.projectorAppend must be true or false, got the string "on"'
# By --set every one of these words is a string.
for w in off no y n Yes; do
  refuse_set "$w by --set is a string" "labelPolicy.keyFilter=$w" "labelPolicy.keyFilter must be true or false, got the string \"$w\""
done
# A tier's policySet takes the bare words the same way.
same_as "a bare yes at a tier's policySet is true" "$SET_ON
  tiers: {edge-01: {policySet: yes}}" "$SET_ON
  tiers: {edge-01: {policySet: true}}"
same_as "a bare no at a tier's policySet is false" "$SET_ON
  tiers: {edge-01: {policySet: no}}" "$SET_ON
  tiers: {edge-01: {policySet: false}}"
if [ "$(render "$SET_ON
  tiers: {edge-01: {policySet: yes}}" "${BASE[@]}" | sha256sum)" != "$(render "$SET_ON
  tiers: {edge-01: {policySet: no}}" "${BASE[@]}" | sha256sum)" ]; then
  echo "PASS N yes and no at a tier's policySet render differently"
else
  echo "FAIL N yes and no at a tier's policySet render the same: the comparison cannot tell true from false"; FAIL=1
fi
# The inventory switch takes the bare words the same way, everywhere and at a tier.
INV='labelPolicy: {projectorAppend: true, projectorInventoryFromRecord: %s}'
INV_TIER='labelPolicy: {tiers: {hq: {projectorAppend: true, projectorInventoryFromRecord: %s}}}'
# shellcheck disable=SC2059
same_as "a bare yes at the inventory switch is true" "$(printf "$INV" yes)" "$(printf "$INV" true)"
# shellcheck disable=SC2059
same_as "a bare no at the inventory switch is false" "$(printf "$INV" no)" "$(printf "$INV" false)"
# shellcheck disable=SC2059
same_as "a bare yes at a tier's inventory switch is true" "$(printf "$INV_TIER" yes)" "$(printf "$INV_TIER" true)"
# shellcheck disable=SC2059
if [ "$(render "$(printf "$INV" yes)" "${BASE[@]}" | sha256sum)" != "$(render "$(printf "$INV" no)" "${BASE[@]}" | sha256sum)" ] \
   && [ "$(render "$(printf "$INV_TIER" yes)" "${BASE[@]}" | sha256sum)" != "$(render "$(printf "$INV_TIER" no)" "${BASE[@]}" | sha256sum)" ]; then
  echo "PASS N yes and no at the inventory switch render differently, everywhere and at a tier"
else
  echo "FAIL N yes and no at the inventory switch render the same: the comparison cannot tell true from false"; FAIL=1
fi
refuse_set "yes by --set at the inventory switch is a string" 'labelPolicy.projectorInventoryFromRecord=yes' 'labelPolicy.projectorInventoryFromRecord must be true or false, got the string "yes"'
# shellcheck disable=SC2059
same_as "a bare no at a tier's inventory switch is false" "$(printf "$INV_TIER" no)" "$(printf "$INV_TIER" false)"
# By --set the words for false are strings too, everywhere and at a tier.
for w in off no; do
  refuse_set "$w by --set at the inventory switch is a string" "labelPolicy.projectorInventoryFromRecord=$w" "labelPolicy.projectorInventoryFromRecord must be true or false, got the string \"$w\""
  refuse_set "$w by --set at a tier's inventory switch is a string" "labelPolicy.tiers.hq.projectorInventoryFromRecord=$w" "labelPolicy.tiers.hq.projectorInventoryFromRecord must be true or false, got the string \"$w\""
done
# A quoted word is a string here as at the other switches.
# shellcheck disable=SC2059
refuse "a quoted yes at the inventory switch is a string" "$(printf "$INV" '"yes"')" 'labelPolicy.projectorInventoryFromRecord must be true or false, got the string "yes"'
# shellcheck disable=SC2059
refuse "a quoted yes at a tier's inventory switch is a string" "$(printf "$INV_TIER" '"yes"')" 'labelPolicy.tiers.hq.projectorInventoryFromRecord must be true or false, got the string "yes"'

if [ "$FAIL" -ne 0 ]; then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: all PASS"
