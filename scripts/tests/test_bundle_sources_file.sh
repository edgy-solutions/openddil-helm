#!/usr/bin/env bash
# ===========================================================================
# test_bundle_sources_file.sh -- offline tests for the bundle's /bundle/SOURCES
# file: the static shape of the Dockerfile, the workflow and build-bundle.sh,
# and the behaviour of scripts/write-bundle-sources.sh against temporary git
# repos. The red check points the static checks at broken copies of the
# Dockerfile and the workflow and requires each to fail.
#
# The files under test can be replaced for the red check:
#   BS_DOCKERFILE, BS_WORKFLOW, BS_BUILD_SCRIPT
# BS_NO_RED=1 skips the red check (the red check sets it when it runs the
# test against a broken copy).
# No network, no docker, no helm, no render.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
DF="${BS_DOCKERFILE:-$ROOT/bundle/Dockerfile}"
WF="${BS_WORKFLOW:-$ROOT/.github/workflows/build-bundle.yml}"
BS="${BS_BUILD_SCRIPT:-$ROOT/scripts/build-bundle.sh}"
WRITER="$ROOT/scripts/write-bundle-sources.sh"
CHK="$HERE/bundle_sources_file_check.py"

PY=""
for c in python3 python; do
  if $c -I -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
if [ -z "$PY" ]; then
  echo "FAIL: PyYAML needed"
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP:?}"' EXIT

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

GIT=(git -c user.name=test -c user.email=test@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false)

# ---- static -----------------------------------------------------------------
if $PY -I "$CHK" "$DF" "$WF" "$BS" > "$TMP/static.out" 2>&1; then
  while IFS= read -r ln; do pass "static ${ln#PASS: }"; done < "$TMP/static.out"
else
  while IFS= read -r ln; do
    case "$ln" in
      FAIL:*) fail "static ${ln#FAIL: }" ;;
      PASS:*) pass "static ${ln#PASS: }" ;;
      *) fail "static checker: $ln" ;;
    esac
  done < "$TMP/static.out"
fi

# ---- behaviour: the writer ---------------------------------------------------
REPOS="helm contracts stack tactical-agents demo"
mkrepos() {
  # mkrepos DIR: five one-commit repos named openddil-<repo>.
  local d="$1" r
  for r in $REPOS; do
    mkdir -p "$d/openddil-$r"
    "${GIT[@]}" -C "$d/openddil-$r" init -q
    echo "$r" > "$d/openddil-$r/f.txt"
    "${GIT[@]}" -C "$d/openddil-$r" add f.txt
    "${GIT[@]}" -C "$d/openddil-$r" commit -q -m "first"
  done
}

W1="$TMP/w1"
mkdir -p "$W1"
mkrepos "$W1"
if bash "$WRITER" "$W1" "$TMP/out1.txt" > /dev/null 2>&1; then
  n=$(wc -l < "$TMP/out1.txt" | tr -d ' ')
  order=$(cut -d' ' -f1 "$TMP/out1.txt" | tr '\n' ' ')
  bad=$(grep -vcE '^[a-z-]+ [0-9a-f]{40}$' "$TMP/out1.txt")
  if [ "$n" = 5 ] && [ "$order" = "helm contracts stack tactical-agents demo " ] && [ "$bad" = 0 ]; then
    pass "writer: five clean repos give 5 lines, in order, each repo and 40 hex"
  else
    fail "writer: five clean repos (lines $n, order '$order', malformed $bad)"
  fi
  want=$("${GIT[@]}" -C "$W1/openddil-stack" rev-parse HEAD)
  if grep -qx "stack $want" "$TMP/out1.txt"; then
    pass "writer: the stack line carries the checkout's HEAD"
  else
    fail "writer: the stack line does not carry the checkout's HEAD"
  fi
else
  fail "writer: five clean repos exited non-zero"
fi

echo "changed" >> "$W1/openddil-contracts/f.txt"
bash "$WRITER" "$W1" "$TMP/out2.txt" --mark-dirty > /dev/null 2>&1
bash "$WRITER" "$W1" "$TMP/out3.txt" > /dev/null 2>&1
d2=$(grep -c ' dirty$' "$TMP/out2.txt")
if [ "$d2" = 1 ] && grep -qE '^contracts [0-9a-f]{40} dirty$' "$TMP/out2.txt"; then
  pass "writer: --mark-dirty marks the dirty repo's line only"
else
  fail "writer: --mark-dirty (dirty lines: $d2)"
fi
if [ "$(awk 'NF != 2' "$TMP/out3.txt" | wc -l | tr -d ' ')" = 0 ] && [ "$(wc -l < "$TMP/out3.txt" | tr -d ' ')" = 5 ]; then
  pass "writer: without the flag no line has a third field"
else
  fail "writer: without the flag a line has a third field"
fi

W2="$TMP/w2"
mkdir -p "$W2"
mkrepos "$W2"
rm -rf -- "${W2:?}/openddil-tactical-agents"
if bash "$WRITER" "$W2" "$TMP/out4.txt" > "$TMP/out4.log" 2>&1; then
  fail "writer: a missing repo still exited 0"
elif [ -e "$TMP/out4.txt" ] || ls "$TMP"/out4.txt.tmp.* > /dev/null 2>&1; then
  fail "writer: a missing repo left an output file"
elif grep -q 'tactical-agents' "$TMP/out4.log"; then
  pass "writer: a missing repo fails, writes nothing and names the repo"
else
  fail "writer: the message does not name the missing repo"
fi

# ---- red check --------------------------------------------------------------
if [ "${BS_NO_RED:-0}" != 1 ]; then
  grep -v '^COPY bundle-sources.txt /bundle/SOURCES$' "$DF" > "$TMP/bad.Dockerfile"
  sed 's|\$GITHUB_WORKSPACE/bundle-sources.txt|$RUNNER_TEMP/bundle-sources.txt|' "$WF" > "$TMP/bad.yml"
  BS_NO_RED=1 BS_DOCKERFILE="$TMP/bad.Dockerfile" bash "${BASH_SOURCE[0]}" > "$TMP/red1.out" 2>&1
  rc1=$?
  BS_NO_RED=1 BS_WORKFLOW="$TMP/bad.yml" bash "${BASH_SOURCE[0]}" > "$TMP/red2.out" 2>&1
  rc2=$?
  f1=$(grep -c '^FAIL: static' "$TMP/red1.out")
  f2=$(grep -c '^FAIL: static' "$TMP/red2.out")
  if [ "$rc1" != 0 ] && [ "$f1" -ge 1 ]; then
    pass "red: a Dockerfile without the COPY fails the static checks ($f1 failed)"
  else
    fail "red: a Dockerfile without the COPY passed (rc=$rc1)"
  fi
  if [ "$rc2" != 0 ] && [ "$f2" -ge 1 ]; then
    pass "red: a workflow with the old writer fails the static checks ($f2 failed)"
  else
    fail "red: a workflow with the old writer passed (rc=$rc2)"
  fi
fi

if [ "$FAIL" = 0 ]; then
  echo "all bundle sources file checks passed"
else
  echo "bundle sources file checks FAILED"
fi
exit "$FAIL"
