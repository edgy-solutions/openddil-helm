#!/usr/bin/env bash
# =============================================================================
# check-entity-assignment.sh — does the render actually carry the DIS entity
# allow-list that sensorIngest.entityAssignment declares?
# =============================================================================
#
# WHY THIS EXISTS
# ---------------
# templates/edge.yaml validates sensorIngest.entityAssignment (values.yaml)
# at render time and groups it per edge, but a render-time `fail` only ever
# catches a MALFORMED map — not a correctly-shaped map that quietly renders
# the wrong thing (an id dropped from every sidecar, or one id copied into
# two). This independently re-derives the map from the merged values files
# and asserts the render agrees with it.
#
# USAGE
#   scripts/check-entity-assignment.sh <chart-dir> [helm template args...]
#   e.g. scripts/check-entity-assignment.sh ./openddil-demo -n openddil \
#          -f base.yaml -f site.yaml
#
# The map itself is read from the merged -f/--values files, IN THE ORDER
# GIVEN — the last file that sets sensorIngest.entityAssignment wins, same as
# Helm's own "a later -f file's list fully replaces an earlier one" for this
# key (it is one list, not a per-element deep merge). A file that never
# mentions the key does not touch whatever an earlier file set. If no -f
# file sets it, the chart's own values.yaml default applies.
#
# WHAT THIS CHECKS (all must hold). The fallback edge is
# sensorIngest.unassignedEdge, read from the same files, last wins; it is
# the one sidecar that carries a deny list instead of an admit list.
#   1. the union of every rendered DIS_ADMITTED_ENTITY_IDS == the ids
#      assigned to the non-fallback edges
#   2. no id is rendered into more than one admit list
#   3. every non-fallback sensor-ingest Deployment carries the admit env iff
#      the map is non-empty (empty map -> no sidecar carries any admit or
#      deny env; non-empty -> every listed edge does)
#   4. the fallback edge carries no DIS_ADMITTED_ENTITY_IDS, and its
#      DIS_DENIED_ENTITY_IDS == the ids assigned to the other edges (absent
#      when that set is empty -- its own entries, if any, are not denied)
#   5. no other edge carries DIS_DENIED_ENTITY_IDS
#   6. every sidecar's DIS_NON_ASSET_SOURCES agrees with
#      sensorIngest.nonAssetSources (absent iff the list is empty; a source
#      with no site is `*:<app>[:<kind>]`)
#
# RULES MODE. When sensorIngest.assignment.rules is non-empty the chart
# renders no per-edge id list at all, so checks 1-5 have nothing to compare
# and would pass vacuously. The checker recognises the mode (any sidecar
# carrying DIS_ASSIGNMENT_RULES, or rules in the values) and checks instead:
#   a. the mode in the render and in the values agree
#   b. every sidecar carries DIS_ASSIGNMENT_RULES, all identical, equal to
#      the rules in the values, and the same DIS_FALLBACK_EDGE as the values
#   c. no sidecar carries DIS_ADMITTED_ENTITY_IDS or DIS_DENIED_ENTITY_IDS
#   d. check 6 above
# and reports "rules mode" in its OK line.
#
# TESTABILITY
# -----------
# Set CHECK_ENTITY_ASSIGNMENT_RENDER_FILE to a path holding a pre-rendered
# manifest to check that file instead of invoking `helm template` — the
# expected map is still read from the -f files given on the command line.
# This is the seam the tampered-render tests use to prove disagreement is
# actually caught, without needing a template defect to produce one.
#
# NO RENDER ON DISK. The render, or the file handed in, is held in a
# variable and given to the reader on stdin; nothing is written to a file.
# A render carries every Secret the values give it, and a temp file made
# here lands in whatever folder TMPDIR names, a test's own included.
# The same holds for the render's error text, which can quote template
# lines: when the render fails, it is run again and its last five error
# lines are passed to stderr through a pipe. No temp file is made at all.
#
# EXIT
#   0  the render agrees with the map
#   1  it does not; each disagreement is listed
#   3  NOT RUN: the render failed, or produced no sensor-ingest Deployments.
#      Zero Deployments is not "nothing to disagree with"; it is a render
#      that measured nothing.
# =============================================================================
set -uo pipefail

if [ $# -lt 1 ] || [ ! -d "$1" ]; then
  echo "usage: $0 <chart-dir> [helm template args...]" >&2
  exit 3
fi
chart="$1"; shift

PY=$(command -v python3 || command -v python || echo py)

# -- which -f/--values files were given, in order (last wins) --------------
valuefiles=()
i=0
while [ $i -lt $# ]; do
  idx=$((i + 1))
  arg="${!idx}"
  case "$arg" in
    -f|--values)
      nidx=$((idx + 1))
      valuefiles+=("${!nidx}")
      i=$((i + 2))
      ;;
    --values=*)
      valuefiles+=("${arg#--values=}")
      i=$((i + 1))
      ;;
    *)
      i=$((i + 1))
      ;;
  esac
done

if [ -n "${CHECK_ENTITY_ASSIGNMENT_RENDER_FILE:-}" ]; then
  render=$(cat -- "$CHECK_ENTITY_ASSIGNMENT_RENDER_FILE") \
    || { echo "NOT RUN: cannot read $CHECK_ENTITY_ASSIGNMENT_RENDER_FILE" >&2; exit 3; }
elif ! render=$(helm template entity-assignment-check "$chart" "$@" 2>/dev/null); then
  echo "NOT RUN: helm template failed:" >&2
  # The error text from the same render run again, through a pipe and the render guard's own Secret
  # filter, never in a file: a caller's flag or a template's fail message can put rendered text in
  # it. The filter is loaded in a subshell, so its folder and its exit trap end there; when it
  # cannot be loaded, no error text is printed. At most the last five lines the filter keeps.
  ( . "$(dirname -- "${BASH_SOURCE[0]}")/lib/render-secrets.sh" \
      || { echo "(the error text is not printed: the Secret filter could not be loaded)"; exit 3; }
    helm template entity-assignment-check "$chart" "$@" 2>&1 >/dev/null | drop_secrets | tail -5
  ) >&2
  exit 3
fi

IFS= read -r -d '' EA_PY <<'PYEOF' || true
import collections
import re
import sys

import yaml

render_path = sys.argv[1]  # "-": the render comes on stdin
chart_values_path = sys.argv[2]
value_file_paths = sys.argv[3:]

ENTITY_RE = re.compile(r"^dis:[0-9]+:[0-9]+:[0-9]+$")


def read_key(path, key, default):
    """(present, value) for sensorIngest.<key>; see read_entity_assignment."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            doc = yaml.safe_load(f) or {}
    except FileNotFoundError:
        print(f"NOT RUN: values file not found: {path}", file=sys.stderr)
        sys.exit(3)
    sensor = doc.get("sensorIngest")
    if not isinstance(sensor, dict) or key not in sensor:
        return False, None
    return True, (sensor[key] or default)


def merged_key(key, default):
    present, value = read_key(chart_values_path, key, default)
    value = value if present else default
    for path in value_file_paths:
        p, v = read_key(path, key, default)
        if p:
            value = v
    return value


def read_entity_assignment(path):
    """(present, value). `present` is False when the file does not set
    sensorIngest.entityAssignment at all -- that must not be confused with
    an explicit empty list, which IS a value and must win over an earlier
    file's non-empty one."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            doc = yaml.safe_load(f) or {}
    except FileNotFoundError:
        print(f"NOT RUN: values file not found: {path}", file=sys.stderr)
        sys.exit(3)
    sensor = doc.get("sensorIngest")
    if not isinstance(sensor, dict) or "entityAssignment" not in sensor:
        return False, None
    return True, (sensor["entityAssignment"] or [])


present, entity_map = read_entity_assignment(chart_values_path)
if not present:
    entity_map = []
for path in value_file_paths:
    p, v = read_entity_assignment(path)
    if p:
        entity_map = v

for entry in entity_map:
    if not isinstance(entry, dict) or "id" not in entry or "edge" not in entry:
        print(f"NOT RUN: malformed sensorIngest.entityAssignment entry: {entry!r}",
              file=sys.stderr)
        sys.exit(3)

unassigned_edge = merged_key("unassignedEdge", "")
non_asset = merged_key("nonAssetSources", [])


def source_token(src):
    site = "*" if src.get("site") is None else f"{int(src['site'])}"
    t = f"{site}:{int(src['application'])}"
    if src.get("kind") is not None:
        t += f":{int(src['kind'])}"
    return t


expected_sources = ",".join(sorted(source_token(x) for x in non_asset))
fallback_suffix = f"-sensor-ingest-{unassigned_edge}" if unassigned_edge else None
# ids owned by a listed (non-fallback) edge
expected_ids = {e["id"] for e in entity_map if e["edge"] != unassigned_edge}

if render_path == "-":
    docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
else:
    with open(render_path, "r", encoding="utf-8") as f:
        docs = [d for d in yaml.safe_load_all(f) if d]

sensor_deploys = []
for d in docs:
    if d.get("kind") != "Deployment":
        continue
    name = (d.get("metadata") or {}).get("name", "")
    if "-sensor-ingest-" not in name:
        continue
    containers = (((d.get("spec") or {}).get("template") or {})
                  .get("spec", {}).get("containers", []))
    for c in containers:
        if c.get("name") == "sensor-ingest":
            sensor_deploys.append((name, c))
            break

if not sensor_deploys:
    print("NOT RUN: the render produced no sensor-ingest Deployments.", file=sys.stderr)
    sys.exit(3)

def merged_assignment():
    """sensorIngest.assignment across the files: a dict, so Helm merges it
    key by key -- the last file to set `rules` (or `fallbackEdge`) wins."""
    out = {"rules": [], "fallbackEdge": ""}
    for path in [chart_values_path] + value_file_paths:
        with open(path, "r", encoding="utf-8") as fh:
            doc = yaml.safe_load(fh) or {}
        a = (doc.get("sensorIngest") or {}).get("assignment")
        if isinstance(a, dict):
            for k in out:
                if k in a:
                    out[k] = a[k] or ([] if k == "rules" else "")
    return out


import json

envs = {}
for name, c in sensor_deploys:
    envs[name] = {e.get("name"): e.get("value") for e in (c.get("env") or [])}
assign = merged_assignment()
render_rules_mode = any("DIS_ASSIGNMENT_RULES" in e for e in envs.values())
values_rules_mode = len(assign["rules"]) > 0

if render_rules_mode or values_rules_mode:
    fail = False
    if render_rules_mode != values_rules_mode:
        print(f"FAIL: rules mode in the render is {render_rules_mode} but "
              f"sensorIngest.assignment.rules says {values_rules_mode}")
        sys.exit(1)
    if entity_map:
        print("FAIL: sensorIngest.entityAssignment is set in rules mode; "
              "one model per deployment")
        fail = True
    want_rules = assign["rules"]
    seen_rules = {}
    for name, env in sorted(envs.items()):
        raw = env.get("DIS_ASSIGNMENT_RULES")
        if raw is None:
            print(f"FAIL: {name} carries no DIS_ASSIGNMENT_RULES in rules mode")
            fail = True
            continue
        try:
            got = json.loads(raw)
        except ValueError:
            print(f"FAIL: {name} DIS_ASSIGNMENT_RULES is not JSON")
            fail = True
            continue
        seen_rules[name] = raw
        if got != want_rules:
            print(f"FAIL: {name} DIS_ASSIGNMENT_RULES differs from "
                  f"sensorIngest.assignment.rules")
            fail = True
        if env.get("DIS_FALLBACK_EDGE") != assign["fallbackEdge"]:
            print(f"FAIL: {name} DIS_FALLBACK_EDGE {env.get('DIS_FALLBACK_EDGE')!r} != "
                  f"{assign['fallbackEdge']!r} from sensorIngest.assignment.fallbackEdge")
            fail = True
        for bad in ("DIS_ADMITTED_ENTITY_IDS", "DIS_DENIED_ENTITY_IDS"):
            if bad in env:
                print(f"FAIL: {name} carries {bad} in rules mode")
                fail = True
    if len(set(seen_rules.values())) > 1:
        print("FAIL: sidecars do not carry identical DIS_ASSIGNMENT_RULES")
        fail = True
    for name, env in sorted(envs.items()):
        if (env.get("DIS_NON_ASSET_SOURCES") or "") != expected_sources:
            print(f"FAIL: {name} DIS_NON_ASSET_SOURCES {env.get('DIS_NON_ASSET_SOURCES')!r} != "
                  f"{expected_sources!r} from sensorIngest.nonAssetSources")
            fail = True
    if fail:
        sys.exit(1)
    print(f"OK: rules mode: {len(envs)} sensor-ingest Deployment(s) carry the same "
          f"{len(want_rules)} assignment rule(s) and fallback edge "
          f"{assign['fallbackEdge']!r}; no admit or deny env.")
    sys.exit(0)

rendered = {}  # name -> (has_env, set(ids)); non-fallback edges only
fallback = {}  # name -> (admit raw, deny raw)
sources_seen = {}
fail = False
for name, c in sensor_deploys:
    env = {e.get("name"): e.get("value") for e in (c.get("env") or [])}
    raw = env.get("DIS_ADMITTED_ENTITY_IDS")
    sources_seen[name] = env.get("DIS_NON_ASSET_SOURCES")
    if fallback_suffix and name.endswith(fallback_suffix):
        fallback[name] = (raw, env.get("DIS_DENIED_ENTITY_IDS"))
        continue
    if env.get("DIS_DENIED_ENTITY_IDS") is not None:
        print(f"FAIL: {name} carries DIS_DENIED_ENTITY_IDS but is not the "
              f"fallback edge (sensorIngest.unassignedEdge={unassigned_edge!r})")
        fail = True
    ids = set(raw.split(",")) if raw else set()
    rendered[name] = (raw is not None, ids)

if fallback_suffix and not fallback:
    print(f"NOT RUN: no sensor-ingest Deployment for unassignedEdge "
          f"{unassigned_edge!r}.", file=sys.stderr)
    sys.exit(3)

rendered_union = set()
for _name, (_has_env, ids) in rendered.items():
    rendered_union |= ids

missing = expected_ids - rendered_union
extra = rendered_union - expected_ids
if missing:
    print(f"FAIL: id(s) in sensorIngest.entityAssignment but rendered into no sidecar: "
          f"{sorted(missing)}")
    fail = True
if extra:
    print(f"FAIL: id(s) rendered into a sidecar but not in sensorIngest.entityAssignment: "
          f"{sorted(extra)}")
    fail = True

seen_in = collections.defaultdict(list)
for name, (_has_env, ids) in rendered.items():
    for entity_id in ids:
        seen_in[entity_id].append(name)
dupes = {eid: names for eid, names in seen_in.items() if len(names) > 1}
for eid, names in sorted(dupes.items()):
    print(f"FAIL: id {eid!r} is rendered into more than one sidecar: {sorted(names)}")
    fail = True

map_nonempty = len(entity_map) > 0
for name, (has_env, _ids) in sorted(rendered.items()):
    if map_nonempty and not has_env:
        print(f"FAIL: {name} carries no DIS_ADMITTED_ENTITY_IDS although "
              f"sensorIngest.entityAssignment is non-empty")
        fail = True
    if not map_nonempty and has_env:
        print(f"FAIL: {name} carries DIS_ADMITTED_ENTITY_IDS although "
              f"sensorIngest.entityAssignment is empty")
        fail = True

for name, (admit_raw, deny_raw) in sorted(fallback.items()):
    if admit_raw is not None:
        print(f"FAIL: fallback {name} carries DIS_ADMITTED_ENTITY_IDS; it must "
              f"carry a deny list (or nothing)")
        fail = True
    got = set(deny_raw.split(",")) if deny_raw else set()
    if got != expected_ids:
        print(f"FAIL: fallback {name} DIS_DENIED_ENTITY_IDS {sorted(got)} != "
              f"ids assigned to the other edges {sorted(expected_ids)}")
        fail = True
    if not expected_ids and deny_raw is not None:
        print(f"FAIL: fallback {name} carries an empty DIS_DENIED_ENTITY_IDS; "
              f"it must be absent when no other edge has ids")
        fail = True

for name, got_sources in sorted(sources_seen.items()):
    if (got_sources or "") != expected_sources:
        print(f"FAIL: {name} DIS_NON_ASSET_SOURCES {got_sources!r} != "
              f"{expected_sources!r} from sensorIngest.nonAssetSources")
        fail = True

if fail:
    sys.exit(1)

print(f"OK: {len(sensor_deploys)} sensor-ingest Deployment(s), "
      f"{len(rendered_union)} id(s), agree with sensorIngest.entityAssignment.")
PYEOF
printf '%s\n' "$render" | "$PY" -c "$EA_PY" - "$chart/values.yaml" "${valuefiles[@]}"
exit "${PIPESTATUS[1]}"
