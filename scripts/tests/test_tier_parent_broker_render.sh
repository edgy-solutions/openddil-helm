#!/usr/bin/env bash
# ===========================================================================
# test_tier_parent_broker_render.sh -- offline proof for a tier's parent
# identity broker (identity.parent on a replica tier).
#
# NO RENDER IS EVER WRITTEN TO DISK. Each `helm template` is piped straight
# into tier_parent_broker_extract.py, which drops every secret document first
# and prints only the facts asserted. The files this script writes are values
# fixtures, hand-written realm inputs and the one broker ConfigMap key each
# import case needs; none holds a rendered secret.
#
# Cases:
#   1. a release with no parent renders none of the broker's objects: the
#      default render and a replica-on render with no parent hold no
#      tier-broker.json key, no broker env and no broker marker; the same
#      check fails on a render that declares parents, naming all three. The
#      import script's text in each tier ConfigMap must be the chart's file
#      as it ships and carry no marker that only a broker input brings; a
#      marker planted in the file, and a line the render adds to it, each
#      fail the check.
#   2. a to n: each declared-parent mistake fails the render, naming the
#      tier: a parent set but empty or null, a missing issuer, two equal
#      client ids in the root realm or in a tier's realm, and a child whose
#      own origin is not https among them.
#   3. the root ancestor: the broker client, the guard and the sed line, and
#      the credential env of the child that brokers through the root.
#   4. a replica ancestor and its child: the client list, every field of the
#      identity provider, and the env.
#   5. the import step on a hand-written realm: unchanged without the broker
#      input; with it, the clients, provider, mappers, flow and protocol
#      mapper, no placeholder; a bad credential and a bundle that already
#      carries flows are refused.
#   6. red: cases 2 to 4 all FAIL on the base commit's chart. Cases 5i and 6
#      use the base commit, so a shallow checkout skips them and says so.
#      BASE_REF is the commit before the parent broker, fixed on purpose: a
#      merge base would become this change itself once it is merged. So 5i
#      and 6 show this change against the chart before it, and 5i goes red
#      the first time the import script changes after that commit; it is
#      then to be re-based on the new script or retired, not loosened.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
REPO="$(git -C "$HERE" rev-parse --show-toplevel 2>/dev/null || true)"
BASE_REF=2e277ee
EXTRACT="$HERE/tier_parent_broker_extract.py"

PY=""
for c in python3 python py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0
SKIPPED=0

ok() {  # $1 = label, $2 = rc (0 = pass), $3 = detail
  if [ "$2" = 0 ]; then echo "PASS $1"; else echo "FAIL $1: $3"; FAIL=1; fi
}

# The base commit's chart, for the equality and red cases. Without the commit
# (a shallow checkout) those cases are skipped and say so; a skip is not a pass.
BASE_CHART=""
if [ -n "$REPO" ] && git -C "$REPO" cat-file -e "$BASE_REF^{commit}" 2>/dev/null; then
  mkdir -p "$TMP/base"
  git -C "$REPO" archive "$BASE_REF" openddil-demo | tar -x -C "$TMP/base"
  BASE_CHART="$TMP/base/openddil-demo"
fi

# fixture <out> : a values file, steered by shell variables.
#   region-a runs a replica; region-b does not. edge-a sits under region-a and
#   brokers it; edge-b sits under region-b, so the root is its nearest issuer.
#   NOPARENT=1 leaves out both parent blocks.
A_REPLICA=true
A_ISSUER=https://region-a.example.test/idp/realms/openddil
A_SNAME=broker-edge-a
A_SKEY=client-secret
A_PARENT_LINE=""
NOPARENT=""
B_ISSUER=https://root.example.test/idp/realms/openddil
#   RA_ID names region-a's tier; A_RAW replaces edge-a's whole parent block
#   ("none" leaves it out); A_NOISSUER=1 leaves its issuer line out;
#   EXTRA_REGION adds a region with that id; TIER_SCHEME is every tier's
#   origin scheme; TLS="" leaves the root ingress without a TLS block.
RA_ID=region-a
A_RAW=""
A_NOISSUER=""
EXTRA_REGION=""
TIER_SCHEME=https
TLS=1
fixture() {
  local out="$1" apar="" bpar="" aiss="" extra="" ingress=""
  [ -z "$TLS" ] || ingress="ingress:
  tls:
    - secretName: fixture-tls
      hosts: [openddil.local]"
  [ -n "$A_NOISSUER" ] || aiss="
        issuer: \"$A_ISSUER\""
  [ -z "$EXTRA_REGION" ] || extra="  - id: $EXTRA_REGION
    publicOrigin: $TIER_SCHEME://$EXTRA_REGION.example.test"
  if [ -z "$NOPARENT" ]; then
    apar="      parent:$aiss
        existingSecret: { name: \"$A_SNAME\", key: \"$A_SKEY\" }"
    [ -z "$A_RAW" ] || apar="$A_RAW"
    [ "$A_RAW" != none ] || apar=""
    bpar="      parent:
        issuer: \"$B_ISSUER\"
        existingSecret: { name: broker-edge-b, key: client-secret }"
  fi
  cat > "$out" <<EOF
$ingress
tierNode:
  enabled: true
releasability:
  enabled: true
  publicOrigin: https://root.example.test
  oidc:
    enabled: true
  keycloak:
    enabled: true
regions:
  - id: $RA_ID
    publicOrigin: $TIER_SCHEME://region-a.example.test
    identity:
      replica: true
  - id: region-b
    publicOrigin: $TIER_SCHEME://region-b.example.test
$extra
edges:
  - id: edge-a
    region: $RA_ID
    udpPort: 62040
    publicOrigin: $TIER_SCHEME://edge-a.example.test
$A_PARENT_LINE
    identity:
      replica: $A_REPLICA
$apar
  - id: edge-b
    region: region-b
    udpPort: 62041
    publicOrigin: $TIER_SCHEME://edge-b.example.test
    identity:
      replica: true
$bpar
EOF
}
reset_fixture() { A_REPLICA=true; A_ISSUER=https://region-a.example.test/idp/realms/openddil
  A_SNAME=broker-edge-a; A_SKEY=client-secret; A_PARENT_LINE=""; NOPARENT=""
  B_ISSUER=https://root.example.test/idp/realms/openddil
  RA_ID=region-a; A_RAW=""; A_NOISSUER=""; EXTRA_REGION=""; TIER_SCHEME=https; TLS=1; }

# render <chart> <values> <extractor args...> : render piped into the extractor.
render_to() {
  local chart="$1" vals="$2"; shift 2
  helm template t "$chart" ${vals:+-f "$vals"} 2>/dev/null | "$PY" -I "$EXTRACT" "$@"
}

# ---- case 2: refusals (each takes a chart; rc 0 = the render failed as wanted)
refusal() {  # $1 = chart, $2 = tier id, $3 = message fragment
  local err
  err="$(helm template t "$1" -f "$TMP/fx.yaml" 2>&1 >/dev/null)" && return 1
  case "$err" in *"tier $2"*) ;; *) return 1 ;; esac
  case "$err" in *"$3"*) return 0 ;; *) return 1 ;; esac
}
case_2a() { reset_fixture; A_REPLICA=false; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "identity.parent needs identity.replica"; }
case_2b() { reset_fixture; A_ISSUER=""; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "identity.parent.issuer is empty"; }
case_2c() { reset_fixture; A_ISSUER=http://region-a.example.test/idp/realms/openddil; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "must start with https://"; }
case_2d() { reset_fixture; A_SNAME=""; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "existingSecret.name is empty"; }
case_2e() { reset_fixture; A_SKEY=""; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "existingSecret.key is empty"; }
case_2f() { reset_fixture; A_ISSUER=https://nowhere.example.test/idp/realms/openddil; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "is no tier's issuer"; }
# The root's issuer is a tier's, but region-a is edge-a's nearest.
case_2g() { reset_fixture; A_ISSUER=https://root.example.test/idp/realms/openddil; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "is not the nearest ancestor region-a"; }
case_2h() { reset_fixture; A_PARENT_LINE="    parent: ghost-tier"; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "the ancestor walk reached \"ghost-tier\""; }
# A parent key that is there but empty, or null, is not read as no parent.
case_2i() { reset_fixture; A_RAW="      parent: {}"; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "identity.parent is set but is not a map"; }
case_2j() { reset_fixture; A_RAW="      parent: null"; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "identity.parent is set but is not a map"; }
# A map with a secret reference and no issuer line.
case_2k() { reset_fixture; A_NOISSUER=1; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "identity.parent.issuer is empty or missing"; }
# Tier broker-edge-b's client and edge-b's broker client share an id in the
# root realm, where edge-b brokers.
case_2l() { reset_fixture; EXTRA_REGION=broker-edge-b; fixture "$TMP/fx.yaml"; refusal "$1" edge-b "is given twice in the root realm: by the client of tier broker-edge-b and by the broker client of tier edge-b"; }
# Region broker-edge-a's own client and edge-a's broker client share an id
# in that region's realm.
case_2m() { reset_fixture; RA_ID=broker-edge-a; fixture "$TMP/fx.yaml"; refusal "$1" edge-a "is given twice in tier broker-edge-a's realm: by the client of tier broker-edge-a and by the broker client of tier edge-a"; }
# The root ancestor's client for edge-b redirects to edge-b's origin. With
# no TLS block on the root ingress the scheme check takes http tiers, while
# the root's issuer stays https; edge-a's parent is left out, since its
# issuer would follow region-a onto http.
case_2n() { reset_fixture; TLS=""; TIER_SCHEME=http; A_RAW=none; fixture "$TMP/fx.yaml"; refusal "$1" edge-b "needs the tier's publicOrigin to start with https://"; }

# ---- cases 3 and 4: the render holds the wiring
case_3() { reset_fixture; fixture "$TMP/fx.yaml"; render_to "$1" "$TMP/fx.yaml" assert-root >"$TMP/c3.out"; }
case_4() { reset_fixture; fixture "$TMP/fx.yaml"; render_to "$1" "$TMP/fx.yaml" assert-replica >"$TMP/c4.out"; }

# ---- case 1: a release with no parent renders none of the broker ---------
# A failed render gives the extractor nothing to read, so each case also
# requires the render itself to succeed.
absent_on() {  # $1 = values file or "", $2 = output file, $3 = chart; rc of the extractor
  local r chart="${3:-$CHART}"
  r="$(helm template t "$chart" ${1:+-f "$1"} 2>/dev/null)" || { echo "bad render failed" > "$2"; return 3; }
  printf '%s\n' "$r" | "$PY" -I "$EXTRACT" absent "$chart/files/tier-realm-import.py" > "$2"
}
absent_on "" "$TMP/c1a.out"; rc=$?
ok "1a default render: no broker key, env or marker" "$rc" "$(grep '^bad' "$TMP/c1a.out" | tr '\n' ';')"
reset_fixture; NOPARENT=1; fixture "$TMP/fx0.yaml"
absent_on "$TMP/fx0.yaml" "$TMP/c1b.out"; rc=$?
n="$(sed -n 's/^import scripts read: \([0-9]*\)$/\1/p' "$TMP/c1b.out")"
ok "1b replica-on, no parent: no broker key, env or marker, and the import script read" \
  "$([ "$rc" = 0 ] && [ "${n:-0}" -ge 1 ] && echo 0 || echo 1)" "rc=$rc scripts=${n:-none} $(grep '^bad' "$TMP/c1b.out" | tr '\n' ';')"
# The same check must fail where parents are declared, on all three counts.
reset_fixture; fixture "$TMP/fx1.yaml"
absent_on "$TMP/fx1.yaml" "$TMP/c1c.out"; rc=$?
n="$(grep -c -E '^bad no (ConfigMap key tier-broker.json|broker env in any pod|broker marker in a ConfigMap value or command) \(' "$TMP/c1c.out")"
ok "1c with parents declared the check fails on key, env and marker" \
  "$([ "$rc" = 1 ] && [ "$n" = 3 ] && echo 0 || echo 1)" "rc=$rc bad=$n"
# And it must see the import script's own text: a broker marker planted in
# the script file (1d), and a line the render adds to the script (1e), each
# fail it with no parent declared.
plant_chart() {  # $1 = folder; a copy of the chart to plant in
  mkdir -p "$1" && cp -R "$CHART/." "$1/"
}
plant_chart "$TMP/plant-d"
printf '%s\n' "# openddil-parent-link" >> "$TMP/plant-d/files/tier-realm-import.py"
absent_on "$TMP/fx0.yaml" "$TMP/c1d.out" "$TMP/plant-d"; rc=$?
ok "1d a broker marker in the import script fails the check" \
  "$([ "$rc" = 1 ] && grep -q '^bad import script text .*openddil-parent-link' "$TMP/c1d.out" && echo 0 || echo 1)" "rc=$rc"
plant_chart "$TMP/plant-e"
"$PY" -I -c 'import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
a = "{{- $root.Files.Get \"files/tier-realm-import.py\" | nindent 4 }}"
assert s.count(a) == 1
open(p, "w", encoding="utf-8").write(s.replace(a, a + "\n    # added by the render"))' "$TMP/plant-e/templates/tier-identity.yaml"
absent_on "$TMP/fx0.yaml" "$TMP/c1e.out" "$TMP/plant-e"; rc=$?
ok "1e a line the render adds to the import script fails the check" \
  "$([ "$rc" = 1 ] && grep -q '^bad import script text .*differs from the chart' "$TMP/c1e.out" && echo 0 || echo 1)" "rc=$rc"

# ---- cases 2 to 4 on the new chart -----------------------------------------
CASES="2a 2b 2c 2d 2e 2f 2g 2h 2i 2j 2k 2l 2m 2n 3 4"
for c in $CASES; do
  if "case_$c" "$CHART"; then ok "case $c" 0 ""; else
    detail=""
    case "$c" in 3) detail="$(grep '^bad' "$TMP/c3.out" | tr '\n' ';')" ;; 4) detail="$(grep '^bad' "$TMP/c4.out" | tr '\n' ';')" ;; esac
    ok "case $c" 1 "$detail"
  fi
done

# ---- case 5: the import step -----------------------------------------------
IMPORT="$HERE/../../openddil-demo/files/tier-realm-import.py"
[ -f "$IMPORT" ] || IMPORT="$CHART/files/tier-realm-import.py"
WORK="$TMP/import"; mkdir -p "$WORK"
BUNDLE_REALM='{"realm":"openddil","clients":[__TIER_CLIENTS__{"clientId":"openddil-pep"}],"users":[
  {"id":"11111111-1111-1111-1111-111111111111","username":"alice","attributes":{"home_tiers":["edge-a"]},"credentials":[{"type":"password","value":"x"}]},
  {"id":"22222222-2222-2222-2222-222222222222","username":"bob","attributes":{"home_tiers":["region-a"]},"credentials":[{"type":"password","value":"y"}]}]}'
printf '%s' "$BUNDLE_REALM" > "$WORK/realm.json"
printf '%s' '{"realm":"openddil","authenticationFlows":[],"clients":[__TIER_CLIENTS__{"clientId":"openddil-pep"}],"users":[{"id":"11111111-1111-1111-1111-111111111111","username":"alice"}]}' > "$WORK/realm-flows.json"
printf '%s' '{"clientId":"openddil-pep-region-a","secret":"__PEP_CLIENT_SECRET__","publicClient":false},' > "$WORK/tier-client.json"
printf '%s' '["edge-a","edge-b","region-a","region-b"]' > "$WORK/known.json"

run_import() {  # $1 = script, $2 = realm, $3 = out, rest = extra env assignments
  local script="$1" realm="$2" out="$3"; shift 3
  env -i PATH="$PATH" OPENDDIL_TIER_ID=region-a OPENDDIL_PEP_CLIENT_SECRET=test-pep \
    OPENDDIL_SSO_IDLE_SECONDS=100 OPENDDIL_SSO_MAX_SECONDS=200 OPENDDIL_LOGIN_THEME=openddil "$@" \
    "$PY" -I "$script" "$realm" "$WORK/tier-client.json" "$WORK/known.json" - "$out"
}

reset_fixture; fixture "$TMP/fx.yaml"
render_to "$CHART" "$TMP/fx.yaml" cm t-tier-keycloak-region-a tier-broker.json > "$WORK/region.broker.json"
render_to "$CHART" "$TMP/fx.yaml" cm t-tier-keycloak-edge-a tier-broker.json > "$WORK/edge.broker.json"
if [ -s "$WORK/region.broker.json" ] && [ -s "$WORK/edge.broker.json" ]; then
  "$PY" -I "$EXTRACT" merge "$WORK/region.broker.json" "$WORK/edge.broker.json" > "$WORK/both.broker.json"
else
  echo "FAIL 5 setup: the render holds no tier-broker.json"; FAIL=1
  : > "$WORK/both.broker.json"
fi

if [ -n "$BASE_CHART" ]; then
  run_import "$BASE_CHART/files/tier-realm-import.py" "$WORK/realm.json" "$WORK/out.base.json" > "$WORK/stdout.base" 2>&1
  run_import "$IMPORT" "$WORK/realm.json" "$WORK/out.new.json" > "$WORK/stdout.new" 2>&1
  ok "5i no broker input: output and summary equal the base script's" \
    "$(cmp -s "$WORK/out.base.json" "$WORK/out.new.json" && cmp -s "$WORK/stdout.base" "$WORK/stdout.new" && [ -s "$WORK/out.new.json" ] && echo 0 || echo 1)" "differs"
else
  echo "SKIP 5i: base commit $BASE_REF not present; not counted as a pass"
  SKIPPED=$((SKIPPED + 1))
fi

run_import "$IMPORT" "$WORK/realm.json" "$WORK/out.broker.json" \
  OPENDDIL_TIER_BROKER="$WORK/both.broker.json" \
  OPENDDIL_BROKER_CLIENT_SECRET_0=test-broker-0 OPENDDIL_PARENT_CLIENT_SECRET=test-parent \
  > "$WORK/stdout.broker" 2>&1
rc=$?
verdict="$("$PY" -I "$EXTRACT" check-import "$WORK/out.broker.json" "$WORK/stdout.broker")"
ok "5ii broker input: 1 + n clients, provider, mappers, flow, protocol mapper, no placeholder" \
  "$([ "$rc" = 0 ] && [ -z "$verdict" ] && echo 0 || echo 1)" "rc=$rc $verdict"

out="$(run_import "$IMPORT" "$WORK/realm.json" "$WORK/out.bad.json" \
  OPENDDIL_TIER_BROKER="$WORK/both.broker.json" \
  OPENDDIL_BROKER_CLIENT_SECRET_0='bad|value' OPENDDIL_PARENT_CLIENT_SECRET=test-parent 2>&1)"; rc=$?
ok "5iii bad-charset child credential refused, named, never echoed" \
  "$([ "$rc" != 0 ] && echo "$out" | grep -q 'OPENDDIL_BROKER_CLIENT_SECRET_0' && ! echo "$out" | grep -q 'bad|value' && [ ! -e "$WORK/out.bad.json" ] && echo 0 || echo 1)" "rc=$rc"

out="$(run_import "$IMPORT" "$WORK/realm-flows.json" "$WORK/out.flows.json" \
  OPENDDIL_TIER_BROKER="$WORK/both.broker.json" \
  OPENDDIL_BROKER_CLIENT_SECRET_0=test-broker-0 OPENDDIL_PARENT_CLIENT_SECRET=test-parent 2>&1)"; rc=$?
ok "5iv a bundle already carrying authenticationFlows is refused" \
  "$([ "$rc" != 0 ] && echo "$out" | grep -q 'authenticationFlows' && [ ! -e "$WORK/out.flows.json" ] && echo 0 || echo 1)" "rc=$rc"

# ---- case 6: red check on the base chart ------------------------------------
if [ -n "$BASE_CHART" ]; then
  total=0; failing=0
  for c in $CASES; do
    total=$((total + 1))
    if "case_$c" "$BASE_CHART"; then echo "  (red) case $c PASSED on the base chart"; else failing=$((failing + 1)); fi
  done
  echo "red: $failing of $total cases fail on the base chart"
  ok "6 every case fails on the base chart" "$([ "$failing" = "$total" ] && echo 0 || echo 1)" "$((total - failing)) passed there"
else
  echo "SKIP 6: base commit $BASE_REF not present; not counted as a pass"
  SKIPPED=$((SKIPPED + 1))
fi

[ "$SKIPPED" = 0 ] || echo "skipped: $SKIPPED group(s), not counted as passes"
[ "$FAIL" = 0 ] && echo "OVERALL PASS" || echo "OVERALL FAIL"
exit "$FAIL"
