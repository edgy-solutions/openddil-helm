#!/usr/bin/env bash
# ===========================================================================
# test_bundle_lock_behind.sh -- offline tests for scripts/check_bundle_lock_behind.py.
#
# The script lists the commits a lock is behind on, counting only commits that
# touch a path the bundle's Dockerfile copies. The cases build temporary git
# repos, a temporary Dockerfile and a temporary lock, and run the script
# against them.
#
# Red check: the same cases run against two comparators written in the temp
# folder. One drops the path filter and must fail case 3. One always answers
# "current" and must fail cases 2 and 4. BLB_PY overrides the comparator.
# No network, no cluster, no helm.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"
PYC="${BLB_PY:-$SRC/check_bundle_lock_behind.py}"

TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP:?}"' EXIT

GIT=(git -c user.name=test -c user.email=test@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false)

FAIL=0
FAILED_CASES=""
QUIET=0
pass() { [ "$QUIET" = 1 ] || echo "PASS: $1"; }
fail() {
  FAILED_CASES="$FAILED_CASES ${1%% *}"
  [ "$QUIET" = 1 ] && return 0
  echo "FAIL: $1"
  FAIL=1
}

# The Dockerfile names two copied paths of one repo, one file of another, and
# a file that is not from any repo.
printf '%s\n' \
  'FROM alpine:3.20' \
  'COPY openddil-contracts/proto       /bundle/contracts/proto/' \
  'COPY openddil-contracts/gen/python  /bundle/contracts/gen/python/' \
  'COPY openddil-demo/base.yaml        /bundle/demo/base.yaml' \
  'COPY bundle-sources.txt /bundle/SOURCES' > "$TMP/Dockerfile"

# base_repo DIR: a one-commit repo with copied and uncopied paths.
base_repo() {
  mkdir -p "$1/proto" "$1/other" "$1/gen/python"
  echo p > "$1/proto/a.txt"
  echo o > "$1/other/b.txt"
  echo g > "$1/gen/python/x.txt"
  echo y > "$1/base.yaml"
  "${GIT[@]}" -C "$1" init -q
  "${GIT[@]}" -C "$1" add proto other gen base.yaml
  "${GIT[@]}" -C "$1" commit -q -m "base"
}

BASE="$TMP/base"
mkdir -p "$BASE"
base_repo "$BASE/openddil-contracts"
base_repo "$BASE/openddil-demo"
base_repo "$BASE/openddil-tactical-agents"

# new_case NAME: a fresh copy of the base umbrella in $U.
new_case() {
  U="$TMP/case-$1"
  rm -rf -- "${U:?}"
  cp -r "$BASE" "$U"
}
head_of() { "${GIT[@]}" -C "$U/openddil-$1" rev-parse HEAD; }
# lock_at_head: a lock naming each of contracts and demo at its HEAD.
lock_at_head() {
  printf '%s\n' '# test lock' "contracts $(head_of contracts)" "demo $(head_of demo)" > "$TMP/lock.txt"
}
commit_file() {  # commit_file REPO PATH SUBJECT
  mkdir -p "$(dirname "$U/openddil-$1/$2")"
  echo "$3" >> "$U/openddil-$1/$2"
  "${GIT[@]}" -C "$U/openddil-$1" add -- "$2"
  "${GIT[@]}" -C "$U/openddil-$1" commit -q -m "$3"
}

OUT=""
RC=0
run() {
  OUT="$(python3 -I "$PYC" --umbrella "$U" --lock "$TMP/lock.txt" --dockerfile "$TMP/Dockerfile" 2>&1)"
  RC=$?
}
expect() {  # NAME RC PATTERN
  if [ "$RC" = "$2" ] && printf '%s\n' "$OUT" | grep -qE -- "$3"; then
    pass "$1"
  else
    fail "$1 (rc=$RC, want $2 /$3/)"
    [ "$QUIET" = 1 ] || printf '%s\n' "$OUT" | tail -n 4
  fi
}

cases() {
  FAILED_CASES=""

  new_case 1; lock_at_head
  run
  expect "1 all current" 0 '^contracts current at [0-9a-f]+$'

  new_case 2; lock_at_head
  commit_file contracts proto/a.txt "change the proto"
  run
  expect "2 a commit on a copied path" 1 '^contracts behind by 1 on copied paths|^  [0-9a-f]+ change the proto$'

  new_case 3; lock_at_head
  commit_file contracts other/b.txt "change an uncopied path"
  run
  expect "3 a commit only on a path not copied" 0 '^contracts current at '

  new_case 4; lock_at_head
  commit_file contracts gen/python/sub/deep.txt "change a subfolder"
  run
  expect "4 a commit under a copied directory's subfolder" 1 '^  [0-9a-f]+ change a subfolder$'

  new_case 5
  printf '%s\n' "contracts $(printf 'f%.0s' $(seq 1 40))" > "$TMP/lock.txt"
  run
  expect "5 the locked commit is unknown" 2 'contracts.*not in the local checkout'

  new_case 6; lock_at_head
  rm -rf -- "${U:?}/openddil-demo"
  run
  expect "6 a missing checkout" 2 'demo: no checkout'

  new_case 7
  side="$("${GIT[@]}" -C "$U/openddil-contracts" commit-tree 'HEAD^{tree}' -p HEAD -m "side")"
  commit_file contracts proto/a.txt "main moves on"
  printf '%s\n' "contracts $side" > "$TMP/lock.txt"
  run
  expect "7 diverged" 2 'diverged'

  new_case 8
  printf '%s\n' "tactical-agents $(head_of tactical-agents)" > "$TMP/lock.txt"
  run
  expect "8 a lock repo with no COPY line" 2 'tactical-agents.*no COPY'
}

# ---- the real comparator ----------------------------------------------------
cases

# ---- red check --------------------------------------------------------------
# A copy of the script without the path filter, and one that always answers
# current. The copy needs its sibling module, which holds the COPY pattern.
mkdir -p "$TMP/red-nofilter"
cp "$SRC/check_bundle_sources.py" "$TMP/red-nofilter/"
sed 's/"--", \*paths)/"--")/' "$SRC/check_bundle_lock_behind.py" > "$TMP/red-nofilter/check_bundle_lock_behind.py"
printf '%s\n' 'import sys' 'print("contracts current at 0000000")' 'sys.exit(0)' > "$TMP/always-current.py"

QUIET=1
PYC="$TMP/red-nofilter/check_bundle_lock_behind.py"
cases
NOFILTER="$FAILED_CASES"
PYC="$TMP/always-current.py"
cases
ALWAYS="$FAILED_CASES"
QUIET=0

case " $NOFILTER " in
  *" 3 "*) pass "red: a comparator without the path filter fails case 3 (failed:$NOFILTER)" ;;
  *) fail "red: a comparator without the path filter did not fail case 3 (failed:$NOFILTER)" ;;
esac
case " $ALWAYS " in
  *" 2 "*)
    case " $ALWAYS " in
      *" 4 "*) pass "red: a comparator that always answers current fails cases 2 and 4 (failed:$ALWAYS)" ;;
      *) fail "red: the always-current comparator did not fail case 4 (failed:$ALWAYS)" ;;
    esac ;;
  *) fail "red: the always-current comparator did not fail case 2 (failed:$ALWAYS)" ;;
esac

if [ "$FAIL" = 0 ]; then
  echo "all bundle lock behind checks passed"
else
  echo "bundle lock behind checks FAILED"
fi
exit "$FAIL"
