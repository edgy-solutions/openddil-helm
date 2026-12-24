#!/usr/bin/env bash
# ===========================================================================
# test_intake_kinds_declared.sh -- offline render proof that the chart
# refuses the egress intake on with egress.kinds empty, and an intake entry
# whose kind or answers.kind is not a key of egress.kinds.
#
# The intake reads both declarations from the kinds folder at
# OPENDDIL_EGRESS_KINDS_DIR. That folder holds only egress.kinds and is
# mounted only when egress.kinds is set, while the env always points at it.
# With no kinds the folder is not there, so the intake on is refused even
# with no entries. intake.py refuses an undeclared kind at start; the render
# refuses it first, naming egress.intake.config[<i>] and the entry's name.
#
# Cases (each a values file; a refused render's stdout goes to /dev/null and
# only its stderr is read; an accepted render is piped to a count of the
# intake Deployment; nothing rendered is written to disk):
#   A. both kinds declared: renders, with the intake Deployment.
#   B. the entry's kind undeclared: refused, naming [0], its name and kind.
#   C. answers.kind undeclared: refused, naming the entry and answers.kind.
#   D. egress.kinds unset, the intake on with an entry: refused, naming
#      egress.kinds.
#   E. the second entry bad, the first good: refused, naming [1].
#   F. no kind: refused, naming the entry.
#   G. no answers: refused, naming answers.kind.
#   H. an entry that is not an object: refused, naming [0].
#   I. the intake off, an undeclared kind: renders (the switch reads nothing).
#   J. scripts/produces-fixture-values.yaml, which turns the intake on:
#      renders, with the intake Deployment.
#   K. egress.kinds unset, the intake on with no entries: refused, naming
#      egress.kinds.
#   L. kinds declared, the intake on with no entries: renders, with the
#      intake Deployment.
# Exit 2 = SKIP (no helm).
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
FIXTURE="${FIXTURE:-$HERE/../produces-fixture-values.yaml}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0

# values <file> <kinds block or empty> <intake enabled> <config lines>
values() {
  {
    printf 'releasability:\n  enabled: true\negress:\n'
    [ -n "$2" ] && printf '  kinds:\n%s\n' "$2"
    printf '  intake:\n    enabled: %s\n    config:\n%s\n' "$3" "$4"
  } > "$TMP/$1.yaml"
}
KINDS='    Finding: {type: object}
    Report: {type: object}'
GOOD='      - {name: in-a, kind: Finding, answers: {kind: Report, topic: reports}, onward_topic: findings}'

accepts() {  # case label, values file
  local n
  n=$(helm template t "$CHART" -f "$2" 2>"$TMP/err" </dev/null | grep -c '^  name: t-egress-intake$')
  if [ "$n" = 1 ]; then
    echo "PASS $1: renders, with the intake Deployment"
  else
    echo "FAIL $1: want a render with one intake Deployment, got $n ($(grep -m1 . "$TMP/err"))"; fail=1
  fi
}
refuses() {  # case label, values file, text the refusal must hold
  if helm template t "$CHART" -f "$2" >/dev/null 2>"$TMP/err" </dev/null; then
    echo "FAIL $1: rendered, want a refusal holding: $3"; fail=1
  elif grep -qF -- "$3" "$TMP/err"; then
    echo "PASS $1: refused: $3"
  else
    echo "FAIL $1: refused, but not with: $3 (got: $(grep -m1 . "$TMP/err"))"; fail=1
  fi
}

values a "$KINDS" true "$GOOD"
accepts "A both declared" "$TMP/a.yaml"

values b "$KINDS" true '      - {name: in-a, kind: Missing, answers: {kind: Report}}'
refuses "B kind undeclared" "$TMP/b.yaml" 'egress.intake.config[0] (in-a): kind "Missing" is not a key of egress.kinds'

values c "$KINDS" true '      - {name: in-a, kind: Finding, answers: {kind: Missing}}'
refuses "C answers.kind undeclared" "$TMP/c.yaml" 'egress.intake.config[0] (in-a): answers.kind "Missing" is not a key of egress.kinds'

values d "" true "$GOOD"
refuses "D kinds unset" "$TMP/d.yaml" 'egress.intake.enabled is true but egress.kinds is empty'

values e "$KINDS" true "$GOOD
      - {name: in-b, kind: Finding, answers: {kind: Missing}}"
refuses "E second entry" "$TMP/e.yaml" 'egress.intake.config[1] (in-b): answers.kind "Missing" is not a key of egress.kinds'

values f "$KINDS" true '      - {name: in-a, answers: {kind: Report}}'
refuses "F no kind" "$TMP/f.yaml" 'egress.intake.config[0] (in-a) has no kind'

values g "$KINDS" true '      - {name: in-a, kind: Finding}'
refuses "G no answers" "$TMP/g.yaml" 'egress.intake.config[0] (in-a) has no answers.kind'

values h "$KINDS" true '      - in-a'
refuses "H not an object" "$TMP/h.yaml" 'egress.intake.config[0] is not an object'

values i "$KINDS" false '      - {name: in-a, kind: Missing, answers: {kind: Missing}}'
if helm template t "$CHART" -f "$TMP/i.yaml" >/dev/null 2>"$TMP/err" </dev/null; then
  echo "PASS I intake off: renders"
else
  echo "FAIL I intake off: refused ($(grep -m1 . "$TMP/err"))"; fail=1
fi

accepts "J the produces fixture" "$FIXTURE"

values k "" true '      []'
refuses "K kinds unset, no entries" "$TMP/k.yaml" 'egress.intake.enabled is true but egress.kinds is empty'

values l "$KINDS" true '      []'
accepts "L kinds set, no entries" "$TMP/l.yaml"

exit $fail
