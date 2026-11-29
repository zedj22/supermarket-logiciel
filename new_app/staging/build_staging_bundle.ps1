#Requires -Version 5.1
<#
  Builds the ISOLATED KlickPOS staging bundle.

  Source : new_app\build\windows\x64\runner\Release   (Flutter release output,
                                                        READ ONLY here)
  Output : new_app\dist\KlickPOS-Staging\KlickPOS-Staging.exe
           + the launcher, this README and STAGING-BUILD.json

  Hard guarantees (enforced below, not just documented):

  * the official release directory is never written: it is only read, and
    the official supermarket_pos.exe hash is compared before/after;
  * nothing is written outside the staging output directory;
  * the Installer tree is never written;
  * the production executable keeps its name — only the COPY is renamed.

  The staging backend trust configuration is chosen at run time by
  run_staging_backend.ps1 (LICENSE_TRUST_PROFILE=staging), so the bundle
  itself carries no key material and no secret.  The single public key it
  trusts is app\licensing\verification_keys.staging.json inside the backend
  tree (stg-2026-11).

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File build_staging_bundle.ps1
    powershell ... -File build_staging_bundle.ps1 -Plan   # print destinations, write nothing
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$OutDir = '',
    [switch]$Plan
)

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) {
    # this script lives in <repo>\new_app\staging
    $RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path))
}

$AppRoot = Join-Path $RepoRoot 'new_app'
$SourceDir = Join-Path $AppRoot 'build\windows\x64\runner\Release'
$InstallerDir = Join-Path $RepoRoot 'installer'
$StagingSrc = Join-Path $AppRoot 'staging'
if (-not $OutDir) { $OutDir = Join-Path $AppRoot 'dist\KlickPOS-Staging' }

$SourceFull = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
$OutFull = [System.IO.Path]::GetFullPath($OutDir).TrimEnd('\')
$AppFull = [System.IO.Path]::GetFullPath($AppRoot).TrimEnd('\')
$InstallerFull = [System.IO.Path]::GetFullPath($InstallerDir).TrimEnd('\')

# ── isolation guards (fail closed before writing anything) ──────────────────
if ($OutFull -eq $SourceFull) {
    throw 'STAGING_ISOLATION_FAILED: the output directory is the official Release directory'
}
if ($OutFull -eq $InstallerFull -or $OutFull.StartsWith($InstallerFull + '\')) {
    throw 'STAGING_ISOLATION_FAILED: the output directory is inside the Installer tree'
}
if (-not $OutFull.StartsWith($AppFull + '\')) {
    throw "STAGING_ISOLATION_FAILED: the output directory must live inside $AppFull"
}
$relOut = $OutFull.Substring($AppFull.Length + 1)
if ($relOut -notlike 'dist\*') {
    throw 'STAGING_ISOLATION_FAILED: the output directory must be under new_app\dist'
}

foreach ($rel in @(
        'supermarket_pos.exe',
        'flutter_windows.dll',
        'data\flutter_assets\AssetManifest.bin',
        'data\icudtl.dat')) {
    if (-not (Test-Path -LiteralPath (Join-Path $SourceFull $rel))) {
        throw "staging source bundle is incomplete: missing $rel in $SourceFull"
    }
}
foreach ($file in @('run_staging_backend.ps1', 'README.md')) {
    if (-not (Test-Path -LiteralPath (Join-Path $StagingSrc $file))) {
        throw "staging support file is missing: $(Join-Path $StagingSrc $file)"
    }
}

if ($Plan) {
    Write-Host (('STAGING_PLAN out={0} source={1} exe=KlickPOS-Staging.exe ' +
        'trust_profile=staging key_id=stg-2026-11 writes_outside_staging=no') -f $OutFull, $SourceFull)
    exit 0
}

$OfficialExe = Join-Path $SourceFull 'supermarket_pos.exe'
$beforeHash = (Get-FileHash -LiteralPath $OfficialExe -Algorithm SHA256).Hash

# ── assemble the staging copy (the source is only read) ─────────────────────
if (Test-Path -LiteralPath $OutFull) { Remove-Item -LiteralPath $OutFull -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutFull | Out-Null

& robocopy $SourceFull $OutFull /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE): $SourceFull -> $OutFull" }

# Rename the COPY only — the official executable and its name are untouched.
Rename-Item -LiteralPath (Join-Path $OutFull 'supermarket_pos.exe') -NewName 'KlickPOS-Staging.exe'

Copy-Item -LiteralPath (Join-Path $StagingSrc 'run_staging_backend.ps1') -Destination $OutFull -Force
Copy-Item -LiteralPath (Join-Path $StagingSrc 'README.md') -Destination $OutFull -Force

$afterHash = (Get-FileHash -LiteralPath $OfficialExe -Algorithm SHA256).Hash
if ($beforeHash -ne $afterHash) {
    throw 'STAGING_ISOLATION_FAILED: the official release executable changed during the build'
}

$stagingExe = Join-Path $OutFull 'KlickPOS-Staging.exe'
if (-not (Test-Path -LiteralPath $stagingExe)) {
    throw 'STAGING_BUILD_FAILED: KlickPOS-Staging.exe was not produced'
}
if (Test-Path -LiteralPath (Join-Path $OutFull 'supermarket_pos.exe')) {
    throw 'STAGING_BUILD_FAILED: the staging bundle still carries supermarket_pos.exe'
}

$marker = [ordered]@{
    format              = 'klickpos/staging-build'
    version             = 1
    channel             = 'staging'
    trust_profile       = 'staging'
    trusted_key_ids     = @('stg-2026-11')
    staging_registry    = 'app/licensing/verification_keys.staging.json'
    production_registry = 'app/licensing/verification_keys.json (unchanged)'
    source_release      = $SourceFull
    source_exe_sha256   = $beforeHash
    built_utc           = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
$marker | ConvertTo-Json -Depth 4 |
    Set-Content -LiteralPath (Join-Path $OutFull 'STAGING-BUILD.json') -Encoding UTF8

$stagingHash = (Get-FileHash -LiteralPath $stagingExe -Algorithm SHA256).Hash
$files = Get-ChildItem -LiteralPath $OutFull -Recurse -File
$bytes = ($files | Measure-Object -Property Length -Sum).Sum
Write-Host ('STAGING_BUILD_OK out={0} exe=KlickPOS-Staging.exe sha256={1} files={2} total_mb={3:n1}' -f
    $OutFull, $stagingHash.ToLowerInvariant(), $files.Count, ($bytes / 1MB))
exit 0
