#Requires -Version 5.1
<#
.SYNOPSIS
Runs an isolated KlickPOS test instance beside the installed one.

.DESCRIPTION
Starts a SECOND local backend (`app.main:app`) whose licensing state lives
in its own directory, waits for it, prints its licensing snapshot, then
launches a copy of the built KlickPOS window against it with
`--server-url` and `--isolated-test-instance`.

Readiness is polled on `GET /api/v1/health/live` — the real liveness route:
`app.main` mounts the whole `api_router` under `/api/v1`, so `/health/live`
itself is a 404. Liveness (200 + `{"status": "alive"}`) is the right probe
here: it only needs the process to serve, while `/api/v1/health/ready`
also requires PostgreSQL and is unrelated to licensing.

The launcher also gives the test backend its own `APP_SECRET_KEY` and
`JWT_SECRET_KEY` (generated once into -DataRoot, so a normal development
start is untouched and the placeholder warning disappears). Those secrets
only affect the isolated process: its session tokens are no longer
interchangeable with the installed backend's, which is exactly the
isolation we want. `backend/.env` is never modified.

Nothing here touches the installed backend's state: LICENSE_STATE_DIR,
SERVER_ID_FILE and LOG_DIR all point inside -DataRoot (default
%LOCALAPPDATA%\KlickPOS\test-instance), and the script refuses a
-DataRoot inside the backend's own data tree. The installed window keeps
its own `LICENSE_STATE_DIR`, its `trial.state`/`license.state`, its
preferences and its credentials.

The isolated window uses the same machine fingerprint (it IS the same
machine), so a Lifetime license issued for its Request Code is bound to
this computer exactly like a normal activation.

.PARAMETER Port
Port of the isolated backend. Default 8001 (the installed backend owns
8000).

.PARAMETER DataRoot
Directory holding the test instance's license state, server id, logs and
app copy. Default %LOCALAPPDATA%\KlickPOS\test-instance.

.PARAMETER AppSource
Folder containing the built KlickPOS app. Default: the repository's
build\windows\x64\runner\Debug, then Release.

.PARAMETER Build
Runs `flutter build windows --debug` before copying the app. The
installed KlickPOS window must be closed first: Windows locks a running
executable.

.PARAMETER Reset
Deletes ONLY -DataRoot (the test instance's state, including its
test-only secrets) before starting, so the test window goes back to a
fresh, unactivated trial.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File new_app\tool\run_isolated_test_instance.ps1

.EXAMPLE
powershell -ExecutionPolicy Bypass -File new_app\tool\run_isolated_test_instance.ps1 -Reset -Build
#>
[CmdletBinding()]
param(
    [int]$Port = 8001,
    [string]$DataRoot = (Join-Path $env:LOCALAPPDATA 'KlickPOS\test-instance'),
    [string]$AppSource = '',
    [switch]$Build,
    [switch]$Reset
)

$ErrorActionPreference = 'Stop'

function Test-TcpPort {
    param([string]$HostName, [int]$PortNumber)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect($HostName, $PortNumber, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(500)) { return $false }
        $client.EndConnect($async)
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function New-TestSecret {
    # 64 URL-safe characters, the same shape `app.core.secrets` generates.
    $bytes = New-Object byte[] 48
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [System.Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

$appRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$backendRoot = Join-Path $appRoot 'backend'
$python = Join-Path $backendRoot '.venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { $python = 'python' }

# The installed instance's own data tree must never become the test state.
$dataRootFull = [System.IO.Path]::GetFullPath($DataRoot)
$backendData = [System.IO.Path]::GetFullPath((Join-Path $backendRoot 'data'))
if ($dataRootFull.TrimEnd('\').StartsWith(
        $backendData.TrimEnd('\') + '\', 'OrdinalIgnoreCase')) {
    throw "-DataRoot must not live inside '$backendData': that is the installed instance's data tree. Pass e.g. -DataRoot `$env:LOCALAPPDATA\KlickPOS\test-instance."
}

$licenseDir = Join-Path $dataRootFull 'license'
$serverDataDir = Join-Path $dataRootFull 'data'
$logDir = Join-Path $dataRootFull 'logs'
$configDir = Join-Path $dataRootFull 'config'
$appDir = Join-Path $dataRootFull 'app'

if ($Reset -and (Test-Path -LiteralPath $dataRootFull)) {
    Write-Host "Resetting ONLY the test instance data: $dataRootFull"
    Remove-Item -LiteralPath $dataRootFull -Recurse -Force
}

foreach ($directory in @($licenseDir, $serverDataDir, $logDir, $configDir, $appDir)) {
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
}

if (Test-TcpPort -HostName '127.0.0.1' -PortNumber $Port) {
    throw "127.0.0.1:$Port is already in use - stop that process or pass -Port <free port>. The installed backend normally owns 8000."
}

if ($Build) {
    Write-Host 'Building the Windows app (close the installed KlickPOS window first) ...'
    Push-Location $appRoot
    try {
        & flutter build windows --debug
        if ($LASTEXITCODE -ne 0) {
            throw 'flutter build windows --debug failed. Close the installed KlickPOS window (Windows locks a running executable) and run again.'
        }
    } finally {
        Pop-Location
    }
}

if ([string]::IsNullOrWhiteSpace($AppSource)) {
    foreach ($candidate in @(
            (Join-Path $appRoot 'build\windows\x64\runner\Debug'),
            (Join-Path $appRoot 'build\windows\x64\runner\Release'))) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'supermarket_pos.exe')) {
            $AppSource = $candidate
            break
        }
    }
}
if ([string]::IsNullOrWhiteSpace($AppSource)) {
    throw 'No built app found. Run: cd new_app; flutter build windows --debug'
}

$appSourceFull = [System.IO.Path]::GetFullPath($AppSource)
$sourceExe = Join-Path $appSourceFull 'supermarket_pos.exe'
if (-not (Test-Path -LiteralPath $sourceExe)) {
    throw "No supermarket_pos.exe in $appSourceFull"
}

# Test-only secrets for THIS process. Persisted under -DataRoot so the
# isolated window keeps its session across restarts; the installed
# instance and backend\.env are never touched.
$secretFile = Join-Path $configDir 'test-instance.secrets.env'
if (-not (Test-Path -LiteralPath $secretFile)) {
    $lines = @(
        ('APP_SECRET_KEY=' + (New-TestSecret))
        ('JWT_SECRET_KEY=' + (New-TestSecret))
    )
    Set-Content -LiteralPath $secretFile -Value $lines -Encoding ASCII
    Write-Host "Generated test-only secrets (never the installed instance's): $secretFile"
}
foreach ($line in Get-Content -LiteralPath $secretFile) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.+)$') {
        $name = $Matches[1]
        $value = $Matches[2].Trim()
        $existing = [Environment]::GetEnvironmentVariable($name, 'Process')
        $placeholder = $existing -in @('change-me-in-production', 'jwt-change-me-in-production')
        if ([string]::IsNullOrEmpty($existing) -or $placeholder) {
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        } else {
            Write-Host "Keeping the caller-provided $name for the isolated backend."
        }
    }
}

Write-Host "Copying the built app to the isolated folder: $appDir"
Copy-Item -Path (Join-Path $appSourceFull '*') -Destination $appDir -Recurse -Force
# A descriptor copied from the build is removed: for this window the
# runtime --server-url is the authority.
Remove-Item -LiteralPath (Join-Path $appDir 'supermarket_endpoint.json') -ErrorAction SilentlyContinue

$env:PORT = "$Port"
$env:HOST = '127.0.0.1'
$env:LICENSE_STATE_DIR = $licenseDir
$env:SERVER_ID_FILE = (Join-Path $serverDataDir 'server_id')
$env:LOG_DIR = $logDir
$env:DISCOVERY_ENABLED = 'false'
$env:PYTHONUNBUFFERED = '1'

$liveUrl = "http://127.0.0.1:$Port/api/v1/health/live"
$backendOut = Join-Path $logDir 'backend.stdout.log'
$backendErr = Join-Path $logDir 'backend.stderr.log'

Write-Host "Starting the isolated backend on http://127.0.0.1:$Port"
Write-Host "  license state : $licenseDir"
Write-Host "  server id     : $env:SERVER_ID_FILE"
Write-Host "  backend log   : $backendOut"
$backend = Start-Process -FilePath $python `
    -ArgumentList @('-m', 'uvicorn', 'app.main:app', '--host', '127.0.0.1', '--port', "$Port") `
    -WorkingDirectory $backendRoot -PassThru -NoNewWindow `
    -RedirectStandardOutput $backendOut -RedirectStandardError $backendErr

function Show-BackendLog {
    foreach ($file in @($backendErr, $backendOut)) {
        if (Test-Path -LiteralPath $file) {
            Get-Content -LiteralPath $file -Tail 25 | ForEach-Object { Write-Host "  $_" }
        }
    }
}

try {
    Write-Host "Waiting for $liveUrl ..."
    $deadline = (Get-Date).AddSeconds(90)
    $ready = $false
    $lastProbeError = 'the backend never answered'
    while ((Get-Date) -lt $deadline) {
        if ($backend.HasExited) {
            Write-Host "The isolated backend exited with code $($backend.ExitCode)."
            Show-BackendLog
            throw "The isolated backend failed to start (log: $backendOut)."
        }
        try {
            $live = Invoke-RestMethod -Uri $liveUrl -TimeoutSec 3
            if ($live.status -eq 'alive') {
                $ready = $true
                break
            }
            $lastProbeError = "unexpected liveness body: $($live | ConvertTo-Json -Compress)"
        } catch {
            $lastProbeError = $_.Exception.Message
        }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) {
        Write-Host "The isolated backend did not become live within 90 s."
        Write-Host "Last probe error on $liveUrl : $lastProbeError"
        Show-BackendLog
        throw "The isolated backend did not answer $liveUrl with status 'alive' within 90 s (log: $backendOut)."
    }

    $status = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/v1/license/status" -TimeoutSec 5
    Write-Host ("Licensing snapshot: mode={0} status={1} license_id={2}" -f $status.mode, $status.status, $status.license_id)
    if ($status.mode -eq 'lifetime') {
        Write-Warning 'This isolated backend already holds a Lifetime license in its own state dir; pass -Reset to start it unactivated.'
    } else {
        Write-Host 'The isolated instance is UNACTIVATED - open its licensing screen and generate the Request Code.'
    }

    Write-Host 'Launching the isolated KlickPOS window ...'
    $appProcess = Start-Process -FilePath (Join-Path $appDir 'supermarket_pos.exe') `
        -ArgumentList @("--server-url=http://127.0.0.1:$Port", '--isolated-test-instance') `
        -WorkingDirectory $appDir -PassThru
    Write-Host "Close the KlickPOS test window to stop the isolated backend (PID $($backend.Id))."
    if (-not $appProcess.HasExited) {
        Wait-Process -Id $appProcess.Id
    }
} finally {
    if ($backend -and -not $backend.HasExited) {
        Stop-Process -Id $backend.Id -Force
        Write-Host 'The isolated backend was stopped.'
    }
}
