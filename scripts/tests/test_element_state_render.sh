#!/usr/bin/env bash
# ===========================================================================
# test_element_state_render.sh -- offline render proof for the elementState
# block (values.yaml) and its seven render refusals.
#
# Render values: --set tierNode.enabled=true (the chart's default edges then
# yield tier projectors and faust-edge apps).
#
# Cases:
#   A. defaults  -> every tier-projector container whose config maps
#                   asset_element_telemetry carries ELEMENT_STATE_JSON once
#                   (4 layers at 11.19 / 38.7, heartbeat_s 300); every
#                   faust-edge carries ALGORITHM_PARAMS_JSON once, whose
#                   element_bands.bands is the health band (limits, names,
#                   hysteresis, severity; limits 0.9 / 0.97), and no
#                   ELEMENT_BANDS_JSON (the algorithm units replaced it);
#                   the hub projector carries no ELEMENT_STATE_JSON.
#      A-P1, A-P2 plant faults in the default render, held in memory: the
#                   bands without severity, and the old ELEMENT_BANDS_JSON
#                   in place of the parameters. Each must fail case A.
#   B. a profile layer with no kinds entry, or a field with no class.
#   C. a window key on a band or transition field.
#   D. upstream valueWindow other than none, or any upstream valueWindowS.
#   E. element_publish_tier absent or hq while logisticsSim is enabled.
#   F. a value field with a missing/non-positive deadband or no measured note.
#   G. one layer name in two profiles with different value-field deadbands.
#   H. any declared kind with a schema renders: H1 two new profiles pass and
#      every layer's value keys are {temp_c, load_pct}; H2 a profile with no
#      kinds entry is refused; H3-H6 a layer whose value fields are not
#      exactly temp_c and load_pct is refused (only voltage, empty, band-only,
#      a third value field); H7 the projector's VALUE_FIELDS line still reads
#      temp_c, load_pct. H7 reads $PROJECTOR_REPO/src/handlers/
#      asset_element_telemetry.py; when PROJECTOR_REPO is set or CI is true it
#      never skips (a missing file, or an unset PROJECTOR_REPO with CI=true, is a
#      FAIL). Otherwise (CI unset, false or any other value) it reads the sibling
#      checkout and skips when that is absent.
# Each refusal render must fail and its stderr must name the offender.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

. "$HERE/../lib/render-secrets.sh" || exit 1
TMP="$RUN_TMP"
FAIL=0

render() {  # $1 = out file, rest = extra helm flags
  local out="$1"; shift
  write_render "$out" helm template t "$CHART" --set tierNode.enabled=true "$@" 2> "$out.err"
}

# Case A facts, one "key=value" per line. $2, when given, plants a fault in
# the faust-edge containers of the render as read, in memory only:
#   shape    element_bands.bands.health loses severity
#   old-env  the parameters lose element_bands, and ELEMENT_BANDS_JSON comes
#            back with the bands of the right shape
inspect() {
  "$PY" - "$1" "${2:-}" <<'PYEOF' | tr -d '\r'
import sys, json, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]
plant = sys.argv[2]
cms = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "ConfigMap"}
state_ok = band_n = band_ok = mapped = other_state = ttl_ok = 0
bad = []

def plant_into(envs):
    for e in envs:
        if e["name"] != "ALGORITHM_PARAMS_JSON":
            continue
        p = json.loads(e["value"])
        if plant == "shape":
            p["element_bands"]["bands"]["health"].pop("severity")
        elif plant == "old-env":
            bands = p.pop("element_bands")["bands"]
            envs.append({"name": "ELEMENT_BANDS_JSON", "value": json.dumps(bands)})
        e["value"] = json.dumps(p)
        return

for d in docs:
    if d.get("kind") != "Deployment":
        continue
    name = d["metadata"]["name"]
    pod = d["spec"]["template"]["spec"]
    for c in pod["containers"]:
        envs = c.get("env", [])
        if plant and c["name"] == "faust-edge":
            plant_into(envs)
        st = [e["value"] for e in envs if e["name"] == "ELEMENT_STATE_JSON"]
        bd = [e["value"] for e in envs if e["name"] == "ELEMENT_BANDS_JSON"]
        pa = [e["value"] for e in envs if e["name"] == "ALGORITHM_PARAMS_JSON"]
        if c["name"] == "faust-edge":
            band_n += 1
            if bd:
                bad.append(f"{name}: ELEMENT_BANDS_JSON x{len(bd)}, which the algorithm units replaced")
            if len(pa) != 1:
                bad.append(f"{name}: ALGORITHM_PARAMS_JSON x{len(pa)}")
            else:
                j = ((json.loads(pa[0]) or {}).get("element_bands") or {}).get("bands")
                if (isinstance(j, dict) and set(j) == {"health"} and isinstance(j["health"], dict)
                        and set(j["health"]) == {"limits", "names", "hysteresis", "severity"}
                        and j["health"]["limits"] == [0.9, 0.97]):
                    band_ok += 1
                else:
                    bad.append(f"{name}: bands shape in ALGORITHM_PARAMS_JSON element_bands.bands")
        if c["name"] == "projector" and "-tier-projector-" in name:
            cfgname = None
            for v in pod.get("volumes", []):
                if "configMap" in v and "tier-projector-config" in v["configMap"]["name"]:
                    cfgname = v["configMap"]["name"]
            text = "".join(cms[cfgname]["data"].values()) if cfgname in cms else ""
            if "handler: asset_element_telemetry" in text:
                mapped += 1
                maps = [m for t in cms[cfgname]["data"].values()
                        for m in ((yaml.safe_load(t) or {}).get("mappings") or [])
                        if m.get("handler") == "asset_element_telemetry"]
                if maps and all(m.get("mode") == "custom" and m.get("asset_ttl_hours") == 24 for m in maps):
                    ttl_ok += 1
                else:
                    bad.append(f"{name}: element mapping not custom/24")
                if len(st) != 1:
                    bad.append(f"{name}: ELEMENT_STATE_JSON x{len(st)}")
                else:
                    j = json.loads(st[0])
                    ok = (sorted(j["deadbands"]) == sorted(["RADAR UNIT", "BACKPLANE", "PROCESSOR BANK", "GAN MMIC CHIP"])
                          and all(v == {"temp_c": 11.19, "load_pct": 38.7} for v in j["deadbands"].values())
                          and j["heartbeat_s"] == 300
                          and j["bands"]["health"]["limits"] == [0.9, 0.97])
                    if ok:
                        state_ok += 1
                    else:
                        bad.append(f"{name}: state content")
            elif st:
                other_state += 1
        elif c["name"] == "projector" and st:
            other_state += 1   # the hub or an edge projector
print(f"mapping_projectors={mapped}")
print(f"state_ok={state_ok}")
print(f"custom_ttl_ok={ttl_ok}")
print(f"faust_edges={band_n}")
print(f"bands_ok={band_ok}")
print(f"other_projectors_with_state={other_state}")
print(f"problems={'; '.join(bad) or 'none'}")
PYEOF
}

val() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

render "$TMP/default.yaml"; rc=$?
if [ "$rc" != 0 ]; then
  echo "FAIL default render: helm template exited $rc"; tail -n 3 "$TMP/default.yaml.err"; exit 1
fi
[ -n "${KEEP_A:-}" ] && cp "$TMP/default.yaml" "$KEEP_A"
got="$(inspect "$TMP/default.yaml")"
echo "$got" | sed 's/^/  /'
a_holds() {  # $1 = inspect's output; true when case A holds
  local mapped ok fe bok
  mapped="$(val "$1" mapping_projectors)"; ok="$(val "$1" state_ok)"
  fe="$(val "$1" faust_edges)"; bok="$(val "$1" bands_ok)"
  [ "${mapped:-0}" -ge 1 ] && [ "$mapped" = "$ok" ] && [ "$mapped" = "$(val "$1" custom_ttl_ok)" ] && [ "${fe:-0}" -ge 1 ] && [ "$fe" = "$bok" ] \
    && [ "$(val "$1" other_projectors_with_state)" = 0 ] && [ "$(val "$1" problems)" = none ]
}
if a_holds "$got"; then
  echo "PASS A defaults: $(val "$got" state_ok)/$(val "$got" mapping_projectors) tier projectors carry ELEMENT_STATE_JSON once, $(val "$got" bands_ok)/$(val "$got" faust_edges) faust-edges carry the health band in ALGORITHM_PARAMS_JSON element_bands.bands and no ELEMENT_BANDS_JSON, hub none; $(val "$got" custom_ttl_ok)/$(val "$got" mapping_projectors) element mappings are custom with asset_ttl_hours 24"
else
  echo "FAIL A defaults"; FAIL=1
fi

# A-P1, A-P2: a fault planted in the same render must fail case A, naming it.
for plant in "shape:bands shape" "old-env:ELEMENT_BANDS_JSON x1"; do
  pg="$(inspect "$TMP/default.yaml" "${plant%%:*}")"
  case "$(val "$pg" problems)" in
    *"${plant#*:}"*) a_holds "$pg" && { echo "FAIL A plant ${plant%%:*}: named but case A still holds"; FAIL=1; } \
                       || echo "PASS A plant ${plant%%:*}: case A fails, naming \"${plant#*:}\"";;
    *) echo "FAIL A plant ${plant%%:*}: not caught (problems: $(val "$pg" problems))"; FAIL=1;;
  esac
done

expect_fail() {  # $1 = label, $2 = values file, $3 = text the stderr must contain
  local key="${1%% *}"
  if render "$TMP/$key.yaml" -f "$2"; then
    echo "FAIL $1: a bad declaration rendered"; FAIL=1
  elif grep -qF -- "$3" "$TMP/$key.yaml.err"; then
    echo "PASS $1: render refused, names: $3"
  else
    echo "FAIL $1: refused for another reason (wanted: $3):"; tail -2 "$TMP/$key.yaml.err"; FAIL=1
  fi
}

mk() { cat > "$TMP/$1.values.yaml"; }

# B: refusal 1
mk B1 <<'Y'
logisticsSim:
  config:
    asset_profiles:
      - name: mrad
        layers:
          - { name: "RADAR UNIT", prefix: "TR" }
          - { name: "NEW LAYER", prefix: "NL" }
Y
expect_fail "B1 layer without a kinds entry" "$TMP/B1.values.yaml" 'elementState.kinds.mrad has no entry for layer "NEW LAYER"'
mk B2 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        health: { class: null }
Y
expect_fail "B2 field without a class" "$TMP/B2.values.yaml" 'elementState.kinds.mrad."BACKPLANE".health has no valid class'

# C: refusal 2
mk C1 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        health: { valueWindowS: 2 }
Y
expect_fail "C1 window on a band field" "$TMP/C1.values.yaml" 'elementState.kinds.mrad."BACKPLANE".health: window key "valueWindowS" is not allowed on a band field'
mk C2 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        tx_active: { windowS: 2 }
Y
expect_fail "C2 window on a transition field" "$TMP/C2.values.yaml" 'elementState.kinds.mrad."BACKPLANE".tx_active: window key "windowS" is not allowed on a transition field'

# D: refusal 3
mk D1 <<'Y'
elementState:
  destinations:
    upstream: { valueWindow: 5 }
Y
expect_fail "D1 upstream valueWindow not none" "$TMP/D1.values.yaml" 'elementState.destinations.upstream.valueWindow must be none'
mk D2 <<'Y'
elementState:
  destinations:
    upstream: { valueWindowS: 5 }
Y
expect_fail "D2 upstream valueWindowS" "$TMP/D2.values.yaml" 'elementState.destinations.upstream.valueWindowS is not allowed'

# E: refusal 4
mk E1 <<'Y'
logisticsSim:
  config:
    element_publish_tier: hq
Y
expect_fail "E1 publish tier hq" "$TMP/E1.values.yaml" 'logisticsSim.config.element_publish_tier must be edge'
mk E2 <<'Y'
logisticsSim:
  config:
    element_publish_tier: null
Y
expect_fail "E2 publish tier absent" "$TMP/E2.values.yaml" 'logisticsSim.config.element_publish_tier must be edge'

# F: refusal 5
mk F1 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        temp_c: { class: value, deadband: 0, measured: "x" }
Y
expect_fail "F1 non-positive deadband" "$TMP/F1.values.yaml" 'elementState.kinds.mrad."BACKPLANE".temp_c: a value field needs a deadband greater than 0'
mk F2 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        load_pct: { measured: null }
Y
expect_fail "F2 missing measured" "$TMP/F2.values.yaml" 'elementState.kinds.mrad."BACKPLANE".load_pct: a value field needs a non-empty measured note'
mk F3 <<'Y'
elementState:
  kinds:
    mrad:
      "BACKPLANE":
        load_pct: { deadband: null }
Y
expect_fail "F3 missing deadband" "$TMP/F3.values.yaml" 'elementState.kinds.mrad."BACKPLANE".load_pct: a value field needs a deadband greater than 0'

# G: refusal 6
mk G <<'Y'
elementState:
  kinds:
    other:
      "BACKPLANE":
        temp_c: { class: value, deadband: 5, measured: "x" }
        load_pct: { class: value, deadband: 38.7, measured: "x" }
Y
expect_fail "G same layer, different deadbands" "$TMP/G.values.yaml" 'layer "BACKPLANE" has different value-field deadbands in profiles'

# H1: a declared kind with a schema renders, beside the chart defaults
mk H1 <<'Y'
logisticsSim:
  config:
    element_publish_tier: edge
    asset_profiles:
      - name: anykind
        layers:
          - { name: "ANY LAYER", prefix: "AL" }
          - { name: "ANY BOARD", prefix: "AB" }
      - name: other_kind
        layers:
          - { name: "OTHER LAYER", prefix: "OL" }
elementState:
  kinds:
    anykind:
      "ANY LAYER":
        temp_c: { class: value, deadband: 3.5, measured: "test fixture" }
        load_pct: { class: value, deadband: 7.25, measured: "test fixture" }
        health: { class: band }
        tx_active: { class: transition }
      "ANY BOARD":
        temp_c: { class: value, deadband: 4.5, measured: "test fixture" }
        load_pct: { class: value, deadband: 8.25, measured: "test fixture" }
        health: { class: band }
        tx_active: { class: transition }
    other_kind:
      "OTHER LAYER":
        temp_c: { class: value, deadband: 5.5, measured: "test fixture" }
        load_pct: { class: value, deadband: 9.25, measured: "test fixture" }
        health: { class: band }
        tx_active: { class: transition }
Y
render "$TMP/H1.yaml" -f "$TMP/H1.values.yaml"; rc=$?
if [ "$rc" = 0 ]; then
  h1="$("$PY" - "$TMP/H1.yaml" <<'PYEOF' | tr -d '\r'
import sys, json, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if d]
want = {"ANY LAYER": {"temp_c": 3.5, "load_pct": 7.25},
        "ANY BOARD": {"temp_c": 4.5, "load_pct": 8.25},
        "OTHER LAYER": {"temp_c": 5.5, "load_pct": 9.25}}
mrad = ["RADAR UNIT", "BACKPLANE", "PROCESSOR BANK", "GAN MMIC CHIP"]
n = 0; bad = []
for d in docs:
    if d.get("kind") != "Deployment" or "-tier-projector-" not in d["metadata"]["name"]:
        continue
    for c in d["spec"]["template"]["spec"]["containers"]:
        for e in c.get("env", []):
            if e["name"] != "ELEMENT_STATE_JSON":
                continue
            n += 1
            db = json.loads(e["value"])["deadbands"]
            if sorted(db) != sorted(list(want) + mrad):
                bad.append(d["metadata"]["name"] + ": layers " + str(sorted(db)))
            for k, v in want.items():
                if db.get(k) != v:
                    bad.append(d["metadata"]["name"] + ": " + k)
            for k, v in db.items():
                if set(v) != {"temp_c", "load_pct"}:
                    bad.append(d["metadata"]["name"] + ": keys of " + k)
print("carriers=%d" % n)
print("problems=%s" % ("; ".join(bad) or "none"))
PYEOF
)"
  if [ "$(val "$h1" problems)" = none ] && [ "$(val "$h1" carriers)" -ge 1 ]; then
    echo "PASS H1 declared kinds render: $(val "$h1" carriers) tier projectors carry the 3 new layers and the 4 default layers, every layer temp_c + load_pct"
  else
    echo "FAIL H1 declared kinds: $h1"; FAIL=1
  fi
else
  echo "FAIL H1: helm template exited $rc"; tail -n 3 "$TMP/H1.yaml.err"; exit 1
fi

# H2: that kind's profile with no kinds entry
mk H2 <<'Y'
logisticsSim:
  config:
    element_publish_tier: edge
    asset_profiles:
      - name: anykind
        layers:
          - { name: "ANY LAYER", prefix: "AL" }
Y
expect_fail "H2 declared profile without a kinds entry" "$TMP/H2.values.yaml" 'elementState.kinds.anykind has no entry for layer "ANY LAYER"'

# H3-H6: refusal 7
mk H3 <<'Y'
elementState:
  kinds:
    anykind:
      "ANY LAYER":
        voltage: { class: value, deadband: 1, measured: "x" }
Y
expect_fail "H3 only voltage" "$TMP/H3.values.yaml" 'elementState.kinds.anykind."ANY LAYER": value fields must be exactly temp_c and load_pct (got "voltage")'
mk H4 <<'Y'
elementState:
  kinds:
    anykind:
      "ANY LAYER": {}
Y
expect_fail "H4 empty layer" "$TMP/H4.values.yaml" 'elementState.kinds.anykind."ANY LAYER": value fields must be exactly temp_c and load_pct (got "")'
mk H5 <<'Y'
elementState:
  kinds:
    anykind:
      "ANY LAYER":
        health: { class: band }
Y
expect_fail "H5 band-only layer" "$TMP/H5.values.yaml" 'elementState.kinds.anykind."ANY LAYER": value fields must be exactly temp_c and load_pct (got "")'
mk H6 <<'Y'
elementState:
  kinds:
    anykind:
      "ANY LAYER":
        temp_c: { class: value, deadband: 1, measured: "x" }
        load_pct: { class: value, deadband: 1, measured: "x" }
        voltage: { class: value, deadband: 1, measured: "x" }
Y
expect_fail "H6 third value field" "$TMP/H6.values.yaml" 'elementState.kinds.anykind."ANY LAYER": value fields must be exactly temp_c and load_pct (got "load_pct,temp_c,voltage")'

# H7: the projector still demands exactly these two value fields
if [ -n "${PROJECTOR_REPO:-}" ]; then
  PROJ="$PROJECTOR_REPO/src/handlers/asset_element_telemetry.py"
  H7_MODE=run
elif [ "${CI:-}" = true ]; then
  echo "FAIL H7: PROJECTOR_REPO is not set; with CI=true the projector checkout must be named"; FAIL=1
  H7_MODE=none
else
  PROJ="$HERE/../../../openddil-projector/src/handlers/asset_element_telemetry.py"
  H7_MODE=local
fi
if [ "$H7_MODE" = none ]; then
  :
elif [ -f "$PROJ" ]; then
  if grep -qxF 'VALUE_FIELDS = ("temp_c", "load_pct")' <(tr -d '\r' < "$PROJ"); then
    echo "PASS H7 projector VALUE_FIELDS is (\"temp_c\", \"load_pct\")"
  else
    echo "FAIL H7: VALUE_FIELDS in $PROJ no longer reads exactly (\"temp_c\", \"load_pct\"); update openddil-demo/templates/_element_state.tpl Refusal 7 to match"; FAIL=1
  fi
elif [ "$H7_MODE" = run ]; then
  echo "FAIL H7: no projector handler at $PROJ (PROJECTOR_REPO)"; FAIL=1
else
  echo "SKIP H7"
fi

[ "$FAIL" = 0 ] && echo "OVERALL PASS" || echo "OVERALL FAIL"
exit "$FAIL"
