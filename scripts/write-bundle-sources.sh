#!/usr/bin/env bash
# Write the commits the runtime bundle is built from, one line per repo.
#
# Usage: write-bundle-sources.sh <dir> <out> [--mark-dirty]
#
# <dir> holds the five checkouts openddil-helm, openddil-contracts,
# openddil-stack, openddil-tactical-agents and openddil-demo. <out> gets one
# line per repo, in that order: "<repo> <40 lowercase hex commit>". With
# --mark-dirty a checkout whose working tree has changes gets a third field,
# "dirty", so a local build shows that it is not built from a commit alone.
# Without the flag a line never has a third field, which keeps the file's
# digest a function of the five commits only.
#
# The script fails and writes nothing when a checkout is missing, when
# rev-parse fails, or when its answer is not 40 lowercase hex. The output is
# written beside <out> and moved into place, so a failure leaves no partial
# file.
set -euo pipefail

usage() {
  echo "usage: write-bundle-sources.sh <dir> <out> [--mark-dirty]" >&2
  exit 2
}

[[ $# -ge 2 && $# -le 3 ]] || usage
DIR="$1"
OUT="$2"
MARK=0
if [[ $# -eq 3 ]]; then
  [[ "$3" == "--mark-dirty" ]] || usage
  MARK=1
fi

TMP="${OUT}.tmp.$$"
trap 'rm -f -- "$TMP"' EXIT
: > "$TMP"

for r in helm contracts stack tactical-agents demo; do
  repo="${DIR}/openddil-${r}"
  if [[ ! -d "$repo" ]]; then
    echo "ERROR: checkout for ${r} not found at ${repo}" >&2
    exit 1
  fi
  if ! sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null)"; then
    echo "ERROR: git rev-parse HEAD failed for ${r} at ${repo}" >&2
    exit 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "ERROR: commit for ${r} is not 40 lowercase hex" >&2
    exit 1
  fi
  line="${r} ${sha}"
  if [[ "$MARK" -eq 1 ]]; then
    if ! status="$(git -C "$repo" status --porcelain 2>/dev/null)"; then
      echo "ERROR: git status failed for ${r} at ${repo}" >&2
      exit 1
    fi
    if [[ -n "$status" ]]; then
      line="${line} dirty"
    fi
  fi
  echo "$line" >> "$TMP"
done

mv -- "$TMP" "$OUT"
