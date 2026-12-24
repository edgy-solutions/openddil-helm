#!/usr/bin/env bash
# ===========================================================================
# test_scratch_volumes_bounded.sh -- every scratch volume (emptyDir) in the
# chart carries a size limit, or its volume name is on a short list, for the
# template it is in, with its reason (scripts/scratch-volumes-without-limit.txt).
#
# WHY (ADR-0036 UD-7). A scratch volume with no size limit is charged to the
# node's ephemeral storage with no cap. A component that fills it gets pods
# evicted across the whole node, chosen by usage, so the pod that dies is often
# not the one at fault. With a limit, the component that filled its own volume
# is the one evicted, and the reason names it. The chart fixed two data volumes
# for this in 0.1.46; this test holds the whole class.
#
# TWO PARTS, because each sees what the other cannot.
#   S. The sources. Every emptyDir in templates/ and its subfolders, outside a
#      template comment or a YAML comment, has a sizeLimit line under it, or
#      its volume's name is on the list for that template. This reads every
#      branch, whatever the values are. An emptyDir written in any form but a
#      block (`emptyDir:` at the start of its line) fails, because this scan
#      reads only that form.
#   R. The renders. In every render this test makes, here and in E, every
#      scratch volume of every workload has a size limit that is not empty,
#      or its name is on the list for the template it renders from. This
#      catches a limit whose value renders as nothing, and a volume a helper
#      builds as a string.
# And the list is held to account:
#   L. Every line of the list is "name | templates | reason" with a reason; no
#      name twice; every listed name is seen without a limit in at least one
#      render, and every listed template uses that name without a limit in
#      the sources (a line or a template nothing uses is stale and fails).
#   E. Each scratch size refuses the render when it is emptied, a word, a
#      bare number, zero (0Gi or 0.0Gi), or a whole number with a leading
#      zero, and the
#      message names the value. Each renders a size it accepts as the limit
#      of the data volume on every workload it bounds: 0.5Gi, a decimal below
#      one, for all but the broker, and a whole 20Gi for the broker, because
#      the edge topic budget reads the broker size and takes whole numbers
#      only. Where the chart has that budget, a decimal broker size must fail
#      the render naming the value; where it has none, that case prints a
#      SKIP line saying so, and cannot fail.
#   P. The rule can fail. A copy of the chart in the temp folder gets one
#      planted template: a workload of each kind with a scratch volume and no
#      limit, a listed name in a template it is not listed for, a limit that
#      renders empty, and a volume a helper builds as a string. Each must fail
#      the rule and be named, and nothing else may; the clean copy must pass.
#      The same planted volume must also fail a data case and a decimal case
#      from E, so each of their calls to the rule is shown to be made.
#
# What this does not see: a new volume that reuses a listed name inside one of
# that name's listed templates passes, as the list's own header says.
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
# Prints "NAMES <name> ..." and "PAIRS <name>@<template> ...".
[ -f "$LIST" ] || { echo "FAIL L: no list at $LIST"; exit 1; }
LISTOUT="$("$PY" -c '
import sys
names, pairs, bad = [], [], []
for n, line in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    parts = [p.strip() for p in s.split("|", 2)]
    if len(parts) != 3 or not parts[0] or len(parts[2]) < 20:
        bad.append("line %d: want \"name | templates | reason\" with a reason of 20 characters or more" % n)
        continue
    name, tpls = parts[0], [t.strip() for t in parts[1].split(",")]
    if not all(tpls) or len(set(tpls)) != len(tpls) or any(" " in t or "@" in t for t in tpls):
        bad.append("line %d: want a comma-separated list of templates, each once" % n)
        continue
    if name in names:
        bad.append("line %d: %s is listed twice" % (n, name))
        continue
    names.append(name)
    pairs += ["%s@%s" % (name, t) for t in tpls]
for b in bad:
    sys.stderr.write(b + "\n")
print("NAMES " + " ".join(names))
print("PAIRS " + " ".join(pairs))
sys.exit(1 if bad else 0)
' "$LIST" 2>"$TMP/list.err")" || { fail "L the list: $(tr '\n' ';' < "$TMP/list.err")"; }
NAMES="$(printf '%s\n' "$LISTOUT" | sed -n 's/^NAMES //p')"
PAIRS="$(printf '%s\n' "$LISTOUT" | sed -n 's/^PAIRS //p')"
[ "$FAIL" = 0 ] && pass "L the list reads cleanly: $(printf '%s\n' $NAMES | grep -c .) name(s) on $(printf '%s\n' $PAIRS | grep -c .) template(s), each with a reason"

# --- S: the sources ---------------------------------------------------------
# Prints "BOUNDED <n>", "FILES <n>", then one "UNBOUNDED <file>:<line> <volume
# name>" per scratch volume with no sizeLimit line under it, and one "FORM
# <file>:<line>" per emptyDir not written as a block. <file> is the path under
# templates/.
SRC="$("$PY" -c '
import os, re, sys
root = sys.argv[1]
bounded = 0
files = []
for d, subs, fns in os.walk(root):
    subs.sort()
    for fn in fns:
        if fn.endswith((".yaml", ".yml", ".tpl")):
            files.append(os.path.relpath(os.path.join(d, fn), root).replace(os.sep, "/"))
for rel in sorted(files):
    text = open(os.path.join(root, rel), encoding="utf-8").read()
    # blank out template comments, keeping the line numbers
    text = re.sub(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    lines = text.split("\n")
    def directive(s):
        t = s.strip()
        return t.startswith("{{") and t.endswith("}}")
    for i, line in enumerate(lines):
        m = re.match(r"^(\s*)emptyDir:\s*(.*)$", line)
        if not m:
            if re.search(r"\bemptyDir\s*:", line) and not line.strip().startswith("#"):
                print("FORM %s:%d" % (rel, i + 1))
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
        print("UNBOUNDED %s:%d %s" % (rel, i + 1, name))
print("BOUNDED %d" % bounded)
print("FILES %d" % len(files))
' "$CHART/templates")" || { echo "FAIL S: the source scan did not run"; exit 1; }

src_bounded="$(printf '%s\n' "$SRC" | awk '$1=="BOUNDED"{print $2}')"
src_files="$(printf '%s\n' "$SRC" | awk '$1=="FILES"{print $2}')"
src_unlisted=""; src_form=""; src_listed=0; SEEN_SRC=""
while read -r tag where name; do
  case "$tag" in
    FORM) src_form="$src_form $where" ;;
    UNBOUNDED)
      file="${where%:*}"
      case " $PAIRS " in
        *" $name@$file "*) src_listed=$((src_listed+1)); SEEN_SRC="$SEEN_SRC $name@$file" ;;
        *) src_unlisted="$src_unlisted $where($name)" ;;
      esac ;;
  esac
done <<EOF
$SRC
EOF
if [ -n "$src_form" ]; then
  fail "S sources: emptyDir written in a form this scan does not read (write it as a block):$src_form"
fi
if [ -n "$src_unlisted" ]; then
  fail "S sources: scratch volume(s) with no sizeLimit and not on the list for their template:$src_unlisted"
elif [ "${src_bounded:-0}" -lt 1 ]; then
  fail "S sources: the scan found no scratch volume with a size limit, so it is not reading the templates"
elif [ -z "$src_form" ]; then
  pass "S sources: $src_files template file(s), $src_bounded scratch volume(s) with a sizeLimit, $src_listed without one and on the list for their template, 0 others"
fi

# --- R: the renders ---------------------------------------------------------
# volumes LABEL [helm args]: prints "WORKLOADS <n>", one "WL <kind>/<name>"
# per workload, then per scratch volume "VOL <kind>/<name> <volume name>
# <limit or -> <template>", <template> being the path under templates/ that
# the render names as its source. A document of any other kind that carries
# containers fails the read, naming its kind: this test would not know where
# its volumes are, and skipping it would pass whatever volumes it has.
volumes() {
  local label="$1"; shift
  helm template t "$CHART" "$@" 2>"$TMP/$label.err" | "$PY" -c '
import re, sys, yaml
KINDS = ("Deployment", "StatefulSet", "Job", "DaemonSet", "CronJob", "Pod")
def has_containers(o):
    if isinstance(o, dict):
        if any(isinstance(o.get(k), list) for k in ("containers", "initContainers", "ephemeralContainers")):
            return True
        return any(has_containers(v) for v in o.values())
    if isinstance(o, list):
        return any(has_containers(v) for v in o)
    return False
n = 0
unread = []
for chunk in re.split(r"(?m)^---\s*$", sys.stdin.read()):
    m = re.search(r"(?m)^# Source: [^/]+/templates/(\S+)", chunk)
    src = m.group(1) if m else "?"
    d = yaml.safe_load(chunk)
    if not isinstance(d, dict):
        continue
    if d.get("kind") not in KINDS:
        if has_containers(d):
            k = d.get("kind")
            unread.append("%s/%s (templates/%s) carries containers, and this test does not read the kind %s: "
                          "add it to KINDS, with where its pod spec sits"
                          % (k, (d.get("metadata") or {}).get("name"), src, k))
        continue
    n += 1
    who = "%s/%s" % (d["kind"], d["metadata"]["name"])
    print("WL " + who)
    spec = d.get("spec") or {}
    if d["kind"] == "CronJob":
        spec = (spec.get("jobTemplate") or {}).get("spec") or {}
    pod = spec if d["kind"] == "Pod" else (spec.get("template") or {}).get("spec") or {}
    for v in pod.get("volumes") or []:
        if "emptyDir" not in v:
            continue
        lim = (v.get("emptyDir") or {}).get("sizeLimit")
        lim = str(lim).strip() if lim is not None else ""
        print("VOL %s %s %s %s" % (who, v.get("name"), lim if lim else "-", src))
print("WORKLOADS %d" % n)
for u in unread:
    sys.stderr.write(u + "\n")
sys.exit(3 if unread else 0)
' 2>>"$TMP/$label.err"
  return $(( PIPESTATUS[0] != 0 || PIPESTATUS[1] != 0 ))
}

# judge OUT LABEL WHAT RECORD: the rule over the output of volumes. Sets
# JUDGED to the line to print and UNLISTED to the volumes that broke the rule,
# and returns 1 if any did or if the render has no scratch volume. RECORD 1
# counts each listed name it sees as used, for the stale check in L.
SEEN_RENDER="" JUDGED="" UNLISTED=""
judge() {
  local out="$1" label="$2" what="$3" record="$4"
  local workloads total listed=0 withlim=0 seen=""
  UNLISTED=""
  workloads="$(printf '%s\n' "$out" | awk '$1=="WORKLOADS"{print $2}')"
  while read -r tag who name lim src; do
    [ "$tag" = VOL ] || continue
    if [ "$lim" != "-" ]; then withlim=$((withlim+1)); continue; fi
    case " $PAIRS " in
      *" $name@$src "*) listed=$((listed+1)); seen="$seen $name" ;;
      *) UNLISTED="$UNLISTED $who:$name($src)" ;;
    esac
  done <<EOF
$out
EOF
  total=$((withlim+listed))
  if [ -n "$UNLISTED" ]; then
    JUDGED="$label ($what): scratch volume(s) with no size limit and not on the list for their template:$UNLISTED"; return 1
  elif [ "$total" -lt 1 ]; then
    JUDGED="$label ($what): no scratch volume in $workloads workload(s), so this render checks nothing"; return 1
  fi
  [ "$record" = 1 ] && SEEN_RENDER="$SEEN_RENDER$seen"
  JUDGED="$label ($what): $workloads workloads, $withlim scratch volume(s) with a limit, $listed without one and on the list for their template, 0 others"
}

render_case() { # LABEL WHAT [helm args]
  local label="$1" what="$2"; shift 2
  local out
  out="$(volumes "$label" "$@")" || { fail "R $label ($what): the render failed: $(head -c 300 "$TMP/$label.err" | tr '\n' ' ')"; return; }
  if judge "$out" "R $label" "$what" 1; then pass "$JUDGED"; else fail "$JUDGED"; fi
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
  --set egress.kinds.ScratchKind.type=object \
  --set egress.trust.caConfigMap=extra-ca

# The three data volumes this test was written for must really be in the
# renders below, with a limit: otherwise R would pass by not looking. Each
# workload the pattern matches must carry one data scratch volume with a
# limit, and the pattern must match at least one.
data_case() { # LABEL WORKLOAD-PATTERN [helm args]
  local label="$1" pat="$2"; shift 2
  local out n got
  out="$(volumes "$label-data" "$@")" || { fail "R $label: the render failed: $(head -c 300 "$TMP/$label-data.err" | tr '\n' ' ')"; return; }
  n="$(printf '%s\n' "$out" | awk -v p="$pat" '$1=="WL" && $2 ~ p' | grep -c .)"
  got="$(printf '%s\n' "$out" | awk -v p="$pat" '$1=="VOL" && $2 ~ p && $3=="data" && $4!="-"' | grep -c .)"
  if ! { [ "$n" -ge 1 ] && [ "$got" = "$n" ]; }; then fail "R $label: want a data scratch volume with a limit on each workload on $pat, and at least one workload; got $got of $n"
  elif ! judge "$out" "R $label" "every scratch volume in this render" 0; then fail "$JUDGED"
  else pass "R $label: $got of $n workload(s) on $pat carry a data scratch volume with a limit; ${JUDGED#*: }"; fi
}
data_case tier-postgres '^StatefulSet/t-tier-pg-' --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.postgres.useEmptyDir=true
data_case tier-restate '^StatefulSet/t-tier-restate-' --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.restate.useEmptyDir=true
data_case stand-in '^Deployment/t-egress-stub-sink$' --set releasability.enabled=true --set egress.stubSink.enabled=true

# --- E: a size that is not a size fails the render; one that is renders ------------------------------
bad_case() { # LABEL WANT-TEXT ALSO-WANT-TEXT [helm args]; ALSO-WANT-TEXT may be ""
  local label="$1" want="$2" also="$3"; shift 3
  if helm template t "$CHART" "$@" >/dev/null 2>"$TMP/$label.err"; then
    fail "E $label: the render went through with that size value"
  elif grep -qF -- "$want" "$TMP/$label.err" && { [ -z "$also" ] || grep -qF -- "$also" "$TMP/$label.err"; }; then
    pass "E $label: the render fails and names $want"
  else
    fail "E $label: the render failed, but not naming $want${also:+ and saying $also}: $(head -c 200 "$TMP/$label.err" | tr '\n' ' ')"
  fi
}
good_case() { # LABEL KEY VALUE WORKLOAD-PATTERN [helm args]
  local label="$1" key="$2" val="$3" pat="$4"; shift 4
  local out n got
  out="$(volumes "$label" "$@" --set "$key=$val")" || { fail "E $label: the render failed with $key=$val: $(head -c 300 "$TMP/$label.err" | tr '\n' ' ')"; return; }
  n="$(printf '%s\n' "$out" | awk -v p="$pat" '$1=="WL" && $2 ~ p' | grep -c .)"
  got="$(printf '%s\n' "$out" | awk -v p="$pat" -v v="$val" '$1=="VOL" && $2 ~ p && $3=="data" && $4==v' | grep -c .)"
  if ! { [ "$n" -ge 1 ] && [ "$got" = "$n" ]; }; then fail "E $label: want $key=$val as the limit of the data volume on each workload on $pat, and at least one workload; got $got of $n"
  elif ! judge "$out" "E $label" "every scratch volume in this render" 0; then fail "$JUDGED"
  else pass "E $label: $key=$val renders as the limit of the data volume on each of $n workload(s); ${JUDGED#*: }"; fi
}
UNIT="so it must be a number with a unit"
for c in \
  "tier-postgres|tierNode.postgres.storageSize|^StatefulSet/t-tier-pg-|0.5Gi|--set tierNode.enabled=true --set releasability.enabled=true --set tierNode.postgres.useEmptyDir=true" \
  "tier-restate|tierNode.restate.storageSize|^StatefulSet/t-tier-restate-|0.5Gi|--set tierNode.enabled=true --set releasability.enabled=true --set tierNode.restate.useEmptyDir=true" \
  "stand-in|egress.stubSink.dataSizeLimit|^Deployment/t-egress-stub-sink$|0.5Gi|--set releasability.enabled=true --set egress.stubSink.enabled=true" \
  "broker|persistence.redpandaSize|^StatefulSet/t-redpanda-|20Gi|--set persistence.redpandaUseEmptyDir=true" \
  "hub-restate|persistence.restateSize|^StatefulSet/t-restate-server$|0.5Gi|--set persistence.restateUseEmptyDir=true"; do
  IFS='|' read -r what key wl size args <<EOF
$c
EOF
  # shellcheck disable=SC2086 # args is a list of words on purpose
  bad_case "emptied-$what" "$key is needed" "" $args --set "$key=null"
  # shellcheck disable=SC2086
  bad_case "word-$what" "$key is \"eight\": " "$UNIT" $args --set "$key=eight"
  # shellcheck disable=SC2086
  bad_case "number-$what" "$key is \"8\": " "$UNIT" $args --set "$key=8"
  # shellcheck disable=SC2086
  bad_case "zero-$what" "$key is \"0Gi\": " "so it must be more than zero" $args --set "$key=0Gi"
  bad_case "zero-decimal-$what" "$key is \"0.0Gi\": " "so it must be more than zero" $args --set "$key=0.0Gi"
  # shellcheck disable=SC2086
  bad_case "leading-zero-$what" "$key is \"08Gi\": " "$UNIT" $args --set "$key=08Gi"
  # shellcheck disable=SC2086
  case $size in *.*) form=decimal ;; *) form=whole ;; esac
  # shellcheck disable=SC2086
  good_case "$form-$what" "$key" "$size" "$wl" $args
done
# The edge topic budget, where the chart has it, reads the broker size and refuses a decimal one by name.
if grep -q '^edgeTopicBudget:' "$CHART/values.yaml"; then
  bad_case decimal-broker-budget 'edgeTopicBudget: cannot read persistence.redpandaSize "0.5Gi"' "use a whole number" \
    --set persistence.redpandaUseEmptyDir=true --set persistence.redpandaSize=0.5Gi
else
  echo "SKIP E decimal-broker-budget: this chart has no edgeTopicBudget, so nothing reads the broker size as a whole number"
fi

# --- P: a planted scratch volume with no limit fails the rule ---------------
# A copy of the chart in the temp folder (a chart, not a render) gets one
# planted template. Its renders are not counted as uses of a listed name.
PLANT="$TMP/chart-planted" PLANTED=zz-planted-scratch.yaml
wl() { # KIND VOLUME-NAME EMPTYDIR: one workload of KIND with one scratch volume
  local pod="{containers: [{name: c, image: planted}], volumes: [{name: $2, emptyDir: $3}]}"
  printf -- '---\napiVersion: v1\nkind: %s\nmetadata: {name: "{{ .Release.Name }}-planted-%s"}\nspec: ' "$1" "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$1" in
    Pod) printf '%s\n' "$pod" ;;
    CronJob) printf '{schedule: "@daily", jobTemplate: {spec: {template: {spec: %s}}}}\n' "$pod" ;;
    *) printf '{template: {spec: %s}}\n' "$pod" ;;
  esac
}
planted_case() { # LABEL WHAT BODY-FILE (empty: the clean copy) WANT...
  local label="$1" what="$2" body="$3" out w miss="" other="" e; shift 3
  rm -rf "${PLANT:?}"
  if ! cp -R "$CHART" "$PLANT" || { [ -n "$body" ] && ! cp "$body" "$PLANT/templates/$PLANTED"; }; then
    fail "P $label ($what): could not copy the chart"; return
  fi
  out="$(CHART="$PLANT" volumes "planted-$label")" || { fail "P $label ($what): the render failed: $(head -c 300 "$TMP/planted-$label.err" | tr '\n' ' ')"; return; }
  if [ -z "$body" ]; then
    if judge "$out" "P $label" "$what" 0; then pass "$JUDGED"; else fail "$JUDGED"; fi
    return
  fi
  if judge "$out" "P $label" "$what" 0; then fail "P $label ($what): the planted volume(s) passed the rule: $JUDGED"; return; fi
  for w in "$@"; do case " $UNLISTED " in *" $w($PLANTED) "*) ;; *) miss="$miss $w" ;; esac; done
  for e in $UNLISTED; do case "$e" in *"($PLANTED)") ;; *) other="$other $e" ;; esac; done
  if [ -n "$miss" ] || [ -n "$other" ]; then
    fail "P $label ($what): want the rule to fail on exactly the planted volume(s); not named:${miss:- none}; named but not planted:${other:- none}"
  else pass "P $label ($what): the rule fails it and names each planted volume ($#)"; fi
}
KINDS6="Deployment StatefulSet DaemonSet Job CronJob Pod"
: > "$TMP/p-kinds.yaml"; want=""
for k in $KINDS6; do
  wl "$k" scratch-planted '{}' >> "$TMP/p-kinds.yaml"
  want="$want $k/t-planted-$(printf '%s' "$k" | tr '[:upper:]' '[:lower:]'):scratch-planted"
done
wl Deployment bundle-shared '{}' > "$TMP/p-listed.yaml"
wl Deployment scratch-planted '{sizeLimit: ""}' > "$TMP/p-empty.yaml"
# A volume a helper builds as a string: the source holds no emptyDir block for
# S to see, so only the render shows it.
{
  printf '%s\n' '{{- define "zz-planted.volume" -}}' \
    '{{ printf "{name: %s, emptyDir: {}}" "scratch-planted" }}' '{{- end -}}'
  printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata: {name: "{{ .Release.Name }}-planted-deployment"}\n'
  printf '%s\n' 'spec: {template: {spec: {containers: [{name: c, image: planted}], volumes: [{{ include "zz-planted.volume" . }}]}}}'
} > "$TMP/p-helper.yaml"
# refused_case LABEL WHAT BODY-FILE WANT-TEXT: the planted copy's read must
# fail, and its error must carry WANT-TEXT.
refused_case() {
  local label="$1" what="$2" body="$3" want="$4"
  rm -rf "${PLANT:?}"
  if ! cp -R "$CHART" "$PLANT" || ! cp "$body" "$PLANT/templates/$PLANTED"; then
    fail "P $label ($what): could not copy the chart"; return
  fi
  if CHART="$PLANT" volumes "planted-$label" >/dev/null; then
    fail "P $label ($what): the render went through"
  elif grep -qF -- "$want" "$TMP/planted-$label.err"; then
    pass "P $label ($what): the read fails and names $want"
  else
    fail "P $label ($what): the read failed, but not naming $want: $(head -c 300 "$TMP/planted-$label.err" | tr '\n' ' ')"
  fi
}
planted_case control "the clean copy of the chart" ""
# shellcheck disable=SC2086 # want is a list of words on purpose
planted_case kinds "one workload of each kind, each with a scratch volume and no limit" "$TMP/p-kinds.yaml" $want
planted_case listed-name "a listed name in a template it is not listed for" "$TMP/p-listed.yaml" \
  Deployment/t-planted-deployment:bundle-shared
planted_case empty-limit "a limit that renders empty" "$TMP/p-empty.yaml" \
  Deployment/t-planted-deployment:scratch-planted
planted_case helper-string "a volume a helper builds as a string, with no limit" "$TMP/p-helper.yaml" \
  Deployment/t-planted-deployment:scratch-planted
# reach_case LABEL WHAT CASE-FUNCTION ARGS...: with the planted copy, a data
# case or a decimal case from above must fail naming the planted volume. Its
# own checks pass on that render, so only its call to the rule can fail it.
# It runs in a subshell, so its FAIL line is read here and not counted.
wl Deployment scratch-planted '{}' > "$TMP/p-one.yaml"
reach_case() {
  local label="$1" what="$2" got; shift 2
  rm -rf "${PLANT:?}"
  if ! cp -R "$CHART" "$PLANT" || ! cp "$TMP/p-one.yaml" "$PLANT/templates/$PLANTED"; then
    fail "P $label ($what): could not copy the chart"; return
  fi
  got="$(CHART="$PLANT" "$@")"
  if printf '%s\n' "$got" | grep -qF -- " Deployment/t-planted-deployment:scratch-planted($PLANTED)" \
    && [ "$(printf '%s\n' "$got" | grep -c '^FAIL ')" = 1 ] && ! printf '%s\n' "$got" | grep -q '^PASS '; then
    pass "P $label ($what): it fails on the planted volume, so its call to the rule is made"
  else
    fail "P $label ($what): want one FAIL naming the planted volume and no PASS; got: $(printf '%s' "$got" | tr '\n' ' ' | head -c 300)"
  fi
}
reach_case data-call "the data case for tier Postgres" \
  data_case planted-tier-postgres '^StatefulSet/t-tier-pg-' --set tierNode.enabled=true --set releasability.enabled=true \
  --set tierNode.postgres.useEmptyDir=true
reach_case decimal-call "the decimal case for tier Postgres" \
  good_case planted-decimal-tier-postgres tierNode.postgres.storageSize 0.5Gi '^StatefulSet/t-tier-pg-' \
  --set tierNode.enabled=true --set releasability.enabled=true --set tierNode.postgres.useEmptyDir=true
# A kind the reader does not know fails the read, whatever its volumes'
# limits: the ReplicaSet's volume has one.
wl ReplicaSet scratch-planted '{sizeLimit: 1Gi}' > "$TMP/p-unknown.yaml"
printf -- '---\napiVersion: v1\nkind: List\nmetadata: {name: "{{ .Release.Name }}-planted-list"}\nitems: [{apiVersion: v1, kind: Pod, metadata: {name: planted-in-list}, spec: {containers: [{name: c, image: planted}], volumes: [{name: scratch-planted, emptyDir: {}}]}}]\n' > "$TMP/p-list.yaml"
refused_case unknown-kind "a ReplicaSet, a kind the reader does not know" "$TMP/p-unknown.yaml" \
  "ReplicaSet/t-planted-replicaset (templates/$PLANTED) carries containers"
refused_case unknown-in-list "a List holding a Pod" "$TMP/p-list.yaml" \
  "List/t-planted-list (templates/$PLANTED) carries containers"

# --- L, second half: no stale line -------------------------------------------
stale=""
for p in $PAIRS; do
  case " $SEEN_SRC " in *" $p "*) ;; *) stale="$stale $p(sources)" ;; esac
done
for n in $NAMES; do
  case " $SEEN_RENDER " in *" $n "*) ;; *) stale="$stale $n(renders)" ;; esac
done
if [ -n "$stale" ]; then fail "L a listed name or template that nothing uses without a limit:$stale"
else pass "L every listed template uses its name without a limit in the sources, and every name is used so in a render"; fi

exit "$FAIL"
