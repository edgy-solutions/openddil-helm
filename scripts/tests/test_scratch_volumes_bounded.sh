#!/usr/bin/env bash
# ===========================================================================
# test_scratch_volumes_bounded.sh -- every scratch volume (emptyDir) in the
# chart carries a size limit, or its volume name is on a short list with its
# reason (scripts/scratch-volumes-without-limit.txt).
#
# WHY (ADR-0036 UD-7). A scratch volume with no size limit is charged to the
# node's ephemeral storage with no cap. A component that fills it gets pods
# evicted across the whole node, chosen by usage, so the pod that dies is often
# not the one at fault. With a limit, the component that filled its own volume
# is the one evicted, and the reason names it. The chart fixed two data volumes
# for this in 0.1.46; this test holds the whole class.
#
# TWO PARTS, because each sees what the other cannot.
#   S. The sources. Every emptyDir in templates/, outside a template comment
#      or a YAML comment, has a sizeLimit line under it, or its volume's name
#      is on the list. This reads every branch, whatever the values are.
#   R. The renders. In each render below, every scratch volume of every
#      workload has a size limit that is not empty, or its name is on the
#      list. This catches a limit whose value renders as nothing.
# And the list is held to account:
#   L. Every line of the list is "name | reason" with a reason; no name twice;
#      every listed name is seen without a limit in the sources and in at
#      least one render (a line nothing uses is stale and fails).
#   E. A scratch switch with its size value emptied fails the render.
#
# Renders are piped into python and never written to disk (a render carries
# Secrets). Only the error stream of a render is kept, in a temp folder.
#
# Exit 0: all lines pass. Exit 1: a line failed. Exit 2: no python with PyYAML.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
LIST="${LIST:-$HERE/../scratch-volumes-without-limit.txt}"

PY=""
for c in python python3 py; do
  if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "SKIP: no python with PyYAML"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAIL=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; FAIL=1; }

# --- L, first half: the list reads cleanly ---------------------------------
[ -f "$LIST" ] || { echo "FAIL L: no list at $LIST"; exit 1; }
NAMES="$("$PY" -c '
import sys
names, bad = [], []
for n, line in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    parts = [p.strip() for p in s.split("|", 1)]
    if len(parts) != 2 or not parts[0] or len(parts[1]) < 20:
        bad.append("line %d: want \"name | reason\" with a reason of 20 characters or more" % n)
        continue
    if parts[0] in names:
        bad.append("line %d: %s is listed twice" % (n, parts[0]))
        continue
    names.append(parts[0])
for b in bad:
    sys.stderr.write(b + "\n")
print(" ".join(names))
sys.exit(1 if bad else 0)
' "$LIST" 2>"$TMP/list.err")" || { fail "L the list: $(tr '\n' ';' < "$TMP/list.err")"; }
[ "$FAIL" = 0 ] && pass "L the list reads cleanly: $(printf '%s\n' $NAMES | grep -c .) name(s), each with a reason"

# --- S: the sources ---------------------------------------------------------
# Prints "BOUNDED <n>", then one "UNBOUNDED <file>:<line> <volume name>" per
# scratch volume with no sizeLimit line under it.
SRC="$("$PY" -c '
import os, re, sys
root = sys.argv[1]
bounded = 0
for fn in sorted(os.listdir(root)):
    if not fn.endswith((".yaml", ".yml", ".tpl")):
        continue
    text = open(os.path.join(root, fn), encoding="utf-8").read()
    # blank out template comments, keeping the line numbers
    text = re.sub(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    lines = text.split("\n")
    def directive(s):
        t = s.strip()
        return t.startswith("{{") and t.endswith("}}")
    for i, line in enumerate(lines):
        m = re.match(r"^(\s*)emptyDir:\s*(.*)$", line)
        if not m:
            continue
        indent, rest = len(m.group(1)), m.group(2).strip()
        has = False
        if rest in ("", "|"):
            j = i + 1
            while j < len(lines):
                s = lines[j]
                if not s.strip() or directive(s) or s.strip().startswith("#"):
                    j += 1
                    continue
                if len(s) - len(s.lstrip()) <= indent:
                    break
                k = re.match(r"^\s*sizeLimit:\s*(\S.*)$", s)
                if k:
                    has = True
                    break
                j += 1
        if has:
            bounded += 1
            continue
        name = "?"
        j = i - 1
        while j >= 0:
            s = lines[j]
            k = re.match(r"^(\s*)-\s+name:\s*(\S.*?)\s*$", s)
            if k and len(k.group(1)) < indent:
                name = k.group(2).strip("\"")
                break
            if s.strip() and not directive(s) and not s.strip().startswith("#") and len(s) - len(s.lstrip()) < indent - 2:
                break
            j -= 1
        print("UNBOUNDED %s:%d %s" % (fn, i + 1, name))
print("BOUNDED %d" % bounded)
' "$CHART/templates")" || { echo "FAIL S: the source scan did not run"; exit 1; }

src_bounded="$(printf '%s\n' "$SRC" | awk '$1=="BOUNDED"{print $2}')"
src_unlisted=""; src_listed=0; SEEN_SRC=""
while read -r tag where name; do
  [ "$tag" = UNBOUNDED ] || continue
  case " $NAMES " in
    *" $name "*) src_listed=$((src_listed+1)); SEEN_SRC="$SEEN_SRC $name" ;;
    *) src_unlisted="$src_unlisted $where($name)" ;;
  esac
done <<EOF
$SRC
EOF
if [ -n "$src_unlisted" ]; then
  fail "S sources: scratch volume(s) with no sizeLimit and not on the list:$src_unlisted"
elif [ "${src_bounded:-0}" -lt 1 ]; then
  fail "S sources: the scan found no scratch volume with a size limit, so it is not reading the templates"
else
  pass "S sources: $src_bounded scratch volume(s) with a sizeLimit, $src_listed without one and on the list, 0 others"
fi

# --- R: the renders ---------------------------------------------------------
# volumes LABEL [helm args]: prints "WORKLOADS <n>", then per scratch volume
# "VOL <kind>/<name> <volume name> <limit or ->".
volumes() {
  local label="$1"; shift
  helm template t "$CHART" "$@" 2>"$TMP/$label.err" | "$PY" -c '
import sys, yaml
KINDS = ("Deployment", "StatefulSet", "Job", "DaemonSet", "CronJob", "Pod")
n = 0
for d in yaml.safe_load_all(sys.stdin):
    if not isinstance(d, dict) or d.get("kind") not in KINDS:
        continue
    n += 1
    spec = d.get("spec") or {}
    if d["kind"] == "CronJob":
        spec = (spec.get("jobTemplate") or {}).get("spec") or {}
    pod = spec if d["kind"] == "Pod" else (spec.get("template") or {}).get("spec") or {}
    for v in pod.get("volumes") or []:
        if "emptyDir" not in v:
            continue
        lim = (v.get("emptyDir") or {}).get("sizeLimit")
        lim = str(lim).strip() if lim is not None else ""
        print("VOL %s/%s %s %s" % (d["kind"], d["metadata"]["name"], v.get("name"), lim if lim else "-"))
print("WORKLOADS %d" % n)
'
  return $(( PIPESTATUS[0] != 0 || PIPESTATUS[1] != 0 ))
}

SEEN_RENDER=""
render_case() { # LABEL WHAT [helm args]
  local label="$1" what="$2"; shift 2
  local out workloads total unlisted="" listed=0 withlim=0
  out="$(volumes "$label" "$@")" || { fail "R $label ($what): the render failed: $(head -c 300 "$TMP/$label.err" | tr '\n' ' ')"; return; }
  workloads="$(printf '%s\n' "$out" | awk '$1=="WORKLOADS"{print $2}')"
  while read -r tag who name lim; do
    [ "$tag" = VOL ] || continue
    if [ "$lim" != "-" ]; then withlim=$((withlim+1)); continue; fi
    case " $NAMES " in
      *" $name "*) listed=$((listed+1)); SEEN_RENDER="$SEEN_RENDER $name" ;;
      *) unlisted="$unlisted $who:$name" ;;
    esac
  done <<EOF
$out
EOF
  total=$((withlim+listed))
  if [ -n "$unlisted" ]; then
    fail "R $label ($what): scratch volume(s) with no size limit and not on the list:$unlisted"
  elif [ "$total" -lt 1 ]; then
    fail "R $label ($what): no scratch volume in $workloads workload(s), so this render checks nothing"
  else
    pass "R $label ($what): $workloads workloads, $withlim scratch volume(s) with a limit, $listed without one and on the list, 0 others"
  fi
}

render_case default "the chart's defaults"
render_case hatch "broker, Restate and Electric data on scratch volumes" \
  --set persistence.redpandaUseEmptyDir=true --set persistence.restateUseEmptyDir=true \
  --set electric.persistence.useEmptyDir=true
render_case tier "tier nodes with Postgres and Restate on scratch volumes" \
  --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.postgres.useEmptyDir=true --set tierNode.restate.useEmptyDir=true
render_case egress "egress with the stand-in destination and an extra trust store" \
  --set releasability.enabled=true --set egress.stubSink.enabled=true \
  --set egress.intake.enabled=true --set egress.forwarder.enabled=true \
  --set egress.trust.caConfigMap=extra-ca

# The three data volumes this test was written for must really be in the
# renders above, with a limit: otherwise R would pass by not looking.
data_case() { # LABEL WORKLOAD-PATTERN WANT-COUNT [helm args]
  local label="$1" pat="$2" want="$3"; shift 3
  local got
  got="$(volumes "$label-data" "$@" | awk -v p="$pat" '$1=="VOL" && $2 ~ p && $3=="data" && $4!="-"' | grep -c .)"
  if [ "$got" = "$want" ]; then pass "R $label: $got data scratch volume(s) on $pat, each with a limit"
  else fail "R $label: want $want data scratch volume(s) with a limit on $pat, got $got"; fi
}
data_case tier-postgres '^StatefulSet/t-tier-pg-' 5 --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.postgres.useEmptyDir=true
data_case tier-restate '^StatefulSet/t-tier-restate-' 5 --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.restate.useEmptyDir=true
data_case stand-in '^Deployment/t-egress-stub-sink$' 1 --set releasability.enabled=true --set egress.stubSink.enabled=true

# --- E: an emptied size value fails the render ------------------------------
empty_case() { # LABEL WANT-TEXT [helm args]
  local label="$1" want="$2"; shift 2
  if helm template t "$CHART" "$@" >/dev/null 2>"$TMP/$label.err"; then
    fail "E $label: the render went through with the size value emptied"
  elif grep -q "$want" "$TMP/$label.err"; then
    pass "E $label: the render fails and names $want"
  else
    fail "E $label: the render failed, but not naming $want: $(head -c 200 "$TMP/$label.err" | tr '\n' ' ')"
  fi
}
empty_case tier-postgres "tierNode.postgres.storageSize" --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.postgres.useEmptyDir=true --set tierNode.postgres.storageSize=null
empty_case tier-restate "tierNode.restate.storageSize" --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.restate.useEmptyDir=true --set tierNode.restate.storageSize=null
empty_case stand-in "egress.stubSink.dataSizeLimit" --set releasability.enabled=true --set egress.stubSink.enabled=true \
  --set egress.stubSink.dataSizeLimit=null

# --- L, second half: no stale line -------------------------------------------
stale=""
for n in $NAMES; do
  case " $SEEN_SRC " in *" $n "*) ;; *) stale="$stale $n(sources)" ;; esac
  case " $SEEN_RENDER " in *" $n "*) ;; *) stale="$stale $n(renders)" ;; esac
done
if [ -n "$stale" ]; then fail "L a listed name that nothing uses without a limit:$stale"
else pass "L every listed name is used without a limit in the sources and in a render"; fi

exit "$FAIL"
