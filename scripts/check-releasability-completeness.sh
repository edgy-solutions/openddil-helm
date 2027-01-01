#!/usr/bin/env bash
# ADR-0029 §7 — the label-completeness gate.
#
#   ./scripts/check-releasability-completeness.sh --context CTX [-n NAMESPACE] [-p POD]
#
# --context is required: every kubectl call names it, and the current context
# is never read.
#
# Exit 0 = every populated labelled table is fully labelled in THIS
#          deployment, apart from assets DECLARED unlabelled (named on the
#          PASS line). Enforcement may be enabled here.
#          Rows the projector holds (hidden, with a hold mark: any
#          refused: label_key) are a named exception: counted on a HELD
#          line and by reason, never a failure.
# Exit 1 = it is not. GATE FAILS.
# Exit 3 = the gate could not answer. GATE NOT RUN. Any exit other than 0 or
#          1 (78 from the cluster guard, 2 for a bad argument, 126/127 for a
#          self-call that could not execute) means the same thing.
#
# Environment: OPENDDIL_DECLARED_UNLABELLED_EXTRA=<path> names an optional
# second declared-unlabelled file (a private, deployment-local file kept
# outside this repository), same format and same context rule as
# lab-declared-unlabelled.yaml. A missing path or an id declared in both
# files exits 3.
#
# A declared-unlabelled entry means "unlabelled unless a declaration exists in
# that store". The gate reads asset_declaration before trusting the file: an id
# with a declaration row there is expected labelled and its excuse is inactive.
#
# NOT RUN IS ITS OWN VERDICT. Until 2026-09-29 a gate that could not answer
# exited 1 like a gate that found leaks, and the every-store summary said
# "AT LEAST ONE STORE FAILS" after checking no store at all (the self-call
# could not execute when invoked as `bash <name>.sh`). A reader cannot act on
# a verdict that means two opposite things: one says fix the data, the other
# says the data was never looked at.
#
# LABEL FIRST, ENFORCE SECOND, NEVER THE REVERSE.
# Deny-unlabeled blanks legitimate data when it meets a partially-labelled
# dataset, and an operator cannot tell that from correct enforcement — both
# look like an empty screen. This gate is the only instrument standing
# between those two outcomes.
#
# ---------------------------------------------------------------------------
# THE TABLE LIST IS DERIVED FROM information_schema, NEVER HARDCODED
# ---------------------------------------------------------------------------
# ADR-0029 §7's added constraint, and it is a constraint rather than a style
# preference. Running this check by hand on 2026-08-12 found inventory_items
# — named in the migration's scope list AND present in schema.hcl — ABSENT
# from the deployed schema. A gate iterating the migration's list would issue
# SELECT ... FROM inventory_items and get:
#
#     ERROR:  column "originator_nation" does not exist
#
# A gate that errors is a gate that did not run, and an errored gate is
# indistinguishable from an unreachable database: both surface as "the check
# failed", both invite a retry, and neither says "your schema of record and
# your deployed schema disagree."
#
# The deeper reason: this gate's question is "is every labelled row in THIS
# DEPLOYMENT labelled?" A hardcoded list answers a question about the schema
# of record instead, and silently substitutes one for the other.
#
# ---------------------------------------------------------------------------
# EMPTY TABLES PROVE NOTHING, AND MUST BE EXPLAINED BY SOMEONE WHO KNOWS
# ---------------------------------------------------------------------------
# A zero over zero rows is vacuous. Counting it as evidence is the same error
# this gate exists to prevent, one layer up. So empty tables never contribute
# to a pass, and a run where EVERY table is empty exits non-zero: a gate with
# nothing to check is not a gate that passed.
#
# Added 2026-09-05: an empty table is now also a FAILURE unless the
# deployment has DECLARED it empty with a reason. There are two reasons a
# table is empty —
#
#   * nothing here produces that data, which is normal;
#   * something that should be producing it has stopped, which is a fault;
#
# — and from this gate's position they are byte-identical. The deployment is
# the only party that knows, so it writes the reason down
# (ontology/expected-empty.yaml) and the gate refuses to report a reassuring
# zero for a table nobody has explained.
#
# The declaration is read from the deployment overlay, NOT from a flag on
# this script. A reason typed on a command line vanishes; one in a file has
# an author and a date and shows up in a diff when it becomes untrue.
set -uo pipefail

# ---------------------------------------------------------------------------
# WHICH CLUSTER. Asserted, never inherited. See lib/require-cluster.sh for
# why this is a mechanism rather than a line in the README.
#
# The `|| exit 3` is load-bearing: these scripts run under `set -u` without
# `-e`, so a missing or unreadable helper would otherwise print a warning and
# let the script continue UNGUARDED -- a guard that fails open is worse than
# none, because it is also reassuring. It is 3 (NOT RUN), not 1: nothing was
# checked.
# ---------------------------------------------------------------------------
# The context is found before the guard is sourced, because the guard asserts
# it. OPENDDIL_NAMED_CONTEXT is a plain shell variable, never exported.
CTX=""
ctx_prev=""
for ctx_arg in "$@"; do
  case "$ctx_arg" in
    --context) CTX="" ;;
    --context=*) CTX="${ctx_arg#--context=}" ;;
    *) [ "$ctx_prev" = "--context" ] && CTX="$ctx_arg" ;;
  esac
  ctx_prev="$ctx_arg"
done
if [ -z "$CTX" ]; then
  echo "no --context given: this gate names its cluster on every call and never reads the current context. GATE NOT RUN." >&2
  exit 3
fi
OPENDDIL_NAMED_CONTEXT="$CTX"
. "$(dirname "$0")/lib/require-cluster.sh" || exit 3


# ---------------------------------------------------------------------------
# WHY THIS FILE USES `grep -q PATTERN <<<"$var"` AND NEVER `printf | grep -q`
# ---------------------------------------------------------------------------
# `set -o pipefail` and `grep -q` are a false-negative generator, and the
# failure is SIZE-DEPENDENT, which is the worst property it could have.
#
# `grep -q` exits on the FIRST match and closes its input. The upstream
# `printf` then takes SIGPIPE and exits 141. With `pipefail` the pipeline
# reports 141 — so a pipeline that MATCHED reports FAILURE.
#
# It only happens when the data exceeds the pipe buffer (~64KB). Below that,
# printf finishes writing before grep exits, there is no SIGPIPE, and the
# check is correct. So every one of these worked on small inputs and would
# have started lying as the fleet grew.
#
# The direction of the lie is what makes it worth this comment. In the
# `match && bad || ok` shape a SIGPIPE reads as "no match" and takes the
# `ok` branch — REPORTING A PASS ON A REAL LEAK. A check that gets quieter
# as the data gets bigger is the exact opposite of what these files are for.
#
# A here-string is not a pipeline, so `pipefail` has nothing to report.

NS="${OPENDDIL_NAMESPACE:-openddil}"
POD="${OPENDDIL_PG_POD:-openddil-postgres-hq-0}"
PGUSER="${OPENDDIL_PG_USER:-postgres}"
PGDB="${OPENDDIL_PG_DB:-openddil}"
# Where the deployment declares which labelled tables it expects to be empty.
# Defaults to the overlay beside this checkout; override for another layout.
EXPECTED_EMPTY="${OPENDDIL_EXPECTED_EMPTY:-$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)/openddil-demo/ontology/expected-empty.yaml}"
# Where the deployment declares assets it keeps unlabelled on purpose (a lab
# fixture). Scoped to one kube-context inside the file; see its header.
DECLARED_UNLABELLED_FILE="${OPENDDIL_DECLARED_UNLABELLED:-$(cd "$(dirname "$0")" 2>/dev/null && pwd)/lab-declared-unlabelled.yaml}"
# OPTIONAL second declared-unlabelled file: a private, deployment-local file
# kept outside this repository. Same format and same `context:` rule as
# lab-declared-unlabelled.yaml (a context mismatch ignores the whole file).
# Unset or empty = no second file, and nothing changes. When set, the path
# must exist (else exit 3, GATE NOT RUN), and an id declared in both files is
# a config error (exit 3).
DECLARED_UNLABELLED_FILE_EXTRA="${OPENDDIL_DECLARED_UNLABELLED_EXTRA:-}"
if [ -n "$DECLARED_UNLABELLED_FILE_EXTRA" ] && [ ! -f "$DECLARED_UNLABELLED_FILE_EXTRA" ]; then
  echo "OPENDDIL_DECLARED_UNLABELLED_EXTRA names '$DECLARED_UNLABELLED_FILE_EXTRA', which is not a file. GATE NOT RUN." >&2
  exit 3
fi

# --- which store? -----------------------------------------------------------
# ONE GATE PER STORE, AND EVERY TIER HAS ONE.
#
# The §7 gate's question is "is every labelled row in THIS DEPLOYMENT
# labelled?" — and once tiers have their own stores and their own
# authorizers, "this deployment" stops being one place. A tier decides
# locally against its own data, so enabling enforcement there is a decision
# about THAT store, and a pass at the root says nothing about it.
#
# That is the same error the script's closing paragraph already refuses one
# level up: a result about one cluster restated as a claim about another.
# Tiers make it available one level down, inside a single cluster.
#
#   --context <ctx>  REQUIRED: the kube context every call names
#                 (also --context=<ctx>)
#   --tier <id>   gate ONE tier's own store (tier-pg-<id>, user `openddil`)
#   --root-only   gate ONLY the root store
#   --all-tiers   accepted, and now the default; kept so existing invocations
#                 and runbooks keep working unchanged
#
# EVERY STORE IS THE DEFAULT, BY CONSTRUCTION.
#
# This used to default to the root alone and require `--all-tiers` to do the
# whole deployment. The flag existed and worked; the readiness checklist
# invoked the single-store form, and on 2026-09-17 that run was recorded as
# readiness while two tier stores held unlabelled rows. The gate's own footer
# said what it was -- "a statement about the root store AND NOTHING ELSE" --
# and it was read as a pass anyway.
#
# That is the covers-one-of-N shape one level up from the code: the mechanism
# existed, the procedure did not use it. A correct default fixes it where
# remembering a flag does not, so the narrow answer is now the one you have
# to ask for by name.
TIER=""
ALL_TIERS=1
while [ $# -gt 0 ]; do
  case "$1" in
    -n) NS="$2"; shift 2 ;;
    -p) POD="$2"; shift 2 ;;
    --context) shift 2 ;;       # read above, before the guard
    --context=*) shift ;;
    --tier) TIER="$2"; ALL_TIERS=0; shift 2 ;;
    --root-only) ALL_TIERS=0; shift ;;
    --all-tiers) ALL_TIERS=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# The two stores are NOT symmetric and the difference has bitten before: the
# ROOT store's superuser is `postgres`, a TIER store's is `openddil`. Using
# the wrong one fails with `FATAL: role "openddil" does not exist`, which
# reads as a broken gate rather than a wrong flag. (PILOT-RUNBOOK §4 rung
# (ii) carries the same note for the same reason.)
if [ -n "$TIER" ]; then
  REL="${OPENDDIL_RELEASE:-openddil}"
  POD="${REL}-tier-pg-${TIER}-0"
  PGUSER="openddil"
fi

# Reads that did not finish are collected here (see q below). A non-empty file
# at exit replaces whatever verdict the script reached with 3, GATE NOT RUN.
Q_FAIL="$(mktemp)" || { echo "cannot create a scratch file. GATE NOT RUN." >&2; exit 3; }
on_exit() {
  if [ -s "$Q_FAIL" ]; then
    echo "GATE NOT RUN: an in-pod read did not finish:" >&2
    cat "$Q_FAIL" >&2
    rm -f "$Q_FAIL"
    exit 3
  fi
  rm -f "$Q_FAIL"
}
trap on_exit EXIT

if [ "$ALL_TIERS" -eq 1 ]; then
  # Discover tiers from the cluster rather than from a list. Same rule as the
  # table enumeration below: ask the running system, because a hardcoded list
  # answers a question about the schema of record instead of the deployment.
  # Resolved to an absolute path and run through bash, so the self-call works
  # however this was invoked. `self="$0"` broke under `bash <name>.sh`: $0 is
  # then a bare name, the exec fails with 127, and that 127 used to be
  # reported as a failing store.
  self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  # A list that never answered is not an empty list: with no tiers read, the
  # verdict below would claim no tier store exists.
  pods_out="$(kubectl --context "$CTX" get pods -n "$NS" -o name --request-timeout=30s 2>&1)"; pods_rc=$?
  if [ "$pods_rc" -ne 0 ]; then
    echo "cannot list pods in namespace $NS on context $CTX (exit $pods_rc): ${pods_out%%$'\n'*}" >&2
    echo "Tier stores cannot be discovered, so no claim about them or about the root alone can be made. GATE NOT RUN." >&2
    exit 3
  fi
  tiers="$(printf '%s\n' "$pods_out" | sed -n 's|^pod/.*-tier-pg-\(.*\)-0$|\1|p' | sort -u)"
  echo "gating the root store and $(printf '%s' "$tiers" | grep -c .) tier store(s)"
  echo
  failed=""; notrun=""; declared_all=""
  sub_out="$(mktemp)"
  # One store: stream its report, keep a copy to read its declared-unlabelled
  # line, and sort its exit into PASS / FAIL / NOT RUN.
  run_store() {
    local label="$1"; shift
    bash "$self" "$@" 2>&1 | tee "$sub_out"
    local s="${PIPESTATUS[0]}"
    case "$s" in
      0) : ;;
      1) failed="$failed $label" ;;
      *) notrun="$notrun $label(exit $s)" ;;
    esac
    declared_all="$declared_all $(sed -n 's/^DECLARED-UNLABELLED-EXCUSED://p' "$sub_out")"
  }
  # --root-only is REQUIRED here: the default is now every store, so a bare
  # self-call would recurse until something ran out.
  run_store root --context "$CTX" -n "$NS" --root-only
  for t in $tiers; do
    echo
    echo "=============================================================="
    run_store "$t" --context "$CTX" -n "$NS" --tier "$t"
  done
  rm -f "$sub_out"
  echo
  n_tiers="$(printf '%s' "$tiers" | grep -c .)"
  declared_ids="$(printf '%s\n' $declared_all | sed '/^$/d' | sort -u | tr '\n' ' ')"
  n_declared="$(printf '%s\n' $declared_all | sed '/^$/d' | sort -u | grep -c . || true)"
  if [ -n "$failed" ]; then
    echo "AT LEAST ONE STORE FAILS:$failed — enforcement must not be enabled there." >&2
    echo "Every store is reported above; the first failure is not the only one." >&2
    [ -n "$notrun" ] && echo "ALSO NOT RUN (no verdict about these):$notrun" >&2
    exit 1
  fi
  if [ -n "$notrun" ]; then
    echo "GATE NOT RUN on:$notrun" >&2
    echo "Those stores were NOT CHECKED. This is the absence of an answer about" >&2
    echo "them -- not a pass, and not a failure of their data." >&2
    exit 3
  fi
  if [ "$n_tiers" -eq 0 ]; then
    # "ALL STORES PASS" over zero tier stores is a true statement that
    # reads as a claim about tiers. It is not one. A deployment with
    # tierNode disabled has exactly one store, and saying so is the
    # difference between a result and an impression.
    echo "THE ROOT STORE PASSES. No tier store exists in this deployment,"
    echo "so this says NOTHING about per-tier enforcement — there is none"
    echo "to say anything about."
  else
    echo "ALL $((n_tiers + 1)) STORES PASS (root + $n_tiers tier)."
  fi
  # The excuse is part of the verdict, so it is printed with it -- never only
  # in a per-store section someone may have scrolled past.
  if [ "$n_declared" -gt 0 ]; then
    echo "$n_declared declared unlabelled asset(s), excused by declaration: $declared_ids"
    echo "  ($DECLARED_UNLABELLED_FILE${DECLARED_UNLABELLED_FILE_EXTRA:+, $DECLARED_UNLABELLED_FILE_EXTRA})"
  else
    echo "0 declared unlabelled assets."
  fi
  exit 0
fi

# WHICH CLUSTER AM I ABOUT TO ASSERT ABOUT?
# Printed always, because this gate's output is a claim about ONE deployment
# and the most expensive mistake available here is restating one cluster's
# result as a claim about another (EXCHANGE-LEDGER X-7). It is the --context
# argument, which every kubectl call below names.
# THE LABEL-KEY FILTER MODE, READ FROM THE GATEWAY THAT SERVES THIS STORE.
#
# Which rows are hidden is decided by what the gateway filters on, so the
# gate asks the gateway as deployed rather than assuming a mode. The PEP
# reads OPENDDIL_LABEL_KEY_FILTER: "true" (trimmed, any case) is on, and
# anything else, or the variable unset, is off (its own default). The root
# store is served by deploy/<release>-pep, a tier store by
# deploy/<release>-tier-pep-<tier>; the variable is read from the `pep`
# container's env.
#
# The gate does not guess. If it cannot tell the mode, it does not run: the
# Deployment or its pep container is missing, the variable is set more than
# once or from a reference (valueFrom), or it is unset while the container
# has envFrom, which could set it. With the filter on, the same holds for
# the three table lists the PEP classes tables by, because they say which
# tables it filters by key.
KF_REL="${OPENDDIL_RELEASE:-openddil}"
if [ -n "$TIER" ]; then KF_DEPLOY="${KF_REL}-tier-pep-${TIER}"; else KF_DEPLOY="${KF_REL}-pep"; fi
KF_C='.spec.template.spec.containers[?(@.name=="pep")]'
kf_get() { kubectl --context "$CTX" get deploy -n "$NS" "$KF_DEPLOY" --request-timeout=30s -o "jsonpath={$1}" 2>&1; }
kf_cannot_tell() {
  echo "cannot tell the label-key filter mode from deploy/$KF_DEPLOY: $1" >&2
  echo "  Which rows are hidden depends on that mode, so no row can be judged." >&2
  echo "GATE NOT RUN." >&2
  exit 3
}
# kf_env <VAR>: KF_SET=1 and KF_VAL=<value> if the pep container sets VAR
# with a plain value; KF_SET=0 if it does not set it and has no envFrom.
# Anything else stops the gate.
kf_env() {
  local names vf ef rc
  names="$(kf_get "$KF_C.env[?(@.name==\"$1\")].name")"; rc=$?
  [ "$rc" -eq 0 ] || kf_cannot_tell "reading $1 failed: $(printf '%s' "$names" | head -1)"
  case "$names" in
    "") KF_SET=0; KF_VAL=""
        ef="$(kf_get "$KF_C.envFrom")"; rc=$?
        [ "$rc" -eq 0 ] || kf_cannot_tell "reading envFrom failed: $(printf '%s' "$ef" | head -1)"
        [ -z "$ef" ] || kf_cannot_tell "$1 is not set in env, and the pep container has envFrom, which could set it"
        return 0 ;;
    "$1") : ;;
    *) kf_cannot_tell "$1 is set more than once" ;;
  esac
  vf="$(kf_get "$KF_C.env[?(@.name==\"$1\")].valueFrom")"; rc=$?
  [ "$rc" -eq 0 ] || kf_cannot_tell "reading $1 failed: $(printf '%s' "$vf" | head -1)"
  [ -z "$vf" ] || kf_cannot_tell "$1 is set from a reference (valueFrom), not a value"
  KF_VAL="$(kf_get "$KF_C.env[?(@.name==\"$1\")].value")"; rc=$?
  [ "$rc" -eq 0 ] || kf_cannot_tell "reading $1 failed: $(printf '%s' "$KF_VAL" | head -1)"
  KF_SET=1
}
kf_names="$(kf_get '.spec.template.spec.containers[*].name')" ||
  kf_cannot_tell "the Deployment could not be read: $(printf '%s' "$kf_names" | head -1)"
case " $kf_names " in
  *" pep "*) : ;;
  *) kf_cannot_tell "it has no container named pep (containers: ${kf_names:-none})" ;;
esac
kf_env OPENDDIL_LABEL_KEY_FILTER
# Trim the ends only, as the gateway's strip() does. LC_ALL=C makes [[:space:]]
# space, \t, \n, \v, \f and \r. One known difference: Python's strip() also
# trims \x1c-\x1f and Unicode spaces, and this trim does not.
kf_norm="$(LC_ALL=C
  v="$KF_VAL"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"
if [ "$KF_SET" -eq 0 ]; then
  KEY_FILTER=off; KF_WHY="OPENDDIL_LABEL_KEY_FILTER not set: the gateway's default"
elif [ "$kf_norm" = "true" ]; then
  KEY_FILTER=on; KF_WHY="OPENDDIL_LABEL_KEY_FILTER=$KF_VAL"
else
  KEY_FILTER=off; KF_WHY="OPENDDIL_LABEL_KEY_FILTER=$KF_VAL, which the gateway reads as off"
fi
# With the filter on, the PEP filters by key every table it classes as
# nation-filtered: its labelled list, plus failure_episodes whenever that
# list is set, or every table when none of its three lists is set
# (pep.py's table_class). The lists are read the same way as the mode.
KF_LABELED=""; KF_ALL_NATION=0
if [ "$KEY_FILTER" = on ]; then
  kf_env OPENDDIL_LABELED_TABLES; KF_LABELED="$(printf '%s' "$KF_VAL" | tr -d ' \t')"
  kf_env OPENDDIL_ROLE_SERVED_TABLES; kf_role="$(printf '%s' "$KF_VAL" | tr -d ' \t,')"
  kf_env OPENDDIL_SUBJECT_SCOPED_TABLES; kf_subj="$(printf '%s' "$KF_VAL" | tr -d ' \t,')"
  if [ -z "$(printf '%s' "$KF_LABELED" | tr -d ',')" ] && [ -z "$kf_role" ] && [ -z "$kf_subj" ]; then
    KF_ALL_NATION=1
  elif [ -n "$(printf '%s' "$KF_LABELED" | tr -d ',')" ]; then
    KF_LABELED="$KF_LABELED,failure_episodes"
  fi
fi

# THE ROLLOUT. A template is what was asked for, not what serves: after a
# rollout that did not finish, the serving pods can run the other mode.
# kf_read <NAME> <jsonpath>: sets NAME, or stops the gate.
kf_read() {
  local out
  out="$(kf_get "$2")" || kf_cannot_tell "reading $2 failed: $(printf '%s' "$out" | head -1)"
  printf -v "$1" '%s' "$out"
}
kf_read RO_GEN '.metadata.generation'
kf_read RO_OBS '.status.observedGeneration'
kf_read RO_WANT '.spec.replicas'
kf_read RO_HAVE '.status.replicas'
kf_read RO_UPD '.status.updatedReplicas'
kf_read RO_AVAIL '.status.availableReplicas'
RO_OBS="${RO_OBS:-0}"; RO_HAVE="${RO_HAVE:-0}"; RO_UPD="${RO_UPD:-0}"; RO_AVAIL="${RO_AVAIL:-0}"
if ! { [ "$RO_OBS" = "$RO_GEN" ] && [ "${RO_WANT:-0}" -ge 1 ] && [ "$RO_HAVE" = "$RO_WANT" ] \
       && [ "$RO_UPD" = "$RO_WANT" ] && [ "$RO_AVAIL" = "$RO_WANT" ]; }; then
  kf_cannot_tell "its rollout is not complete (generation=$RO_GEN observedGeneration=$RO_OBS spec.replicas=$RO_WANT status.replicas=$RO_HAVE updatedReplicas=$RO_UPD availableReplicas=$RO_AVAIL), so the serving pods may run a mode other than the template's"
fi

echo "ADR-0029 completeness gate"
echo "  context:   $CTX"
echo "  store:     $([ -n "$TIER" ] && echo "tier $TIER" || echo root)"
echo "  namespace: $NS   pod: $POD   db: $PGDB   user: $PGUSER"
echo "  key filter: $KEY_FILTER, read from deploy/$KF_DEPLOY container pep ($KF_WHY)"
if [ "$KEY_FILTER" = on ]; then
  if [ "$KF_ALL_NATION" -eq 1 ]; then
    echo "              hidden by key (a refused: label_key) on every table: the PEP sets no table list"
  else
    echo "              hidden by key (a refused: label_key) on the PEP's nation-filtered tables; others by the projector's shape"
  fi
else
  echo "              hidden by the projector's shape only (no nation, empty release list)"
fi
echo "KEY-FILTER-MODE: $KEY_FILTER"
echo "KEY-FILTER-ROLLOUT: complete generation=$RO_GEN observed=$RO_OBS replicas=$RO_WANT updated=$RO_UPD available=$RO_AVAIL"
echo

# The read carries its own timeout inside the pod: a local kill leaves psql
# running there. An unfinished read is no answer, so it is recorded in $Q_FAIL
# (the EXIT trap then exits 3) and also printed as an ERROR for the callers
# that grep the output. A psql error (exit 1, 2, 3) is an answer and is left
# as it is. q runs in subshells, which is why the record is a file.
q() {
  local out rc unfinished=0
  out="$(kubectl --context "$CTX" exec --request-timeout="${COMPLETENESS_REQUEST_TIMEOUT:-60s}" -n "$NS" "$POD" -- timeout "${COMPLETENESS_REMOTE_TIMEOUT:-45}" psql -U "$PGUSER" -d "$PGDB" -At -c "$1" 2>&1)"
  rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  case "$rc" in
    0) : ;;
    124|137) unfinished=1 ;;
    *) case "${out%%$'\n'*}" in
         "Error from server"*|"Unable to connect"*|"error: "*) unfinished=1 ;;
       esac ;;
  esac
  if [ "$unfinished" -eq 1 ]; then
    printf '  exit %s: %s\n' "$rc" "${1:0:60}" >> "$Q_FAIL"
    echo "ERROR: in-pod read did not finish (exit $rc)"
  fi
  return "$rc"
}

# Declared-empty tables. Parsed with grep/sed rather than a YAML library so
# this script keeps its only dependency being kubectl — the same reason the
# rest of it composes SQL by hand.
# A DECLARATION MAY BE SCOPED TO A CLASS OF STORE.
#
# `asset_registry` is populated at the ROOT (14 rows) and empty at every tier,
# because the registry is a root-side component (ADR-0028) and no tier
# projector has a mapping for it. Declaring it empty without a scope would
# excuse it at the root too -- so the day the root's registry emptied, the
# gate that exists to notice would be the thing explaining it away.
#
# An entry may therefore carry `stores: [tier]` or `stores: [root]`, or name
# tiers explicitly. NO `stores:` KEY MEANS EVERY STORE, so every existing
# declaration keeps its current meaning.
#
# Found 2026-09-18 on the first --all-tiers run that got far enough to reach
# this branch: the edge stores were failing earlier on unlabelled rows, so
# nothing had ever asked the question at a tier.
THIS_STORE="root"
TIER_KIND=""
if [ -n "$TIER" ]; then
  THIS_STORE="tier"
  # LEAF OR INTERMEDIATE, derived rather than listed.
  #
  # Some tables are empty at a LEAF and populated at an INTERMEDIATE: the
  # region_* rollups are produced by a tier with children, so an edge store
  # has nothing that could write them, while the region's copies must keep
  # being checked. Declaring them `stores: [tier]` would excuse both.
  #
  # The distinction is taken from the RELAY KIND the chart already derives
  # from hasChildren: an intermediate runs `tier-uplink-<id>`, a leaf runs
  # `edge-hq-bridge-<id>`. Asked of the running deployment rather than read
  # from a list, same rule as the tier enumeration -- a hardcoded roster in
  # an ontology file answers a question about a topology instead of about
  # this one.
  if kubectl --context "$CTX" get deploy -n "$NS" -o name --request-timeout=30s 2>/dev/null \
       | grep -q -- "-tier-uplink-${TIER}\$"; then
    TIER_KIND="intermediate"
  else
    TIER_KIND="leaf"
  fi
fi

DECLARED_EMPTY=""
if [ -f "$EXPECTED_EMPTY" ]; then
  # Emit "table<TAB>scope-list" then filter to the entries in scope here. The
  # awk keeps the grep/sed-only dependency rule: kubectl and nothing else.
  # A SPARSE ENTRY IS NOT AN EXPECTED-EMPTY ENTRY and must never be read as
  # one. Found 2026-09-18 by red-checking the sparse branch: this awk emitted
  # every entry lacking a `stores:` key, so `tactical_events` -- which carries
  # `sparse: true` and no scope -- landed in BOTH lists. is_declared_empty is
  # tested first, so it won, and the conditional producer check never ran.
  # A conditional declaration silently became an unconditional one: precisely
  # the "explains away a stopped producer" failure the sparse category was
  # added to prevent, arriving inside the parser for it.
  DECLARED_EMPTY="$(sed -n '/^expected_empty:/,$p' "$EXPECTED_EMPTY" | awk -v store="$THIS_STORE" -v tier="$TIER" -v kind="$TIER_KIND" '
    /^  [a-z_][a-z_0-9]*:[[:space:]]*$/ {
      if (tbl != "") emit()
      tbl = $1; sub(":", "", tbl); scopes = ""; sparse = 0
      next
    }
    /^    sparse:[[:space:]]*true[[:space:]]*$/ { sparse = 1; next }
    /^    stores:[[:space:]]*\[/ {
      scopes = $0
      sub(/^[^[]*\[/, "", scopes); sub(/\].*$/, "", scopes); gsub(/[ \t"]/, "", scopes)
      next
    }
    END { if (tbl != "") emit() }
    function emit(   n, a, i) {
      if (sparse) return                               # conditional: handled elsewhere
      if (scopes == "") { print tbl; return }          # unscoped = every store
      n = split(scopes, a, ",")
      for (i = 1; i <= n; i++)
        if (a[i] == store || (tier != "" && a[i] == tier) \
            || (kind != "" && a[i] == kind)) { print tbl; return }
    }')"
  # SPARSE tables: empty is expected only WHILE THE PRODUCER IS ALIVE.
  # Parsed separately from declared-empty because it is a different claim --
  # "nothing produces this here" versus "this producer speaks rarely".
  #
  # EACH ENTRY NAMES ITS OWN PRODUCER. `tactical_events`'s producer is the
  # fusion derive stage; `effector_launch`'s is its own projector consumer
  # group, and fusion's verdict says nothing about it. DECLARED_SPARSE is
  # therefore "table<TAB>producer" lines, not a bare table list -- a sparse
  # entry with no `producer:` key defaults to `derive-stage` (backward
  # compatible with every entry written before this key existed).
  DECLARED_SPARSE="$(sed -n '/^expected_empty:/,$p' "$EXPECTED_EMPTY" | awk '
    /^  [a-z_][a-z_0-9]*:[[:space:]]*$/ {
      if (tbl != "" && sparse) emit()
      tbl = $1; sub(":", "", tbl); sparse = 0; producer = ""
      next
    }
    /^    sparse:[[:space:]]*true[[:space:]]*$/ { sparse = 1; next }
    /^    producer:[[:space:]]*/ {
      producer = $0
      sub(/^[^:]*:[[:space:]]*/, "", producer); gsub(/[[:space:]]+$/, "", producer)
      next
    }
    END { if (tbl != "" && sparse) emit() }
    function emit() { print tbl "\t" (producer == "" ? "derive-stage" : producer) }')"
  DECLARED_SPARSE_NAMES="$(printf '%s\n' "$DECLARED_SPARSE" | cut -f1 | sed '/^$/d')"
  echo "  declared-empty: $(printf '%s' "$DECLARED_EMPTY" | tr '\n' ' ')"
  echo "                  (from $EXPECTED_EMPTY, in scope for: $THIS_STORE${TIER:+ $TIER}${TIER_KIND:+ [$TIER_KIND]})"
  [ -n "$DECLARED_SPARSE_NAMES" ] && \
    echo "  declared-sparse: $(printf '%s' "$DECLARED_SPARSE_NAMES" | tr '\n' ' ') (empty OK only while each one's own producer is alive)"
  if printf '%s\n' "$DECLARED_SPARSE" | cut -f2 | grep -qx 'effector-launch'; then
    if [ -n "${OPENDDIL_EFFECTOR_CONSUMER_RESULT+x}" ]; then
      echo "  effector probe: caller-supplied file ${OPENDDIL_EFFECTOR_CONSUMER_RESULT} (not re-measured)"
    else
      echo "  effector probe: per store (this run measures its own group; OPENDDIL_EFFECTOR_CONSUMER_RESULT not set)"
    fi
  fi
  if printf '%s\n' "$DECLARED_SPARSE" | cut -f2 | grep -qx 'munition-track'; then
    if [ -n "${OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT+x}" ]; then
      echo "  munition-track probe: caller-supplied file ${OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT} (not re-measured)"
    else
      echo "  munition-track probe: per store (this run measures its own group; OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT not set)"
    fi
  fi
else
  echo "  declared-empty: NONE — no $EXPECTED_EMPTY"
  echo "                  every empty labelled table will be reported as"
  echo "                  unexplained, which is the intended default."
fi
echo

is_declared_empty() {
  grep -qx "$1" <<<"$DECLARED_EMPTY"
}

# ---------------------------------------------------------------------------
# DECLARED-UNLABELLED ASSETS: a deliberate unlabelled fixture, named
# ---------------------------------------------------------------------------
# See lab-declared-unlabelled.yaml's header for the whole argument. In short:
# a lab that keeps one asset unlabelled on purpose had a gate that was red on
# every run, and a gate that is always red is not read. A declared asset's
# values -- THAT ASSET's, matched on the key column -- are subtracted from the
# count; every other unlabelled value fails exactly as before. The excused
# assets are named on the verdict line, and a declared asset that is NOT
# unlabelled in a store it is declared for FAILS the gate (stale excuse).
# An entry means "unlabelled unless a declaration exists in that store": the
# gate reads asset_declaration first, and an id with a row there leaves the
# excuse list for this store.
#
# SCOPED TO ONE CLUSTER: the file's `context:` must equal this run's context.
# Parse one declared-unlabelled file. $1 = file, $2 = "scope" (print the ids in
# scope for THIS store) or "all" (print every declared id, scope ignored; used
# only to catch an id declared in both files at any store). One awk block
# serves both files so they cannot disagree about the format.
du_parse() {
  sed -n '/^declared_unlabelled:/,$p' "$1" | awk -v mode="$2" -v store="$THIS_STORE" -v tier="$TIER" -v kind="$TIER_KIND" '
    /^  "[^"]+":[[:space:]]*$/ {
      if (id != "") emit()
      id = $1; gsub(/"/, "", id); sub(/:$/, "", id); scopes = ""
      next
    }
    /^    stores:[[:space:]]*\[/ {
      scopes = $0
      sub(/^[^[]*\[/, "", scopes); sub(/\].*$/, "", scopes); gsub(/[ \t"]/, "", scopes)
      next
    }
    END { if (id != "") emit() }
    function emit(   n, a, i) {
      if (mode == "all" || scopes == "") { print id; return }
      n = split(scopes, a, ",")
      for (i = 1; i <= n; i++)
        if (a[i] == store || (tier != "" && a[i] == tier) \
            || (kind != "" && a[i] == kind)) { print id; return }
    }'
}

# Gate one declared-unlabelled file on its context and report it. $1 = file,
# $2 = variable to receive its in-scope ids, $3 = variable to receive its full
# declared set (both set only when the file's context matches this run).
du_load() {
  local file="$1" ctx ids
  if [ -f "$file" ]; then
    ctx="$(sed -n 's/^context:[[:space:]]*\([^[:space:]#]*\).*$/\1/p' "$file" | head -1)"
    if [ "$ctx" = "$CTX" ]; then
      ids="$(du_parse "$file" scope)"
      printf -v "$2" '%s' "$ids"
      printf -v "$3" '%s' "$(du_parse "$file" all)"
      echo "  declared-unlabelled: $(printf '%s' "${ids:-NONE in scope}" | tr '\n' ' ')"
      echo "                  (from $file, context $ctx)"
    else
      echo "  declared-unlabelled: NONE — $file is for context"
      echo "                  '${ctx:-<unset>}', this run is '$CTX'; the whole file is ignored."
    fi
  else
    echo "  declared-unlabelled: NONE — no $file"
  fi
}

DECLARED_UNLABELLED=""
DU_ALL_MAIN=""
du_load "$DECLARED_UNLABELLED_FILE" DECLARED_UNLABELLED DU_ALL_MAIN
DU_EXTRA_IDS=""
if [ -n "$DECLARED_UNLABELLED_FILE_EXTRA" ]; then
  DU_ALL_EXTRA=""
  du_load "$DECLARED_UNLABELLED_FILE_EXTRA" DU_EXTRA_IDS DU_ALL_EXTRA
  # An id declared in both files is a config error, checked on the full sets
  # so it is caught at every store, before any SQL runs.
  du_dup=""
  while read -r id; do
    [ -n "$id" ] && grep -qxF -- "$id" <<<"$DU_ALL_MAIN" && du_dup="$du_dup $id"
  done <<<"$DU_ALL_EXTRA"
  if [ -n "$du_dup" ]; then
    echo "declared-unlabelled id(s) declared in BOTH files:$du_dup" >&2
    echo "  $DECLARED_UNLABELLED_FILE and $DECLARED_UNLABELLED_FILE_EXTRA. GATE NOT RUN." >&2
    exit 3
  fi
  DECLARED_UNLABELLED="$(printf '%s\n%s\n' "$DECLARED_UNLABELLED" "$DU_EXTRA_IDS" | sed '/^$/d')"
fi

# The file that declared id $1, and its reason text. Looks in the extra file
# only for ids it declared.
du_file_for() {
  if [ -n "$DU_EXTRA_IDS" ] && grep -qxF -- "$1" <<<"$DU_EXTRA_IDS"; then
    echo "$DECLARED_UNLABELLED_FILE_EXTRA"
  else
    echo "$DECLARED_UNLABELLED_FILE"
  fi
}
du_reason() {
  sed -n "/^  \"$1\":/,/^  \"/p" "$(du_file_for "$1")" | sed -n '/reason:/,$p' | sed '1d;/^  "/d' | tr '\n' ' ' | tr -s ' '
}
echo
# SQL list of the declared ids, for `key IN (...)`. Ids are checked against a
# conservative charset first: they are spliced into SQL by hand.
DU_SQL=""
for id in $DECLARED_UNLABELLED; do
  if ! grep -qE '^[A-Za-z0-9:._-]+$' <<<"$id"; then
    echo "declared-unlabelled id '$id' has characters outside [A-Za-z0-9:._-]." >&2
    echo "Refusing to splice it into SQL. GATE NOT RUN." >&2
    exit 3
  fi
  DU_SQL="${DU_SQL:+$DU_SQL,}'$id'"
done

# DECLARATION STATE. An entry above means "unlabelled unless a declaration
# exists in THIS store". Read asset_declaration for the declared ids before
# the table scan; an id with a row there is expected to be labelled, so it
# leaves the excuse list for this store (DECLARED_UNLABELLED, then DU_SQL,
# which every later reader -- the per-table subtraction, the region-rollup and
# phantom-partial correlates, the stale check -- reads) and any unlabelled
# value it still has is an ordinary finding.
if [ -n "$DU_SQL" ]; then
  decl_q="SELECT to_regclass('public.asset_declaration') IS NOT NULL;"
  decl_has="$(q "$decl_q" </dev/null)"
  case "$decl_has" in
    t)
      decl_q="SELECT asset_id FROM asset_declaration WHERE asset_id IN ($DU_SQL);"
      decl_ids="$(q "$decl_q" </dev/null)"
      if [ -n "$decl_ids" ] && printf '%s\n' "$decl_ids" | grep -qvE '^[A-Za-z0-9:._-]+$'; then
        echo "asset_declaration query returned something other than an id list: $decl_ids" >&2
        echo "  query: $decl_q" >&2
        echo "GATE NOT RUN." >&2
        exit 3
      fi
      du_pruned=""
      for id in $DECLARED_UNLABELLED; do
        if grep -qxF -- "$id" <<<"$decl_ids"; then
          echo "  declared-unlabelled: $id HAS A DECLARATION in this store — expected labelled, excuse inactive"
        else
          du_pruned="${du_pruned:+$du_pruned$'\n'}$id"
        fi
      done
      DECLARED_UNLABELLED="$du_pruned"
      DU_SQL=""
      for id in $DECLARED_UNLABELLED; do
        DU_SQL="${DU_SQL:+$DU_SQL,}'$id'"
      done
      ;;
    f)
      echo "  asset_declaration: absent in this store — no declarations"
      ;;
    *)
      echo "asset_declaration probe returned neither t nor f: $decl_has" >&2
      echo "  query: $decl_q" >&2
      echo "GATE NOT RUN." >&2
      exit 3
      ;;
  esac
fi

# The key column a table's rows are named by: asset_id, else subject, else
# region_id, else empty. Shared by the declared-unlabelled subtraction and
# the findings list, so the two cannot disagree about which rows an id names.
key_column() {
  local cand n
  for cand in asset_id subject region_id; do
    n="$(q "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='$1' AND column_name='$cand';")"
    if [ "${n:-0}" = "1" ]; then echo "$cand"; return; fi
  done
}

# ---------------------------------------------------------------------------
# REGION-KEYED ROLLUPS: excused ONLY on an exact match
# ---------------------------------------------------------------------------
# A non-aggregate table keyed on region_id, carrying a per-region fleet_total,
# can show the same shape the phantom-partial correlate further below was
# built for: a region whose only assets are the declared-unlabelled fixture
# composes into a single NULL-nation, NULL-releasable_to row for that region,
# honestly. The rule is generalised past one named view on purpose -- nothing
# below names a table, only the shape "non-aggregate, keyed on region_id,
# carries a per-region fleet_total", so a future rollup of the same shape is
# covered without a second copy of this logic.
#
# EXCUSED ONLY ON AN EXACT MATCH, same discipline as the phantom-partial rule:
# the NULL-label row's fleet_total must EQUAL the number of declared-
# unlabelled assets asset_logistics_status places in that region, and that
# count must be non-zero. One asset more or fewer than declared, and the row
# stays a finding.
#
# ONE RULE, ONE PLACE: the counting path and the findings-listing path both
# call this function for the same table, so they cannot disagree about which
# regions are excused.
#
# Found 2026-10-03, the first gate run after asset_lifecycle_summary landed:
# region-west's only asset is the declared-unlabelled fixture, so the view's
# only row for that region is (region-west, NULL, NULL, fleet_total 1) --
# correct composition, not a missing label.
has_fleet_total_column() {
  local n
  n="$(q "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='$1' AND column_name='fleet_total';" </dev/null)"
  [ "${n:-0}" = "1" ]
}

# Regions of table $1 excused by an exact match. One "region_id|fleet_total"
# line per excused region; nothing if $1 has no fleet_total column or there
# is no declared-unlabelled fixture to match against.
excused_region_rollup_rows() {
  local t="$1" r ft dn
  [ -n "$DU_SQL" ] || return 0
  has_fleet_total_column "$t" || return 0
  while IFS='|' read -r r ft; do
    [ -n "$r" ] || continue
    dn="$(q "SELECT count(*) FROM asset_logistics_status WHERE region_id='$r' AND asset_id IN ($DU_SQL);" </dev/null)"
    if [ "$ft" = "$dn" ] && [ "${dn:-0}" != "0" ]; then
      printf '%s|%s\n' "$r" "$ft"
    fi
  done < <(q "SELECT region_id, fleet_total FROM \"$t\" WHERE originator_nation IS NULL AND releasable_to IS NULL;" </dev/null)
}

# ---------------------------------------------------------------------------
# THE THIRD TERM: is the producer alive?
# ---------------------------------------------------------------------------
# `tactical_events` at the root is empty most of the time and that is CORRECT:
# events fire on TRANSITIONS, a stable fleet emits none, and the root prunes
# at 24h. Declaring it expected-empty would have been wrong -- the declaration
# would equally explain away a producer that had genuinely stopped, which is
# the move expected-empty.yaml's own header exists to make visible.
#
# The table cannot be its own evidence. If it is empty there is no newest row
# to age against retention, so the checkable condition is not "past retention"
# but "the producer is demonstrably completing" -- measured per entry, by a
# probe that NAMES its producer rather than by one script for every table.
# `tactical_events`'s producer is check-derive-stage.sh, which asks whether
# fusion completes invocations. `effector_launch`'s producer is its own
# projector consumer group, which fusion's verdict says nothing about --
# check-effector-consumer.sh measures that one instead; `munition_track`
# (ADR-0049) is a third, its own group again (--producer munition-track), and
# is never answered by the effector group's file. producer_state()
# below takes the producer name from the entry and reads the matching result
# file; it used to come from one script for every entry, and now comes per
# entry (ontology/expected-empty.yaml's `producer:` key).
#
# The effector-launch probe is run BY THE GATE, once per store, unless the
# caller names a result file (OPENDDIL_EFFECTOR_CONSUMER_RESULT). One file
# cannot name every store's consumer group, and the every-store run gates the
# root and each tier in turn; right after a reset every store's
# effector_launch is empty, so a single hand-run result would answer for one
# store and leave the rest unmeasured. Each store therefore gets its own
# file (openddil-effector-consumer-<store>.result), deleted before the probe
# so a stale file can never answer for this run. The probe's exit code is not
# the verdict: the file it writes, read back through the checks below, is.
# A caller-supplied file is read as before, for every store, and is not
# re-measured. OPENDDIL_EFFECTOR_PROBE and OPENDDIL_EFFECTOR_PROBE_WINDOW_S
# override the probe script and its window (seconds, default 60). The
# munition-track twin is OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT, with the
# file openddil-munition-track-consumer-<store>.result.
#
#   empty AND producer completing      -> sparse   (green, with the reason)
#   empty AND producer not completing  -> stopped  (a finding)
#   empty AND no fresh measurement     -> unexplained (a finding)
#
# THE THIRD BRANCH IS THE LOAD-BEARING ONE. Absence of evidence buys nothing:
# a gate that treats "nobody measured" as "probably fine" is the reassuring
# zero this whole file was written to refuse. So this FAILS CLOSED to the
# behaviour it had before the category existed. An unrecognised producer
# name falls in this same branch -- never read as sparse-green.
#
# Same shape as the relay stall probe's `destination reachable` clause: an
# absence is benign only when something else proves the source is alive.
DERIVE_RESULT="${OPENDDIL_DERIVE_RESULT:-${TMPDIR:-/tmp}/openddil-derive-stage.result}"
# A measurement older than this is not evidence about now. Deliberately short:
# the derive stage wedged for eight hours once while every other instrument
# stayed green, so a verdict from that long ago says nothing about this run.
DERIVE_MAX_AGE_S="${OPENDDIL_DERIVE_MAX_AGE_S:-1800}"

if [ -n "${OPENDDIL_EFFECTOR_CONSUMER_RESULT+x}" ]; then
  EFFECTOR_RESULT_CALLER_SET=1
else
  EFFECTOR_RESULT_CALLER_SET=0
fi
EFFECTOR_CONSUMER_RESULT="${OPENDDIL_EFFECTOR_CONSUMER_RESULT:-${TMPDIR:-/tmp}/openddil-effector-consumer.result}"
EFFECTOR_PROBE="${OPENDDIL_EFFECTOR_PROBE:-$(cd "$(dirname "$0")" && pwd)/check-effector-consumer.sh}"
EFFECTOR_PROBE_WINDOW_S="${OPENDDIL_EFFECTOR_PROBE_WINDOW_S:-60}"
EFFECTOR_CONSUMER_MAX_AGE_S="${OPENDDIL_EFFECTOR_CONSUMER_MAX_AGE_S:-1800}"

if [ -n "${OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT+x}" ]; then
  MUNITION_RESULT_CALLER_SET=1
else
  MUNITION_RESULT_CALLER_SET=0
fi
MUNITION_TRACK_CONSUMER_RESULT="${OPENDDIL_MUNITION_TRACK_CONSUMER_RESULT:-${TMPDIR:-/tmp}/openddil-munition-track-consumer.result}"

# The rpk consumer group check-effector-consumer.sh is expected to have
# measured for projector stem $1, AT THIS STORE -- the tier form on a tier
# run, the root form otherwise. A root run's result naming a tier's group (or
# vice versa), or another producer's group, says nothing about this store's
# own projector, same reasoning as the namespace check below, one level more
# specific.
expected_group() {
  if [ -n "$TIER" ]; then
    echo "tier-projector-$1-${TIER}"
  else
    echo "projector-$1"
  fi
}

# Run the per-store probe for producer $1 (log label $3) once per gate process, writing
# result file $2. stdout here is captured by the caller's $(...), so the
# probe's output goes to a log, never to stdout. The marker (this gate's pid)
# keeps the probe to once per gate process even though producer_state runs in
# a subshell.
run_store_probe() {
  local producer="$1" file="$2" label="$3" rc=0
  if [ "$(cat "$file.probed" 2>/dev/null)" != "$$" ]; then
    rm -f "$file" "$file.probed"
    if [ -n "$TIER" ]; then
      OPENDDIL_EFFECTOR_CONSUMER_RESULT="$file" bash "$EFFECTOR_PROBE" --producer "$producer" --tier "$TIER" --context "$CTX" -n "$NS" "$EFFECTOR_PROBE_WINDOW_S" >"$file.log" 2>&1 || rc=$?
    else
      OPENDDIL_EFFECTOR_CONSUMER_RESULT="$file" bash "$EFFECTOR_PROBE" --producer "$producer" --context "$CTX" -n "$NS" "$EFFECTOR_PROBE_WINDOW_S" >"$file.log" 2>&1 || rc=$?
    fi
    printf '%s' "$$" > "$file.probed"
    echo "  $label probe (${TIER:-root}): exit $rc, log $file.log" >&2
  fi
}

producer_state() {
  # $1 = producer name, from the sparse entry's `producer:` key (or the
  # `derive-stage` default). -> "completing" | "not_completing" |
  # "unmeasured:<why>"
  local producer="$1" result max_age ok_verdict bad_verdict expected_grp=""
  case "$producer" in
    derive-stage)
      result="$DERIVE_RESULT"; max_age="$DERIVE_MAX_AGE_S"
      ok_verdict="COMPLETING"; bad_verdict="NOT_COMPLETING"
      ;;
    effector-launch)
      result="$EFFECTOR_CONSUMER_RESULT"; max_age="$EFFECTOR_CONSUMER_MAX_AGE_S"
      if [ "$EFFECTOR_RESULT_CALLER_SET" -eq 0 ]; then
        # Measure THIS store now. stdout here is captured by the caller's
        # $(...), so the probe's output goes to a log, never to stdout. The
        # marker (this gate's pid) keeps the probe to once per gate process
        # even though producer_state runs in a subshell.
        local file
        file="${TMPDIR:-/tmp}/openddil-effector-consumer-${TIER:-root}.result"
        run_store_probe effector-launch "$file" effector
        result="$file"
      fi
      ok_verdict="ALIVE"; bad_verdict="NOT_ALIVE"
      expected_grp="$(expected_group effector-launch)"
      ;;
    munition-track)
      result="$MUNITION_TRACK_CONSUMER_RESULT"; max_age="$EFFECTOR_CONSUMER_MAX_AGE_S"
      if [ "$MUNITION_RESULT_CALLER_SET" -eq 0 ]; then
        local mfile
        mfile="${TMPDIR:-/tmp}/openddil-munition-track-consumer-${TIER:-root}.result"
        run_store_probe munition-track "$mfile" munition-track
        result="$mfile"
      fi
      ok_verdict="ALIVE"; bad_verdict="NOT_ALIVE"
      expected_grp="$(expected_group munition-track)"
      ;;
    *)
      # UNKNOWN PRODUCER IS UNMEASURED, NEVER SPARSE-GREEN. A typo in the
      # ontology file (or a value from before this key existed and this
      # script) must not silently buy an empty table a pass.
      echo "unmeasured:unknown producer '$producer'"
      return
      ;;
  esac

  [ -f "$result" ] || { echo "unmeasured:no result file at $result"; return; }

  local epoch verdict age now line_ns
  epoch="$(sed -n 's/^epoch=//p' "$result" | head -1)"
  verdict="$(sed -n 's/^verdict=//p' "$result" | head -1)"
  case "$epoch" in ''|*[!0-9]*) echo "unmeasured:unreadable timestamp"; return ;; esac
  now="$(date -u +%s)"
  age=$(( now - epoch ))
  if [ "$age" -gt "$max_age" ]; then
    echo "unmeasured:result is ${age}s old, older than ${max_age}s"
    return
  fi

  # NAMESPACE CHECK. A result measured against a different namespace is a
  # measurement about a different deployment and says nothing about this
  # one -- applied to BOTH producers, but only when the file carries the
  # line: an older derive-stage result written before this line existed is
  # still read exactly as before.
  line_ns="$(sed -n 's/^namespace=//p' "$result" | head -1)"
  if [ -n "$expected_grp" ] && [ -z "$line_ns" ]; then
    echo "unmeasured:result names no namespace"
    return
  fi
  if [ -n "$line_ns" ] && [ "$line_ns" != "$NS" ]; then
    echo "unmeasured:result is for namespace $line_ns"
    return
  fi

  # GROUP CHECK (consumer-group producers only). A tier store's sparse entry is
  # answered only by a result measuring THAT tier's own consumer group; a
  # root run needs the root group. The probe has always written both lines,
  # so here (unlike derive-stage) a missing line is unmeasured, not excused.
  if [ -n "$expected_grp" ]; then
    local line_group
    line_group="$(sed -n 's/^group=//p' "$result" | head -1)"
    if [ "$line_group" != "$expected_grp" ]; then
      echo "unmeasured:result is for group $line_group, expected $expected_grp"
      return
    fi
  fi

  case "$verdict" in
    "$ok_verdict")  echo "completing" ;;
    "$bad_verdict") echo "not_completing" ;;
    *)              echo "unmeasured:verdict=${verdict:-<empty>}" ;;
  esac
}

is_declared_sparse() {
  grep -qx "$1" <<<"${DECLARED_SPARSE_NAMES:-}"
}

# The producer named for table $1's sparse declaration, or `derive-stage`
# if the entry carried no `producer:` key (backward compatible default).
producer_for_table() {
  awk -F'\t' -v t="$1" '$1==t{print $2; found=1} END{if(!found) print "derive-stage"}' <<<"${DECLARED_SPARSE:-}"
}

reason_for() {
  # The declared reason, flattened onto one line for the report. Printing it
  # here rather than only in the file is deliberate: the operator reading a
  # gate result is the person who needs to judge whether the reason is still
  # true.
  sed -n "/^  $1:/,/^  [a-z_]*:/p" "$EXPECTED_EMPTY" 2>/dev/null \
    | sed -n '/reason:/,/^    [a-z_]*:/p' \
    | sed '1s/.*reason:[[:space:]]*>-*//' | sed '$d' \
    | tr '\n' ' ' | tr -s ' ' | cut -c1-160
}

# --- step 1: derive the labelled-table set from the LIVE schema -------------
TABLES="$(q "SELECT table_name FROM information_schema.columns WHERE column_name = 'originator_nation' AND table_schema = 'public' ORDER BY table_name;")"
if grep -qiE "error|refused|not found|Unable to connect" <<<"$TABLES"; then
  echo "could not read information_schema — the gate DID NOT RUN." >&2
  echo "This is the absence of an answer, not a pass and not a fail:" >&2
  printf '%s\n' "$TABLES" | sed 's/^/    /' >&2
  exit 3
fi
if [ -z "$TABLES" ]; then
  echo "no table in this deployment carries originator_nation." >&2
  echo "Either the Arc 1 migration has not been applied here, or this is not" >&2
  echo "an OpenDDIL store. Refusing to report a vacuous pass." >&2
  exit 1
fi

# --- step 1b: THE TABLES THIS GATE COULD NOT SEE ----------------------------
# The enumeration above asks for tables that HAVE `originator_nation`, and
# then checks those for NULLs. It therefore answers "are the labelled tables
# labelled?" while being read as "is the served data partitionable?" — and
# those are different questions with different answers.
#
# A table with NO label columns at all was never in the enumeration, so the
# gate said complete while nine of fourteen served tables were answering 502
# through the gateway: the predicate names columns they do not have, Electric
# rejects the query, and the browser renders a transport failure as an
# absence of data. A 502 found what this gate could not.
#
# UNLABELABLE IS A FINDING, NOT A SKIP. It is reported here and, when the
# deployment declares `releasability.labeledTables`, reconciled against it —
# a list in a chart and columns in a schema are two copies of one fact.
echo
echo "labelability of every table in the store"
ALL="$(q "SELECT table_name FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE' ORDER BY table_name;")"
LABELLED_BOTH="$(q "SELECT table_name FROM information_schema.columns WHERE table_schema='public' AND column_name IN ('originator_nation','releasable_to') GROUP BY table_name HAVING count(DISTINCT column_name)=2 ORDER BY table_name;")"
unlabelable=""
for t in $ALL; do
  if ! grep -qx "$t" <<<"$LABELLED_BOTH"; then
    unlabelable="$unlabelable $t"
  fi
done
n_lab="$(printf '%s
' $LABELLED_BOTH | grep -c . || true)"
n_unl="$(printf '%s
' $unlabelable | grep -c . || true)"
echo "  labelable   : $n_lab — $(printf '%s ' $LABELLED_BOTH)"
if [ -n "$unlabelable" ]; then
  echo "  UNLABELABLE : $n_unl —$unlabelable"
  echo "        These carry neither originator_nation nor releasable_to, so the"
  echo "        read path CANNOT filter them. Any that the gateway serves will"
  echo "        fail at Electric and reach the browser as a transport error."
  echo "        Declaring them in releasability.labeledTables would be wrong;"
  echo "        the fix is either labels on the rows or an explicit refusal."
fi

# Reconcile with what the deployment TELLS the gateway about each table.
#
# FOUR CLASSES, and the reconciliation is what stops any of them becoming a
# hiding place:
#   nation-filtered  must HAVE label columns, or the predicate fails
#   role-served      must NOT have them — a table that CAN be partitioned and
#                    is served unfiltered is the failure this path prevents
#   subject-scoped   partitioned by who; the column must exist
#   pending          known to need labels, refused meanwhile
# Anything in NONE of them is the loud case: a table joined the store and
# nobody decided how it may be read.
if [ -n "${OPENDDIL_LABELED_TABLES:-}${OPENDDIL_ROLE_SERVED_TABLES:-}" ]; then
  drift=0
  in_list() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
  SUBJ_TABLES="$(printf '%s' "${OPENDDIL_SUBJECT_SCOPED_TABLES:-}" | tr ',' '
' | cut -d: -f1 | tr '
' ',')"

  for t in $LABELLED_BOTH; do
    if in_list "$t" "${OPENDDIL_ROLE_SERVED_TABLES:-}"; then
      echo "  FAIL: '$t' HAS label columns but is declared role-served —" >&2
      echo "        it would be served unfiltered though it can be" >&2
      echo "        partitioned. That is the bypass this gate exists for." >&2
      drift=1
    elif ! in_list "$t" "${OPENDDIL_LABELED_TABLES:-}"; then
      echo "  FAIL: '$t' carries labels but is declared in no class — it" >&2
      echo "        would be refused as unlabelable, a lie about the data." >&2
      drift=1
    fi
  done

  for t in $unlabelable; do
    if in_list "$t" "${OPENDDIL_LABELED_TABLES:-}"; then
      echo "  FAIL: '$t' is declared nation-filtered but has no label" >&2
      echo "        columns — every query against it fails at Electric." >&2
      drift=1
    elif in_list "$t" "${OPENDDIL_ROLE_SERVED_TABLES:-}"; then
      echo "  ok   $t: role-served (declared — no asset data to partition)"
    elif in_list "$t" "$SUBJ_TABLES"; then
      echo "  ok   $t: subject-scoped (declared)"
    elif in_list "$t" "${OPENDDIL_PENDING_LABEL_TABLES:-}"; then
      echo "  note $t: pending labels — refused until stamped"
    else
      echo "  FAIL: '$t' is in NO declared class. A table reached the store" >&2
      echo "        and nobody decided how it may be read; it is refused by" >&2
      echo "        default, which is safe and silent — and silence is how" >&2
      echo "        the previous nine went unnoticed." >&2
      drift=1
    fi
  done
  [ "$drift" -eq 0 ] && echo "  ok: every table is declared, and each class matches the schema"
  [ "$drift" -eq 0 ] || fail=1
else
  echo "  note: no table-class declaration supplied to this run, so the"
  echo "        chart's classes were NOT reconciled against the schema."
fi

# --- step 2: count per table ------------------------------------------------
# Counting NULLs on BOTH columns. A row with a nation but a NULL
# releasable_to is HALF-labelled, and the §4 filter's second clause
# (user_nation = ANY(releasable_to)) evaluates to NULL rather than false
# against it. Half-labelled is its own state; the gate must not let it hide
# behind the nation column being present.
SQL=""
for t in $TABLES; do
  [ -n "$SQL" ] && SQL="$SQL UNION ALL "
  SQL="$SQL SELECT '$t' AS t, count(*) AS n, count(*) FILTER (WHERE originator_nation IS NULL) AS nn, count(*) FILTER (WHERE releasable_to IS NULL) AS nr FROM \"$t\""
done
ROWS="$(q "$SQL ORDER BY t;")"
if grep -qiE "^ERROR|refused|Unable to connect" <<<"$ROWS"; then
  echo "counting query failed — the gate DID NOT RUN:" >&2
  printf '%s\n' "$ROWS" | sed 's/^/    /' >&2
  exit 3
fi

# --- step 3: report ---------------------------------------------------------
printf '%-28s %8s %12s %16s\n' TABLE ROWS NULL_NATION NULL_RELEASABLE
populated=0
# ---------------------------------------------------------------------------
# AGGREGATE TABLES: labelled by COMPOSITION, and a NULL nation is the answer
# ---------------------------------------------------------------------------
# Everywhere else "labelled" means both columns are non-null, because an
# asset-bearing row carries an authorship claim and a release list. A rollup
# carries no authorship: it is a number over many assets of possibly mixed
# nationality, and ADR-0029's addendum makes originator_nation an AUTHORSHIP
# CLAIM that a derived row inherits only when derivation preserves single
# authorship.
#
# It is not a formality. The §4 predicate is a disjunction, so a non-null
# originator_nation ALONE grants access — stamping a rollup with the nation
# most contributors share would bypass the composed intersection for everyone
# in that nation while looking like a perfectly ordinary label. The NULL is
# what makes the floor hold.
#
# So for these tables the test inverts: releasable_to must be non-null (the
# composition happened), and originator_nation must be NULL (nothing was
# claimed). A rollup WITH a nation is the finding here, not one without.
AGGREGATE_TABLES=" region_fleet_summary region_top_factors region_wear_trends "

is_aggregate() { case "$AGGREGATE_TABLES" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# ---------------------------------------------------------------------------
# HELD ROWS: a named exception, keyed on the projector's own hold mark
# ---------------------------------------------------------------------------
# The projector stores an inventory row it cannot yet label HIDDEN: no
# originator_nation and an empty releasable_to, so the §4 filter shows it to
# nobody. With label append on it also writes a hold mark in label_key (a
# refused: key; the projector writes refused:no_label_record and
# refused:label_record_unlabelled today), and its release sweep labels the
# row once the tier record carries a nation. Such a row is waiting, not
# leaking. It is counted here as HELD and printed, and it is never a
# failure. ANY label_key that starts refused: is a hold mark, including a
# reason this gate has never seen: no list of accepted reasons exists here.
# Held rows are also counted and printed by reason.
#
# THE MARK IS THE KEY, NEVER THE MISSING NATION. A hidden row with no nation
# looks the same whether the projector is holding it or its label was lost
# upstream. Only the mark says which. So:
#   * hidden AND a hold mark            -> HELD: counted, printed, excused
#   * a hold mark, NOT hidden           -> FAILS: a held row must be shown
#                                          to nobody, and this one is not
#   * hidden, no nation, no hold mark   -> unlabelled, FAILS, and the message
#                                          says why: with label append off
#                                          the projector writes no mark
# Hidden is the projector's own shape: originator_nation NULL and
# releasable_to an empty array (a NULL releasable_to is half-labelled, and
# is not hidden). Only a table with a label_key column can carry a mark;
# elsewhere nothing changes. A declared-unlabelled asset's rows are left to
# the declared path, so no row is excused twice.
#
# HIDDEN MEANS WHAT THE GATEWAY FILTERS ON, so it depends on the key-filter
# mode read above:
#   * filter off: the projector's shape only (the rule above), on every
#     table. A marked row that keeps a nation or a release list is shown to
#     someone by the nation predicate, so it is HELD BUT NOT HIDDEN.
#   * filter on: on a table the PEP filters by key, a row whose label_key is
#     a refused: mark is hidden, whatever its nation columns hold: no label
#     is registered under a refused: key, so the filter admits it to nobody.
#     A held row there is excused whatever its nation and release columns
#     hold, and only the NULLs it carries are taken off the counts.
#     A table the PEP does not filter by key keeps the projector's shape.
HOLD_MARK_PRED="COALESCE(label_key,'') LIKE 'refused:%'"
SHAPE_HIDDEN_PRED="(originator_nation IS NULL AND releasable_to IS NOT NULL AND cardinality(releasable_to) = 0)"
KEY_HIDDEN_PRED="(COALESCE(label_key,'') LIKE 'refused:%')"
# key_filtered <table>: 0 if the gateway filters this table by key.
key_filtered() {
  [ "$KEY_FILTER" = on ] || return 1
  [ "$KF_ALL_NATION" -eq 1 ] && return 0
  case ",$KF_LABELED," in
    *",$1,"*) return 0 ;;
  esac
  return 1
}
# hidden_pred <table>: the one place the hidden rule is chosen per table.
hidden_pred() {
  if key_filtered "$1"; then printf '%s' "$KEY_HIDDEN_PRED"; else printf '%s' "$SHAPE_HIDDEN_PRED"; fi
}
has_label_key() {
  local n
  n="$(q "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='$1' AND column_name='label_key';" </dev/null)"
  [ "${n:-0}" = "1" ]
}
# The age of a held row is read from updated_at, the row's last write. A
# table without that column holds rows whose age is not measured, and is
# named as such. No age fails the gate: the age is printed, not judged.
has_updated_at() {
  local n
  n="$(q "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='$1' AND column_name='updated_at';" </dev/null)"
  [ "${n:-0}" = "1" ]
}
# fmt_age <seconds>: 3h12m, 2d4h, 5m10s, 40s.
fmt_age() {
  local s="$1"
  if [ "$s" -lt 0 ]; then printf '%ss (updated_at is in the future: clock skew)' "$s"
  elif [ "$s" -ge 86400 ]; then printf '%dd%dh' $((s / 86400)) $((s % 86400 / 3600))
  elif [ "$s" -ge 3600 ]; then printf '%dh%dm' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then printf '%dm%ds' $((s / 60)) $((s % 60))
  else printf '%ds' "$s"; fi
}
# held_excl <table>: the clause that leaves a declared asset's rows out.
# The case pattern sits on its own line, as in the counting and listing
# paths below. Written on one line with the case word, a quoted subject
# followed by the pattern reads to the asset-id checker as a substring test
# on an id (a false finding on shell syntax).
held_excl() {
  local k
  [ -n "$DU_SQL" ] || return 0
  k="$(key_column "$1" </dev/null)"
  case "$k" in
    asset_id|subject) printf ' AND %s NOT IN (%s)' "$k" "$DU_SQL" ;;
  esac
  return 0
}
held_total=0
held_tables=""
held_visible=0
held_visible_tables=""
hidden_unmarked=0
held_oldest_s=""
held_oldest_table=""
held_unaged_tables=""
# Held rows per reason, over every table, keyed by the whole label_key.
declare -A held_reasons=()
# printable_reason <key>: 0 if the key may be printed. The text comes from
# the database; any other key is reported as refused:<not printable>.
printable_reason() {
  local LC_ALL=C
  [[ "$1" =~ ^refused:[A-Za-z0-9_.:-]{1,80}$ ]]
}
UNPRINTABLE_REASON='refused:<not printable>'

unlabelled=0
aggregate_ok=0
du_values=0
du_found=""
empty_tables=""
declared_tables=""
undeclared_tables=""
sparse_tables=""
stopped_tables=""
unmeasured_tables=""
while IFS='|' read -r t n nn nr; do
  [ -n "$t" ] || continue
  if [ "$n" -eq 0 ]; then
    if is_declared_empty "$t"; then
      printf '%-28s %8s %12s %16s   (empty - DECLARED)\n' "$t" "$n" "$nn" "$nr"
      declared_tables="$declared_tables $t"
    elif is_declared_sparse "$t"; then
      # SPARSE: empty is expected only WHILE THE PRODUCER IS ALIVE. The third
      # term comes per entry now (ontology/expected-empty.yaml's `producer:`
      # key), not from one script for every table, and an unmeasured or
      # stale verdict buys nothing -- see producer_state() for why that
      # branch is the load-bearing one.
      prod="$(producer_for_table "$t")"
      pstate="$(producer_state "$prod")"
      case "$pstate" in
        completing)
          printf '%-28s %8s %12s %16s   (empty - SPARSE, producer %s alive)\n' "$t" "$n" "$nn" "$nr" "$prod"
          sparse_tables="$sparse_tables $t"
          ;;
        not_completing)
          printf '%-28s %8s %12s %16s   <-- EMPTY and PRODUCER STOPPED (%s)\n' "$t" "$n" "$nn" "$nr" "$prod"
          stopped_tables="$stopped_tables $t"
          ;;
        unmeasured:*)
          why="${pstate#unmeasured:}"
          printf '%-28s %8s %12s %16s   <-- EMPTY, PRODUCER UNMEASURED (%s)\n' "$t" "$n" "$nn" "$nr" "$prod"
          printf '%28s   (%s)\n' "" "$why"
          unmeasured_tables="$unmeasured_tables $t"
          ;;
      esac
    else
      printf '%-28s %8s %12s %16s   <-- EMPTY, UNDECLARED\n' "$t" "$n" "$nn" "$nr"
      undeclared_tables="$undeclared_tables $t"
    fi
    empty_tables="$empty_tables $t"
    continue
  fi
  populated=$((populated + 1))
  mark=""
  # Declared-unlabelled subtraction: THAT asset's NULLs, on this table's key
  # column, and nothing else. Aggregates key on region_id and hold no asset,
  # so no asset declaration can excuse a rollup.
  du_note=""
  if [ -n "$DU_SQL" ] && ! is_aggregate "$t"; then
    du_key="$(key_column "$t" </dev/null)"
    case "$du_key" in
      asset_id|subject)
        while IFS='|' read -r du_id du_nn du_nr; do
          [ -n "$du_id" ] || continue
          case "$du_nn$du_nr" in *[!0-9]*)
            echo "declared-unlabelled count on '$t' returned: $du_id|$du_nn|$du_nr" >&2
            echo "GATE NOT RUN." >&2
            exit 3 ;;
          esac
          [ $((du_nn + du_nr)) -gt 0 ] || continue
          nn=$((nn - du_nn)); nr=$((nr - du_nr))
          du_values=$((du_values + du_nn + du_nr))
          du_found="$du_found $du_id"
          du_note="$du_note   ($((du_nn + du_nr)) DECLARED: $du_id)"
        done < <(q "SELECT $du_key, count(*) FILTER (WHERE originator_nation IS NULL), count(*) FILTER (WHERE releasable_to IS NULL) FROM \"$t\" WHERE $du_key IN ($DU_SQL) GROUP BY $du_key;" </dev/null)
        ;;
      region_id)
        # See excused_region_rollup_rows() above: EXCUSED ONLY ON AN EXACT
        # MATCH. Each excused region contributes exactly one row that is NULL
        # in both label columns, so it subtracts 1 from nn and 1 from nr.
        while IFS='|' read -r du_r du_ft; do
          [ -n "$du_r" ] || continue
          nn=$((nn - 1)); nr=$((nr - 1))
          du_note="$du_note   ($du_ft DECLARED: region $du_r)"
          echo "$t region $du_r: NULL-label group holds $du_ft asset(s) = $du_ft declared unlabelled asset(s) there   (DECLARED)"
        done < <(excused_region_rollup_rows "$t")
        ;;
    esac
  fi
  held_note=""
  if ! is_aggregate "$t" && has_label_key "$t"; then
    # Five counts: held; held with a NULL nation; held with a NULL release
    # list (only those NULLs come off the counts: under the shape rule a held
    # row has a NULL nation and a non-NULL list, under the key rule it may
    # have either); marked but not hidden; hidden, unmarked, and carrying a
    # NULL label (counted as unlabelled, and named by mode below).
    hp="$(hidden_pred "$t")"
    hc="$(q "SELECT count(*) FILTER (WHERE $HOLD_MARK_PRED AND $hp), count(*) FILTER (WHERE $HOLD_MARK_PRED AND $hp AND originator_nation IS NULL), count(*) FILTER (WHERE $HOLD_MARK_PRED AND $hp AND releasable_to IS NULL), count(*) FILTER (WHERE $HOLD_MARK_PRED AND NOT $hp), count(*) FILTER (WHERE $hp AND NOT $HOLD_MARK_PRED AND (originator_nation IS NULL OR releasable_to IS NULL)) FROM \"$t\" WHERE true$(held_excl "$t");" </dev/null)"
    h_n=""; h_nn=""; h_nr=""; h_vis=""; h_unm=""
    IFS='|' read -r h_n h_nn h_nr h_vis h_unm <<<"$hc"
    if [ "$(printf '%s\n' "$hc" | wc -l)" != 1 ] ||
       ! [[ "$h_n" =~ ^[0-9]+$ && "$h_nn" =~ ^[0-9]+$ && "$h_nr" =~ ^[0-9]+$ && "$h_vis" =~ ^[0-9]+$ && "$h_unm" =~ ^[0-9]+$ ]] ||
       [ "$h_nn" -gt "$h_n" ] || [ "$h_nr" -gt "$h_n" ]; then
      echo "held-row count on '$t' returned: $hc" >&2
      echo "GATE NOT RUN." >&2
      exit 3
    fi
    if [ "$h_n" -gt 0 ]; then
      nn=$((nn - h_nn)); nr=$((nr - h_nr))
      held_total=$((held_total + h_n))
      held_tables="$held_tables $t($h_n)"
      held_note="   ($h_n HELD: hidden, hold mark)"
      # By reason, over the same rows as the held count. The database maps a
      # key the gate may not print to refused:<not printable> before the
      # answer leaves it, so a key holding a newline or a bar is still one
      # counted line, never a broken answer that stops the gate. The shell
      # checks each key again. The answer is not echoed on failure.
      h_why="$(q "SELECT CASE WHEN label_key ~ '^refused:[A-Za-z0-9_.:-]{1,80}\$' THEN label_key ELSE '$UNPRINTABLE_REASON' END AS reason, count(*) FROM \"$t\" WHERE $HOLD_MARK_PRED AND $hp$(held_excl "$t") GROUP BY 1 ORDER BY 1;" </dev/null)"
      h_sum=0; h_unp=0; h_by=""
      while IFS= read -r h_line; do
        h_key="${h_line%|*}"; h_cnt="${h_line##*|}"
        if [[ "$h_line" != *'|'* ]] || ! [[ "$h_cnt" =~ ^[0-9]+$ ]]; then
          echo "held-reason count on '$t' returned a line that is not <key>|<count>" >&2
          echo "GATE NOT RUN." >&2
          exit 3
        fi
        h_sum=$((h_sum + 10#$h_cnt))
        if printable_reason "$h_key"; then
          held_reasons["$h_key"]=$((${held_reasons["$h_key"]:-0} + 10#$h_cnt))
          h_by="$h_by${h_by:+, }$h_key=$((10#$h_cnt))"
        else
          h_unp=$((h_unp + 10#$h_cnt))
        fi
      done <<<"$h_why"
      if [ "$h_sum" -ne "$h_n" ]; then
        echo "held-reason counts on '$t' sum to $h_sum, not the $h_n held" >&2
        echo "GATE NOT RUN." >&2
        exit 3
      fi
      if [ "$h_unp" -gt 0 ]; then
        held_reasons["$UNPRINTABLE_REASON"]=$((${held_reasons["$UNPRINTABLE_REASON"]:-0} + h_unp))
        h_by="$h_by${h_by:+, }$UNPRINTABLE_REASON=$h_unp"
      fi
      held_note="$held_note by reason: $h_by"
      if has_updated_at "$t"; then
        h_age="$(q "SELECT COALESCE(EXTRACT(EPOCH FROM now() - min(updated_at))::bigint::text,'') FROM \"$t\" WHERE $HOLD_MARK_PRED AND $hp$(held_excl "$t");" </dev/null)"
        if [ "$(printf '%s\n' "$h_age" | wc -l)" != 1 ] || ! [[ "$h_age" =~ ^-?[0-9]+$ ]]; then
          echo "held-row age on '$t' returned: $h_age" >&2
          echo "GATE NOT RUN." >&2
          exit 3
        fi
        held_note="$held_note   (oldest held: $(fmt_age "$h_age"))"
        if [ -z "$held_oldest_s" ] || [ "$h_age" -gt "$held_oldest_s" ]; then
          held_oldest_s="$h_age"; held_oldest_table="$t"
        fi
      else
        held_unaged_tables="$held_unaged_tables $t"
        held_note="$held_note   (age unmeasured: no updated_at)"
      fi
    fi
    if [ "$h_vis" -gt 0 ]; then
      held_visible=$((held_visible + h_vis))
      held_visible_tables="$held_visible_tables $t"
      held_note="$held_note   <-- $h_vis HELD BUT NOT HIDDEN"
    fi
    # Always 0 on a key-filtered table: there, hidden is the hold mark.
    hidden_unmarked=$((hidden_unmarked + h_unm))
  fi
  if is_aggregate "$t"; then
    if [ "$nr" -gt 0 ]; then
      mark="   <-- NOT COMPOSED"
      unlabelled=$((unlabelled + nr))
    elif [ "$nn" -lt "$n" ]; then
      # A rollup that DID claim an authorship it cannot have.
      mark="   <-- AGGREGATE CLAIMS AN ORIGINATOR"
      unlabelled=$((unlabelled + (n - nn)))
    else
      mark="   (aggregate - composed, claims no originator)"
      aggregate_ok=$((aggregate_ok + 1))
    fi
  elif [ "$nn" -gt 0 ] || [ "$nr" -gt 0 ]; then
    mark="   <-- UNLABELLED"
    unlabelled=$((unlabelled + nn + nr))
  fi
  # NULL_NATION / NULL_RELEASABLE are printed AFTER the subtraction: the
  # columns show what fails, and du_note shows what was excused.
  printf '%-28s %8s %12s %16s%s%s%s\n' "$t" "$n" "$nn" "$nr" "$mark" "$du_note" "$held_note"
done <<< "$ROWS"
echo "HELD (a named exception, not a failure): $held_total row(s) hidden with the projector's hold mark${held_tables:+:$held_tables}"
if [ "$held_total" -gt 0 ]; then
  while IFS= read -r why; do
    echo "  held by reason: $why ${held_reasons["$why"]}"
  done < <(printf '%s\n' "${!held_reasons[@]}" | LC_ALL=C sort)
fi
if [ -n "$held_oldest_s" ]; then
  echo "  oldest held row: $(fmt_age "$held_oldest_s") ($held_oldest_s s), in $held_oldest_table, by updated_at (its last write). No age limit applies."
fi
[ -n "$held_unaged_tables" ] && echo "  held-row age unmeasured (no updated_at column):$held_unaged_tables"
# Machine-readable, printed on every run that counts (pass or fail): the held count and the oldest held row's age in seconds
# (none = no held row; unmeasured = held rows, none in a table with updated_at).
if [ "$held_total" -eq 0 ]; then held_age_out=none
elif [ -n "$held_oldest_s" ]; then held_age_out="$held_oldest_s"
else held_age_out=unmeasured; fi
echo "HELD-ROWS: $held_total OLDEST-HELD-AGE-S: $held_age_out"

# ---------------------------------------------------------------------------
# PHANTOM PARTIALS - a legacy rollup replayed from before the partition
# ---------------------------------------------------------------------------
# A new consumer group starts at offset 0 and replays a topic history. A
# rollup emitted BEFORE partitioning by releasability class carries no
# releasable_to, decodes as the EMPTY class, and carries the WHOLE region
# counts. It lands beside the real partials as a phantom.
#
# THE GATE MUST LOOK WHERE THE PEP DENIES. An empty releasable_to denies
# every subject under the section 4 predicate, so this row renders on no
# screen - the filter correctness is what hides it. Wrong data that no
# subject can see is the most patient kind: nobody reports it, no panel
# disagrees, and it surfaces the day entitlements widen. A check that
# inspects only what is served has agreed not to look here.
#
# THIS IS A CORRELATE, NOT A DECLARATION. Neither half is suspicious alone -
# an empty class is legitimate (contributors releasable to nobody), and a
# partial holding every asset is legitimate (a single-class region). Their
# CONJUNCTION indicates a pre-partition row. The declaration that would
# settle it is a producer version stamped on the message (ADR-0034
# addendum); until that exists this is the cheap detector, and it is honest
# about being one.
phantom_sql="SELECT f.region_id FROM region_fleet_summary f"
phantom_sql="$phantom_sql WHERE length(f.releasability_class) = 0"
phantom_sql="$phantom_sql AND f.asset_count >= (SELECT COALESCE(sum(g.asset_count),0)"
phantom_sql="$phantom_sql FROM region_fleet_summary g WHERE g.region_id = f.region_id"
phantom_sql="$phantom_sql AND length(g.releasability_class) > 0);"
phantoms="$(q "$phantom_sql")"
# A DECLARED UNLABELLED ASSET PRODUCES THIS SHAPE HONESTLY. An unlabelled
# contributor composes into the empty class, and a region whose only assets
# are declared-unlabelled has no labelled partial beside it -- so the
# correlate fires on a current rollup, not a replayed one. Found 2026-09-29:
# the lab fixture is region-west's only asset, and this detector was the
# eighth "unlabelled value" every pre-flight had been attributing to it.
#
# EXCUSED ONLY ON AN EXACT MATCH: the empty-class partial's asset_count must
# EQUAL the number of declared-unlabelled assets that asset_logistics_status
# places in that region (the observed placement the rollup composes from; the
# registry holds an undeclared asset as region-unspecified). One more asset in
# that partial than was declared, and it is reported as a phantom as before.
if [ -n "$phantoms" ] && [ -n "$DU_SQL" ]; then
  still=""
  for r in $phantoms; do
    ec="$(q "SELECT asset_count FROM region_fleet_summary WHERE region_id='$r' AND length(releasability_class)=0;")"
    dn="$(q "SELECT count(*) FROM asset_logistics_status WHERE region_id='$r' AND asset_id IN ($DU_SQL);")"
    if [ -n "$ec" ] && [ "$ec" = "$dn" ] && [ "${dn:-0}" != "0" ] 2>/dev/null; then
      echo "empty-class partial in region $r holds $ec asset(s) = $dn declared unlabelled asset(s) there   (DECLARED, not a phantom)"
      du_values=$((du_values + 1))
    else
      still="$still $r"
    fi
  done
  phantoms="$(printf '%s\n' $still | sed '/^$/d')"
fi
if [ -n "$phantoms" ]; then
  echo "PHANTOM PARTIAL(S) - legacy rollups replayed from before the partition:" >&2
  printf "%s
" "$phantoms" | sed "s/^/    region /" >&2
  echo "  Each is releasable to NOBODY, so it renders on no screen and no" >&2
  echo "  operator will report it. It carries the whole region counts under" >&2
  echo "  the empty class, which is what a pre-partition emission decodes to." >&2
  echo "  Retire them; a key change is a migration, not an edit." >&2
  unlabelled=$((unlabelled + 1))
fi
echo
if [ "$populated" -eq 0 ]; then
  echo "every labelled table is EMPTY. The gate has nothing to check, which is" >&2
  echo "not the same as passing — a zero over zero rows is vacuous, and" >&2
  echo "counting it as evidence is the error this gate exists to prevent." >&2
  exit 1
fi

# STALE DECLARATION: a declared asset that is not unlabelled in a store it is
# declared for. The excuse no longer matches anything, so it can only explain
# away whatever arrives next -- and for a fixture it means the asset vanished
# or was labelled, which are findings in their own right.
du_stale=""
for id in $DECLARED_UNLABELLED; do
  grep -qw -- "$id" <<<"$du_found" || du_stale="$du_stale $id"
done
if [ -n "$du_stale" ]; then
  echo "GATE FAILS: declared-unlabelled asset(s) NOT unlabelled in this store:$du_stale"
  echo "  Declared in $(for id in $du_stale; do du_file_for "$id"; done | sort -u | tr '\n' ' ')for this store, but no labelled"
  echo "  table here holds an unlabelled value for them. Either the asset"
  echo "  vanished (which a fixture must not do), it was labelled, or the"
  echo "  declaration's scope is wrong. Fix the cause or remove the row."
  exit 1
fi
du_ids="$(printf '%s\n' $du_found | sed '/^$/d' | sort -u | tr '\n' ' ')"
du_n="$(printf '%s\n' $du_found | sed '/^$/d' | sort -u | grep -c . || true)"

if [ "$held_visible" -gt 0 ]; then
  echo "GATE FAILS: $held_visible row(s) carry the projector's hold mark but are NOT hidden:$held_visible_tables"
  echo "  A held row is stored with no originator_nation and an empty"
  echo "  releasable_to, so nobody sees it until its record can label it. A"
  echo "  row with the mark and a nation or a release list is shown to"
  echo "  someone while marked as waiting: the mark and the label disagree."
  echo "  Judged by the projector's shape: the key filter is $KEY_FILTER, and with it"
  echo "  on only a table the PEP filters by key is judged by the key."
  for t in $held_visible_tables; do
    key="$(key_column "$t")"
    if [ -z "$key" ]; then echo "    $t: NO asset_id/subject/region_id column to name them by"; continue; fi
    q "SELECT DISTINCT '$t' || ' [' || '$key' || '] ' || COALESCE($key::text,'<NULL>') FROM \"$t\" WHERE $HOLD_MARK_PRED AND NOT $(hidden_pred "$t")$(held_excl "$t");"
  done | sort -u | sed '/^$/d' | sed 's/^/    /'
  [ "$unlabelled" -gt 0 ] || exit 1
  echo
fi

if [ "$unlabelled" -gt 0 ]; then
  echo "GATE FAILS: $unlabelled unlabelled value(s) across $populated populated table(s)."
  [ "$du_n" -gt 0 ] && echo "  (not counting $du_values value(s) of $du_n declared unlabelled asset(s): $du_ids)"
  [ "$held_total" -gt 0 ] && echo "  (not counting $held_total held row(s): hidden, with the projector's hold mark)"
  if [ "$hidden_unmarked" -gt 0 ]; then
    echo "  $hidden_unmarked of them: hidden rows with no nation and no hold mark, append off."
    echo "    The projector marks a row it holds only with label append on: the"
    echo "    chart switch labelPolicy.projectorAppend, which sets the projector's"
    echo "    PROJECTOR_LABEL_APPEND=1. With append off a held row carries no"
    echo "    mark, and this gate cannot tell it from a row whose label was lost,"
    echo "    so it does not excuse it. Turn projectorAppend on before activation."
  fi
  echo
  echo "Subjects missing a declaration (table-qualified):"
  # NOT EVERY LABELLED TABLE IS ASSET-KEYED. The rollups key on region_id and
  # tactical_events on `subject`. An earlier version asked every table for
  # `asset_id`, so three of them answered with a raw psql error printed into
  # the findings section, and the fix after that SKIPPED those tables --
  # which is how this gate came to report "6 unlabelled value(s)" and then
  # name nothing at all.
  #
  # A gate that fails without saying what failed sends the operator to find
  # it by hand, and it is indistinguishable from a gate whose finding list is
  # genuinely empty. Trading a loud wrong answer for a quiet empty one is not
  # a fix. So: resolve the key column PER TABLE, and qualify each subject
  # with the table it came from -- ids from different key spaces must not be
  # silently merged into one list.
  #
  # Found 2026-09-17, the first time tactical_events was non-empty: the
  # derive stage had never produced a row, so this branch had never run
  # against the table whose key column it could not handle.
  #
  # ONE RULE, ONE PLACE. The predicate below MUST match the counting rule
  # above, and the first version of it did not: it asked every table for
  # `originator_nation IS NULL OR releasable_to IS NULL`, which is the
  # NON-AGGREGATE rule, and so accused all three region_* rollups of missing
  # a declaration while the count of 6 correctly excluded them. An aggregate
  # with a NULL originator is CORRECT -- composed rows claim no authorship --
  # and naming it as a finding sends the operator to "fix" the one thing that
  # was right.
  #
  # A second implementation of a rule is a second rule. The offence predicate
  # is therefore derived from the same is_aggregate() classification the
  # counter uses, not re-stated from memory of what it does.
  for t in $TABLES; do
    # Offence predicate, per class -- mirrors the counting rule exactly:
    #   aggregate      : releasable_to IS NULL  (not composed)
    #                 OR originator_nation IS NOT NULL  (claims authorship)
    #   non-aggregate  : originator_nation IS NULL OR releasable_to IS NULL
    if is_aggregate "$t"; then
      pred="releasable_to IS NULL OR originator_nation IS NOT NULL"
    else
      pred="originator_nation IS NULL OR releasable_to IS NULL"
      # A held row was excused from the count, so it is not named here.
      has_label_key "$t" && pred="($pred) AND NOT ($HOLD_MARK_PRED AND $(hidden_pred "$t"))"
    fi
    key="$(key_column "$t")"
    # A declared asset was already subtracted from the count, so it must not
    # be named here either: a findings list that includes the excused asset
    # would send the operator to "fix" the fixture.
    if [ -n "$DU_SQL" ] && ! is_aggregate "$t"; then
      case "$key" in
        asset_id|subject) pred="($pred) AND $key NOT IN ($DU_SQL)" ;;
        region_id)
          # Same exact-match rule as the counting path, via the same
          # function (excused_region_rollup_rows) -- not restated.
          excused_regions_sql=""
          while IFS='|' read -r ex_r ex_ft; do
            [ -n "$ex_r" ] || continue
            excused_regions_sql="${excused_regions_sql:+$excused_regions_sql,}'$ex_r'"
          done < <(excused_region_rollup_rows "$t")
          [ -n "$excused_regions_sql" ] && pred="($pred) AND region_id NOT IN ($excused_regions_sql)"
          ;;
      esac
    fi
    if [ -z "$key" ]; then
      # Say so, rather than dropping the table silently. An unlabelled row in
      # a table with no usable key is still a finding; it just cannot be
      # named, and the operator needs to know which table to open.
      bad="$(q "SELECT count(*) FROM \"$t\" WHERE $pred;")"
      [ "${bad:-0}" = "0" ] || echo "$t: ${bad} unlabelled row(s), NO asset_id/subject/region_id column to name them by"
      continue
    fi
    q "SELECT DISTINCT '$t' || ' [' || '$key' || '] ' || COALESCE($key::text,'<NULL>') FROM \"$t\" WHERE $pred;"
  done | sort -u | sed '/^$/d' | sed 's/^/    /'
  echo
  echo "Declare them in the deployment ontology overlay (releasability.yaml)"
  echo "and let the labels flow through ingress. DO NOT enable deny-unlabeled"
  echo "here until this reads zero: enforcing against a partially-labelled"
  echo "dataset blanks legitimate data, and an operator cannot tell that from"
  echo "correct enforcement."
  exit 1
fi

if [ -n "$stopped_tables" ]; then
  echo "GATE FAILS: sparse table(s) empty AND their own producer is not completing:$stopped_tables"
  echo
  echo "These tables are declared sparse, which permits an empty table ONLY"
  echo "while EACH ONE'S OWN producer is demonstrably alive (see each row"
  echo "above for which producer named it and what it said). The emptiness"
  echo "is the downstream half of that outage -- not the rare-event case the"
  echo "declaration describes."
  exit 1
fi

if [ -n "$unmeasured_tables" ]; then
  echo "GATE FAILS: sparse table(s) empty with NO FRESH producer measurement:$unmeasured_tables"
  echo
  echo "A sparse declaration is conditional on its own producer being alive,"
  echo "and nothing has measured that recently (see each row above for which"
  echo "producer and why). Absence of evidence buys nothing: treating"
  echo "'nobody looked' as 'probably fine' is the reassuring zero this gate"
  echo "exists to refuse."
  echo
  echo "Run the named producer's probe, then re-run this gate:"
  echo "  derive-stage probe:    bash scripts/check-derive-stage.sh 60"
  echo "  effector-launch probe: bash scripts/check-effector-consumer.sh"
  echo "  munition-track probe:  bash scripts/check-effector-consumer.sh --producer munition-track"
  echo "Each publishes the result file this gate reads for its own producer."
  exit 1
fi

if [ -n "$undeclared_tables" ]; then
  echo "GATE FAILS: labelled table(s) empty with no declared reason:$undeclared_tables"
  echo
  echo "An empty table and a stalled producer look identical from here. Only"
  echo "the deployment knows which this is, so the deployment has to say —"
  echo "add each table to $EXPECTED_EMPTY with a reason, a producer and a"
  echo "date, or find out why the producer stopped."
  echo
  echo "That file is NOT a suppression list. A row in it is a dated claim"
  echo "that a named producer is absent for a named reason, and it shows up"
  echo "in a diff when it stops being true."
  exit 1
fi

if [ "$du_n" -gt 0 ]; then
  echo "GATE PASSES: $populated populated table(s), zero undeclared unlabelled values."
  echo "  $du_n declared unlabelled asset(s) excused: $du_ids($du_values value(s))"
  echo "  $(printf '%s' "$du_ids" | tr ' ' '\n' | sed '/^$/d' | while read -r id; do
          du_reason "$id"
        done | cut -c1-200)"
else
  echo "GATE PASSES: $populated populated table(s), zero unlabelled values."
fi
if [ "$held_total" -gt 0 ]; then
  echo "  $held_total held row(s) excused (hidden, with the projector's hold mark):$held_tables"
  [ -n "$held_oldest_s" ] && echo "  oldest held row: $(fmt_age "$held_oldest_s"), in $held_oldest_table (no age limit applies)"
fi
# Machine-readable, for the every-store summary: the ids excused HERE.
echo "DECLARED-UNLABELLED-EXCUSED:$du_ids"
if [ -n "$declared_tables" ]; then
  echo
  echo "Empty by declaration, and excluded from that result:"
  for t in $declared_tables; do
    printf '  %s\n' "$t"
    printf '      %s\n' "$(reason_for "$t")"
  done
fi
echo
echo "This is a statement about the ${TIER:+tier-$TIER}${TIER:-root} store on"
echo "'$CTX' AND NOTHING ELSE — not about the other stores in this same"
echo "cluster, which decide locally against their own data. Deployed schemas"
echo "provably diverge between clusters, so a pass here must not be restated"
echo "as a claim about another deployment (EXCHANGE-LEDGER X-7)."
exit 0
