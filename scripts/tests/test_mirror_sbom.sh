#!/usr/bin/env bash
# ===========================================================================
# test_mirror_sbom.sh -- offline tests for scripts/lib/mirror-sbom.ps1, run
# under pwsh with a stub syft. Skipped (exit 0) when pwsh is not installed.
# ===========================================================================
set -u

if ! command -v pwsh >/dev/null 2>&1; then
  echo "SKIP: pwsh not found"
  exit 0
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$HERE/.." && pwd)/lib/mirror-sbom.ps1"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Stub syft. STUB_VERSION sets the reported version, STUB_FAIL=1 makes a scan
# exit 1. A scan fails unless SYFT_FILE_METADATA_SELECTION=none is set.
cat > "$TMP/syft" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then
  echo "Application:   syft"
  echo "Version:  ${STUB_VERSION:-1.58.0}"
  exit 0
fi
if [ "${SYFT_FILE_METADATA_SELECTION:-}" != "none" ]; then
  echo "stub: SYFT_FILE_METADATA_SELECTION=none missing" >&2
  exit 3
fi
[ "${STUB_FAIL:-0}" = "1" ] && exit 1
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    cyclonedx-json@1.7=*) out="${1#*=}" ;;
  esac
  shift
done
[ -n "$out" ] || exit 4
printf '%s' '{"bomFormat":"CycloneDX","specVersion":"1.7"}' > "$out"
STUB
chmod +x "$TMP/syft"

fail=0
ok()  { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fail=1; }

D1="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
D2="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# Run a pwsh snippet with the library loaded.
ps() { pwsh -NoProfile -NonInteractive -Command ". '$LIB'; $1" 2>&1; }

# 1. file names
got="$(ps "Get-SbomFileName -Dst 'edgy-solutions/openddil/frontend:latest' -Digest '$D1'")"
want="edgy-solutions_openddil_frontend_latest@${D1#sha256:}.cdx.json"
[ "$got" = "$want" ] && ok "file name, ghcr path" || bad "file name, ghcr path: got '$got'"
got="$(ps "Get-SbomFileName -Dst 'library/postgres:15' -Digest '$D2'")"
want="library_postgres_15@${D2#sha256:}.cdx.json"
[ "$got" = "$want" ] && ok "file name, docker.io library path" || bad "file name, docker.io library path: got '$got'"

# 2. written, then exists
S1="$TMP/s1"; mkdir -p "$S1"
got="$(ps "Write-ImageSbom -SyftPath '$TMP/syft' -Src 'postgres:15' -Digest '$D2' -Dst 'library/postgres:15' -SbomDir '$S1'; Write-ImageSbom -SyftPath '$TMP/syft' -Src 'postgres:15' -Digest '$D2' -Dst 'library/postgres:15' -SbomDir '$S1'" | tr '\n' ' ')"
[ "$got" = "written exists " ] && ok "written, then exists" || bad "written, then exists: got '$got'"
f="$S1/library_postgres_15@${D2#sha256:}.cdx.json"
grep -q '"specVersion":"1.7"' "$f" && ok "file holds the stub BOM" || bad "file content"
[ "$(ls -A "$S1" | wc -l)" = 1 ] && ok "no temp file left" || bad "temp file left: $(ls -A "$S1")"

# 3. dry run writes nothing
S2="$TMP/s2"; mkdir -p "$S2"
got="$(ps "Write-ImageSbom -SyftPath '$TMP/syft' -Src 'postgres:15' -Digest '$D2' -Dst 'library/postgres:15' -SbomDir '$S2' -DryRun" | tail -n 1)"
[ "$got" = "dry-run" ] && [ -z "$(ls -A "$S2")" ] && ok "dry-run writes nothing" || bad "dry-run: got '$got', files: $(ls -A "$S2")"

# 4. failing syft: no file, failed
S3="$TMP/s3"; mkdir -p "$S3"
got="$(STUB_FAIL=1 ps "Write-ImageSbom -SyftPath '$TMP/syft' -Src 'postgres:15' -Digest '$D2' -Dst 'library/postgres:15' -SbomDir '$S3'" | tail -n 1)"
[ "$got" = "failed" ] && [ -z "$(ls -A "$S3")" ] && ok "failing syft: failed, no file" || bad "failing syft: got '$got', files: $(ls -A "$S3")"

# 5. index: sorted, LF, no BOM, identical across two writes
S4="$TMP/s4"; mkdir -p "$S4"
rows="@([pscustomobject]@{Src='z:1';Dst='r/z:1';Digest='$D1';File='z.cdx.json';Sha256='11'},
        [pscustomobject]@{Src='B:1';Dst='r/B:1';Digest='$D2';File='B.cdx.json';Sha256='22'},
        [pscustomobject]@{Src='a:1';Dst='r/a:1';Digest='$D1';File='a.cdx.json';Sha256='33'})"
ps "Write-SbomIndex -SbomDir '$S4' -Rows $rows" >/dev/null
cp "$S4/index.tsv" "$TMP/index1"
ps "Write-SbomIndex -SbomDir '$S4' -Rows $rows" >/dev/null
cmp -s "$TMP/index1" "$S4/index.tsv" && ok "index identical across two writes" || bad "index differs between writes"
[ "$(cut -f1 "$S4/index.tsv" | tr '\n' ' ')" = "B:1 a:1 z:1 " ] && ok "index sorted ordinally" || bad "index order: $(cut -f1 "$S4/index.tsv" | tr '\n' ' ')"
grep -q $'\r' "$S4/index.tsv" && bad "index has CR" || ok "index has LF only"
[ "$(head -c 3 "$S4/index.tsv" | od -An -tx1 | tr -d ' ')" != "efbbbf" ] && ok "index has no BOM" || bad "index has a BOM"
[ "$(awk -F'\t' '{print NF}' "$S4/index.tsv" | sort -u)" = 5 ] && ok "index has 5 columns" || bad "index columns"

# 6. version check
got="$(ps "Test-SyftVersion -SyftPath '$TMP/syft'" | tail -n 1)"
[ "$got" = "True" ] && ok "syft 1.58.0 accepted" || bad "syft 1.58.0: got '$got'"
got="$(STUB_VERSION=1.57.2 ps "Test-SyftVersion -SyftPath '$TMP/syft'" | tail -n 1)"
[ "$got" = "False" ] && ok "syft 1.57.2 refused" || bad "syft 1.57.2: got '$got'"

# 7. a file that cannot be hashed gives $null and no throw, even under Stop
got="$(ps "\$ErrorActionPreference = 'Stop'; \$r = New-SbomIndexRow -SbomDir '$TMP/no-such-dir' -Src 'postgres:15' -FullDst 'r/library/postgres:15' -ImgDst 'library/postgres:15' -Digest '$D2'; if (\$null -eq \$r) { 'null' } else { 'row' }" | tail -n 1)"
[ "$got" = "null" ] && ok "hash failure: null row, no throw" || bad "hash failure: got '$got'"
# and a file that exists gives a row with the file's sha256
S5="$TMP/s5"; mkdir -p "$S5"
ps "Write-ImageSbom -SyftPath '$TMP/syft' -Src 'postgres:15' -Digest '$D2' -Dst 'library/postgres:15' -SbomDir '$S5'" >/dev/null
want="$(sha256sum "$S5/library_postgres_15@${D2#sha256:}.cdx.json" | cut -d' ' -f1)"
got="$(ps "(New-SbomIndexRow -SbomDir '$S5' -Src 'postgres:15' -FullDst 'r/library/postgres:15' -ImgDst 'library/postgres:15' -Digest '$D2').Sha256" | tail -n 1)"
[ "$got" = "$want" ] && ok "index row carries the file sha256" || bad "index row sha256: got '$got'"

# 8. an empty row list writes an empty index over a stale one
S6="$TMP/s6"; mkdir -p "$S6"
printf 'stale\trow\n' > "$S6/index.tsv"
ps "Write-SbomIndex -SbomDir '$S6' -Rows @()" >/dev/null
[ -f "$S6/index.tsv" ] && [ ! -s "$S6/index.tsv" ] && ok "empty rows: empty index replaces stale one" || bad "empty index: size $(wc -c < "$S6/index.tsv" 2>/dev/null)"

[ "$fail" = 0 ] && echo "PASS" || echo "FAILED"
exit "$fail"
