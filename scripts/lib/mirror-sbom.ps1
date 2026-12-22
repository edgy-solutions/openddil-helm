# ===========================================================================
# mirror-sbom.ps1 -- CycloneDX 1.7 SBOM helpers for mirror-to-artifactory.ps1.
# Dot-sourced; defines functions only. ASCII only, so Windows PowerShell 5.1
# and pwsh 7 read it alike.
#
# The BOM format is CycloneDX (ruled 17 Dec); 1.7 is the version ECMA-424
# 2nd edition defines. The generator is syft, 1.58.0 or later.
# ===========================================================================

$script:SbomMinSyft = [version]'1.58.0'

function Resolve-SbomPath {
    param([string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

# True if '<syft> version' reports 1.58.0 or later. Otherwise writes the
# reason and returns false.
function Test-SyftVersion {
    param([Parameter(Mandatory=$true)][string]$SyftPath)
    $out = $null
    try {
        $out = & $SyftPath version 2>&1 | Out-String
    } catch {
        Write-Host "syft check failed: could not run '$SyftPath': $_"
        return $false
    }
    if ($out -notmatch '(?m)^\s*Version:\s+v?(\d+\.\d+\.\d+)') {
        Write-Host "syft check failed: no 'Version:' line in the output of '$SyftPath version'"
        return $false
    }
    $found = [version]$Matches[1]
    if ($found -lt $script:SbomMinSyft) {
        Write-Host "syft check failed: $found is older than $($script:SbomMinSyft), the first version checked for CycloneDX 1.7"
        return $false
    }
    return $true
}

# '<dst with / and : replaced by _>@<hex>.cdx.json'
function Get-SbomFileName {
    param(
        [Parameter(Mandatory=$true)][string]$Dst,
        [Parameter(Mandatory=$true)][string]$Digest
    )
    $hex = $Digest -replace '^sha256:', ''
    return (($Dst -replace '[/:]', '_') + '@' + $hex + '.cdx.json')
}

# The source with its tag (and any @digest) removed, host kept:
#   postgres:15 -> postgres
#   docker.redpanda.com/redpandadata/redpanda:v26.1.7 -> docker.redpanda.com/redpandadata/redpanda
#   localhost:5000/x/y:1 -> localhost:5000/x/y
function Get-SbomSourceRepo {
    param([string]$Src)
    $r = $Src -replace '@.*$', ''
    return ($r -replace ':[^:/]+$', '')
}

function Get-SbomFileSha256 {
    param([Parameter(Mandatory=$true)][string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

# One index row for an SBOM file already in place, or $null when the file
# cannot be hashed. Never throws, whatever $ErrorActionPreference is: the SBOM
# step must not change the outcome of the image copy.
function New-SbomIndexRow {
    param(
        [Parameter(Mandatory=$true)][string]$SbomDir,
        [Parameter(Mandatory=$true)][string]$Src,
        [Parameter(Mandatory=$true)][string]$FullDst,
        [Parameter(Mandatory=$true)][string]$ImgDst,
        [Parameter(Mandatory=$true)][string]$Digest
    )
    try {
        $f = Get-SbomFileName -Dst $ImgDst -Digest $Digest
        $sha = Get-SbomFileSha256 -Path (Join-Path (Resolve-SbomPath $SbomDir) $f)
        return [pscustomobject]@{
            Src = $Src; Dst = $FullDst; Digest = $Digest; File = $f; Sha256 = $sha
        }
    } catch {
        Write-Host "    sbom hash failed for ${Src}: $_"
        return $null
    }
}

# Returns 'written', 'exists', 'dry-run' or 'failed'.
function Write-ImageSbom {
    param(
        [Parameter(Mandatory=$true)][string]$SyftPath,
        [Parameter(Mandatory=$true)][string]$Src,
        [Parameter(Mandatory=$true)][string]$Digest,
        [Parameter(Mandatory=$true)][string]$Dst,
        [Parameter(Mandatory=$true)][string]$SbomDir,
        [switch]$DryRun
    )
    $dir   = Resolve-SbomPath $SbomDir
    $name  = Get-SbomFileName -Dst $Dst -Digest $Digest
    $final = Join-Path $dir $name
    if (Test-Path -LiteralPath $final) { return 'exists' }

    $ref = (Get-SbomSourceRepo $Src) + '@' + $Digest
    if ($DryRun) {
        Write-Host "    [dry-run] SYFT_FILE_METADATA_SELECTION=none $SyftPath registry:$ref -o `"cyclonedx-json@1.7=$final`" -q"
        return 'dry-run'
    }

    $tmp = Join-Path $dir ('.' + $name + '.tmp')
    $oldSel = $env:SYFT_FILE_METADATA_SELECTION
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        $env:SYFT_FILE_METADATA_SELECTION = 'none'
        & $SyftPath "registry:$ref" -o "cyclonedx-json@1.7=$tmp" -q 2>&1 | Out-Null
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            Write-Host "    syft exited $code for $ref"
            return 'failed'
        }
        # -Force: on Linux and macOS a dot-named file is hidden, and Get-Item
        # without -Force reports it missing although Test-Path finds it.
        if (-not (Test-Path -LiteralPath $tmp) -or (Get-Item -LiteralPath $tmp -Force).Length -eq 0) {
            Write-Host "    syft wrote no output for $ref"
            return 'failed'
        }
        Move-Item -LiteralPath $tmp -Destination $final -Force
        return 'written'
    } catch {
        Write-Host "    sbom failed for ${ref}: $_"
        return 'failed'
    } finally {
        if ($null -eq $oldSel) {
            Remove-Item Env:\SYFT_FILE_METADATA_SELECTION -ErrorAction SilentlyContinue
        } else {
            $env:SYFT_FILE_METADATA_SELECTION = $oldSel
        }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# index.tsv: src, dst, digest, file, sha256 of the file. Tab-separated, sorted
# ordinally, LF, UTF-8 without BOM. Bytes are written directly because
# Windows PowerShell 5.1's Set-Content -Encoding utf8 adds a BOM.
# Each row is an object (or hashtable) with Src, Dst, Digest, File, Sha256.
# No rows gives an empty file (the format has no header), which replaces any
# earlier index.
function Write-SbomIndex {
    param(
        [Parameter(Mandatory=$true)][string]$SbomDir,
        [Parameter(Mandatory=$true)][AllowNull()][AllowEmptyCollection()]$Rows
    )
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $lines.Add(($r.Src, $r.Dst, $r.Digest, $r.File, $r.Sha256) -join "`t")
    }
    $arr = $lines.ToArray()
    [System.Array]::Sort($arr, [System.StringComparer]::Ordinal)
    $text = ''
    if ($arr.Length -gt 0) { $text = ($arr -join "`n") + "`n" }
    $dir = Resolve-SbomPath $SbomDir
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($text)
    [System.IO.File]::WriteAllBytes((Join-Path $dir 'index.tsv'), $bytes)
}
