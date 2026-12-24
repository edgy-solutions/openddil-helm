#!/usr/bin/env bash
# ===========================================================================
# test_intake_kinds_declared.sh -- offline render proof that the chart
# refuses the egress intake on with egress.kinds empty, and an intake entry
# whose kind or answers.kind is not a key of egress.kinds or has no
# x-openddil block with key and label, and any declared kind whose
# x-openddil block, where it has one, is not an object or lacks either.
#
# The intake reads both declarations from the kinds folder at
# OPENDDIL_EGRESS_KINDS_DIR. That folder holds only egress.kinds and is
# mounted only when egress.kinds is set, while the env always points at it.
# With no kinds the folder is not there, so the intake on is refused even
# with no entries. intake.py refuses an undeclared kind at start; the render
# refuses it first, naming egress.intake.config[<i>] and the entry's name.
# A kind's declaration is its schema's x-openddil block, with key and label
# JSON pointer strings: kinds.py skips a schema with no block and refuses a
# block missing either, so the render refuses both for an entry's kinds.
# The loader reads every kind in the folder, so with the intake on a bad
# block is refused on any kind, named or not; a kind with no block is
# passed over, as the loader passes it over.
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
#   M. the entry's kind has no x-openddil block: refused, naming kind.
#   N. the entry's kind's block has no key: refused, naming x-openddil.key.
#   O. the entry's kind's block has no label: refused, naming
#      x-openddil.label.
#   P. answers.kind has no x-openddil block: refused, naming answers.kind.
#   Q. the block's key is not a string: refused, naming x-openddil.key.
#   R. a kind with no block that no entry names: renders (the loader passes
#      it over).
#   S. a kind no entry names, its block with no key: refused, naming it.
#   T. a kind no entry names, its block with no label: refused, naming it.
#   U. a kind no entry names, its key a number: refused, naming it.
#   V. a kind no entry names, its block not an object: refused, naming it.
#   W. the intake on with no entries, a kind's block with no label:
#      refused, naming it.
#   X. the intake off, a kind's block with no key: renders (the switch
#      reads nothing).
#   Y. the entry's kind's block not an object: refused, naming the entry.
#   Z. the entry's kind's label a number: refused, naming the entry and
#      x-openddil.label.
#   The loader also refuses an owning_tier present and not a string, and an
#   episode block present and not an object or without its asset, component
#   or fault_code string, so the render refuses each on any kind, named:
#   AA. a kind no entry names, owning_tier a number: refused, naming it.
#   AB. a kind no entry names, episode not an object: refused, naming it.
#   AC. a kind no entry names, episode with no asset: refused, naming it.
#   AD. a kind no entry names, episode's component a number: refused,
#       naming it.
#   AE. a kind no entry names, episode with no fault_code: refused, naming
#       it.
#   AF. a kind no entry names, with an owning_tier string and a full
#       episode: renders.
#   AG. the entry's own kind, episode with no component: refused, naming
#       the kind.
#
#   The one file an entry names, poll.auth.client_secret_file, must be a
#   file under the credentials mount, the only folder the intake pod holds
#   credential files in, and is refused when no credentials store is set,
#   since nothing is mounted there then. The store is mounted whole, so the
#   part after the mount folder must be one of its keys: one segment of
#   letters, digits, "-", "_" and ".", not "." and not starting with "..".
#   AH, AJ to AM and AP to AX set a store:
#   AH. a path under the mount: renders.
#   AI. an entry whose poll has no auth, no store: renders, untouched.
#   AJ. a path outside the mount: refused, naming the entry and the field.
#   AK. a sibling folder whose name begins with the mount's: refused.
#   AL. a path under the mount that climbs out with "..": refused.
#   AM. the mount folder itself: refused.
#   AN. no store, a path under the mount: refused, naming the entry, the
#       field and the missing store.
#   AO. no store, the field not a string: refused the same way.
#   AP. a path under the mount that ends in a slash: refused.
#   AQ. a path under the mount with a "." segment: refused.
#   AR. a path into a subfolder of the mount: refused.
#   AS. an empty segment after the mount: refused.
#   AT. one of the mount's hidden entries ("..data"): refused.
#   AU. a character outside the key's set: refused.
#   AV. a key with one leading dot: renders.
#   AW. the bare ".": refused.
#   AX. a key with every kind of character allowed: renders.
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
BLOCK='x-openddil: {key: /id, label: /label}'
KINDS="    Finding: {type: object, $BLOCK}
    Report: {type: object, $BLOCK}"
GOOD='      - {name: in-a, kind: Finding, answers: {kind: Report, topic: reports}, onward_topic: findings}'

accepts() {  # case label, values file
  local out n hs
  # The count ends with a marker line "@<helm status>", so a failed render is named by its exit
  # code instead of reading as a render that held no intake Deployment.
  out="$(helm template t "$CHART" -f "$2" 2>"$TMP/err" </dev/null | grep -c '^  name: t-egress-intake$'; echo "@${PIPESTATUS[0]}")"
  n="${out%%$'\n'@*}" hs="${out##*@}"
  if [ "$hs" != 0 ]; then
    echo "FAIL $1: helm template exited $hs ($(grep -m1 . "$TMP/err"))"; fail=1
  elif [ "$n" = 1 ]; then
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

values m "    Finding: {type: object}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "M kind has no block" "$TMP/m.yaml" 'egress.intake.config[0] (in-a): kind "Finding" is in egress.kinds with no x-openddil block'

values n "    Finding: {type: object, x-openddil: {label: /label}}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "N block has no key" "$TMP/n.yaml" 'egress.intake.config[0] (in-a): kind "Finding" has no x-openddil.key'

values o "    Finding: {type: object, x-openddil: {key: /id}}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "O block has no label" "$TMP/o.yaml" 'egress.intake.config[0] (in-a): kind "Finding" has no x-openddil.label'

values p "    Finding: {type: object, $BLOCK}
    Report: {type: object}" true "$GOOD"
refuses "P answers.kind has no block" "$TMP/p.yaml" 'egress.intake.config[0] (in-a): answers.kind "Report" is in egress.kinds with no x-openddil block'

values q "    Finding: {type: object, x-openddil: {key: 5, label: /label}}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "Q key not a string" "$TMP/q.yaml" 'egress.intake.config[0] (in-a): kind "Finding" has no x-openddil.key'

values r "$KINDS
    Spare: {type: object}" true "$GOOD"
accepts "R unnamed kind with no block" "$TMP/r.yaml"

values s "$KINDS
    Spare: {type: object, x-openddil: {label: /label}}" true "$GOOD"
refuses "S unnamed kind, no key" "$TMP/s.yaml" 'egress.kinds "Spare" has an x-openddil block with no key'

values t "$KINDS
    Spare: {type: object, x-openddil: {key: /id}}" true "$GOOD"
refuses "T unnamed kind, no label" "$TMP/t.yaml" 'egress.kinds "Spare" has an x-openddil block with no label'

values u "$KINDS
    Spare: {type: object, x-openddil: {key: 5, label: /label}}" true "$GOOD"
refuses "U unnamed kind, key a number" "$TMP/u.yaml" 'egress.kinds "Spare" has an x-openddil block with no key'

values v "$KINDS
    Spare: {type: object, x-openddil: 5}" true "$GOOD"
refuses "V unnamed kind, block not an object" "$TMP/v.yaml" 'egress.kinds "Spare" has an x-openddil block that is not an object'

values w "$KINDS
    Spare: {type: object, x-openddil: {key: /id}}" true '      []'
refuses "W no entries, a block with no label" "$TMP/w.yaml" 'egress.kinds "Spare" has an x-openddil block with no label'

values x "    Spare: {type: object, x-openddil: {label: /label}}" false "$GOOD"
if helm template t "$CHART" -f "$TMP/x.yaml" >/dev/null 2>"$TMP/err" </dev/null; then
  echo "PASS X intake off, a block with no key: renders"
else
  echo "FAIL X intake off, a block with no key: refused ($(grep -m1 . "$TMP/err"))"; fail=1
fi

values y "    Finding: {type: object, x-openddil: 5}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "Y block not an object" "$TMP/y.yaml" 'egress.intake.config[0] (in-a): kind "Finding" has an x-openddil block that is not an object'

values z "    Finding: {type: object, x-openddil: {key: /id, label: 5}}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "Z label not a string" "$TMP/z.yaml" 'egress.intake.config[0] (in-a): kind "Finding" has no x-openddil.label'

values aa "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, owning_tier: 5}}" true "$GOOD"
refuses "AA unnamed kind, owning_tier a number" "$TMP/aa.yaml" 'egress.kinds "Spare" has an x-openddil owning_tier that is not a JSON pointer string'

values ab "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, episode: 5}}" true "$GOOD"
refuses "AB unnamed kind, episode not an object" "$TMP/ab.yaml" 'egress.kinds "Spare" has an x-openddil episode that is not an object'

values ac "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, episode: {component: /c, fault_code: /f}}}" true "$GOOD"
refuses "AC unnamed kind, episode with no asset" "$TMP/ac.yaml" 'egress.kinds "Spare" has an x-openddil episode with no asset'

values ad "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, episode: {asset: /a, component: 5, fault_code: /f}}}" true "$GOOD"
refuses "AD unnamed kind, episode component a number" "$TMP/ad.yaml" 'egress.kinds "Spare" has an x-openddil episode with no component'

values ae "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, episode: {asset: /a, component: /c}}}" true "$GOOD"
refuses "AE unnamed kind, episode with no fault_code" "$TMP/ae.yaml" 'egress.kinds "Spare" has an x-openddil episode with no fault_code'

values af "$KINDS
    Spare: {type: object, x-openddil: {key: /id, label: /label, owning_tier: /tier, episode: {asset: /a, component: /c, fault_code: /f}}}" true "$GOOD"
accepts "AF unnamed kind, owning_tier and a full episode" "$TMP/af.yaml"

values ag "    Finding: {type: object, x-openddil: {key: /id, label: /label, episode: {asset: /a, fault_code: /f}}}
    Report: {type: object, $BLOCK}" true "$GOOD"
refuses "AG entry's kind, episode with no component" "$TMP/ag.yaml" 'egress.kinds "Finding" has an x-openddil episode with no component'

# poll <client_secret_file entry, or empty for a poll with no auth>
poll() {
  local auth=''
  [ -n "$1" ] && auth=", auth: {token_url: 'https://idp.invalid/token', client_id: intake, client_secret_file: '$1'}"
  printf '      - {name: in-a, kind: Finding, answers: {kind: Report, topic: reports}, onward_topic: findings, poll: {url: %s, interval_s: 30, items_pointer: ''%s}}' "'https://cases.invalid/open'" "$auth"
}
# store <values file>: set a credentials store in it
store() { printf '  credentials:\n    existingSecret: intake-store\n' >> "$TMP/$1.yaml"; }
MOUNT=/etc/openddil/egress-credentials
FIELD='egress.intake.config[0] (in-a): poll.auth.client_secret_file'
NOSTORE="$FIELD is set, but no credentials store is set"

values ah "$KINDS" true "$(poll "$MOUNT/intake-client")"; store ah
accepts "AH credential file under the mount" "$TMP/ah.yaml"

values ai "$KINDS" true "$(poll '')"
accepts "AI poll with no auth, untouched" "$TMP/ai.yaml"

values aj "$KINDS" true "$(poll /run/creds/elsewhere)"; store aj
refuses "AJ credential file outside the mount" "$TMP/aj.yaml" "$FIELD \"/run/creds/elsewhere\" is not a file under the credentials mount $MOUNT/"

values ak "$KINDS" true "$(poll "$MOUNT-old/intake-client")"; store ak
refuses "AK sibling folder sharing the mount's prefix" "$TMP/ak.yaml" "$FIELD \"$MOUNT-old/intake-client\" is not a file under"

values al "$KINDS" true "$(poll "$MOUNT/../egress-intake/config.json")"; store al
refuses "AL climbs out of the mount with .." "$TMP/al.yaml" "$FIELD \"$MOUNT/../egress-intake/config.json\" is not a file under"

values am "$KINDS" true "$(poll "$MOUNT/")"; store am
refuses "AM the mount folder itself" "$TMP/am.yaml" "$FIELD \"$MOUNT/\" is not a file under"

values an "$KINDS" true "$(poll "$MOUNT/intake-client")"
refuses "AN no store, a path under the mount" "$TMP/an.yaml" "$NOSTORE (egress.credentials.existingSecret is empty)"

values ao "$KINDS" true "      - {name: in-a, kind: Finding, answers: {kind: Report, topic: reports}, onward_topic: findings, poll: {url: 'https://cases.invalid/open', interval_s: 30, items_pointer: '', auth: {token_url: 'https://idp.invalid/token', client_id: intake, client_secret_file: 5}}}"
refuses "AO no store, the field not a string" "$TMP/ao.yaml" "$NOSTORE"

values ap "$KINDS" true "$(poll "$MOUNT/sub/")"; store ap
refuses "AP a path ending in a slash" "$TMP/ap.yaml" "$FIELD \"$MOUNT/sub/\" is not a file under"

values aq "$KINDS" true "$(poll "$MOUNT/./intake-client")"; store aq
refuses "AQ a \".\" segment" "$TMP/aq.yaml" "$FIELD \"$MOUNT/./intake-client\" is not a file under"


values ar "$KINDS" true "$(poll "$MOUNT/sub/intake-client")"; store ar
refuses "AR a subfolder of the mount" "$TMP/ar.yaml" "$FIELD \"$MOUNT/sub/intake-client\" is not a file under"

values as "$KINDS" true "$(poll "$MOUNT//intake-client")"; store as
refuses "AS an empty segment" "$TMP/as.yaml" "$FIELD \"$MOUNT//intake-client\" is not a file under"

values at "$KINDS" true "$(poll "$MOUNT/..data")"; store at
refuses "AT a hidden entry of the mount" "$TMP/at.yaml" "$FIELD \"$MOUNT/..data\" is not a file under"

values au "$KINDS" true "$(poll "$MOUNT/intake@client")"; store au
refuses "AU a character outside the key's set" "$TMP/au.yaml" "$FIELD \"$MOUNT/intake@client\" is not a file under"

values av "$KINDS" true "$(poll "$MOUNT/.intake-client")"; store av
accepts "AV a key with one leading dot" "$TMP/av.yaml"

values aw "$KINDS" true "$(poll "$MOUNT/.")"; store aw
refuses "AW the bare \".\"" "$TMP/aw.yaml" "$FIELD \"$MOUNT/.\" is not a file under"

values ax "$KINDS" true "$(poll "$MOUNT/Intake_client.v2-x")"; store ax
accepts "AX every kind of character a key allows" "$TMP/ax.yaml"
exit $fail
