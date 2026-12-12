#Requires -Version 5.1
<#
  Phase 2.1 - S8: health-check failure AFTER a successful migration, through the
  REHEARSAL service path (unique service name, isolated binary, data and port).

  Needs administrator rights: it creates and later removes the service
  SupermarketProBackendRehearsal.  The real Klick POS service is only READ:
  its binary path and start type are compared before and after.

  Evidence: D:\R5Isolation\build\phase21_s8_evidence.log
  Exit: 0 all checks passed, 1 a check failed, 2 precondition.
#>
[CmdletBinding()]
param(
    [string]$IsolationRoot = 'D:\R5Isolation',
    [switch]$CleanupService
)
$ErrorActionPreference = 'Stop'

$setupExe  = Join-Path $IsolationRoot 'build\KlickPOS-Setup-REHEARSAL.exe'
$appRoot   = Join-Path $IsolationRoot 'app'
$dataRoot  = Join-Path $IsolationRoot 'data'
$pgBin     = Join-Path $IsolationRoot 'pg\pgsql\bin'
$pwFile    = Join-Path $IsolationRoot 'pg\superuser_password.txt'
$buildDir  = Join-Path $IsolationRoot 'build'
$evidence  = Join-Path $buildDir 'phase21_s8_evidence.log'
$svcName   = 'SupermarketProBackendRehearsal'
$realName  = 'SupermarketProBackend'
$previous  = Join-Path $appRoot 'previous'
$marker    = Join-Path $appRoot 'app\PHASE21_NEW_PAYLOAD_MARKER.txt'
$dbName    = 'supermarket_pro'
$headRevision = 'f3c9a1d7e5b2'

$script:Failed = $false
$script:Lines = New-Object System.Collections.Generic.List[string]

function Write-Ev([string]$Line) {
    $entry = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Line
    $script:Lines.Add($entry)
    Write-Host $entry
}
function Save-Ev {
    [IO.File]::WriteAllLines($evidence, $script:Lines, (New-Object System.Text.UTF8Encoding($false)))
}
function Assert-Ev([bool]$Cond, [string]$Msg) {
    if ($Cond) { Write-Ev ('  PASS  ' + $Msg) }
    else { Write-Ev ('  FAIL  ' + $Msg); $script:Failed = $true }
}
function Invoke-Step([string]$Name, [scriptblock]$Body) {
    Write-Ev ('==== ' + $Name + ' ====')
    try { & $Body } catch { Write-Ev ('  ERROR ' + $_.Exception.Message); $script:Failed = $true }
    Save-Ev
}
function Get-FileSha([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

$script:Pw = [IO.File]::ReadAllText($pwFile).Trim()
function Invoke-Psql([string]$Query) {
    $env:PGPASSWORD = $script:Pw
    try {
        $out = & (Join-Path $pgBin 'psql.exe') -h 127.0.0.1 -p 15432 -U postgres -w -tA -d $dbName -c $Query 2>&1 | Out-String
    } finally {
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
    return $out.Trim()
}
function Get-Revision { Invoke-Psql 'select version_num from alembic_version' }

function Get-ScQc([string]$Name) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $text = (& sc.exe qc $Name 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $prev }
    return $text
}
function Get-ScBinary([string]$Name) {
    $qc = Get-ScQc $Name
    if ($qc -match '(?m)^\s*BINARY_PATH_NAME\s*:\s*(.+?)\s*$') {
        return ($Matches[1].Trim().Trim('"'))
    }
    return ''
}
function Get-ScStart([string]$Name) {
    $qc = Get-ScQc $Name
    if ($qc -match '(?m)^\s*START_TYPE\s*:\s*(.+?)\s*$') { return $Matches[1].Trim() }
    return ''
}
function Test-ServiceExists([string]$Name) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & sc.exe query $Name *> $null; return ($LASTEXITCODE -eq 0) }
    finally { $ErrorActionPreference = $prev }
}
function Invoke-Setup([string]$Label, [int]$TimeoutMin = 20) {
    $innoLog = Join-Path $buildDir ($Label + '_inno.log')
    Remove-Item -LiteralPath $innoLog -Force -ErrorAction SilentlyContinue
    Write-Ev ('  RUN  ' + $Label + ' (silent)')
    Start-Process -FilePath $setupExe -ArgumentList @(
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/LOG=' + $innoLog)
    ) -PassThru -WindowStyle Hidden | Out-Null
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    $closed = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-Path -LiteralPath $innoLog) {
            try { if ([IO.File]::ReadAllText($innoLog) -match 'Log closed') { $closed = $true; break } }
            catch { }
        }
    }
    $text = ''
    if (Test-Path -LiteralPath $innoLog) {
        try { $text = [IO.File]::ReadAllText($innoLog) } catch { }
    }
    $ok = $closed -and ($text -match 'Installation process succeeded') -and
        ($text -notmatch 'Runtime error')
    if ($ok) { $code = 0 } else { $code = 1 }
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code)
    if ($text -match '(Runtime error[^\r\n]*)') { Write-Ev ('    | ' + $Matches[1].Trim()) }
    if ($text -match '(?s)Runtime error[^\r\n]*\r?\n\r?\n(.{0,300})') {
        Write-Ev ('    | ' + (($Matches[1] -split "`r?`n")[0]).Trim())
    }
    return $code
}

# ── preconditions ─────────────────────────────────────────────────────────
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
Assert-Ev $isAdmin 'running elevated (a service is created and removed)'
if (-not $isAdmin) { Save-Ev; exit 2 }

$installed = Test-Path -LiteralPath (Join-Path $appRoot 'install.txt')
Assert-Ev (Test-Path -LiteralPath $setupExe) 'REHEARSAL installer present'
Assert-Ev $installed 'rehearsal application installed'
if (-not (Test-Path -LiteralPath $setupExe) -or -not $installed) { Save-Ev; exit 2 }

$realBinary = Get-ScBinary $realName
$realStart = Get-ScStart $realName
Write-Ev ('real service: binary="' + $realBinary + '" start="' + $realStart + '"')
Assert-Ev ($realBinary -ne '') 'the real service exists and was read'

if ($CleanupService) {
    if (Test-ServiceExists $svcName) {
        $null = & sc.exe stop $svcName 2>&1
        Start-Sleep -Seconds 2
        $null = & sc.exe delete $svcName 2>&1
        Write-Ev 'rehearsal service removed (-CleanupService)'
    }
    Save-Ev
    exit 0
}
Assert-Ev (-not (Test-ServiceExists $svcName)) 'no rehearsal service exists before the test'
if (Test-ServiceExists $svcName) {
    Write-Ev 'ERROR: remove it first with -CleanupService'
    Save-Ev
    exit 2
}

Write-Ev ('setup sha256=' + (Get-FileSha $setupExe))
$stagedExe = Join-Path $IsolationRoot 'stage\REHEARSAL\app\supermarket_pos.exe'
$newPayloadSha = Get-FileSha $stagedExe

# ── S8: migration succeeds, health gate fails ─────────────────────────────
Invoke-Step 'S8-health-failure' {
    Assert-Ev ((Get-Revision) -eq $headRevision) 'database is at the head before the test'
    [IO.File]::WriteAllText($marker, 'old payload marker')
    Assert-Ev (Test-Path -LiteralPath $marker) 'the marker is in the payload that is live now'

    $env:KLICKPOS_REHEARSAL_HEALTHFAIL = '1'
    try { $code = Invoke-Setup 'S8-setup' }
    finally { Remove-Item Env:KLICKPOS_REHEARSAL_HEALTHFAIL -ErrorAction SilentlyContinue }

    Assert-Ev ($code -ne 0) 'the installer exits with a failure code'

    $steps = Join-Path $dataRoot 'logs\install_steps.log'
    $logText = [IO.File]::ReadAllText($steps)
    Assert-Ev ($logText -match 'health self-check FAILED \(rehearsal\)') 'the health failure is logged'
    Assert-Ev ($logText -match 'migration succeeded') 'the migration had already succeeded'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'database still at f3c9a1d7e5b2'
    Assert-Ev (-not (Test-Path -LiteralPath $marker)) 'the NEW payload is in place (marker gone)'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $previous 'app')) 'previous app payload is kept'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $previous 'backend')) 'previous backend payload is kept'

    $svcExists = Test-ServiceExists $svcName
    Assert-Ev $svcExists 'the rehearsal service was registered'
    if ($svcExists) {
        $start = Get-ScStart $svcName
        Assert-Ev ($start -match 'DEMAND') ('the failed service cannot auto-start: ' + $start)
        Assert-Ev ((Get-ScBinary $svcName) -eq (Join-Path $appRoot 'SupermarketProBackend.exe')) 'the service runs the isolated binary'
        $state = ''
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $q = (& sc.exe query $svcName 2>&1 | Out-String)
            if ($q -match 'RUNNING') { $state = 'RUNNING' }
        } finally { $ErrorActionPreference = $prev }
        Assert-Ev ($state -ne 'RUNNING') 'the failed service is stopped'
    }
    Assert-Ev ((Get-ScBinary $realName) -eq $realBinary) 'real service binary unchanged'
    Assert-Ev ((Get-ScStart $realName) -eq $realStart) 'real service start type unchanged'
}

# ── repair: a second run must complete ────────────────────────────────────
Invoke-Step 'S8-repair' {
    $code = Invoke-Setup 'S8-repair-setup'
    Assert-Ev ($code -eq 0) 'the repair run exits 0'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'database still at f3c9a1d7e5b2'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'previous payload consumed by the successful run'
    Assert-Ev (-not (Test-Path -LiteralPath $marker)) 'new payload active'
    Assert-Ev ((Get-FileSha (Join-Path $appRoot 'app\supermarket_pos.exe')) -eq $newPayloadSha) 'live payload equals the staged REHEARSAL payload'
    if (Test-ServiceExists $svcName) {
        $start = Get-ScStart $svcName
        Assert-Ev ($start -match 'AUTO') ('the service is automatic after recovery: ' + $start)
    }
    Assert-Ev ((Get-ScBinary $realName) -eq $realBinary) 'real service binary unchanged after recovery'
    Assert-Ev ((Get-ScStart $realName) -eq $realStart) 'real service start type unchanged after recovery'
}

# ── cleanup of the rehearsal service ──────────────────────────────────────
Invoke-Step 'cleanup-rehearsal-service' {
    if (Test-ServiceExists $svcName) {
        $bin = Get-ScBinary $svcName
        Assert-Ev ($bin -eq (Join-Path $appRoot 'SupermarketProBackend.exe')) 'only the isolated service is removed'
        $null = & sc.exe stop $svcName 2>&1
        Start-Sleep -Seconds 3
        $null = & sc.exe delete $svcName 2>&1
        Start-Sleep -Seconds 2
    }
    Assert-Ev (-not (Test-ServiceExists $svcName)) 'rehearsal service removed'
    Assert-Ev ((Get-ScBinary $realName) -eq $realBinary) 'real service binary still unchanged'
    Assert-Ev ((Get-ScStart $realName) -eq $realStart) 'real service start type still unchanged'
}

Save-Ev
if ($script:Failed) { Write-Ev 'PHASE21_S8_FAILED'; exit 1 }
Write-Ev 'PHASE21_S8_OK'
exit 0
