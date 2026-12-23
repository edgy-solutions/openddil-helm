#!/usr/bin/env bash
# ===========================================================================
# test_pep_gateway_image_render.sh -- releasability.pep.gatewayImage.
#
# The PEP containers (the hub's and each tier's) run the stock python image
# by default. With releasability.pep.gatewayImage.enabled they run the built
# gateway image instead; the source still comes from the bundle and the
# command is unchanged. Every render is piped from `helm template` into a
# python reader or held in a shell variable; none is written to a file.
#
# Cases (per shape where noted):
#   G0  nothing rolls: the off render equals BASE_CHART's, as raw text
#       (NOT RUN without BASE_CHART). The realm shape is compared parsed,
#       without the values of one credential every render generates anew.
#   G1  every container named pep runs the gateway image, and their count is
#       the one typed for the shape (a count of 0 fails)
#   G2  nothing else moves: with the pep images put back, the on and off
#       renders are equal; the containers typed for the shape (the two realm
#       init steps, the exercise control adapter) are rendered and still use
#       the stock image
#   G3  every pep container keeps its command, its /app mount and its bundle
#       init container
#   G4  a tag instead of a digest; with both, the digest wins
#   G5  global registry and prefix apply
#   G6  refusals: no pin, a string for the switch, no name
#   G7  off with a digest set equals the plain off render
#   G8  defaults: the switch does nothing where no PEP renders
#
# Exit: 0 all pass, 1 a failure, 2 not run (no helm, or no PyYAML).
# Env: CHART (default ../../openddil-demo), BASE_CHART (optional).
# ===========================================================================
set -u
export KUBECONFIG=/dev/null

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
BASE_CHART="${BASE_CHART:-}"
FIXTURE="$HERE/../produces-fixture-values.yaml"

command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

DIGEST="sha256:$(printf 'a%.0s' $(seq 1 64))"
TAG="sha-0000000"
GW="ghcr.io/edgy-solutions/openddil/gateway"
ON_ARGS=(--set releasability.pep.gatewayImage.enabled=true --set "releasability.pep.gatewayImage.digest=$DIGEST")

# shape name -> helm args, and the number of pep containers it renders. The
# exercise shape also renders the exercise control adapter, and the realm shape
# the two realm init steps (the users merge at the hub, the import at a tier
# with an identity replica); all three must stay on the stock image (G2 sees
# one move if the helper reaches it). The args are split on spaces, with
# globbing off, so no value holds a space.
REALM_EDGES='[{"id":"edge-01","region":"region-east","udpPort":62040,"publicOrigin":"http://edge-01.example.test","identity":{"replica":true}}]'
REALM_USERS='"[{\"id\":\"00000000-0000-4000-8000-000000000001\",\"username\":\"extra-user\"}]"'
declare -A SHAPE_ARGS=(
  [hub]="--set releasability.enabled=true"
  [tiers]="--set releasability.enabled=true --set tierNode.enabled=true"
  [fixture]="-f $FIXTURE"
  [exercise]="--set releasability.enabled=true --set exerciseControl.enabled=true --set exerciseControl.adapter.endpoint=http://adapter.invalid:8080"
  [realm]="--set releasability.enabled=true --set tierNode.enabled=true --set releasability.keycloak.enabled=true --set releasability.oidc.enabled=true --set-json edges=$REALM_EDGES --set-json releasability.deploymentLayer.realmUsersJson=$REALM_USERS"
  [defaults]=""
)
declare -A SHAPE_PEPS=([hub]=1 [tiers]=6 [fixture]=2 [exercise]=1 [realm]=4 [defaults]=0)
# shape name -> containers that must be rendered on the stock image with the switch on
declare -A SHAPE_STOCK=([hub]="" [tiers]="" [fixture]="" [exercise]="exercise-control" [realm]="merge-realm-users,import-realm")

FAIL=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; FAIL=$((FAIL + 1)); }

# render <chart> <args...>: stdout only, raw text.
render() { local c="$1"; shift; helm template t "$c" "$@" 2>/dev/null; }

# Reader: argv[1] = mode, argv[2] = extra; the render comes on stdin.
READER='
import sys, json, yaml
mode = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]

# The admin credential of a tier identity replica is generated anew by every
# render, so two renders of the same chart never agree on it. Its values are
# left out of every comparison; the object itself is still compared.
for d in docs:
    if d.get("kind") == "Secret" and "-tier-keycloak-admin-" in d["metadata"]["name"]:
        d["data"] = sorted(d.get("data") or {})

def pods(d):
    spec = (((d.get("spec") or {}).get("template") or {}).get("spec")) or {}
    return spec

def peps(docs):
    out = []
    for d in docs:
        for c in pods(d).get("containers") or []:
            if c.get("name") == "pep":
                out.append((d, c))
    return out

if mode == "images":
    print(json.dumps(sorted(c["image"] for _, c in peps(docs))))
elif mode == "g3":
    bad = []
    n = 0
    for d, c in peps(docs):
        n += 1
        who = d["metadata"]["name"]
        if c.get("command") != ["python", "-u", "/app/pep.py"]:
            bad.append(who + ": command " + str(c.get("command")))
        if "/app" not in [m.get("mountPath") for m in c.get("volumeMounts") or []]:
            bad.append(who + ": no /app mount")
        if not pods(d).get("initContainers"):
            bad.append(who + ": no init container")
    print(json.dumps({"n": n, "bad": bad}))
elif mode == "g2":
    # stdin: the on render; argv[2]: a pipe path carrying the off docs as JSON
    off = json.load(open(sys.argv[2]))
    want = {}
    for d in off:
        for c in pods(d).get("containers") or []:
            if c.get("name") == "pep":
                want[d["metadata"]["name"] + "/" + d["kind"]] = c["image"]
    for d, c in peps(docs):
        c["image"] = want[d["metadata"]["name"] + "/" + d["kind"]]
    stock = sorted({
        c["name"] for d in docs
        for c in (pods(d).get("initContainers") or []) + (pods(d).get("containers") or [])
        if str(c.get("image", "")).startswith("python")
    })
    print(json.dumps({"equal": docs == off, "stock": stock}))
elif mode == "dump":
    print(json.dumps(docs))
'

images() { "$PY" -c "$READER" images; }

for shape in hub tiers fixture exercise realm defaults; do
  # shellcheck disable=SC2206
  set -f; args=(${SHAPE_ARGS[$shape]}); set +f
  OFF="$(render "$CHART" "${args[@]}")"
  ON="$(render "$CHART" "${args[@]}" "${ON_ARGS[@]}")"
  [ -n "$OFF" ] || { fail "render $shape: off render is empty"; continue; }

  # G0
  if [ -n "$BASE_CHART" ]; then
    BASE="$(render "$BASE_CHART" "${args[@]}")"
    if [ "$shape" = realm ]; then
      # parsed, with the generated credential's values left out (see the reader)
      if [ -n "$BASE" ] && [ "$(printf '%s' "$OFF" | "$PY" -c "$READER" dump)" = "$(printf '%s' "$BASE" | "$PY" -c "$READER" dump)" ]; then
        pass "G0 $shape: off render equals BASE_CHART's (parsed; the generated admin credential's values not compared)"
      else fail "G0 $shape: off render differs from BASE_CHART's"; fi
    elif [ "$OFF" = "$BASE" ]; then pass "G0 $shape: off render equals BASE_CHART's"; else fail "G0 $shape: off render differs from BASE_CHART's"; fi
  else
    echo "NOT RUN G0 $shape: set BASE_CHART to compare with another chart"
  fi

  if [ "$shape" = defaults ]; then
    # G8
    n="$(printf '%s' "$ON" | "$PY" -c "$READER" images | "$PY" -c 'import sys,json; print(len(json.load(sys.stdin)))')"
    if [ -n "$ON" ] && [ "$n" = 0 ] && [ "$ON" = "$OFF" ]; then pass "G8 defaults: ON renders, no pep container, equals the plain render"
    else fail "G8 defaults: ON empty=$([ -z "$ON" ] && echo yes || echo no) peps=$n equal=$([ "$ON" = "$OFF" ] && echo yes || echo no)"; fi
    continue
  fi

  want="${SHAPE_PEPS[$shape]}"
  # G1
  imgs="$(printf '%s' "$ON" | images)"
  ok="$(printf '%s' "$imgs" | "$PY" -c '
import sys, json
imgs = json.load(sys.stdin)
want, n, img = sys.argv[1], int(sys.argv[2]), sys.argv[3]
print("ok" if n > 0 and len(imgs) == n and all(i == img for i in imgs) else "bad %d %s" % (len(imgs), sorted(set(imgs))))
' "$want" "$want" "$GW@$DIGEST")"
  if [ "$ok" = ok ]; then pass "G1 $shape: $want pep container(s) run the gateway image"; else fail "G1 $shape: expected $want at $GW@$DIGEST, got $ok"; fi

  # G2
  g2="$(printf '%s' "$ON" | "$PY" -c "$READER" g2 <(printf '%s' "$OFF" | "$PY" -c "$READER" dump))"
  g2ok="$(printf '%s' "$g2" | "$PY" -c '
import sys, json
r = json.load(sys.stdin)
shape = sys.argv[1]
need = [n for n in sys.argv[2].split(",") if n]
missing = [n for n in need if n not in r["stock"]]
print("ok" if r["equal"] and (shape != "tiers" or r["stock"]) and not missing else "bad equal=%s stock=%s not on the stock image=%s" % (r["equal"], r["stock"], missing))
' "$shape" "${SHAPE_STOCK[$shape]}")"
  if [ "$g2ok" = ok ]; then pass "G2 $shape: nothing but the pep images moves ($(printf '%s' "$g2" | "$PY" -c 'import sys,json; print(",".join(json.load(sys.stdin)["stock"]) or "no stock-image container")'))"
  else fail "G2 $shape: $g2ok"; fi

  # G3
  g3="$(printf '%s' "$ON" | "$PY" -c "$READER" g3)"
  g3ok="$(printf '%s' "$g3" | "$PY" -c '
import sys, json
r = json.load(sys.stdin)
want = int(sys.argv[1])
print("ok" if r["n"] == want and not r["bad"] else "bad n=%d %s" % (r["n"], r["bad"]))
' "$want")"
  if [ "$g3ok" = ok ]; then pass "G3 $shape: command, /app mount and bundle init kept on $want pep container(s)"; else fail "G3 $shape: $g3ok"; fi
done

HUB=(--set releasability.enabled=true)
OFFHUB="$(render "$CHART" "${HUB[@]}")"

# G4
t="$(render "$CHART" "${HUB[@]}" --set releasability.pep.gatewayImage.enabled=true --set "releasability.pep.gatewayImage.tag=$TAG" | images)"
if [ "$t" = "[\"$GW:$TAG\"]" ]; then pass "G4 hub: a tag alone gives $GW:$TAG"; else fail "G4 hub: tag alone gave $t"; fi
b="$(render "$CHART" "${HUB[@]}" "${ON_ARGS[@]}" --set "releasability.pep.gatewayImage.tag=$TAG" | images)"
if [ "$b" = "[\"$GW@$DIGEST\"]" ]; then pass "G4 hub: with both set the digest wins"; else fail "G4 hub: both set gave $b"; fi

# G5
r5="$(render "$CHART" "${HUB[@]}" "${ON_ARGS[@]}" --set global.imageRegistry=registry.example --set global.imagePrefix=mirror/openddil | images)"
if [ "$r5" = "[\"registry.example/mirror/openddil/gateway@$DIGEST\"]" ]; then pass "G5 hub: registry and prefix apply"; else fail "G5 hub: got $r5"; fi

# G6: non-zero exit AND the words on stderr
refuse() { # label, words (space-separated, all must appear), helm args...
  local label="$1" words="$2" err rc w ok=1
  shift 2
  err="$(helm template t "$CHART" "${HUB[@]}" "$@" 2>&1 >/dev/null)"; rc=$?
  for w in $words; do printf '%s' "$err" | grep -qF -- "$w" || ok=0; done
  if [ "$rc" -ne 0 ] && [ "$ok" = 1 ]; then pass "G6 $label"; else fail "G6 $label (rc=$rc, wanted: $words)"; fi
}
refuse "no digest and no tag is refused" "releasability.pep.gatewayImage digest" \
  --set releasability.pep.gatewayImage.enabled=true
refuse "the string false is refused" "releasability.pep.gatewayImage.enabled" \
  --set-string releasability.pep.gatewayImage.enabled=false
refuse "the string true is refused" "releasability.pep.gatewayImage.enabled" \
  --set-string releasability.pep.gatewayImage.enabled=true --set "releasability.pep.gatewayImage.digest=$DIGEST"
refuse "an empty name is refused" "releasability.pep.gatewayImage.name" \
  "${ON_ARGS[@]}" --set releasability.pep.gatewayImage.name=

# G7
g7="$(render "$CHART" "${HUB[@]}" --set releasability.pep.gatewayImage.enabled=false --set "releasability.pep.gatewayImage.digest=$DIGEST")"
if [ -n "$g7" ] && [ "$g7" = "$OFFHUB" ]; then pass "G7 hub: off with a digest set equals the plain off render"; else fail "G7 hub: differs from the plain off render"; fi

echo
if [ "$FAIL" -eq 0 ]; then echo "test_pep_gateway_image_render.sh: ALL PASS"; else echo "test_pep_gateway_image_render.sh: $FAIL FAILED"; fi
[ "$FAIL" -eq 0 ]
