#Requires -Version 5.1
<#
  H3: prove that a Flutter Release bundle belongs to the CURRENT sources.

  A bundle is a build artefact: nothing inside it says which sources produced
  it.  A stale bundle shipped next to a new backend is exactly the failure the
  audit found (the Release exe was six days older than the Dart sources that
  were packaged with it).

  Two modes, one implementation of the digest:

    -Mode Record   after `flutter build windows --release`: compute the source
                   digest and the exe hash, write
                   <repo>\new_app\build\flutter_bundle_provenance.json.
    -Mode Verify   before staging / before compiling: re-compute the digest of
                   the CURRENT sources and compare it with the recorded one,
                   plus the exe hash.  Any difference = stale bundle = fail.

  The digest covers every file that changes the compiled bundle:
    new_app\lib\**  new_app\assets\**  pubspec.yaml  pubspec.lock

  Exit codes: 0 ok, 1 stale/incomplete/unverifiable (fail closed), 2 setup error.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass -File flutter_bundle_provenance.ps1 `
        -Mode Verify -RepoRoot C:\repo
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Record', 'Verify')]
    [string]$Mode,

    [string]$RepoRoot = '',

    [string]$ReleaseDir = '',
    [string]$ProvenancePath = ''
)

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) {
    $RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
}
$AppRoot = Join-Path $RepoRoot 'new_app'
if (-not $ReleaseDir) {
    $ReleaseDir = Join-Path $AppRoot 'build\windows\x64\runner\Release'
}
if (-not $ProvenancePath) {
    $ProvenancePath = Join-Path $AppRoot 'build\flutter_bundle_provenance.json'
}

function Fail([string]$Message) {
    Write-Host "BUNDLE_FAILED: $Message" -ForegroundColor Red
    exit 1
}

function Get-FileSha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant()
    } finally { $fs.Close() }
}

# Files whose content decides what the compiled bundle contains.
function Get-SourceFiles {
    $files = New-Object System.Collections.Generic.List[object]
    foreach ($rel in @('lib', 'assets')) {
        $dir = Join-Path $AppRoot $rel
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in (Get-ChildItem -LiteralPath $dir -Recurse -File -Force)) {
            $files.Add($f)
        }
    }
    foreach ($rel in @('pubspec.yaml', 'pubspec.lock')) {
        $f = Join-Path $AppRoot $rel
        if (Test-Path -LiteralPath $f) { $files.Add((Get-Item -LiteralPath $f)) }
    }
    return $files
}

function Get-SourceDigest {
    $files = Get-SourceFiles
    if ($files.Count -eq 0) { Fail "no source files found under $AppRoot" }
    $entries = @()
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($AppRoot.Length + 1).Replace('\', '/')
        $entries += ('{0}`n{1}' -f $rel, (Get-FileSha256 $f.FullName))
    }
    $sorted = ($entries | Sort-Object) -join "`n"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($sorted)
        $digest = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
    return [pscustomobject]@{ Digest = $digest; Count = $files.Count }
}

function Assert-BundleComplete {
    $missing = @()
    foreach ($rel in @(
            'supermarket_pos.exe',
            'flutter_windows.dll',
            'data\flutter_assets\AssetManifest.bin',
            'data\icudtl.dat')) {
        if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir $rel))) { $missing += $rel }
    }
    if ($missing.Count -gt 0) {
        Fail ("release bundle is incomplete, missing: {0} (under {1})" -f
            ($missing -join ', '), $ReleaseDir)
    }
}

$source = Get-SourceDigest

if ($Mode -eq 'Record') {
    Assert-BundleComplete
    $exe = Join-Path $ReleaseDir 'supermarket_pos.exe'
    $releaseFiles = Get-ChildItem -LiteralPath $ReleaseDir -Recurse -File -Force
    $payload = [ordered]@{
        format           = 'klickpos/flutter-bundle-provenance'
        version          = 1
        built_utc        = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        repo_root        = $RepoRoot
        source_digest    = $source.Digest
        source_file_count = $source.Count
        exe              = 'supermarket_pos.exe'
        exe_sha256       = (Get-FileSha256 $exe)
        exe_bytes        = (Get-Item -LiteralPath $exe).Length
        release_file_count = $releaseFiles.Count
        release_bytes    = ($releaseFiles | Measure-Object -Property Length -Sum).Sum
    }
    $targetDir = Split-Path -Parent $ProvenancePath
    if (-not (Test-Path -LiteralPath $targetDir)) {
        New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
    }
    $json = ($payload | ConvertTo-Json -Depth 4)
    [System.IO.File]::WriteAllText($ProvenancePath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ("[bundle] provenance recorded: {0}" -f $ProvenancePath)
    Write-Host ("BUNDLE_RECORDED source_digest={0} sources={1} exe_sha256={2}" -f
        $source.Digest, $source.Count, $payload.exe_sha256)
    exit 0
}

# ---- Verify --------------------------------------------------------------
if (-not (Test-Path -LiteralPath $ProvenancePath)) {
    Fail (("no provenance file at {0}: the bundle cannot be proven to belong " +
        "to these sources. Run build_flutter.ps1 (or build_release.ps1 " +
        "without -SkipFlutter) to rebuild it.") -f $ProvenancePath)
}
try {
    $record = Get-Content -LiteralPath $ProvenancePath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Fail "provenance file is unreadable or not JSON: $ProvenancePath"
}
if (-not $record.source_digest -or -not $record.exe_sha256) {
    Fail "provenance file is incomplete (missing source_digest or exe_sha256): $ProvenancePath"
}
if ($record.format -ne 'klickpos/flutter-bundle-provenance') {
    Fail "provenance file has an unexpected format: $($record.format)"
}

Assert-BundleComplete

$exe = Join-Path $ReleaseDir 'supermarket_pos.exe'
$actualExe = Get-FileSha256 $exe
if ($actualExe -ne $record.exe_sha256) {
    Fail (("supermarket_pos.exe does not match its provenance " +
        "(recorded {0}, on disk {1}); the bundle was replaced or rebuilt " +
        "outside build_flutter.ps1 - rebuild it.") -f $record.exe_sha256, $actualExe)
}

if ($source.Digest -ne $record.source_digest) {
    Fail (("the Release bundle is STALE: the Dart sources changed after it " +
        "was built (bundle digest {0}, sources now {1}). Rebuild with " +
        "build_flutter.ps1; do not package this bundle.") -f
        $record.source_digest, $source.Digest)
}

# NOTE: the exe timestamp is NOT a build marker.  `flutter build windows
# --release` keeps the runner exe byte-identical (and its old mtime) when the
# native stub did not change; only the asset bundle is rewritten.  The hash
# binding above is the real proof, so the timestamp is never compared.
if ($record.built_utc) {
    $builtUtc = [datetime]::Parse($record.built_utc).ToUniversalTime()
    if ($builtUtc -gt (Get-Date).ToUniversalTime().AddMinutes(10)) {
        Fail (("provenance records a build time in the future ({0:u}); the " +
            "file was not written by this build") -f $builtUtc)
    }
}

Write-Host ("BUNDLE_VERIFIED source_digest={0} sources={1} built={2}" -f
    $source.Digest, $source.Count, $record.built_utc)
exit 0
