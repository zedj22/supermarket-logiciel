#Requires -Version 5.1
<#
  Automated tests for the REHEARSAL process-identity guard.

  Compiles installer\tests\rehearsal_guard_test.iss (which includes the REAL
  installer\rehearsal_process_guard.iss) and runs four live scenarios on
  port 18000 with harmless synthetic listener executables in a temp folder:

    1 expected rehearsal backend process      -> verified and stopped
    2 unrelated process on port 18000         -> refused, process stays alive
    3 process with unexpected executable path -> refused, process stays alive
    4 process identity lookup failure         -> refused, nothing stopped

  It also checks static wiring: setup.iss has no raw taskkill call and every
  rollback/reinstall cleanup path uses the guarded stop function.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass `
      -File installer\tests\test_rehearsal_process_guard.ps1 `
      [-Iscc <path>] [-KeepWork]
#>
[CmdletBinding()]
param(
    [string]$Iscc = '',
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

function Find-Iscc {
    if ($Iscc) { return $Iscc }
    $candidates = @(
        'D:\R5HelperRehearsal\tools\innosetup-7\ISCC.exe',
        'D:\R5Isolation\tools\innosetup-7\ISCC.exe',
        (Join-Path $env:ProgramFiles 'Inno Setup 7\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 7\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return ''
}

function Invoke-Iscc([string[]]$Arguments) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $text = & $script:IsccPath @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Code = $code; Output = $text }
}

function Get-PortPids([int]$Port) {
    $pids = @()
    $lines = & netstat.exe -ano -p tcp 2>$null
    foreach ($line in $lines) {
        $t = ([string]$line).Trim()
        if ($t -match ('^TCP\s+\S+:' + $Port + '\s+\S+:0\s+\S+\s+(\d+)$')) {
            $pids += [int]$Matches[1]
        }
    }
    return @($pids | Select-Object -Unique)
}

function Wait-PortListener([int]$Port, [int]$ProcessId, [int]$TimeoutMs = 10000) {
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        if ((Get-PortPids $Port) -contains $ProcessId) { return $true }
        if ($script:Listeners[$ProcessId] -and $script:Listeners[$ProcessId].HasExited) { return $false }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

function Wait-ProcessExit([System.Diagnostics.Process]$Process, [int]$TimeoutMs = 8000) {
    try { return $Process.WaitForExit($TimeoutMs) } catch { return $true }
}

function Stop-TestProcess([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            & taskkill.exe /PID $Process.Id /T /F 2>&1 | Out-Null
        }
    } catch { }
    try { $Process.Dispose() } catch { }
}

function Start-Listener([string]$Exe, [int]$Port, [string]$Label) {
    $p = Start-Process -FilePath $Exe -ArgumentList @([string]$Port) -PassThru -WindowStyle Hidden
    $script:Listeners[$p.Id] = $p
    if (-not (Wait-PortListener $Port $p.Id)) {
        Stop-TestProcess $p
        throw ("listener $Label did not bind 127.0.0.1:$Port")
    }
    return $p
}

function Invoke-GuardHost([string[]]$GuardArgs, [string]$OutFile) {
    if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
    $argList = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/OUT=' + $OutFile)) + $GuardArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $script:HostExe @argList 2>&1 | Out-Null
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $text = ''
    if (Test-Path -LiteralPath $OutFile) {
        $text = ([IO.File]::ReadAllText($OutFile)).Trim()
    }
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}

$script:IsccPath = Find-Iscc
if (-not $script:IsccPath) {
    Write-Host 'SETUP_FAILED: ISCC.exe not found; pass -Iscc <path>' -ForegroundColor Red
    exit 2
}
$here = $PSScriptRoot
$installerDir = Split-Path -Parent $here
$guardIss = Join-Path $installerDir 'rehearsal_process_guard.iss'
$setupIss = Join-Path $installerDir 'setup.iss'
$testIss = Join-Path $here 'rehearsal_guard_test.iss'
foreach ($p in @($guardIss, $setupIss, $testIss)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host ('SETUP_FAILED: missing ' + $p) -ForegroundColor Red
        exit 2
    }
}

# ── static wiring checks ─────────────────────────────────────────────────────
$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Passed = 0
function Assert-That([bool]$Cond, [string]$Msg) {
    if ($Cond) {
        $script:Passed++
        Write-Host ('  PASS  ' + $Msg) -ForegroundColor Green
    } else {
        $script:Failures.Add($Msg)
        Write-Host ('  FAIL  ' + $Msg) -ForegroundColor Red
    }
}

Write-Host '==== static protection wiring ====' -ForegroundColor Cyan
$setupText = [IO.File]::ReadAllText($setupIss)
$guardText = [IO.File]::ReadAllText($guardIss)
Assert-That ($setupText -notmatch 'taskkill') 'setup.iss contains no raw taskkill call'
Assert-That ($guardText -match 'taskkill') 'taskkill exists only in rehearsal_process_guard.iss'
Assert-That ($setupText -match '#include "rehearsal_process_guard\.iss"') 'setup.iss includes the shared guard'
Assert-That ($setupText -match 'function RehearsalStopBackend') 'setup.iss has one guarded RehearsalStopBackend wrapper'
Assert-That ([regex]::Matches($setupText, 'RehearsalStopBackend\(').Count -ge 4) 'rollback/reinstall/health paths call RehearsalStopBackend'
Assert-That ($setupText -match 'PrepareRollbackPayload[\s\S]{0,2500}RehearsalStopBackend') 'reinstall prep (PrepareRollbackPayload) uses guarded stop'
Assert-That ($setupText -match 'RestorePreviousPayload[\s\S]{0,2500}RehearsalStopBackend') 'rollback restore uses guarded stop'
Assert-That ($guardText -match 'RehearsalVerifyBackendPid') 'guard verifies PID executable path and installation identity'
Assert-That ($guardText -match 'GuardSamePath\(ExePath, ExpectedExe\)') 'guard requires exact executable path match'
Assert-That ($guardText -match 'GuardSamePath\(FirstToken, ExpectedExe\)') 'guard requires command line to start with expected executable'

# ── compile test host ────────────────────────────────────────────────────────
$rootTmp = 'D:\R5HelperRehearsal\tmp'
if (-not (Test-Path -LiteralPath $rootTmp)) { New-Item -ItemType Directory -Force -Path $rootTmp | Out-Null }
$work = Join-Path $rootTmp ('kpos-guard-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
if ($work -match '\s') {
    Write-Host ('SETUP_FAILED: temp path contains a space: ' + $work) -ForegroundColor Red
    exit 2
}
New-Item -ItemType Directory -Force -Path $work | Out-Null
Write-Host ('[guard] ISCC: ' + $script:IsccPath)
Write-Host ('[guard] work: ' + $work)

$compiled = Invoke-Iscc @(('/O' + $work), '/Q', $testIss)
if ($compiled.Code -ne 0) {
    Write-Host $compiled.Output
    Write-Host 'SETUP_FAILED: rehearsal_guard_test.iss did not compile' -ForegroundColor Red
    exit 2
}
$script:HostExe = Join-Path $work 'rehearsal_guard_test.exe'
if (-not (Test-Path -LiteralPath $script:HostExe)) {
    Write-Host 'SETUP_FAILED: rehearsal_guard_test.exe was not produced' -ForegroundColor Red
    exit 2
}

# ── build harmless synthetic listener exe ────────────────────────────────────
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    Write-Host ('SETUP_FAILED: csc.exe not found: ' + $csc) -ForegroundColor Red
    exit 2
}
$csPath = Join-Path $work 'listener.cs'
[IO.File]::WriteAllText($csPath, @'
using System;
using System.Net;
using System.Net.Sockets;
using System.Threading;
class Listener {
    static int Main(string[] args) {
        int port = int.Parse(args[0]);
        TcpListener l = new TcpListener(IPAddress.Loopback, port);
        l.Start();
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
'@)
$compiledExe = Join-Path $work 'csc-out.exe'
$cscLog = & $csc /nologo /target:exe ('/out:' + $compiledExe) $csPath 2>&1 | Out-String
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $compiledExe)) {
    Write-Host $cscLog
    Write-Host 'SETUP_FAILED: could not compile synthetic listener' -ForegroundColor Red
    exit 2
}

$port = 18000
$existing = @(Get-PortPids $port)
if ($existing.Count -gt 0) {
    Write-Host ('SETUP_FAILED: port ' + $port + ' is already in use by PID ' + ($existing -join ',') + '; refusing to run tests') -ForegroundColor Red
    exit 2
}

$script:Listeners = @{}
$failureCode = 0
try {
    # Scenario 1: expected rehearsal backend process.
    Write-Host ''
    Write-Host '==== 1 expected rehearsal backend process ====' -ForegroundColor Cyan
    $s1 = Join-Path $work 's1\app'
    New-Item -ItemType Directory -Force -Path $s1 | Out-Null
    Copy-Item -LiteralPath $compiledExe -Destination (Join-Path $s1 'SupermarketProBackend.exe')
    $p1 = Start-Listener (Join-Path $s1 'SupermarketProBackend.exe') $port 'expected'
    $r1 = Invoke-GuardHost @('/MODE=stop', '/PORT=18000', ('/ROOT=' + $s1), ('/OUT=' + (Join-Path $work 's1.out'))) (Join-Path $work 's1.out')
    Assert-That ($r1.Text -eq 'rc=0') ('expected backend verified and stop accepted (' + $r1.Text + ')')
    $exited = Wait-ProcessExit $p1
    Assert-That $exited 'expected backend process was terminated'
    Assert-That (@(Get-PortPids $port).Count -eq 0) 'port 18000 is free after expected stop'

    # Scenario 2: unrelated process on port 18000.
    Write-Host ''
    Write-Host '==== 2 unrelated process on port 18000 ====' -ForegroundColor Cyan
    $s2 = Join-Path $work 's2\app'
    New-Item -ItemType Directory -Force -Path $s2 | Out-Null
    Copy-Item -LiteralPath $compiledExe -Destination (Join-Path $s2 'SupermarketProBackend.exe')
    $otherDir = Join-Path $work 'unrelated'
    New-Item -ItemType Directory -Force -Path $otherDir | Out-Null
    Copy-Item -LiteralPath $compiledExe -Destination (Join-Path $otherDir 'unrelated.exe')
    $p2 = Start-Listener (Join-Path $otherDir 'unrelated.exe') $port 'unrelated'
    $r2 = Invoke-GuardHost @('/MODE=stop', '/PORT=18000', ('/ROOT=' + $s2), ('/OUT=' + (Join-Path $work 's2.out'))) (Join-Path $work 's2.out')
    Assert-That ($r2.Text -eq 'rc=2') ('unrelated process refused with path mismatch (' + $r2.Text + ')')
    Start-Sleep -Milliseconds 400
    Assert-That (-not $p2.HasExited) 'unrelated process was NOT terminated'
    Stop-TestProcess $p2

    # Scenario 3: process with unexpected executable path (same file name and prefix).
    Write-Host ''
    Write-Host '==== 3 process with unexpected executable path ====' -ForegroundColor Cyan
    $s3Root = Join-Path $work 's3'
    $s3 = Join-Path $s3Root 'app'
    $s3Old = Join-Path $s3Root 'app-old'
    New-Item -ItemType Directory -Force -Path $s3, $s3Old | Out-Null
    Copy-Item -LiteralPath $compiledExe -Destination (Join-Path $s3 'SupermarketProBackend.exe')
    Copy-Item -LiteralPath $compiledExe -Destination (Join-Path $s3Old 'SupermarketProBackend.exe')
    $p3 = Start-Listener (Join-Path $s3Old 'SupermarketProBackend.exe') $port 'wrong-path'
    $r3 = Invoke-GuardHost @('/MODE=stop', '/PORT=18000', ('/ROOT=' + $s3), ('/OUT=' + (Join-Path $work 's3.out'))) (Join-Path $work 's3.out')
    Assert-That ($r3.Text -eq 'rc=2') ('unexpected executable path refused (' + $r3.Text + ')')
    Start-Sleep -Milliseconds 400
    Assert-That (-not $p3.HasExited) 'unexpected-path process was NOT terminated'
    Stop-TestProcess $p3

    # Scenario 4: process identity lookup failure.
    Write-Host ''
    Write-Host '==== 4 process identity lookup failure ====' -ForegroundColor Cyan
    $dead = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/C', 'exit 0') -PassThru -WindowStyle Hidden
    $deadPid = $dead.Id
    [void](Wait-ProcessExit $dead 5000)
    try { $dead.Dispose() } catch { }
    $r4 = Invoke-GuardHost @('/MODE=verify', ('/PID=' + $deadPid), ('/ROOT=' + $s1), ('/OUT=' + (Join-Path $work 's4.out'))) (Join-Path $work 's4.out')
    Assert-That ($r4.Text -eq 'rc=1') ('missing process PID refused as lookup failure (' + $r4.Text + ')')
    $r4b = Invoke-GuardHost @('/MODE=verify', '/PID=not-a-pid', ('/ROOT=' + $s1), ('/OUT=' + (Join-Path $work 's4b.out'))) (Join-Path $work 's4b.out')
    Assert-That ($r4b.Text -eq 'rc=1') ('invalid PID refused as lookup failure (' + $r4b.Text + ')')
} catch {
    $script:Failures.Add('unexpected exception: ' + $_.Exception.Message)
    Write-Host ('FAIL  ' + $_.Exception.Message) -ForegroundColor Red
} finally {
    foreach ($entry in $script:Listeners.GetEnumerator()) {
        Stop-TestProcess $entry.Value
    }
    # ensure test processes are gone and port released
    foreach ($pidNow in @(Get-PortPids $port)) {
        & taskkill.exe /PID $pidNow /T /F 2>&1 | Out-Null
    }
}

Write-Host ''
Write-Host ('[guard] passed=' + $script:Passed + ' failed=' + $script:Failures.Count)
if ($script:Failures.Count -gt 0) {
    $script:Failures | ForEach-Object { Write-Host ('  FAILED: ' + $_) -ForegroundColor Red }
    $failureCode = 1
}
if (-not $KeepWork) {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
} else {
    Write-Host ('[guard] kept work: ' + $work)
}
if ($failureCode -eq 0) { Write-Host 'GUARD_TESTS_OK' -ForegroundColor Green }
else { Write-Host 'GUARD_TESTS_FAILED' -ForegroundColor Red }
exit $failureCode
