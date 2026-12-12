#Requires -Version 5.1
<#
  Phase 2.1 - two scenarios that need no administrator rights:

    S11  disk-space preflight refuses the upgrade BEFORE any file moves
    S10  restoring the previous payload fails partway; the last good copy is
         kept, the installer reports an error, and the next run recovers

  Only D:\R5Isolation is written.  The real Windows service is only READ.

  Evidence: D:\R5Isolation\build\phase21_scenarios_evidence.log
  Exit: 0 all checks passed, 1 a check failed, 2 precondition.
#>
[CmdletBinding()]
param([string]$IsolationRoot = 'D:\R5Isolation')
$ErrorActionPreference = 'Stop'

$setupExe = Join-Path $IsolationRoot 'build\KlickPOS-Setup-REHEARSAL.exe'
$appRoot  = Join-Path $IsolationRoot 'app'
$dataRoot = Join-Path $IsolationRoot 'data'
$pgBin    = Join-Path $IsolationRoot 'pg\pgsql\bin'
$pwFile   = Join-Path $IsolationRoot 'pg\superuser_password.txt'
$buildDir = Join-Path $IsolationRoot 'build'
$evidence = Join-Path $buildDir 'phase21_scenarios_evidence.log'
$previous = Join-Path $appRoot 'previous'
$marker   = Join-Path $appRoot 'app\PHASE21_PREFLIGHT_MARKER.txt'
$dbName   = 'supermarket_pro'
$headRevision = 'f3c9a1d7e5b2'
$realName = 'SupermarketProBackend'

$script:Failed = $false
$script:Lines = New-Object System.Collections.Generic.List[string]
$script:Pw = [IO.File]::ReadAllText($pwFile).Trim()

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
function Invoke-Psql([string]$Query) {
    $env:PGPASSWORD = $script:Pw
    try {
        $out = & (Join-Path $pgBin 'psql.exe') -h 127.0.0.1 -p 15432 -U postgres -w -tA -d $dbName -c $Query 2>&1 | Out-String
    } finally { Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue }
    return $out.Trim()
}
function Get-Revision { Invoke-Psql 'select version_num from alembic_version' }
function Get-RealService {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $qc = (& sc.exe qc $realName 2>&1 | Out-String) } finally { $ErrorActionPreference = $prev }
    $bin = ''
    $start = ''
    if ($qc -match '(?m)^\s*BINARY_PATH_NAME\s*:\s*(.+?)\s*$') { $bin = $Matches[1].Trim().Trim('"') }
    if ($qc -match '(?m)^\s*START_TYPE\s*:\s*(.+?)\s*$') { $start = $Matches[1].Trim() }
    return [pscustomobject]@{ Binary = $bin; Start = $start }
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
    return [pscustomobject]@{ Code = $code; Log = $innoLog; Text = $text }
}
function Stop-RehearsalBackend {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $appRoot + '*') -and
            $_.CommandLine -like '*run_production.py*' })
    foreach ($p in $procs) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1 | Out-String }
        finally { $ErrorActionPreference = $prev }
    }
    Start-Sleep -Seconds 2
}
function Assert-BackendRuns([string]$When) {
    Stop-RehearsalBackend
    $py = Join-Path $appRoot 'backend\.venv\Scripts\python.exe'
    $out = Join-Path $dataRoot 'logs\phase21_backend_stdout.log'
    $err = Join-Path $dataRoot 'logs\phase21_backend_stderr.log'
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    foreach ($name in @('PORT', 'HOST', 'APP_ENV', 'DATABASE_URL', 'PG_SERVICE_NAME')) {
        Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
    }
    $env:DATA_DIR = $dataRoot
    $proc = Start-Process -FilePath $py -ArgumentList @('run_production.py') `
        -WorkingDirectory (Join-Path $appRoot 'backend') -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $out -RedirectStandardError $err
    $deadline = (Get-Date).AddSeconds(120)
    $ok = $false
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri 'http://127.0.0.1:18000/api/v1/health/ready' -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { $ok = $true; break }
        } catch { Start-Sleep -Seconds 2 }
    }
    Assert-Ev $ok ('backend healthy after ' + $When)
    Stop-RehearsalBackend
}

# ── preconditions ─────────────────────────────────────────────────────────
$installed = Test-Path -LiteralPath (Join-Path $appRoot 'install.txt')
Assert-Ev (Test-Path -LiteralPath $setupExe) 'REHEARSAL installer present'
Assert-Ev $installed 'rehearsal application installed'
if (-not (Test-Path -LiteralPath $setupExe) -or -not $installed) { Save-Ev; exit 2 }
Assert-Ev ((Get-Revision) -eq $headRevision) 'database is at the head before the tests'
Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'no previous payload before the tests'
Write-Ev ('setup sha256=' + (Get-FileSha $setupExe))
$realBefore = Get-RealService
Write-Ev ('real service: binary="' + $realBefore.Binary + '" start="' + $realBefore.Start + '"')

# ── S11: disk-space preflight ─────────────────────────────────────────────
Invoke-Step 'S11-disk-preflight' {
    [IO.File]::WriteAllText($marker, 'preflight marker')
    $exeSha = Get-FileSha (Join-Path $appRoot 'app\supermarket_pos.exe')
    $installTxt = [IO.File]::ReadAllText((Join-Path $appRoot 'install.txt'))
    $revision = Get-Revision

    $env:KLICKPOS_PREFLIGHT_FREE_MB = '1'
    try { $run = Invoke-Setup 'S11-setup' }
    finally { Remove-Item Env:KLICKPOS_PREFLIGHT_FREE_MB -ErrorAction SilentlyContinue }

    Assert-Ev ($run.Code -ne 0) 'the installer refuses to upgrade'
    Assert-Ev ($run.Text -match 'Not enough free disk space') 'the refusal names the disk-space cause'
    Assert-Ev (Test-Path -LiteralPath $marker) 'nothing was replaced (marker still present)'
    Assert-Ev ((Get-FileSha (Join-Path $appRoot 'app\supermarket_pos.exe')) -eq $exeSha) 'the application executable is unchanged'
    Assert-Ev ((Get-Revision) -eq $revision) 'the database revision is unchanged'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'no previous payload was created'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $appRoot 'install.txt')) -eq $installTxt) 'install.txt is unchanged'
    $real = Get-RealService
    Assert-Ev ($real.Binary -eq $realBefore.Binary) 'real service binary unchanged'
    Assert-Ev ($real.Start -eq $realBefore.Start) 'real service start type unchanged'
    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
}

# ── S10: the restore itself fails ─────────────────────────────────────────
Invoke-Step 'S10-restore-failure' {
    # Build the state a killed upgrade leaves: a working backend is already
    # preserved in previous\, the live application tree is still there.  The
    # installer therefore takes its normal upgrade path (prepare -> copy ->
    # migrate -> restore), which is what this scenario must exercise.
    New-Item -ItemType Directory -Force -Path $previous | Out-Null
    Move-Item -LiteralPath (Join-Path $appRoot 'backend') -Destination (Join-Path $previous 'backend')
    Assert-Ev (Test-Path -LiteralPath (Join-Path $previous 'backend\run_production.py')) 'the working backend is preserved in previous\'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'app\supermarket_pos.exe')) 'the live application tree is still in place'

    # Make the migration fail (unknown revision) so a rollback is attempted.
    Invoke-Psql "update alembic_version set version_num='deadbeef0000'" | Out-Null
    Assert-Ev ((Get-Revision) -eq 'deadbeef0000') 'the isolated database is stamped with an unknown revision'

    # Hold a file of the NEW backend open, so the restore cannot clear the
    # destination directory and the move back must fail.  A watcher process
    # waits for the new payload to appear (the installer copies it before it
    # migrates) and locks one file of it.
    # The file copy must be finished before the lock is taken, otherwise the
    # install would stop at the copy step instead of at the restore.  The
    # venv step runs after the copy, so its python.exe is the signal.
    $lockTarget = Join-Path $appRoot 'backend\run_production.py'
    $readySignal = Join-Path $appRoot 'backend\.venv\Scripts\python.exe'
    $lockMarker = Join-Path $buildDir 's10_lock_taken.txt'
    Remove-Item -LiteralPath $lockMarker -Force -ErrorAction SilentlyContinue
    $watcher = Start-Job -ScriptBlock {
        param($Target, $Ready, $Marker)
        $deadline = (Get-Date).AddMinutes(4)
        while ((Get-Date) -lt $deadline) {
            if ((Test-Path -LiteralPath $Ready) -and (Test-Path -LiteralPath $Target)) {
                try {
                    $h = [IO.File]::Open($Target, [IO.FileMode]::Open,
                        [IO.FileAccess]::Read, [IO.FileShare]::None)
                    [IO.File]::WriteAllText($Marker, 'locked ' + $Target)
                    Start-Sleep -Seconds 180
                    $h.Close()
                    return
                } catch { }
            }
            Start-Sleep -Milliseconds 200
        }
    } -ArgumentList $lockTarget, $readySignal, $lockMarker
    try {
        Start-Sleep -Seconds 2
        $run = Invoke-Setup 'S10-setup'
    } finally {
        Stop-Job -Job $watcher -ErrorAction SilentlyContinue
        Remove-Job -Job $watcher -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }

    Assert-Ev (Test-Path -LiteralPath $lockMarker) 'the restore was blocked by a locked file (injection worked)'
    Assert-Ev ($run.Code -ne 0) 'the installer reports a failure'
    Assert-Ev ($run.Text -match 'could not be restored automatically') 'the error explains the failed restore'
    $steps = [IO.File]::ReadAllText((Join-Path $dataRoot 'logs\install_steps.log'))
    Assert-Ev ($steps -match 'ROLLBACK FAILED') 'the failed restore is logged'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $previous 'backend\run_production.py')) 'the only recoverable backend copy is kept'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'app\supermarket_pos.exe')) 'the application payload was restored'
    Assert-Ev (-not (Test-Path -LiteralPath (Join-Path $appRoot 'backend\.venv'))) 'the live backend is not a complete payload (interrupted restore)'
    Assert-Ev ((Get-Revision) -eq 'deadbeef0000') 'the database revision is unchanged'
    $real = Get-RealService
    Assert-Ev ($real.Binary -eq $realBefore.Binary) 'real service binary unchanged'
    Assert-Ev ($real.Start -eq $realBefore.Start) 'real service start type unchanged'
}

# ── recovery: the next run repairs the interrupted state ──────────────────
Invoke-Step 'S10-recovery' {
    # An operator repairs the revision that matches the tables (the schema is
    # already at the head; only the version row was damaged).
    Invoke-Psql "update alembic_version set version_num='$headRevision'" | Out-Null
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision repaired to f3c9a1d7e5b2'

    $run = Invoke-Setup 'S10-recovery-setup'
    Assert-Ev ($run.Code -eq 0) 'the recovery run exits 0'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'previous payload consumed'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'app\supermarket_pos.exe')) 'application payload present'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'backend\run_production.py')) 'backend payload present'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision still at the head'
    Assert-BackendRuns 'the recovery run'
    $real = Get-RealService
    Assert-Ev ($real.Binary -eq $realBefore.Binary) 'real service binary unchanged after recovery'
    Assert-Ev ($real.Start -eq $realBefore.Start) 'real service start type unchanged after recovery'
}

Save-Ev
if ($script:Failed) { Write-Ev 'PHASE21_SCENARIOS_FAILED'; exit 1 }
Write-Ev 'PHASE21_SCENARIOS_OK'
exit 0
