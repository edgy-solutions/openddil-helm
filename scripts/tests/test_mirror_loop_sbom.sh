#!/usr/bin/env bash
# ===========================================================================
# test_mirror_loop_sbom.sh -- offline test of the SBOM wiring in the mirror
# script's own image loop (scripts/mirror-to-artifactory.ps1, -Method crane).
# The real script runs under pwsh; 'crane' (a small fake registry kept in a
# file) and 'syft' are stubs on PATH inside a temp folder. Skipped (exit 0)
# when pwsh is not installed.
#
# MIRROR_SCRIPT may point at another copy of the script (its lib/ folder must
# sit next to it); the default is the repo's script.
# ===========================================================================
set -u

if ! command -v pwsh >/dev/null 2>&1; then
  echo "SKIP: pwsh not found"
  exit 0
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${MIRROR_SCRIPT:-$(cd "$HERE/.." && pwd)/mirror-to-artifactory.ps1}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/bin"; mkdir -p "$BIN"
PWSH="$(command -v pwsh)"

# ---- stub crane ------------------------------------------------------------
# A fake registry in $CRANE_REG, one line per destination: "<ref> <digest>".
# A source ref's digest is sha256 of "$CRANE_SALT<ref>", so a new salt makes
# every source "change". CRANE_COPY_FAIL is "all" or a list of source refs
# whose copy fails. Every call is logged to $CRANE_LOG.
cat > "$BIN/crane" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CRANE_LOG"
dig() { printf '%s%s' "${CRANE_SALT:-}" "$1" | sha256sum | cut -d' ' -f1; }
case "${1:-}" in
  digest)
    ref="${@: -1}"
    case "$ref" in
      registry.example/*)
        line="$(grep -F -- "$ref " "$CRANE_REG" 2>/dev/null | tail -n 1)"
        if [ -z "$line" ]; then echo "MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1; fi
        echo "${line#* }" ;;
      *) echo "sha256:$(dig "$ref")" ;;
    esac ;;
  copy)
    src="${@: -2:1}"; dst="${@: -1}"
    if [ "${CRANE_COPY_FAIL:-}" = "all" ]; then echo "stub: copy refused" >&2; exit 1; fi
    for f in ${CRANE_COPY_FAIL:-}; do
      [ "$f" = "$src" ] && { echo "stub: copy refused" >&2; exit 1; }
    done
    touch "$CRANE_REG"
    grep -v -F -- "$dst " "$CRANE_REG" > "$CRANE_REG.new"; mv "$CRANE_REG.new" "$CRANE_REG"
    echo "$dst sha256:$(dig "$src")" >> "$CRANE_REG" ;;
  *) echo "stub: unexpected crane call: $*" >&2; exit 9 ;;
esac
STUB

# ---- stub syft -------------------------------------------------------------
# SYFT_FAIL is "all" or a list of source repos (no tag) whose scan fails.
# Every scan's source argument is logged to $SYFT_LOG.
cat > "$BIN/syft" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then
  echo "Application:   syft"
  echo "Version:  1.58.0"
  exit 0
fi
if [ "${SYFT_FILE_METADATA_SELECTION:-}" != "none" ]; then
  echo "stub: SYFT_FILE_METADATA_SELECTION=none missing" >&2
  exit 3
fi
arg="$1"
echo "$arg" >> "$SYFT_LOG"
repo="${arg#registry:}"; repo="${repo%%@*}"
[ "${SYFT_FAIL:-}" = "all" ] && exit 1
for f in ${SYFT_FAIL:-}; do
  [ "$f" = "$repo" ] && exit 1
done
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    cyclonedx-json@1.7=*) out="${1#*=}" ;;
  esac
  shift
done
[ -n "$out" ] || exit 4
printf '%s' "{\"bomFormat\":\"CycloneDX\",\"specVersion\":\"1.7\",\"source\":\"$arg\"}" > "$out"
STUB
chmod +x "$BIN/crane" "$BIN/syft"

fail=0
ok()  { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fail=1; }

# Source refs singled out, read from the script's own image list.
mapfile -t SRCS < <(grep -o "@{ src='[^']*'" "$SCRIPT" | head -n 3 | sed "s/@{ src='//; s/'\$//")
if [ "${#SRCS[@]}" -lt 3 ]; then echo "FAIL - could not read image sources from the script"; exit 1; fi
S_BAD="${SRCS[0]}"; S_BAD_REPO="${S_BAD%:*}"
S_CPY="${SRCS[1]}"

# run <name> <registry file> <sbom dir> [extra script args...]
# Environment for the stubs comes from the caller's variables. Output goes to
# $TMP/<name>.out, the exit code to $RC.
RC=0
run() {
  local name="$1" reg="$2" sd="$3"; shift 3
  : > "$TMP/$name.crane.log"; : > "$TMP/$name.syft.log"
  env PATH="$BIN:$PATH" CRANE_REG="$reg" CRANE_LOG="$TMP/$name.crane.log" \
      SYFT_LOG="$TMP/$name.syft.log" \
      CRANE_SALT="${SALT:-}" CRANE_COPY_FAIL="${COPY_FAIL:-}" SYFT_FAIL="${SYFT_FAILS:-}" \
      "$PWSH" -NoProfile -NonInteractive -File "$SCRIPT" \
        -RepoBase registry.example/mirror -Method crane -SbomDir "$sd" \
        -PinnedValuesPath "${PINNED:-}" "$@" > "$TMP/$name.out" 2>&1
  RC=$?
}

# field <name> <label>: the number after "  <label> :" in the copy summary.
field() { sed -nE "s/^ *$2 *: *([0-9]+) *\$/\1/p" "$TMP/$1.out" | head -n 1; }
sbomline() { grep -E '^ *sbom +: written' "$TMP/$1.out" | head -n 1 | sed -E 's/^ *sbom +: //'; }
has() { grep -qF -- "$2" "$TMP/$1.out"; }
rows() { [ -f "$1/index.tsv" ] && wc -l < "$1/index.tsv" | tr -d ' ' || echo none; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
ncalls() { grep -c "$2" "$TMP/$1" 2>/dev/null || true; }

# ---- L1: all NEW, all SBOMs good ------------------------------------------
REG1="$TMP/reg1"; SD1="$TMP/sbom1"
SALT=a run L1 "$REG1" "$SD1"
N="$(sed -nE 's/^Mirroring ([0-9]+) images.*/\1/p' "$TMP/L1.out" | head -n 1)"
[ -n "$N" ] && [ "$N" -ge 3 ] && ok "L1 image count read from the script: $N" || { bad "L1 image count: '$N'"; N=0; }
got="mirrored=$(field L1 mirrored) unchanged=$(field L1 unchanged) failed=$(field L1 failed) rc=$RC"
[ "$got" = "mirrored=$N unchanged=0 failed=0 rc=0" ] && ok "L1 all mirrored, none failed" || bad "L1 counts: $got"
got="$(sbomline L1)"
[ "$got" = "written $N, exists 0, failed 0" ] && ok "L1 sbom line" || bad "L1 sbom line: '$got'"
nfiles="$(ls "$SD1"/*.cdx.json 2>/dev/null | wc -l | tr -d ' ')"
ndist="$(cut -f4 "$SD1/index.tsv" 2>/dev/null | sort -u | wc -l | tr -d ' ')"
[ "$nfiles" = "$ndist" ] && [ "$nfiles" -gt 0 ] && ok "L1 one .cdx.json per distinct file name ($nfiles)" || bad "L1 files $nfiles, distinct index files $ndist"
[ "$(rows "$SD1")" = "$N" ] && ok "L1 index has $N rows" || bad "L1 index rows: $(rows "$SD1")"
has L1 "Wrote $SD1/index.tsv ($N row(s))." && ok "L1 Wrote line" || bad "L1 Wrote line missing"
cp "$SD1/index.tsv" "$TMP/index.L1" 2>/dev/null

# ---- L2: all UNCHANGED, second run over the same folder -------------------
SALT=a run L2 "$REG1" "$SD1"
got="unchanged=$(field L2 unchanged) mirrored=$(field L2 mirrored) failed=$(field L2 failed) rc=$RC"
[ "$got" = "unchanged=$N mirrored=0 failed=0 rc=0" ] && ok "L2 all unchanged" || bad "L2 counts: $got"
[ "$(ncalls L2.crane.log '^copy')" = 0 ] && ok "L2 no copy call" || bad "L2 copy calls: $(ncalls L2.crane.log '^copy')"
got="$(sbomline L2)"
[ "$got" = "written 0, exists $N, failed 0" ] && ok "L2 sbom line" || bad "L2 sbom line: '$got'"
cmp -s "$TMP/index.L1" "$SD1/index.tsv" && ok "L2 index identical to L1's" || bad "L2 index differs from L1's"

# ---- L3: UNCHANGED images get an SBOM on a fresh folder -------------------
SD3="$TMP/sbom3"
SALT=a run L3 "$REG1" "$SD3"
got="unchanged=$(field L3 unchanged) mirrored=$(field L3 mirrored)"
[ "$got" = "unchanged=$N mirrored=0" ] && ok "L3 all unchanged" || bad "L3 counts: $got"
got="$(sbomline L3)"
[ "$got" = "written $N, exists 0, failed 0" ] && ok "L3 unchanged branch writes SBOMs" || bad "L3 sbom line: '$got'"
[ "$(rows "$SD3")" = "$N" ] && ok "L3 index has $N rows" || bad "L3 index rows: $(rows "$SD3")"

# ---- L4: one SBOM fails after a good copy ----------------------------------
REG4="$TMP/reg4"; SD4="$TMP/sbom4"
SALT=a SYFT_FAILS="$S_BAD_REPO" run L4 "$REG4" "$SD4"
got="mirrored=$(field L4 mirrored) failed=$(field L4 failed) rc=$RC"
[ "$got" = "mirrored=$N failed=0 rc=0" ] && ok "L4 image still mirrored, not a copy failure, exit 0" || bad "L4 counts: $got"
got="$(sbomline L4)"
[ "$got" = "written $((N-1)), exists 0, failed 1" ] && ok "L4 sbom line" || bad "L4 sbom line: '$got'"
blk="$(sed -n '/^SBOM failed (image mirrored; rerun to retry):/,/^$/p' "$TMP/L4.out" | grep -E '^ *- ' | sed -E 's/^ *- //')"
[ "$blk" = "$S_BAD" ] && ok "L4 SBOM failed block names exactly that source" || bad "L4 SBOM failed block: '$blk'"
[ "$(rows "$SD4")" = "$((N-1))" ] && ok "L4 index has $((N-1)) rows" || bad "L4 index rows: $(rows "$SD4")"
if cut -f1 "$SD4/index.tsv" | grep -qxF "$S_BAD"; then bad "L4 index has a row for the failed SBOM"; else ok "L4 no index row for that image"; fi
has L4 "No SBOM was made" && bad "L4 printed No SBOM was made" || ok "L4 no No-SBOM-was-made line"

# ---- L5: one copy fails ----------------------------------------------------
REG5="$TMP/reg5"; SD5="$TMP/sbom5"
SALT=a COPY_FAIL="$S_CPY" run L5 "$REG5" "$SD5"
got="failed=$(field L5 failed) mirrored=$(field L5 mirrored) rc=$RC"
[ "$got" = "failed=1 mirrored=$((N-1)) rc=1" ] && ok "L5 one copy failure, exit 1" || bad "L5 counts: $got"
if grep -qF "registry:${S_CPY%:*}@" "$TMP/L5.syft.log"; then bad "L5 syft was called for the failed copy"; else ok "L5 no syft call for the failed copy"; fi
[ "$(wc -l < "$TMP/L5.syft.log" | tr -d ' ')" = "$((N-1))" ] && ok "L5 syft called for each other image" || bad "L5 syft calls: $(wc -l < "$TMP/L5.syft.log")"
[ "$(rows "$SD5")" = "$((N-1))" ] && ok "L5 index has $((N-1)) rows" || bad "L5 index rows: $(rows "$SD5")"
if cut -f1 "$SD5/index.tsv" | grep -qxF "$S_CPY"; then bad "L5 index has a row for the failed copy"; else ok "L5 no index row for that image"; fi

# ---- L6: every SBOM fails, old index present --------------------------------
# Same folder and registry as L1, but new source digests, so every image is
# UPDATEd and no SBOM file exists for this run's digests.
touch -d '50 hours ago' "$SD1/index.tsv"
T6="$(date -u -r "$SD1/index.tsv" +%Y-%m-%dT%H:%M:%SZ)"
before="$(sha "$SD1/index.tsv")"
SALT=b SYFT_FAILS=all run L6 "$REG1" "$SD1"
got="$(sbomline L6)"
[ "$got" = "written 0, exists 0, failed $N" ] && ok "L6 every SBOM failed" || bad "L6 sbom line: '$got'"
[ "$(field L6 mirrored)" = "$N" ] && [ "$RC" = 1 ] && ok "L6 copies succeeded, no SBOM made, exit 1" || bad "L6 mirrored=$(field L6 mirrored) rc=$RC"
has L6 "No SBOM was made: $N image(s) needed one and every attempt failed. The copies stand; rerun to retry." && ok "L6 No SBOM was made line" || bad "L6 No SBOM was made line missing"
[ "$(sha "$SD1/index.tsv")" = "$before" ] && ok "L6 index unchanged" || bad "L6 index changed"
has L6 "Kept $SD1/index.tsv: this run made no SBOM row, so the previous index stands. It was last written $T6 (50 h ago) and may list older digests than this run copied." && ok "L6 Kept line" || bad "L6 Kept line missing"
has L6 "Wrote " && bad "L6 has a Wrote line" || ok "L6 no Wrote line"

# ---- L7: every copy fails, old index present --------------------------------
before="$(sha "$SD1/index.tsv")"
SALT=c COPY_FAIL=all run L7 "$REG1" "$SD1"
got="failed=$(field L7 failed) mirrored=$(field L7 mirrored) rc=$RC"
[ "$got" = "failed=$N mirrored=0 rc=1" ] && ok "L7 every copy failed, exit 1" || bad "L7 counts: $got"
[ "$(sha "$SD1/index.tsv")" = "$before" ] && ok "L7 index unchanged" || bad "L7 index changed"
has L7 "Kept $SD1/index.tsv: this run made no SBOM row, so the previous index stands." && ok "L7 Kept line" || bad "L7 Kept line missing"
has L7 " It was last written " && has L7 " h ago) and may list older digests than this run copied." && ok "L7 Kept line carries an age" || bad "L7 Kept age missing"
has L7 "No SBOM was made" && bad "L7 printed No SBOM was made" || ok "L7 no No-SBOM-was-made line"
[ ! -s "$TMP/L7.syft.log" ] && ok "L7 no syft call" || bad "L7 syft calls: $(wc -l < "$TMP/L7.syft.log")"

# ---- L8: every SBOM fails, no old index -------------------------------------
REG8="$TMP/reg8"; SD8="$TMP/sbom8"
PINNED="$TMP/pinned8.yaml" SALT=a SYFT_FAILS=all run L8 "$REG8" "$SD8"
got="$(sbomline L8)"
[ "$got" = "written 0, exists 0, failed $N" ] && ok "L8 every SBOM failed" || bad "L8 sbom line: '$got'"
[ ! -e "$SD8/index.tsv" ] && ok "L8 no index.tsv created" || bad "L8 index.tsv exists"
has L8 "No index written: this run made no SBOM row." && ok "L8 No index written line" || bad "L8 No index line missing"
[ "$RC" = 1 ] && ok "L8 exit 1" || bad "L8 rc=$RC"
# The copies succeeded, so the pinned values are still written before the exit.
[ "$(grep -c 'digest: *"\{0,1\}sha256:' "$TMP/pinned8.yaml" 2>/dev/null)" -ge 1 ] && ok "L8 pinned values written before the exit" || bad "L8 pinned values missing or empty"
has L8 "Exit 1: the copies finished, but no SBOM was made (see above)." && ok "L8 closing exit line" || bad "L8 closing exit line missing"
has L8 "No SBOM was made: $N image(s) needed one and every attempt failed. The copies stand; rerun to retry." && ok "L8 No SBOM was made line" || bad "L8 No SBOM was made line missing"

# ---- L9: dry run over an empty folder ---------------------------------------
REG9="$TMP/reg9"; SD9="$TMP/sbom9"
SALT=a run L9 "$REG9" "$SD9" -DryRun
[ "$RC" = 0 ] && ok "L9 exit 0" || bad "L9 rc=$RC"
[ -z "$(ls -A "$SD9")" ] && ok "L9 nothing written in the folder" || bad "L9 files: $(ls -A "$SD9")"
if grep -qE "^ *sbom +: dry-run $N\$" "$TMP/L9.out"; then ok "L9 dry-run $N"; else bad "L9 dry-run line missing"; fi
if grep -qE '^(Wrote |Kept |No index written)' "$TMP/L9.out"; then bad "L9 printed an index line"; else ok "L9 no Wrote/Kept/No-index line"; fi
has L9 "No SBOM was made" && bad "L9 printed No SBOM was made" || ok "L9 no No-SBOM-was-made line"

# ---- L10: SBOMs off -----------------------------------------------------------
# An empty -SbomDir is the parameter's default, so this is a run that asks for
# no SBOM. The syft stub is set to fail every call: if the run made any, the
# no-SBOM exit would fire.
REG10="$TMP/reg10"
SALT=a SYFT_FAILS=all run L10 "$REG10" ""
got="mirrored=$(field L10 mirrored) failed=$(field L10 failed) rc=$RC"
[ "$got" = "mirrored=$N failed=0 rc=0" ] && ok "L10 all mirrored, exit 0" || bad "L10 counts: $got"
[ ! -s "$TMP/L10.syft.log" ] && ok "L10 no syft call" || bad "L10 syft calls: $(wc -l < "$TMP/L10.syft.log")"
has L10 "No SBOM was made" && bad "L10 printed No SBOM was made" || ok "L10 no No-SBOM-was-made line"
has L10 "Exit 1:" && bad "L10 printed the closing exit line" || ok "L10 no closing exit line"
if grep -qE '^(Wrote .*index\.tsv|Kept |No index written)|^ *sbom +:' "$TMP/L10.out"; then bad "L10 printed an SBOM or index line"; else ok "L10 no sbom, Wrote, Kept or No-index line"; fi

[ "$fail" = 0 ] && echo "PASS" || echo "FAILED"
exit "$fail"
