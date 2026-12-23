<#
.SYNOPSIS
  Mirror every container image the openddil-demo chart references from its
  upstream registry (ghcr.io / Docker Hub / docker.redpanda.com) into a
  single Artifactory (or any other) registry under one base path.

  Hash-aware: each image is checked against the destination first. If the
  destination tag already points at the source's desired digest, the
  image is logged as UNCHANGED and no bytes are transferred. Saves
  bandwidth and gives a clear "what changed since last run" report at
  the end (UPDATE / NEW / UNCHANGED counts).

.DESCRIPTION
  Two copy engines, selectable with -Method:

    buildx  (DEFAULT) -- uses 'docker buildx imagetools', which ships with
            Docker Desktop. No extra tool to install or get approved.
    crane             -- uses 'crane' (github.com/google/go-containerregistry).
            Slightly simpler internally, but requires installing crane.

  WHY this is not just 'docker pull / tag / push':
  Every openddil-* GHA workflow uses docker/build-push-action, which adds
  a provenance attestation as an extra manifest entry with platform
  unknown/unknown. Docker Desktop with the containerd image store keeps
  that full OCI index locally even after 'docker pull --platform', and a
  subsequent 'docker push' sends the index, which Artifactory rejects:
    image with reference X was found but does not provide any platform

  Both engines here avoid that:
    buildx -- inspects the source index, resolves the single
              <Platform> child manifest by digest, and copies ONLY that
              child. The attestation entry is never referenced.
    crane  -- streams blobs registry-to-registry and honours --platform
              to copy exactly one architecture.

  Auth: both engines reuse Docker's credential store
  (~/.docker/config.json), so the standard logins set up credentials:
    docker login ghcr.io
    docker login artifactory.mycorp.com

  Destination naming: registry host stripped, rest of the path preserved
  under -RepoBase:
    ghcr.io/edgy-solutions/openddil/frontend:latest
      -> <RepoBase>/edgy-solutions/openddil/frontend:latest
    docker.redpanda.com/redpandadata/redpanda:v26.1.7
      -> <RepoBase>/redpandadata/redpanda:v26.1.7
    postgres:15  (= docker.io/library/postgres:15)
      -> <RepoBase>/library/postgres:15

.PARAMETER RepoBase
  Destination registry + path prefix. Examples:
    artifactory.mycorp.com/docker-openddil
    artifactory.mycorp.com
  Trailing slashes get trimmed.

.PARAMETER Method
  Copy engine: 'buildx' (default, no install) or 'crane'.

.PARAMETER Platform
  Architecture to copy (default linux/amd64). arm64 builds are not yet
  published by the openddil-* GHA workflows; until those add multi-arch,
  linux/arm64 will fail at the upstream resolve step.

.PARAMETER DryRun
  Print the commands without executing.

.PARAMETER Release
  Mirror a release instead of :latest, e.g. -Release v2.0.0. Each
  OpenDDIL-owned image is looked up on ghcr at the release tag first:
    ghcr.io/edgy-solutions/openddil/cm-service:v2.0.0
      -> <RepoBase>/edgy-solutions/openddil/cm-service:v2.0.0
  An image that has the tag is mirrored at it, whether or not
  release/suite-<Release>.yaml lists it. An image without it is mirrored
  at :latest instead and named in a WARNING. dis-sim is treated the same
  way: under -Release it is not held at its 1.0 pin. A lookup that fails
  for any reason other than "not found" keeps the release tag, so that
  image ends FAILED rather than quietly falling back to :latest.
  Third-party and utility images are unchanged. The lookups are registry
  reads, so they run under -DryRun too. Format: vX.Y.Z or vX.Y.Z-rcN.

.EXAMPLE
  .\mirror-to-artifactory.ps1 -RepoBase artifactory.mycorp.com/docker-openddil -Release v2.0.0

.EXAMPLE
  .\mirror-to-artifactory.ps1 -RepoBase artifactory.mycorp.com

.EXAMPLE
  .\mirror-to-artifactory.ps1 -RepoBase artifactory.mycorp.com/docker-openddil -Method crane

.PARAMETER SbomDir
  Write a CycloneDX 1.7 SBOM for each image into this directory, named
  <dst path with / and : as _>@<sha256 hex>.cdx.json, plus an index.tsv
  (source, destination, digest, file, file sha256; sorted). A real run
  rewrites index.tsv from that run's rows; a run that makes no row leaves
  the previous index as it is, and its "Kept" line gives that index's last
  write time (UTC) and age in hours. A run in which every SBOM attempt failed
  exits 1, though the copies stand. The SBOM is of
  the platform digest the mirror resolves, UNCHANGED images included. A file
  that exists is not rewritten. A failed SBOM is counted and listed in the
  summary; it does not fail the copy (the exit code is 1 only when no SBOM
  was made at all, as above). Empty (default) = no SBOMs, and syft
  is not looked up. Needs syft 1.58.0 or later.

.PARAMETER SyftPath
  The syft binary used with -SbomDir (default 'syft' on PATH).

.EXAMPLE
  .\mirror-to-artifactory.ps1 -RepoBase artifactory.mycorp.com/docker-openddil -DryRun

.EXAMPLE
  .\mirror-to-artifactory.ps1 -RepoBase artifactory.mycorp.com/docker-openddil -SbomDir .\sbom
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$RepoBase,

    [ValidateSet('buildx','crane')]
    [string]$Method = 'buildx',

    [string]$Platform = 'linux/amd64',

    [switch]$DryRun,

    # Emit a Helm values-pinned.yaml at this path with the destination
    # digest of every OpenDDIL-owned image. Default is values-pinned.yaml
    # next to the script. Use with `helm install -f values-pinned.yaml`
    # to eliminate the `:latest pulled at different times to different
    # nodes produced different content` drift class that broke
    # asset_cm_state replays after redeploys.
    #
    # Set to '' to skip emission (back-compat / dry-run scenarios).
    [string]$PinnedValuesPath = "$PSScriptRoot\..\values-pinned.yaml",

    # Mirror this release's tag instead of :latest for the OpenDDIL-owned
    # images (see .PARAMETER Release). Empty = :latest, as before.
    [ValidatePattern('^$|^v\d+\.\d+\.\d+(-rc\.?\d+)?$')]
    [string]$Release = '',

    # Per-image CycloneDX 1.7 SBOMs (see .PARAMETER SbomDir). The BOM format
    # is CycloneDX (ruled 17 Dec); 1.7 is the version ECMA-424 2nd edition
    # defines. Empty = off, and the script behaves as before.
    [string]$SbomDir = '',

    [string]$SyftPath = 'syft'
)

$ErrorActionPreference = 'Stop'
$RepoBase = $RepoBase.TrimEnd('/')

# -----------------------------------------------------------------------
# Prereq check for the selected engine.
# -----------------------------------------------------------------------
if ($Method -eq 'crane') {
    if (-not (Get-Command crane -ErrorAction SilentlyContinue)) {
        Write-Host "ERROR: -Method crane selected but 'crane' is not on PATH." -ForegroundColor Red
        Write-Host "Install crane, or use the default -Method buildx (no install)." -ForegroundColor Yellow
        exit 1
    }
} else {
    # buildx: confirm 'docker buildx' responds.
    & docker buildx version *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ERROR: 'docker buildx' is not available." -ForegroundColor Red
        Write-Host "buildx ships with Docker Desktop; update Docker Desktop if missing." -ForegroundColor Yellow
        exit 1
    }
}

# -SbomDir: syft must be 1.58.0 or later; the directory is created.
if ($SbomDir) {
    . (Join-Path $PSScriptRoot 'lib/mirror-sbom.ps1')
    if (-not (Get-Command $SyftPath -ErrorAction SilentlyContinue)) {
        Write-Host "ERROR: -SbomDir set but '$SyftPath' was not found." -ForegroundColor Red
        exit 1
    }
    if (-not (Test-SyftVersion -SyftPath $SyftPath)) { exit 1 }
    New-Item -ItemType Directory -Force -Path $SbomDir | Out-Null
}

# -----------------------------------------------------------------------
# Image inventory: every image the openddil-demo chart references.
#   1. OpenDDIL-owned (ghcr.io/edgy-solutions/openddil/*) at :latest,
#      published by the per-service GHA workflows. -Release puts the
#      release tag on them, where ghcr has it, after this list (see below).
#   2. Third-party services, semver-pinned (synced with values.yaml).
#   3. Utility images: atlas / alpine / curl, semver-pinned.
# Keep the src tags synced with openddil-demo/values.yaml.
# -----------------------------------------------------------------------
$Images = @(
    # OpenDDIL-owned (13)
    @{ src='ghcr.io/edgy-solutions/openddil/frontend:latest';                 dst='edgy-solutions/openddil/frontend:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/sensor-ingest:latest';            dst='edgy-solutions/openddil/sensor-ingest:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/faust-edge:latest';               dst='edgy-solutions/openddil/faust-edge:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/faust-regional:latest';           dst='edgy-solutions/openddil/faust-regional:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/projector:latest';                dst='edgy-solutions/openddil/projector:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/cm-service:latest';               dst='edgy-solutions/openddil/cm-service:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/logistics-fusion-service:latest'; dst='edgy-solutions/openddil/logistics-fusion-service:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/asset-registry-service:latest';   dst='edgy-solutions/openddil/asset-registry-service:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/logistics-sim:latest';             dst='edgy-solutions/openddil/logistics-sim:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/hub-restate-projector:latest';    dst='edgy-solutions/openddil/hub-restate-projector:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/runtime-bundle:latest';           dst='edgy-solutions/openddil/runtime-bundle:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/egress:latest';                   dst='edgy-solutions/openddil/egress:latest' },
    @{ src='ghcr.io/edgy-solutions/openddil/tak-server:latest';               dst='edgy-solutions/openddil/tak-server:latest' },
    # The exercise-control reset Job's image. The chart renders it inside a
    # ConfigMap; it only runs when exerciseControl.resetJob.enabled.
    @{ src='ghcr.io/edgy-solutions/openddil/reset-runner:latest';            dst='edgy-solutions/openddil/reset-runner:latest' },
    #
    # dis-sim is the ONE entry here the chart does not render. It is the DIS
    # PDU generator that feeds the pipeline's front door, deployed by
    # openddil-customer-bundle-example/tools/dis-sim/k8s/dis-sim.yaml, and an
    # air-gapped site that mirrors only what the chart renders has a stack
    # with nothing arriving at it.
    #
    # Tag-pinned rather than :latest, unlike every other OpenDDIL image here,
    # because 1.0 is the opendis version baked into it -- the wire contract
    # with sensor-ingest's decoder, not a build number -- and :1.0 is what the
    # manifest actually deploys. Mirroring :latest would mirror a tag nothing
    # pulls. check-mirror-coverage.sh pass 4 holds that manifest against this
    # row, so the two cannot drift silently the way the chart's images did for
    # 30 versions. Under -Release, dis-sim takes the release tag like the rest
    # (see below); the 1.0 pin is for a :latest mirror.
    @{ src='ghcr.io/edgy-solutions/openddil/dis-sim:1.0';                     dst='edgy-solutions/openddil/dis-sim:1.0' },
    #
    # simulator is the other image a site runs beside the chart rather than
    # through it, so the chart does not render it either. :latest like the
    # rest; -Release takes its release tag where ghcr has one.
    @{ src='ghcr.io/edgy-solutions/openddil/simulator:latest';                dst='edgy-solutions/openddil/simulator:latest' },

    # Third-party services (semver-pinned, security-review-friendly)
    @{ src='docker.redpanda.com/redpandadata/redpanda:v26.1.7';               dst='redpandadata/redpanda:v26.1.7' },
    @{ src='docker.redpanda.com/redpandadata/connect:4.91.0';                 dst='redpandadata/connect:4.91.0' },
    @{ src='electricsql/electric:1.6.2';                                      dst='electricsql/electric:1.6.2' },
    @{ src='postgres:15';                                                     dst='library/postgres:15' },
    @{ src='restatedev/restate:1.6.2';                                        dst='restatedev/restate:1.6.2' },
    @{ src='ghcr.io/shopify/toxiproxy:2.12.0';                                dst='shopify/toxiproxy:2.12.0' },

    # Optional stacks: releasability (topaz + keycloak + the PEP's stock
    # python base). Off by default in the chart, mirrored anyway -- a
    # customer who enables them in an air-gapped environment has no route
    # back to the public registries at that point.
    @{ src='ghcr.io/aserto-dev/topaz:0.33.16';                                dst='aserto-dev/topaz:0.33.16' },
    @{ src='quay.io/keycloak/keycloak:26.0';                                  dst='keycloak/keycloak:26.0' },
    @{ src='python:3.11-slim';                                                dst='library/python:3.11-slim' },

    # Utility images
    @{ src='arigaio/atlas:0.32.0';                                            dst='arigaio/atlas:0.32.0' },
    @{ src='alpine:3.20';                                                     dst='library/alpine:3.20' },
    #
    # The chart's kubectl image. The restate-wipe hook is a PRE-INSTALL /
    # PRE-UPGRADE Job and is on by default (restate.ephemeralOnUpgrade),
    # so this one is pulled before any workload starts -- a miss here
    # surfaces as helm's "timed out waiting for the condition" with an
    # ImagePullBackOff hidden inside a hook Job.
    #
    # It is alpine/k8s rather than bitnami/kubectl: Bitnami's August-2025
    # catalog restructure deprecated most of the historical tags, and
    # docker.io/bitnami/kubectl:1.30 is not reliably pullable anymore.
    # A site that would rather use its own blessed kubectl image overrides
    # the chart instead, in which case mirror that one in place of this:
    #
    #   --set restate.wipe.image.repository=<your-registry>/path/to/kubectl
    #   --set restate.wipe.image.tag=<your-version>
    #
    # Customer-overlay chart equivalent:
    #   --set hooks.image.repository=<your-registry>/path/to/kubectl
    #   --set hooks.image.tag=<your-version>
    @{ src='docker.io/alpine/k8s:1.31.4';                                     dst='alpine/k8s:1.31.4' },
    @{ src='curlimages/curl:8.9.1';                                           dst='curlimages/curl:8.9.1' }
)

# -----------------------------------------------------------------------
# Strip the :tag suffix from an image reference, leaving the repository.
# The tag is the part after the LAST colon that is not followed by a
# slash. Registry ports (registry:5000/...) are not matched because the
# port colon is followed by '/'. None of the inventory uses a digest.
# -----------------------------------------------------------------------
function Get-RepoOnly {
    param([string]$Ref)
    return ($Ref -replace ':[^:/]+$', '')
}

# -----------------------------------------------------------------------
# -Release: for each OpenDDIL-owned image, use the release tag if ghcr has
# it, whether or not the release's suite manifest lists the image, and fall
# back to :latest, with a warning, only when the tag is not there. dis-sim
# included: under -Release it leaves its 1.0 pin like the rest. A lookup
# that fails some other way (network, auth, rate limit) keeps the release
# tag, so the main loop reports that image FAILED instead of quietly
# mirroring :latest.
# -----------------------------------------------------------------------
$OpenddilPrefix = 'ghcr.io/edgy-solutions/openddil/'
$KeptAtLatest   = @()

# $true = the tag exists; $false = the registry says it does not;
# $null = the lookup failed some other way.
function Test-TagExists {
    param([string]$Ref)
    # 'Continue' for the same PowerShell 5.1 stderr reason as in
    # Resolve-DesiredDigest below.
    $ErrorActionPreference = 'Continue'
    if ($Method -eq 'crane') {
        $out = & crane digest $Ref 2>&1 | ForEach-Object { "$_" }
    } else {
        $out = & docker buildx imagetools inspect $Ref --raw 2>&1 | ForEach-Object { "$_" }
    }
    if ($LASTEXITCODE -eq 0) { return $true }
    if (($out -join "`n") -match '(?i)not found|manifest unknown|NAME_UNKNOWN') { return $false }
    return $null
}

if ($Release) {
    Write-Host "Release ${Release}: looking up the $Release tag of each OpenDDIL image on ghcr" -ForegroundColor Cyan
    $inventoryShort = @{}
    $swapped = @()
    foreach ($i in $Images) {
        $s = $i.src
        if (-not $s.StartsWith($OpenddilPrefix)) { $swapped += $i; continue }
        $repo    = Get-RepoOnly $s
        $dstRepo = Get-RepoOnly $i.dst
        $inventoryShort[($repo -split '/')[-1]] = $true
        $exists  = Test-TagExists "${repo}:$Release"
        if ($exists -eq $false) {
            $KeptAtLatest += $repo
            $swapped += @{ src = "${repo}:latest"; dst = "${dstRepo}:latest" }
            continue
        }
        if ($null -eq $exists) {
            Write-Host "  WARNING: could not look up ${repo}:$Release; keeping the release tag." -ForegroundColor Yellow
        }
        $swapped += @{ src = "${repo}:$Release"; dst = "${dstRepo}:$Release" }
    }
    $Images = $swapped

    if ($KeptAtLatest.Count -gt 0) {
        Write-Host "  WARNING: no $Release tag on ghcr, mirrored at :latest instead:" -ForegroundColor Yellow
        $KeptAtLatest | ForEach-Object { Write-Host "    ${_}:latest" -ForegroundColor Yellow }
    }
    # The suite manifest no longer decides anything; it only flags a
    # released image this script does not mirror at all.
    $suitePath = Join-Path $PSScriptRoot "..\release\suite-$Release.yaml"
    if (Test-Path $suitePath) {
        foreach ($line in Get-Content $suitePath) {
            if ($line -match '^\s*-\s*\{\s*name:\s*([a-z0-9-]+)\s*,\s*image:\s*ghcr\.io/edgy-solutions/openddil/' -and
                -not $inventoryShort.ContainsKey($Matches[1])) {
                Write-Host "  WARNING: release $Release lists '$($Matches[1])', which this script does not mirror." -ForegroundColor Yellow
            }
        }
    }
    Write-Host ""
}

# -----------------------------------------------------------------------
# Resolve a reference to the digest we WANT the destination to point at.
# For multi-arch sources, this is the platform-specific child digest (the
# same value Copy-WithBuildx would use as the source-by-digest ref).
# For single-arch sources, it's the manifest's own digest.
#
# Dispatches by $Method (script-scope param) so crane users don't need
# buildx installed too. Returns $null on failure -- caller treats null
# as "can't verify, just mirror."
# -----------------------------------------------------------------------
function Resolve-DesiredDigest {
    param([string]$Ref, [string]$Platform)

    # Relax $ErrorActionPreference inside this function. The script-wide
    # 'Stop' policy turns the stderr `2>$null` redirection below into a
    # terminating error on PowerShell 5.1: when a native exe like
    # `docker buildx imagetools inspect` writes to stderr (e.g. "image not
    # found" on a never-mirrored destination), PS wraps each stderr line in
    # a NativeCommandError ErrorRecord. With Stop, that ErrorRecord
    # terminates BEFORE we get to the `if ($LASTEXITCODE -ne 0)` null-
    # return below, the outer try/catch in the main loop then treats the
    # image as FAILED instead of NEW, and a first-time mirror of a fresh
    # destination tag never happens. Restoring 'Continue' locally lets the
    # exit-code check do its job. See the PowerShell 5.1 note at the top
    # of CLAUDE.md / the system prompt for the underlying behavior.
    $ErrorActionPreference = 'Continue'

    if ($Method -eq 'crane') {
        # crane digest --platform resolves multi-arch indexes to the
        # child digest in one call. For single-arch it returns the
        # manifest's own digest.
        $out = & crane digest --platform $Platform $Ref 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return $out.Trim() }
        return $null
    }

    # buildx path
    $plat  = $Platform -split '/'
    $os    = $plat[0]
    $arch  = $plat[1]

    $rawLines = & docker buildx imagetools inspect $Ref --raw 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $manifest = ($rawLines -join "`n") | ConvertFrom-Json

    if ($manifest.manifests) {
        $child = $manifest.manifests | Where-Object {
            $_.platform.os -eq $os -and $_.platform.architecture -eq $arch
        } | Select-Object -First 1
        if (-not $child) { return $null }
        return $child.digest
    }

    # Single-arch: top-level manifest digest, read from the Digest: line of
    # the default text output. Not --format '{{.Manifest.Digest}}': the
    # buildx versions that ignore it (see the note below) print the whole
    # Name/MediaType/Digest block, and returning that verbatim produced a
    # source reference of "<repo>@Name: ..." for every single-arch image.
    $top = & docker buildx imagetools inspect $Ref 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $top) { return $null }
    $m = [regex]::Match(($top -join "`n"), '(?m)^\s*Digest:\s*(sha256:[0-9a-f]{64})')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

# -----------------------------------------------------------------------
# Destination digest = same resolution path as source. We removed a
# separate Get-DestinationTagDigest helper that used `--format
# '{{.Manifest.Digest}}'` because of two stacked bugs:
#
#   1. Some buildx versions silently ignore --format here. The helper
#      ended up returning the entire default text-format output (the
#      `Name:` / `MediaType:` / `Digest:` lines all concatenated).
#      Comparison against the source's clean sha256 never matched, so
#      every image was treated as "needs mirroring" and re-pushed.
#
#   2. Even with --format working, the returned value was the multi-
#      arch INDEX digest, not the platform-specific child digest. The
#      source side resolves to the platform child (correct); the
#      destination side resolved to the index (wrong). Two different
#      layers of the same manifest tree -- never equal -- and every
#      mirror "missed" the cache.
#
# Fix: just reuse Resolve-DesiredDigest for the destination too. It
# already resolves multi-arch indexes to the same platform-specific
# child digest the source side uses, so the comparison is apples-to-
# apples by construction.
# -----------------------------------------------------------------------

# -----------------------------------------------------------------------
# buildx engine: inspect the source, resolve the <Platform> child by
# digest, copy ONLY that child via 'imagetools create'. Drops the
# provenance attestation (it is a different, unreferenced child).
# Accepts a pre-resolved $SrcDigest so the caller's hash-skip check
# doesn't need to re-inspect.
# -----------------------------------------------------------------------
function Copy-WithBuildx {
    param([string]$Src, [string]$Dst, [string]$Platform, [string]$SrcDigest)

    if ($SrcDigest) {
        # Caller already resolved the digest. Tag the destination with the
        # exact source-by-digest reference (drops provenance attestation
        # for multi-arch; harmless no-op for single-arch).
        $srcByDigest = (Get-RepoOnly $Src) + '@' + $SrcDigest
        if ($DryRun) {
            Write-Host "[dry-run] docker buildx imagetools create --tag $Dst $srcByDigest" -ForegroundColor Yellow
        } else {
            & docker buildx imagetools create --tag $Dst $srcByDigest
            if ($LASTEXITCODE -ne 0) { throw "buildx create failed for $Dst" }
        }
        return
    }

    # Fallback path -- should not be reached in normal flow because the
    # main loop resolves the digest up-front, but keep for safety in
    # case anyone calls Copy-WithBuildx directly.
    if ($DryRun) {
        Write-Host "[dry-run] docker buildx imagetools create --tag $Dst $Src" -ForegroundColor Yellow
    } else {
        & docker buildx imagetools create --tag $Dst $Src
        if ($LASTEXITCODE -ne 0) { throw "buildx create failed for $Dst" }
    }
}

# -----------------------------------------------------------------------
# crane engine: one-shot registry-to-registry copy with --platform.
# -----------------------------------------------------------------------
function Copy-WithCrane {
    param([string]$Src, [string]$Dst, [string]$Platform)
    if ($DryRun) {
        Write-Host "[dry-run] crane copy --platform $Platform $Src $Dst" -ForegroundColor Yellow
    } else {
        & crane copy --platform $Platform $Src $Dst
        if ($LASTEXITCODE -ne 0) { throw "crane copy failed for $Dst" }
    }
}

Write-Host "Mirroring $($Images.Count) images to $RepoBase" -ForegroundColor Cyan
Write-Host "Method: $Method   Platform: $Platform" -ForegroundColor Cyan
Write-Host ""

$failed     = @()
$mirrored   = @()
$unchanged  = @()

# Captured digests for values-pinned.yaml emission. Key = source image
# short name (last path segment, no tag). Value = sha256 string.
# Populated for every image successfully resolved (mirrored OR unchanged)
# so the file always reflects "what's actually at the destination right
# now," not just "what was new this run."
$DigestByShortName = @{}

# SBOM bookkeeping (only used with -SbomDir).
$sbomWritten = 0
$sbomExists  = 0
$sbomDry     = 0
$sbomFailed  = @()
$sbomRows    = @()

function Invoke-ImageSbom {
    param([string]$Src, [string]$Digest, [string]$ImgDst, [string]$FullDst)
    if (-not $SbomDir) { return }
    # Nothing in this step may throw into the per-image catch: the copy result
    # stands, and an SBOM problem is only counted as an SBOM failure.
    try {
        $r = Write-ImageSbom -SyftPath $SyftPath -Src $Src -Digest $Digest `
                -Dst $ImgDst -SbomDir $SbomDir -DryRun:$DryRun
        if ($r -eq 'written' -or $r -eq 'exists') {
            $row = New-SbomIndexRow -SbomDir $SbomDir -Src $Src -FullDst $FullDst `
                    -ImgDst $ImgDst -Digest $Digest
            if ($null -eq $row) {
                $r = 'failed'
            } else {
                $script:sbomRows += $row
            }
        }
    } catch {
        Write-Host "    sbom failed for ${Src}: $_"
        $r = 'failed'
    }
    switch ($r) {
        'written' { $script:sbomWritten++ }
        'exists'  { $script:sbomExists++ }
        'dry-run' { $script:sbomDry++ }
        default   { $script:sbomFailed += $Src }
    }
    Write-Host "    sbom: $r"
}

foreach ($img in $Images) {
    $src = $img.src
    $dst = "$RepoBase/$($img.dst)"

    Write-Host "==> $src" -ForegroundColor Green
    Write-Host "    -> $dst"

    try {
        # Hash-aware skip: resolve source AND destination to the
        # platform-specific child digest (Resolve-DesiredDigest handles
        # both single-arch and multi-arch indexes). Compare.
        $srcDigest = Resolve-DesiredDigest -Ref $src -Platform $Platform
        if (-not $srcDigest) {
            throw "could not resolve source digest for $src (image missing / not logged in?)"
        }

        # Record source digest for values-pinned.yaml. Same content lands
        # at the destination whether we copy or skip; the short-name key
        # is the last path segment of the source ref, before the ':tag'.
        # Example: 'ghcr.io/edgy-solutions/openddil/cm-service:latest'
        #          -> 'cm-service'.
        $repoOnly = Get-RepoOnly $src
        $shortName = ($repoOnly -split '/')[-1]
        $DigestByShortName[$shortName] = $srcDigest

        # Destination may not exist yet (never mirrored) -> null -> NEW.
        $dstDigest = Resolve-DesiredDigest -Ref $dst -Platform $Platform

        if ($dstDigest -eq $srcDigest) {
            Write-Host "    UNCHANGED: destination already at $srcDigest" -ForegroundColor DarkGray
            $unchanged += $src
            Invoke-ImageSbom -Src $src -Digest $srcDigest -ImgDst $img.dst -FullDst $dst
            Write-Host ""
            continue
        }

        if ($dstDigest) {
            Write-Host "    UPDATE  src=$srcDigest" -ForegroundColor Yellow
            Write-Host "            dst=$dstDigest (will be replaced)" -ForegroundColor Yellow
        } else {
            Write-Host "    NEW     src=$srcDigest (destination tag absent)" -ForegroundColor Yellow
        }

        if ($Method -eq 'crane') {
            Copy-WithCrane  -Src $src -Dst $dst -Platform $Platform
        } else {
            Copy-WithBuildx -Src $src -Dst $dst -Platform $Platform -SrcDigest $srcDigest
        }
        $mirrored += $src
        Invoke-ImageSbom -Src $src -Digest $srcDigest -ImgDst $img.dst -FullDst $dst
    } catch {
        Write-Host "    FAILED: $_" -ForegroundColor Red
        $failed += $src
    }
    Write-Host ""
}

Write-Host ""
Write-Host "Summary:" -ForegroundColor Cyan
Write-Host ("  unchanged : {0,3}" -f $unchanged.Count) -ForegroundColor DarkGray
Write-Host ("  mirrored  : {0,3}" -f $mirrored.Count)  -ForegroundColor Green
$failColor = if ($failed.Count -gt 0) { 'Red' } else { 'DarkGray' }
Write-Host ("  failed    : {0,3}" -f $failed.Count)    -ForegroundColor $failColor
if ($SbomDir) {
    $sbomColor = if ($sbomFailed.Count -gt 0) { 'Red' } else { 'DarkGray' }
    Write-Host ("  sbom      : written {0}, exists {1}, failed {2}" -f $sbomWritten, $sbomExists, $sbomFailed.Count) -ForegroundColor $sbomColor
    if ($sbomDry -gt 0) { Write-Host ("  sbom      : dry-run {0}" -f $sbomDry) -ForegroundColor DarkGray }
}
Write-Host ""

if ($mirrored.Count -gt 0) {
    Write-Host "Newly mirrored / updated images:" -ForegroundColor Green
    $mirrored | ForEach-Object { Write-Host "  + $_" -ForegroundColor Green }
    Write-Host ""
}

if ($sbomFailed.Count -gt 0) {
    Write-Host "SBOM failed (image mirrored; rerun to retry):" -ForegroundColor Red
    $sbomFailed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    Write-Host ""
}

$noSbom = $false
if ($SbomDir -and -not $DryRun) {
    $indexPath = Join-Path $SbomDir 'index.tsv'
    if ($sbomRows.Count -gt 0) {
        Write-SbomIndex -SbomDir $SbomDir -Rows $sbomRows
        Write-Host "Wrote $indexPath ($($sbomRows.Count) row(s))." -ForegroundColor Green
    } elseif (Test-Path -LiteralPath $indexPath) {
        # A run with no row says nothing about the SBOM files already on disk,
        # so it must not replace the index that lists them.
        $keptLine = "Kept ${indexPath}: this run made no SBOM row, so the previous index stands."
        try {
            $written = (Get-Item -LiteralPath $indexPath).LastWriteTimeUtc
            $ageH = [int][math]::Floor(([datetime]::UtcNow - $written).TotalHours)
            if ($ageH -lt 0) { $ageH = 0 }
            $keptLine += " It was last written $($written.ToString('yyyy-MM-ddTHH:mm:ssZ')) ($ageH h ago) and may list older digests than this run copied."
        } catch { }
        Write-Host $keptLine -ForegroundColor Yellow
    } else {
        Write-Host "No index written: this run made no SBOM row." -ForegroundColor Yellow
    }
    if ($sbomFailed.Count -gt 0 -and $sbomRows.Count -eq 0) {
        $noSbom = $true
        Write-Host "No SBOM was made: $($sbomFailed.Count) image(s) needed one and every attempt failed. The copies stand; rerun to retry." -ForegroundColor Red
    }
    Write-Host ""
}

if ($failed.Count -gt 0) {
    Write-Host "Failed images:" -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    exit 1
}

if ($mirrored.Count -eq 0) {
    Write-Host "All images already up to date at $RepoBase -- no bytes transferred." -ForegroundColor Cyan
} else {
    Write-Host "Mirror complete: $($mirrored.Count) updated, $($unchanged.Count) skipped." -ForegroundColor Cyan
}

# -----------------------------------------------------------------------
# values-pinned.yaml — Helm overlay file with destination digests
# -----------------------------------------------------------------------
# Mapping table: source image short name (last path segment, no tag)
# -> one or more dotted Helm values paths whose .digest field should
# get the captured sha256. One source can fan out to multiple chart
# values blocks (e.g. the `redpanda` image is referenced by BOTH
# redpandaEdge and redpandaHq), which is what makes a per-image map
# of paths rather than a 1:1 dict the right shape.
#
# When a source image short name has no entry here, the script logs a
# warning at emit time and skips it -- safe default for new images
# added to the inventory above. The operator either adds a mapping
# here or accepts the digest pinning gap for that one image. CI does not
# accept it: scripts/check-mirror-coverage.sh renders the chart with the
# digests this table would write and fails on any image reference that
# comes out by tag.
#
# A path is any dotted values path ending in `digest`, at any depth --
# `restate.wipe.image.digest` and `utilities.atlas.digest` are as valid
# as `frontend.image.digest`.
$SrcShortNameToValuesPaths = @{
    # OpenDDIL-owned (use openddil.image helper, accepts .digest)
    'frontend'                 = @('frontend.image.digest')
    'sensor-ingest'            = @('sensorIngest.image.digest')
    'faust-edge'               = @('faustEdge.image.digest')
    'faust-regional'           = @('faustRegional.image.digest')
    'projector'                = @('projector.image.digest')
    'cm-service'               = @('cmService.image.digest')
    'logistics-fusion-service' = @('logisticsFusion.image.digest')
    'asset-registry-service'   = @('assetRegistry.image.digest')
    'logistics-sim'            = @('logisticsSim.image.digest')
    'hub-restate-projector'    = @('restateHub.image.digest')
    'runtime-bundle'           = @('bundle.image.digest')
    'egress'                   = @('egress.image.digest')
    'tak-server'               = @('egress.tak.image.digest')
    # dis-sim has no chart values path because the chart does not deploy it.
    # An explicit empty list, not an omission: an unmapped short name prints
    # "no values-path mapping defined" on every run, which reads as a pinning
    # gap somebody should close. There is nothing to close -- the reference
    # lives in the bundle-example manifest.
    'dis-sim'                  = @()
    # simulator: likewise not deployed by the chart, so likewise empty.
    'simulator'                = @()
    # Third-party (use openddil.thirdPartyImage helper, accepts .digest)
    'redpanda'                 = @('redpandaEdge.image.digest', 'redpandaHq.image.digest')
    'connect'                  = @('redpandaConnect.image.digest', 'edgeHqBridge.image.digest')
    'electric'                 = @('electric.image.digest')
    'postgres'                 = @('postgresHq.image.digest', 'tierNode.postgres.image.digest')
    'restate'                  = @('restate.image.digest')
    'toxiproxy'                = @('toxiproxy.image.digest')
    # OpenDDIL-owned; follows global.imageRegistry unless a repository override is set.
    'reset-runner'             = @('exerciseControl.resetJob.image.digest')
    # The kubectl image the restate-wipe hook runs (docker.io/alpine/k8s).
    # Short name is the last path segment, so 'k8s'.
    'k8s'                      = @('restate.wipe.image.digest')
    # Optional stacks. topaz runs at HQ and, when tiers take the kit, per
    # tier -- two values paths, one image.
    'topaz'                    = @('releasability.topaz.image.digest',
                                   'tierNode.topaz.image.digest')
    'keycloak'                 = @('releasability.keycloak.image.digest')
    'python'                   = @('releasability.pep.image.digest')
    # Utility images. Their values blocks are utilities.<name>, with the
    # image fields directly on them rather than under .image.
    'atlas'                    = @('utilities.atlas.digest')
    'alpine'                   = @('utilities.alpine.digest')
    'curl'                     = @('utilities.curl.digest')
}

# Build a nested hashtable from the dotted paths. Top-level key is the
# first segment (e.g. 'frontend'); we hand-write the YAML below because
# PowerShell 5.1 ships no native ConvertTo-Yaml and we don't want to
# require a module install just for one operational script.
# Emit a nested hashtable as YAML. Leaves are quoted scalars; every other
# node is a mapping. Keys sorted so two runs over the same digests produce
# byte-identical files and a commit of values-pinned.yaml shows only real
# digest changes.
function Write-YamlTree {
    param(
        [hashtable]$Node,
        [int]$Indent
    )
    $out = @()
    $pad = ' ' * $Indent
    foreach ($key in ($Node.Keys | Sort-Object)) {
        $value = $Node[$key]
        if ($value -is [hashtable]) {
            $out += "${pad}${key}:"
            $out += Write-YamlTree -Node $value -Indent ($Indent + 2)
        } else {
            $out += "${pad}${key}: `"$value`""
        }
    }
    return $out
}

function Write-PinnedValuesYaml {
    param(
        [string]$Path,
        [hashtable]$DigestByShortName,
        [hashtable]$Mapping,
        [string]$RepoBase,
        [string]$Platform
    )
    # Grow a nested hashtable from the dotted paths, so a path of any depth
    # lands where the chart reads it. An earlier version accepted only
    # <key>.image.digest and grouped by the first segment, which silently
    # dropped restate.wipe, releasability.* and tierNode.*, and would have
    # collided restate.image.digest with restate.wipe.image.digest under one
    # 'restate' key.
    $tree = @{}
    foreach ($shortName in $DigestByShortName.Keys) {
        if (-not $Mapping.ContainsKey($shortName)) {
            Write-Host "  (skipping $shortName -- no values-path mapping defined)" -ForegroundColor DarkYellow
            continue
        }
        $digest = $DigestByShortName[$shortName]
        foreach ($dotted in $Mapping[$shortName]) {
            $segs = $dotted -split '\.'
            if ($segs.Length -lt 2 -or $segs[-1] -ne 'digest') {
                Write-Host "  (skipping $dotted -- expected a dotted values path ending in .digest)" -ForegroundColor DarkYellow
                continue
            }
            $node = $tree
            for ($i = 0; $i -lt $segs.Length - 1; $i++) {
                $seg = $segs[$i]
                if (-not $node.ContainsKey($seg)) { $node[$seg] = @{} }
                $node = $node[$seg]
            }
            $node['digest'] = $digest
        }
    }

    # Stamp metadata at the top so the operator can tell when the file
    # was generated and what registry it came from. Read date from the
    # filesystem via Get-Item -- we don't import a stamp parameter so
    # the script stays self-contained.
    $now = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    # Each header line is a single-quoted PowerShell string so backticks
    # (PS escape) and dollar signs (PS interpolation) pass through as
    # literal characters into the emitted YAML. The two lines that need
    # variable interpolation ($now / $RepoBase / $Platform) use the
    # -f format operator instead of double-quoted interpolation, which
    # also sidesteps any backtick-in-text gotcha.
    $lines = @(
        '# =============================================================================',
        '# values-pinned.yaml -- digest-pinned image overlay (mirror-emitted)',
        '# =============================================================================',
        ('# Auto-generated by mirror-to-artifactory.ps1 at {0}' -f $now),
        '#',
        ('# Mirror source / destination: {0}' -f $RepoBase),
        ('# Platform pinned: {0}' -f $Platform),
        ('# OpenDDIL release: {0}' -f $(if ($Release) { $Release } else { 'none (:latest)' })),
        '#',
        '# Each <image>.image.digest below is the content sha256 of the image at',
        '# the destination registry RIGHT NOW. The OSS chart uses these in',
        '# preference to .image.tag when set -- net effect: every pod across',
        '# every node pulls the same image content. Eliminates the latest-tag',
        '# content-drift class (different nodes pulling :latest at different',
        '# moments resolved to different shas) that produced the runtime-bundle',
        '# hash-mismatch warnings in diag.sh Section 15.',
        '#',
        '# Usage:',
        '#   helm install openddil openddil-helm/openddil-demo -f values-pinned.yaml',
        '#   helm upgrade openddil openddil-helm/openddil-demo -f values-pinned.yaml',
        '#',
        '# Regenerated on every mirror-to-artifactory.ps1 run. Safe to commit',
        '# to a deploy-config repo so deploys are reproducible across operators.',
        '# =============================================================================',
        ''
    )

    $lines += Write-YamlTree -Node $tree -Indent 0

    # Ensure the parent directory exists.
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $lines | Set-Content -Path $Path -Encoding utf8
}

if ($PinnedValuesPath -and -not $DryRun -and $DigestByShortName.Count -gt 0) {
    Write-Host ""
    Write-Host "Writing values-pinned.yaml: $PinnedValuesPath" -ForegroundColor Cyan
    Write-PinnedValuesYaml `
        -Path $PinnedValuesPath `
        -DigestByShortName $DigestByShortName `
        -Mapping $SrcShortNameToValuesPaths `
        -RepoBase $RepoBase `
        -Platform $Platform
    Write-Host "  Wrote $($DigestByShortName.Count) digest record(s)." -ForegroundColor Green
    Write-Host "  Use with: helm install/upgrade ... -f $PinnedValuesPath" -ForegroundColor White
}
Write-Host ""
Write-Host "Next step: substitute <ARTIFACTORY> in values-artifactory.yaml"
Write-Host "with ${RepoBase}, then helm install. PowerShell substitution:"
Write-Host ""
$sub = '(Get-Content values-artifactory.yaml) -replace ''<ARTIFACTORY>'', ''' + $RepoBase + ''' | Set-Content values-mycorp.yaml'
Write-Host "  $sub" -ForegroundColor White
Write-Host "  helm install openddil oci://$RepoBase/edgy-solutions/openddil/charts/openddil-demo ``" -ForegroundColor White
Write-Host "    --version 0.1.4 ``" -ForegroundColor White
Write-Host "    --namespace openddil --create-namespace ``" -ForegroundColor White
Write-Host "    -f values-mycorp.yaml" -ForegroundColor White

# Last, so that a run whose copies all succeeded still writes values-pinned.yaml:
# the digests it pins are right whether or not an SBOM was made.
if ($noSbom) {
    Write-Host ""
    Write-Host "Exit 1: the copies finished, but no SBOM was made (see above)." -ForegroundColor Red
    exit 1
}
