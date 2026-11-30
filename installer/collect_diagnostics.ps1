<#
.SYNOPSIS
  Klick POS — read-only startup diagnostics (support script, shipped in the app folder).

.DESCRIPTION
  Prints everything a support call needs to explain "the app says it cannot
  connect" *without changing anything*:

    * the two Windows services that matter (frontend API + PostgreSQL) —
      existence, state and start type, read from CIM as numeric/enumerated
      properties, never from localized `sc` text;
    * the API's /health/live and /health/ready answers on the port the
      launcher actually published (supermarket_endpoint.json);
    * the last 40 lines of backend.log, the wrapper .out/.err logs and the
      WinSW wrapper log;
    * the boot instant (LastBootUpTime) and the Service Control Manager
      events 7000, 7009, 7023, 7031 and 7036 for the API service.

  It reads only. It creates no file, starts/stops nothing, changes no ACL,
  and never prints a secret: the endpoint JSON holds a URL and a port, and
  the log tails are the application's own lines.

  Locale rule (French Windows in the field): service state and start type are
  reported as the CIM enum names, and a service is identified by name / SID
  / numeric event id — never by a translated state word.

.PARAMETER ServiceName
  Windows service name of the backend (default SupermarketProBackend).

.PARAMETER SinceHours
  How far back to look for SCM events (default 72).

.PARAMETER OutFile
  Optional path to also write the report to (UTF-8). Omit for console only.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Collect-KlickPosDiagnostics.ps1

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Collect-KlickPosDiagnostics.ps1 `
      -OutFile "$env:USERPROFILE\Desktop\klickpos-diagnostics.txt"
#>
[CmdletBinding()]
param(
    [string]$ServiceName = 'SupermarketProBackend',
    [int]$SinceHours = 72,
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Continue'
$script:lines = New-Object System.Collections.Generic.List[string]

function Write-Line {
    param([string]$Text = '')
    $script:lines.Add($Text)
    Write-Host $Text
}

function Write-Section {
    param([string]$Title)
    Write-Line ''
    Write-Line ('=' * 72)
    Write-Line $Title
    Write-Line ('=' * 72)
}

function Get-ServiceReport {
    param([string]$Name)

    # Win32_Service: Name, State (Stopped/Running/...), StartMode
    # (Auto/Manual/Disabled) and StartName are enum/invariant strings, and the
    # ExitCode is numeric — nothing here is translated by the OS language.
    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" `
        -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Line ("  {0,-34} : NOT INSTALLED (no Win32_Service row)" -f $Name)
        return $null
    }
    Write-Line ("  {0,-34} : State={1}  StartMode={2}  StartName={3}" -f `
            $Name, $svc.State, $svc.StartMode, $svc.StartName)
    Write-Line ("  {0,-34}   ProcessId={1}  ExitCode={2}  PathName={3}" -f `
            '', $svc.ProcessId, $svc.ExitCode, $svc.PathName)

    # Delayed auto-start is the SCM flag behind "the service starts ~4 minutes
    # after boot"; sc.exe reports it as part of START_TYPE (2 AUTO_START
    # (DELAYED)) and cannot be read from Win32_Service, so query the SCM.
    $scOut = & sc.exe qc $Name 2>&1
    $delayed = ($scOut -join ' ') -match '\(DELAYED\)'
    Write-Line ("  {0,-34}   DelayedAutoStart={1}" -f '', $delayed)
    return $svc
}

function Get-EndpointBaseUrl {
    # The launcher publishes {'base_url','host','port'} next to the config; the
    # fallback is the documented default, never a guess from a port scan.
    $candidates = @(
        (Join-Path $env:ProgramData 'SupermarketPro\config\supermarket_endpoint.json'),
        (Join-Path $PSScriptRoot 'app\supermarket_endpoint.json'),
        (Join-Path $PSScriptRoot 'supermarket_endpoint.json')
    )
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            try {
                $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 |
                    ConvertFrom-Json
                if ($data.base_url) {
                    Write-Line ("  endpoint file                      : {0}" -f $path)
                    Write-Line ("  published base_url                 : {0}" -f $data.base_url)
                    return [string]$data.base_url
                }
            }
            catch {
                Write-Line ("  endpoint file unreadable           : {0} ({1})" -f `
                        $path, $_.Exception.GetType().Name)
            }
        }
    }
    Write-Line '  endpoint file                      : none found (default http://127.0.0.1:8000)'
    return 'http://127.0.0.1:8000'
}

function Get-HealthReport {
    param([string]$BaseUrl)

    foreach ($probe in @(
            @{ Path = '/api/v1/health/live'; Name = 'live (process up)' },
            @{ Path = '/api/v1/health/ready'; Name = 'ready (database reachable)' },
            @{ Path = '/api/v1/health'; Name = 'full (version + database)' })) {
        $url = $BaseUrl.TrimEnd('/') + $probe.Path
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 10
            $sw.Stop()
            Write-Line ("  {0,-34} : HTTP {1} in {2} ms" -f `
                    $probe.Name, $response.StatusCode, $sw.ElapsedMilliseconds)
            if ($response.Content) {
                Write-Line ("  {0,-34}   {1}" -f '', ($response.Content -replace '\s+', ' ').Trim())
            }
        }
        catch {
            $sw.Stop()
            $status = ''
            if ($_.Exception.Response) {
                # 503 from /health/ready is a real, useful answer: the API is
                # up but cannot reach PostgreSQL.
                $status = 'HTTP ' + [int]$_.Exception.Response.StatusCode
            }
            else {
                $status = $_.Exception.GetType().Name
            }
            Write-Line ("  {0,-34} : FAILED {1} after {2} ms" -f `
                    $probe.Name, $status, $sw.ElapsedMilliseconds)
        }
    }
}

function Write-LogTail {
    param([string]$Path, [string]$Label, [int]$Lines = 40)

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Line ("  {0,-20} : missing ({1})" -f $Label, $Path)
        return
    }
    $info = Get-Item -LiteralPath $Path
    Write-Line ("  {0,-20} : {1}  ({2:n0} bytes, last write {3:yyyy-MM-dd HH:mm:ss})" -f `
            $Label, $Path, $info.Length, $info.LastWriteTime)
    try {
        Get-Content -LiteralPath $Path -Tail $Lines -Encoding UTF8 |
            ForEach-Object { Write-Line ('    | ' + $_) }
    }
    catch {
        Write-Line ("    | unreadable: {0}" -f $_.Exception.GetType().Name)
    }
}

Write-Line 'Klick POS — startup diagnostics (read-only)'
Write-Line ("Generated : {0:yyyy-MM-dd HH:mm:ss} (local)" -f (Get-Date))
Write-Line ("Host      : {0}    User: {1}" -f $env:COMPUTERNAME, [Environment]::UserName)
Write-Line ("Script    : {0}" -f $PSCommandPath)

Write-Section '1. Boot'
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    Write-Line ("  LastBootUpTime                     : {0:yyyy-MM-dd HH:mm:ss}" -f `
            $os.LastBootUpTime)
    Write-Line ("  Uptime                             : {0}" -f `
            ((Get-Date) - $os.LastBootUpTime).ToString())
}
catch {
    Write-Line ("  boot time unavailable: {0}" -f $_.Exception.GetType().Name)
}
Write-Line ("  Now                                : {0:yyyy-MM-dd HH:mm:ss}" -f (Get-Date))

Write-Section '2. Services (CIM enum + SCM delayed flag)'
$backend = Get-ServiceReport -Name $ServiceName

# PostgreSQL: the service this product installs, plus any other service whose
# ImagePath is postgres.exe (a reused / customer-owned server).  Matched on the
# executable name, not on a localized display name.
$pgServices = @()
try {
    $pgServices = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop |
        Where-Object { $_.PathName -and ($_.PathName -match 'postgres\.exe') }
}
catch {
    Write-Line ("  PostgreSQL enumeration failed: {0}" -f $_.Exception.GetType().Name)
}
foreach ($pg in $pgServices) {
    Write-Line ("  {0,-34} : State={1}  StartMode={2}  StartName={3}  ProcessId={4}" -f `
            $pg.Name, $pg.State, $pg.StartMode, $pg.StartName, $pg.ProcessId)
}
if (-not $pgServices) {
    Write-Line '  no service with postgres.exe in its ImagePath (portable/standalone server?)'
}

Write-Section '3. Service dependencies and account'
if ($backend) {
    $scDepend = (& sc.exe qc $ServiceName 2>&1) -join ' '
    $dependLine = ($scDepend -split '\s{2,}' |
        Where-Object { $_ -match 'DEPENDENCIES|SERVICE_START_NAME' }) -join ' ; '
    Write-Line ("  sc qc (numeric fields only)        : {0}" -f $dependLine)
}

Write-Section '4. API health'
$baseUrl = Get-EndpointBaseUrl
Get-HealthReport -BaseUrl $baseUrl

Write-Section '5. Logs (last 40 lines each)'
$logDir = Join-Path $env:ProgramData 'SupermarketPro\logs'
Write-LogTail -Path (Join-Path $logDir 'backend.log') -Label 'backend.log'
Write-LogTail -Path (Join-Path $logDir "$ServiceName.err.log") -Label '.err.log'
Write-LogTail -Path (Join-Path $logDir "$ServiceName.out.log") -Label '.out.log'
Write-LogTail -Path (Join-Path $logDir "$ServiceName.wrapper.log") -Label '.wrapper.log'

Write-Section ("6. Service Control Manager events (last {0} h)" -f $SinceHours)
try {
    $start = (Get-Date).AddHours(-$SinceHours)
    $events = Get-WinEvent -FilterHashtable @{
        LogName   = 'System'
        Id        = 7000, 7009, 7023, 7031, 7036
        StartTime = $start
    } -ErrorAction Stop
    # 7000 start failed, 7009 timeout, 7023 terminated with error, 7031
    # unexpected termination, 7036 state change.  The message text is localized
    # so only the id, time and provider are printed; `sc qc` above carries the
    # configuration that explains them.
    $events | Where-Object {
        $_.Message -match [regex]::Escape($ServiceName) -or $_.Properties.Count -eq 0
    } | Sort-Object TimeCreated -Descending | Select-Object -First 40 |
        ForEach-Object {
            Write-Line ("  {0:yyyy-MM-dd HH:mm:ss}  id={1}  {2}" -f `
                    $_.TimeCreated, $_.Id, $_.ProviderName)
        }
}
catch {
    if ($_.Exception.GetType().Name -eq 'NoMatchingEventsFoundException' -or
        ($_.Exception.Message -match 'No events')) {
        Write-Line '  no SCM events in the window'
    }
    else {
        Write-Line ("  System log not readable without elevation ({0}); run as administrator for this section" -f `
                $_.Exception.GetType().Name)
    }
}

Write-Section 'Done'
Write-Line 'Nothing was changed: this script only reads services, HTTP probes and logs.'

if ($OutFile) {
    try {
        $script:lines -join [Environment]::NewLine |
            Set-Content -LiteralPath $OutFile -Encoding UTF8
        Write-Host ""
        Write-Host "Report written to $OutFile"
    }
    catch {
        Write-Host ("Could not write {0}: {1}" -f $OutFile, $_.Exception.Message)
        exit 1
    }
}

exit 0
