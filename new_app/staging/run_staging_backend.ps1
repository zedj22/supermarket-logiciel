#Requires -Version 5.1
<#
  Starts the ISOLATED KlickPOS staging backend used to test lifetime activation.

  Isolation rules (all fail-closed):

  * the database comes ONLY from the dedicated process variable
    KLICKPOS_STAGING_DATABASE_URL — never from new_app\backend\.env and never
    from an inherited DATABASE_URL;
  * the staging URL must be a PostgreSQL URL naming a real database and must
    NOT name the live working database `supermarket_pro`;
  * DATA_DIR is a dedicated staging root under
    %LOCALAPPDATA%\KlickPOS\Staging (never the repository, never Program
    Files) and it is set BEFORE Uvicorn starts, so the backend's dotenv file
    (<DATA_DIR>\config\.env) is a fresh location: the repository .env is not
    read at all;
  * licensing uses the staging trust profile
    (app\licensing\verification_keys.staging.json, key id stg-2026-11) with
    LICENSE_VERIFICATION_KEYS_FILE and LICENSE_STATE_DIR cleared from the
    environment so they resolve from DATA_DIR;
  * HTTP binds 127.0.0.1:8010 only, UDP discovery is off, LAN mode is off.

  This script never installs, migrates, creates a database or writes a file.
  A fresh staging DATA_DIR is created by the backend itself at startup
  (ensure_data_dirs), outside the repository.

  Usage:
    $env:KLICKPOS_STAGING_DATABASE_URL = 'postgresql://.../supermarket_pro_staging'
    powershell -NoProfile -ExecutionPolicy Bypass -File run_staging_backend.ps1

  Validate only (prints the plan, starts nothing, writes nothing):
    powershell ... -File run_staging_backend.ps1 -Check
#>
[CmdletBinding()]
param(
    [string]$BackendDir = '',
    [string]$DataDir = '',
    [switch]$Check
)

$ErrorActionPreference = 'Stop'

function Write-Refusal([string]$Code, [string]$Hint) {
    Write-Host "STAGING_REFUSED code=$Code"
    Write-Host "STAGING_HINT $Hint"
    exit 2
}

# ── locate the backend tree ────────────────────────────────────────────────
function Resolve-BackendDir([string]$Candidate) {
    if ($Candidate -and (Test-Path -LiteralPath (Join-Path $Candidate 'app\main.py'))) {
        return [System.IO.Path]::GetFullPath($Candidate)
    }
    return ''
}

if (-not $BackendDir) {
    # Used from new_app\staging (repo) and from new_app\dist\KlickPOS-Staging.
    $here = Split-Path -Parent $MyInvocation.MyCommand.Path
    foreach ($candidate in @(
            (Join-Path $here '..\backend'),
            (Join-Path $here '..\..\backend'))) {
        $resolved = Resolve-BackendDir $candidate
        if ($resolved) { $BackendDir = $resolved; break }
    }
}
else {
    $BackendDir = Resolve-BackendDir $BackendDir
}
if (-not $BackendDir) {
    Write-Refusal 'backend_not_found' 'pass -BackendDir <repo>\new_app\backend'
}

# ── dedicated staging database URL (never from .env) ───────────────────────
$stagingUrl = ''
if ($env:KLICKPOS_STAGING_DATABASE_URL) {
    $stagingUrl = $env:KLICKPOS_STAGING_DATABASE_URL.Trim()
}
if (-not $stagingUrl) {
    Write-Refusal 'missing_staging_database_url' (
        'set KLICKPOS_STAGING_DATABASE_URL to a DEDICATED staging PostgreSQL ' +
        'URL (for example the supermarket_pro_staging database); the launcher ' +
        'never falls back to backend\.env or DATABASE_URL')
}
if ($env:DATABASE_URL -and $env:DATABASE_URL.Trim() -eq $stagingUrl) {
    Write-Refusal 'reuses_existing_database_url' (
        'the staging URL must not be the existing DATABASE_URL')
}
if ($stagingUrl -notmatch '^(?i)postgres(ql)?(\+psycopg2)?://\S+$') {
    Write-Refusal 'invalid_staging_database_url' (
        'expected postgresql://<user>:<password>@<host>:<port>/<database>')
}

# Parse only what is safe to report: host and database name.  Credentials are
# never printed, logged or echoed.
$authorityAndPath = $stagingUrl.Substring($stagingUrl.IndexOf('://') + 3)
$slash = $authorityAndPath.IndexOf('/')
if ($slash -lt 1) {
    Write-Refusal 'invalid_staging_database_url' (
        'the URL must name a target database')
}
$authority = $authorityAndPath.Substring(0, $slash)
$databaseSegment = $authorityAndPath.Substring($slash + 1)
$databaseSegment = ($databaseSegment -split '[?#]', 2)[0].Trim('/')
$databaseName = ''
try {
    $databaseName = [System.Uri]::UnescapeDataString($databaseSegment)
}
catch {
    Write-Refusal 'invalid_staging_database_url' (
        'the database name cannot be decoded')
}
$hostPort = ($authority -split '@')[-1]
if (-not $hostPort) {
    Write-Refusal 'invalid_staging_database_url' 'the URL must name a host'
}
if (-not $databaseName) {
    Write-Refusal 'invalid_staging_database_url' 'the URL must name a target database'
}
if ($databaseName.Trim().ToLowerInvariant() -eq 'supermarket_pro') {
    Write-Refusal 'production_database_refused' (
        'the live working database supermarket_pro is not allowed; create and ' +
        'use a dedicated supermarket_pro_staging database')
}

# ── dedicated staging DATA_DIR ────────────────────────────────────────────
if (-not $DataDir) {
    if (-not $env:LOCALAPPDATA) {
        Write-Refusal 'localappdata_missing' (
            'LOCALAPPDATA is not set; pass -DataDir <absolute staging path>')
    }
    $DataDir = Join-Path $env:LOCALAPPDATA 'KlickPOS\Staging'
}
try {
    $dataFull = [System.IO.Path]::GetFullPath($DataDir).TrimEnd('\')
}
catch {
    Write-Refusal 'invalid_data_dir' '-DataDir must be an absolute path'
}
if (-not $dataFull) {
    Write-Refusal 'invalid_data_dir' '-DataDir must be an absolute path'
}
if (Test-Path -LiteralPath $dataFull -PathType Leaf) {
    Write-Refusal 'invalid_data_dir' '-DataDir points at an existing file'
}

$repoRoot = [System.IO.Path]::GetFullPath(
    (Split-Path -Parent (Split-Path -Parent $BackendDir))).TrimEnd('\')
if ($dataFull.Equals($repoRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
    $dataFull.StartsWith($repoRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Refusal 'data_dir_inside_repository' (
        'the staging data directory must live outside the repository')
}

$programRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432) |
    Where-Object { $_ }
foreach ($programRoot in $programRoots) {
    $programFull = [System.IO.Path]::GetFullPath($programRoot).TrimEnd('\')
    if ($dataFull.StartsWith($programFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Refusal 'data_dir_inside_program_files' (
            'the staging data directory must live outside Program Files')
    }
}

# ── fixed isolated runtime settings ───────────────────────────────────────
$BindHost = '127.0.0.1'
$HttpPort = 8010

# The child process inherits these; process env outranks any dotenv file.
$env:DATABASE_URL = $stagingUrl
$env:DATA_DIR = $dataFull
$env:APP_ENV = 'development'
$env:LICENSE_TRUST_PROFILE = 'staging'
$env:HOST = $BindHost
$env:PORT = "$HttpPort"
$env:DISCOVERY_ENABLED = '0'
# Defence in depth: even a stale configuration cannot choose UDP 8000.
$env:DISCOVERY_PORT = '0'
$env:LAN_MODE = '0'
# Cleared so they resolve from DATA_DIR and the staging profile, never from a
# production path or an explicit production key file.
Remove-Item Env:LICENSE_VERIFICATION_KEYS_FILE -ErrorAction SilentlyContinue
Remove-Item Env:LICENSE_STATE_DIR -ErrorAction SilentlyContinue

$plan = ('STAGING_PLAN ok=1 database={0} data_dir={1} http={2}:{3} ' +
    'trust_profile=staging discovery_enabled={4} lan_mode={5} ' +
    'udp_discovery_port={6} migrations=no') -f `
    $databaseName, $dataFull, $BindHost, $HttpPort, `
    $env:DISCOVERY_ENABLED, $env:LAN_MODE, $env:DISCOVERY_PORT

if ($Check) {
    Write-Host $plan
    exit 0
}

$python = Join-Path $BackendDir '.venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { $python = 'python' }

Write-Host $plan
Push-Location $BackendDir
try {
    # No --reload, no migration step, no installer: a plain Uvicorn start.
    & $python -m uvicorn app.main:app --host $BindHost --port $HttpPort
}
finally {
    Pop-Location
}
