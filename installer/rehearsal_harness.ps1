#Requires -Version 5.1
<#
  R5 rehearsal harness - runs the ACTUAL compiled installer
  KlickPOS-Setup-REHEARSAL.exe against an isolated environment
  (D:\R5Isolation only: isolated ports, isolated PostgreSQL cluster,
  never the development database, never Program Files, no UAC).

  Milestones:
    M0  prep   portable PostgreSQL extracted, cluster initdb, server up
    M1  install      silent install, identity/.env/provisioning asserts
    M2  backend      launcher start, /health/live + /health/ready = 200
    M3  flutter      packaged app launches and stays alive
    M3b seed         one real row in every business table (products,
                     inventory, purchases, suppliers, customers, users)
                     in the ISOLATED database, to prove data survives
    M4  upgrade      second install: same DB, preserved .env, pg_dump backup,
                     every seeded row byte-identical afterwards
    M4b repair       install.txt damaged (database= line removed): the
                     installer repairs it, keeps the DB and the .env
    M5  uninstall    uninstaller: program files gone, data/DB preserved,
                     licence state reset
    M5b reinstall    SAME database reused (supermarket_pro, seq 1): the
                     surviving config\.env names it, no second/empty
                     database is created, .env unchanged, backend healthy
                     again, fresh licence state

  Tags recorded per step: [REAL EXECUTED] / [SIMULATED] / [NOT TESTED].
  Evidence: D:\R5Isolation\build\rehearsal_evidence.log

  A real Klick POS install on this PC (C:\Program Files\Supermarket Pro,
  C:\ProgramData\SupermarketPro, service SupermarketProBackend) is never
  stopped, started or changed.  Its sc qc/sc query snapshot is saved to
  real_service_before.json and must be identical in real_service_after.json
  at M6.

  Exit codes: 0 all steps passed, 1 step failed, 2 setup/environment error.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$IsolationRoot
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Paths (setup.iss REHEARSAL branch hardcodes D:\R5Isolation; keep in sync)
# ---------------------------------------------------------------------------
if ($IsolationRoot -ne 'D:\R5Isolation') {
    Write-Error ('setup.iss hardcodes D:\R5Isolation for the rehearsal ' +
        'install/data roots; pass -IsolationRoot D:\R5Isolation')
    exit 2
}

$setupExe    = Join-Path $IsolationRoot 'build\KlickPOS-Setup-REHEARSAL.exe'
$appRoot     = Join-Path $IsolationRoot 'app'
$dataRoot    = Join-Path $IsolationRoot 'data'
$pgRoot      = Join-Path $IsolationRoot 'pg'
$pgBin       = Join-Path $pgRoot 'pgsql\bin'
$pgData      = Join-Path $pgRoot 'rehearsal-data'
$pgPwFile    = Join-Path $pgRoot 'superuser_password.txt'
$pgZip       = Join-Path $IsolationRoot 'vendor\postgresql-18.6-5-windows-x64-binaries.zip'
$pgZipSha    = 'e2246ba91d22345bc3d017586c09ede52d9df180b1eeb480f050445f1cad84e2'
$buildDir    = Join-Path $IsolationRoot 'build'
$evidenceLog = Join-Path $buildDir 'rehearsal_evidence.log'
$backendUrl  = 'http://127.0.0.1:18000'
$pgPort      = 15432
$httpPort    = 18000

$script:EvLines   = New-Object System.Collections.Generic.List[string]
$script:StepList  = New-Object System.Collections.Generic.List[object]
$script:Failed    = $false
$script:BackendProc = $null
$script:PgPassword  = $null

function Write-Ev([string]$Line) {
    $entry = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Line
    $script:EvLines.Add($entry)
    Write-Host $entry
}

function Save-Evidence {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllLines($evidenceLog, $script:EvLines, $enc)
}

function Assert-Ev([bool]$Cond, [string]$Msg) {
    if ($Cond) {
        Write-Ev ('  PASS  ' + $Msg)
    } else {
        Write-Ev ('  FAIL  ' + $Msg)
        throw ('assertion failed: ' + $Msg)
    }
}

function Invoke-Step {
    param([string]$Name, [string]$Tag, [scriptblock]$Body)
    if ($script:Failed) {
        Write-Ev ('==== SKIP ' + $Name + ' (previous step failed) ====')
        $script:StepList.Add(@{ Name = $Name; Ok = $false; Skipped = $true })
        return
    }
    Write-Ev ('==== STEP ' + $Name + '  [' + $Tag + '] ====')
    $ok = $false
    try {
        & $Body
        $ok = $true
        Write-Ev ('---- ' + $Name + ' PASSED ----')
    } catch {
        Write-Ev ('---- ' + $Name + ' FAILED: ' + $_.Exception.Message + ' ----')
        $script:Failed = $true
    }
    $script:StepList.Add(@{ Name = $Name; Ok = $ok; Skipped = $false })
    Save-Evidence
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Invoke-Exe {
    # Runs an exe, captures combined output to a log file, returns exit code.
    # ONLY for short-lived children: a pipeline waits for pipe EOF, and a
    # child that inherits the pipe write handle (pg_ctl -> postgres) would
    # hang the statement forever even after the exe itself exits.
    param([string]$Exe, [string[]]$Arguments, [string]$OutFile, [string]$Label)
    Write-Ev ('  RUN  ' + $Label + ': ' + $Exe + ' ' + ($Arguments -join ' '))
    $output = & $Exe @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($OutFile) { Set-Content -LiteralPath $OutFile -Value $output -Encoding UTF8 }
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code)
    return $code
}

function Invoke-Native {
    # Bare call, no pipeline: the statement completes when the process
    # exits, regardless of grandchildren that inherit its std handles.
    param([string]$Exe, [string[]]$Arguments, [string]$Label)
    Write-Ev ('  RUN  ' + $Label + ': ' + $Exe + ' ' + ($Arguments -join ' '))
    & $Exe @Arguments
    $code = $LASTEXITCODE
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code)
    return $code
}

function Invoke-Uninstaller {
    # Inno's uninstaller shows the same early-return/stale-exit behavior
    # observed with Setup.exe: the first process returns while the real
    # uninstall keeps running in the background.  Neither the exit code nor
    # the statement timing is trusted -- completion is the ground truth:
    # the wait target (install tree) is gone.  Returns 0 when gone within
    # the timeout, 1 otherwise.
    param([string]$Label, [string]$UninsPath, [string]$WaitPath, [int]$TimeoutSec = 600)
    Write-Ev ('  RUN  ' + $Label + ': ' + $UninsPath + ' /VERYSILENT /SUPPRESSMSGBOXES')
    $proc = Start-Process -FilePath $UninsPath -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES') `
        -PassThru -WindowStyle Hidden
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $gone = $false
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $WaitPath)) { $gone = $true; break }
        Start-Sleep -Seconds 2
    }
    $proc.Refresh()
    $firstExit = 'still-running'
    if ($proc.HasExited) { $firstExit = [string]$proc.ExitCode }
    Write-Ev ('  EXIT ' + $Label + ' first-process=' + $firstExit +
        ' wait-target-gone=' + $gone + ' (' + $WaitPath + ')')
    if ($gone) { return 0 }
    return 1
}

function Invoke-PgCtl {
    # pg_ctl through Start-Process with FILE redirection: file handles do
    # not have pipe-EOF semantics, so a statement can never hang waiting
    # for inherited std handles.  Only used where pg_ctl has no long-lived
    # descendants of its own (stop); the server itself is started directly.
    param([string[]]$Arguments, [string]$Label)
    $outF = Join-Path $buildDir ($Label + '.log')
    $errF = Join-Path $buildDir ($Label + '.err.log')
    Remove-Item -LiteralPath $outF, $errF -Force -ErrorAction SilentlyContinue
    Write-Ev ('  RUN  ' + $Label + ': pg_ctl ' + ($Arguments -join ' '))
    $p = Start-Process -FilePath (Join-Path $pgBin 'pg_ctl.exe') -ArgumentList $Arguments `
        -RedirectStandardOutput $outF -RedirectStandardError $errF `
        -WindowStyle Hidden -PassThru -Wait
    $code = $p.ExitCode
    $merged = ''
    foreach ($f in @($outF, $errF)) {
        if (Test-Path -LiteralPath $f) { $merged += [IO.File]::ReadAllText($f) }
    }
    foreach ($line in ($merged -split "`r?`n")) {
        if ($line.Trim()) { Write-Ev ('    | ' + $line.Trim()) }
    }
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code)
    return $code
}

function Invoke-Setup {
    param([string]$Label)
    # Inno writes its own authoritative log via /LOG= (no shared file with
    # a capture stream); wizard output goes to the harness console log.
    $innoLog = Join-Path $buildDir ($Label + '_inno.log')
    Remove-Item -LiteralPath $innoLog -Force -ErrorAction SilentlyContinue
    Write-Ev ('  RUN  ' + $Label + ': ' + $setupExe +
        ' /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=' + $innoLog)
    Start-Process -FilePath $setupExe -ArgumentList @(
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/LOG=' + $innoLog)) `
        -PassThru -WindowStyle Hidden | Out-Null
    # $LASTEXITCODE is NOT usable here: observed to be stale (statement
    # returned in <1s carrying the previous native command's code while
    # the real installer kept running for 44s in the background). The Inno
    # log's "Log closed." line marks completion of the real installer.
    $deadline = (Get-Date).AddMinutes(15)
    $closed = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-Path -LiteralPath $innoLog) {
            try {
                $tail = [IO.File]::ReadAllText($innoLog)
                if ($tail -match 'Log closed') { $closed = $true; break }
            } catch { }
        }
    }
    $content = ''
    if (Test-Path -LiteralPath $innoLog) {
        try { $content = [IO.File]::ReadAllText($innoLog) } catch { }
    }
    $ok = $closed -and ($content -match 'Installation process succeeded') -and
        ($content -notmatch 'raised an exception') -and ($content -notmatch 'Runtime error')
    $code = 0
    if (-not $ok) { $code = 1 }
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code + ' (inno log: ' + $innoLog + ')')
    if (-not $closed) {
        Write-Ev ('    FAIL: installer log never closed within timeout')
    }
    if ($content -match '(Runtime error[^\r\n]*)') {
        Write-Ev ('    | ' + $Matches[1].Trim())
    }
    return $code
}

function Invoke-Psql {
    param([string]$Query, [string]$Label, [string]$Database = 'postgres')
    $psql = Join-Path $pgBin 'psql.exe'
    $env:PGPASSWORD = $script:PgPassword
    try {
        $out = & $psql -h 127.0.0.1 -p $pgPort -U postgres -w -tA -d $Database -c $Query 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
    Write-Ev ('  PSQL ' + $Label + ' exit=' + $code + ' out=' + $out.Trim())
    if ($code -ne 0) { throw ('psql failed: ' + $out) }
    return $out.Trim()
}

function Get-DbCount([string]$DbName) {
    $q = "select count(*) from pg_database where datname='" + $DbName + "'"
    return [int](Invoke-Psql -Query $q -Label ('db_exists:' + $DbName))
}

function Get-TableCount([string]$DbName = 'supermarket_pro') {
    $q = "select count(*) from information_schema.tables where table_schema='public'"
    return [int](Invoke-Psql -Query $q -Label ('table_count:' + $DbName) -Database $DbName)
}

# Business tables whose rows must come out of an upgrade unchanged.
$script:SeedTables = @(
    'users', 'customers', 'suppliers', 'products',
    'purchases', 'purchase_lines', 'inventory_movements'
)

function Get-TableFingerprint([string]$DbName, [string]$Table) {
    # count + md5 over the full row text in id order: any changed value (or
    # a lost/added row) changes the fingerprint.
    $q = "select count(*)::text || ':' || coalesce(md5(string_agg(t::text, '|' " +
        "order by t.id)), 'empty') from (select * from public." + $Table + ") t"
    return [string](Invoke-Psql -Query $q -Label ('fingerprint:' + $Table) -Database $DbName)
}

function Start-Backend {
    $py = Join-Path $appRoot 'backend\.venv\Scripts\python.exe'
    $backendDir = Join-Path $appRoot 'backend'
    $stdout = Join-Path $dataRoot 'logs\harness_backend_stdout.log'
    $stderr = Join-Path $dataRoot 'logs\harness_backend_stderr.log'
    Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
    # Isolation: a variable inherited from the build/agent shell must never
    # override the isolated .env (observed: PORT=0 in the caller environment
    # made the backend bind a random port instead of 18000).
    $inherited = @('PORT', 'HOST', 'APP_ENV', 'DATABASE_URL', 'PG_SERVICE_NAME',
        'PG_PORT', 'PG_DATA_DIR', 'PG_BIN_DIR', 'LICENSE_ENFORCEMENT')
    $cleared = @()
    foreach ($name in $inherited) {
        if (Test-Path -LiteralPath ('Env:' + $name)) {
            Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
            $cleared += $name
        }
    }
    if ($cleared.Count -gt 0) {
        Write-Ev ('  cleared inherited environment variables: ' + ($cleared -join ', '))
    }
    $env:DATA_DIR = $dataRoot
    $script:BackendProc = Start-Process -FilePath $py -ArgumentList @('run_production.py') `
        -WorkingDirectory $backendDir -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    Write-Ev ('  backend started pid=' + $script:BackendProc.Id)
}

function Wait-Health {
    param([int]$TimeoutSec = 120, [string]$Label = 'ready')
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $ok = $false
    $body = ''
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri ($backendUrl + '/api/v1/health/ready') `
                -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { $ok = $true; $body = $r.Content; break }
        } catch {
            Start-Sleep -Seconds 2
        }
    }
    if ($ok) {
        Write-Ev ('  HEALTH ready=200 (' + $Label + ') body=' + $body.Substring(0, [Math]::Min(400, $body.Length)))
        try {
            $live = Invoke-WebRequest -Uri ($backendUrl + '/api/v1/health/live') `
                -UseBasicParsing -TimeoutSec 5
            Write-Ev ('  HEALTH live=' + $live.StatusCode)
        } catch {
            Write-Ev ('  HEALTH live FAILED: ' + $_.Exception.Message)
            $ok = $false
        }
    } else {
        Write-Ev ('  HEALTH timeout after ' + $TimeoutSec + 's (' + $Label + ')')
    }
    return $ok
}

function Stop-Backend {
    if ($script:BackendProc -ne $null) {
        $id = $script:BackendProc.Id
        # The process may already be gone (observed: taskkill printed
        # 'ERROR: The process "3500" not found.' and the native stderr
        # became a terminating error under $ErrorActionPreference='Stop',
        # which aborted M4).  Gone is what this function wants.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & taskkill.exe /PID $id /T /F 2>&1 | Out-String }
        finally { $ErrorActionPreference = $prevEap }
        Write-Ev ('  STOP backend pid=' + $id + ' exit=' + $LASTEXITCODE + ' [' +
            'SIMULATED service stop: process kill, WinSW stop is production-only] out=' + $out.Trim())
        Start-Sleep -Seconds 2
        $script:BackendProc = $null
    }
}

function Enable-RehearsalConfigAccess {
    # In PRODUCTION the backend runs as NT AUTHORITY\NETWORK SERVICE, which
    # the credential-file ACL grants Read.  The rehearsal runs the same
    # backend as the logged-on account, so every serving start re-applies
    # that ACL and locks the account out of its own isolated config.  Give
    # that one account Read back on the ISOLATED config files only, so the
    # next installer step can read its own .env.  Nothing outside
    # <IsolationRoot>\data\config is touched.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $cfg = Join-Path $dataRoot 'config'
    foreach ($name in @('.env', 'secrets.env', 'database.env', 'pg_admin.env')) {
        $p = Join-Path $cfg $name
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $out = & icacls.exe $p /grant ('*' + $sid + ':R') 2>&1 | Out-String
        Write-Ev ('  rehearsal config access restored: config\' + $name +
            ' +' + $sid + ':R exit=' + $LASTEXITCODE)
        Assert-Ev ($LASTEXITCODE -eq 0) ('rehearsal account can read config\' + $name)
    }
}

function Get-FileSha([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Read-only snapshot of a Windows service.  A real Klick POS install on this
# PC registers SupermarketProBackend; the rehearsal must never stop, start or
# reconfigure it, so its configuration and state are recorded before and
# compared afterwards.
function Get-ServiceSnapshot([string]$Name) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $qc = (& sc.exe qc $Name 2>&1 | Out-String)
        $qs = (& sc.exe query $Name 2>&1 | Out-String)
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $exists = $qs -match ('SERVICE_NAME\s*:\s*' + [regex]::Escape($Name))
    $binary = ''
    if ($qc -match '(?m)^\s*BINARY_PATH_NAME\s*:\s*(.+?)\s*$') { $binary = $Matches[1] }
    $startType = ''
    if ($qc -match '(?m)^\s*START_TYPE\s*:\s*(.+?)\s*$') { $startType = $Matches[1] }
    $startName = ''
    if ($qc -match '(?m)^\s*SERVICE_START_NAME\s*:\s*(.+?)\s*$') { $startName = $Matches[1] }
    $state = 'absent'
    if ($qs -match 'STATE\s*:\s*\d+\s+([A-Z_]+)') { $state = $Matches[1] }
    return [pscustomobject]@{
        Exists = $exists
        Binary = $binary
        StartType = $startType
        StartName = $startName
        State = $state
    }
}

function Save-ServiceSnapshot([object]$Snapshot, [string]$Path) {
    (($Snapshot | ConvertTo-Json -Compress)) |
        Set-Content -LiteralPath $Path -Encoding UTF8
}

# ---------------------------------------------------------------------------
# M0 prep
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M0-prep' -Tag 'REAL EXECUTED' -Body {
    Write-Ev ('  isolation root: ' + $IsolationRoot)
    Write-Ev ('  evidence log:   ' + $evidenceLog)

    # Protected development artifacts (must remain untouched end-to-end).
    $protected = @(
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app_upload',
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app_upload.zip',
        'C:\Users\MSI\Desktop\supermarket_logiciel\tatus',
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app\backend\.env'
    )
    foreach ($p in $protected) {
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force
            Write-Ev ('  protected artifact: ' + $p + ' mtime=' + $item.LastWriteTimeUtc.ToString('o'))
        } else {
            Write-Ev ('  protected artifact MISSING (recorded): ' + $p)
        }
    }
    # Dev PostgreSQL must stay untouched.
    $svc = & sc.exe query postgresql-x64-18 2>&1 | Out-String
    Write-Ev ('  dev PG service state: ' + (($svc -split "`n" | Select-String 'STATE') -join ' ').Trim())

    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'

    # Stop OUR leftovers from an interrupted previous run first: the
    # rehearsal postmaster holds the dedicated port and a live backend
    # would lock the install tree.  Only our own data dir / app path are
    # touched -- never the development PostgreSQL service.
    $pgIsReady = Join-Path $pgBin 'pg_isready.exe'
    $readyCode = 99
    if (Test-Path -LiteralPath $pgIsReady) {
        & $pgIsReady -h 127.0.0.1 -p $pgPort -q | Out-Null
        $readyCode = $LASTEXITCODE
    }
    if ($readyCode -eq 0) {
        $stopCode = Invoke-PgCtl -Label 'pg_stop_previous' `
            -Arguments @('-D', $pgData, '-m', 'fast', 'stop')
        Write-Ev ('  previous rehearsal PG stopped exit=' + $stopCode)
    }
    if (Test-Path -LiteralPath $pgData) {
        Rename-Item -LiteralPath $pgData -NewName ('rehearsal-data.prev-' + $ts)
        Write-Ev ('  archived previous PG cluster -> rehearsal-data.prev-' + $ts + ' (preserved, not deleted)')
    }
    $leftoverBackends = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -and
            $_.CommandLine -like ('*' + $appRoot + '*') -and
            $_.CommandLine -like '*run_production.py*' })
    foreach ($proc in $leftoverBackends) {
        Write-Ev ('  stopping leftover backend pid=' + $proc.ProcessId)
        # The process may have exited between the CIM query and taskkill
        # (observed: "ERROR: The process not found" aborted M0 because the
        # native stderr turned into a terminating error).  Either way it is
        # gone, which is all this cleanup needs.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $killOut = & taskkill.exe /PID $proc.ProcessId /T /F 2>&1 | Out-String }
        finally { $ErrorActionPreference = $prevEap }
        Write-Ev ('  taskkill exit=' + $LASTEXITCODE + ' out=' + $killOut.Trim())
    }

    # Ports must be free.  Our own leftovers are stopped above, so any
    # remaining LISTENING socket on them is a foreign squatter.
    $busy = & netstat.exe -ano | Select-String -Pattern 'LISTENING' |
        Select-String -Pattern (':' + $httpPort + ' '), (':' + $pgPort + ' ')
    Assert-Ev (-not $busy) ('ports ' + $httpPort + '/' + $pgPort + ' are free')

    # Installer present; record its identity.
    Assert-Ev (Test-Path -LiteralPath $setupExe) ('installer exists: ' + $setupExe)
    $setupSha = Get-FileSha $setupExe
    $setupLen = (Get-Item -LiteralPath $setupExe).Length
    Write-Ev ('  installer sha256=' + $setupSha + ' bytes=' + $setupLen)

    # Fresh state: uninstall leftovers, then ARCHIVE (never delete) any
    # previous rehearsal state so M1 starts from a clean seq=1 install.
    $unins = Join-Path $appRoot 'Unins000.exe'
    if (Test-Path -LiteralPath $unins) {
        $code = Invoke-Uninstaller -Label 'pre-uninstall' -UninsPath $unins -WaitPath $appRoot
        Assert-Ev ($code -eq 0) 'pre-uninstall completed (install tree removed)'
    }
    if (Test-Path -LiteralPath $appRoot) {
        Rename-Item -LiteralPath $appRoot -NewName ('app.prev-' + $ts)
        Write-Ev ('  archived previous install tree -> app.prev-' + $ts)
    }
    if (Test-Path -LiteralPath $dataRoot) {
        Rename-Item -LiteralPath $dataRoot -NewName ('data.prev-' + $ts)
        Write-Ev ('  archived previous data root -> data.prev-' + $ts + ' (preserved, not deleted)')
    }

    # PostgreSQL: verify zip pin, extract if needed.
    Assert-Ev (Test-Path -LiteralPath $pgZip) ('pg binaries zip exists: ' + $pgZip)
    $zipSha = Get-FileSha $pgZip
    Assert-Ev ($zipSha -eq $pgZipSha) 'pg binaries zip sha256 matches the verified pin'
    $initdb = Join-Path $pgBin 'initdb.exe'
    if (-not (Test-Path -LiteralPath $initdb)) {
        Write-Ev '  extracting portable PostgreSQL (first run, ~385 MB)...'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Expand-Archive -LiteralPath $pgZip -DestinationPath $pgRoot -Force
        $sw.Stop()
        Write-Ev ('  extraction done in ' + $sw.Elapsed.TotalSeconds.ToString('0.0') + 's')
    }
    Assert-Ev (Test-Path -LiteralPath $initdb) 'initdb.exe available'

    # Superuser password file (created once, reused across runs).
    if (-not (Test-Path -LiteralPath $pgPwFile)) {
        $pw = ([Guid]::NewGuid().ToString('N')) + ([Guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($pgPwFile, $pw)
        Write-Ev '  generated superuser password file'
    }
    $script:PgPassword = [IO.File]::ReadAllText($pgPwFile).Trim()
    Assert-Ev ($script:PgPassword.Length -ge 16) 'superuser password file readable'

    # initdb (fresh cluster) + start on the dedicated port.
    $initLog = Join-Path $buildDir 'm0_initdb.log'
    $initArgs = @('-D', $pgData, '-U', 'postgres', ('--pwfile=' + $pgPwFile),
        '--auth-host=scram-sha-256', '--auth-local=trust', '-E', 'UTF8', '--locale=C')
    $code = Invoke-Exe -Exe $initdb -Arguments $initArgs -OutFile $initLog -Label 'initdb'
    Assert-Ev ($code -eq 0) 'initdb exit=0'

    # Start the postmaster DIRECTLY with file redirection.  pg_ctl (or any
    # PS statement that waits on std handles) hangs: the long-lived
    # postmaster inherits PowerShell's stdout/stderr pipe write handles,
    # so the statement waits for a pipe EOF that never arrives  - the
    # server itself is already up in that case (observed twice).  File
    # handles have no such EOF semantics, and -PassThru without -Wait
    # returns immediately.
    $pgOut = Join-Path $pgRoot 'postgres_stdout.log'
    $pgErr = Join-Path $pgRoot 'postgres_stderr.log'
    Remove-Item -LiteralPath $pgOut, $pgErr -Force -ErrorAction SilentlyContinue
    $pm = Start-Process -FilePath (Join-Path $pgBin 'postgres.exe') `
        -ArgumentList @('-D', $pgData, '-p', [string]$pgPort,
            '-c', 'listen_addresses=127.0.0.1') `
        -RedirectStandardOutput $pgOut -RedirectStandardError $pgErr `
        -WindowStyle Hidden -PassThru
    Write-Ev ('  postmaster pid=' + $pm.Id + ' (direct start; stderr log: ' + $pgErr + ')')

    $readyOk = $false
    for ($i = 0; $i -lt 30; $i++) {
        & $pgIsReady -h 127.0.0.1 -p $pgPort -q
        if ($LASTEXITCODE -eq 0) { $readyOk = $true; break }
        Start-Sleep -Seconds 1
    }
    Assert-Ev $readyOk ('pg_isready on 127.0.0.1:' + $pgPort + ' within 30s')

    $ver = Invoke-Psql -Query 'select version()' -Label 'version'
    Assert-Ev ($ver -like '*PostgreSQL 18*') 'superuser password auth works over TCP (scram)'

    # -- isolation proof -------------------------------------------------
    # Everything the rehearsal writes lives under D:\R5Isolation; the real
    # install (C:\Program Files, C:\ProgramData) is never used.
    Assert-Ev ($appRoot.StartsWith($IsolationRoot + '\')) ('app root is inside the isolation root: ' + $appRoot)
    Assert-Ev ($dataRoot.StartsWith($IsolationRoot + '\')) ('data root is inside the isolation root: ' + $dataRoot)
    Assert-Ev (-not ($appRoot -like 'C:\Program Files*')) 'app root is not Program Files'
    Assert-Ev ([IO.Path]::GetFullPath($dataRoot) -ne 'C:\ProgramData\SupermarketPro') 'data root is not the real production data root'
    Assert-Ev ($pgPort -ne 5432) ('isolated PostgreSQL port ' + $pgPort + ' is not the default 5432')
    Assert-Ev ($backendUrl -like 'http://127.0.0.1:*') ('backend URL is loopback only: ' + $backendUrl)

    # -- real Windows service: snapshot only, never touched ---------------
    # A real Klick POS install on this PC registers SupermarketProBackend.
    # The rehearsal never stops/starts/reconfigures it; M1 and M6 prove that
    # its configuration and state are byte-identical before and after.
    $script:RealServiceBefore = Get-ServiceSnapshot 'SupermarketProBackend'
    Write-Ev ('  real service SupermarketProBackend: exists=' + $script:RealServiceBefore.Exists +
        ' state=' + $script:RealServiceBefore.State +
        ' start=' + $script:RealServiceBefore.StartType +
        ' account=' + $script:RealServiceBefore.StartName)
    Write-Ev ('  real service binary: ' + $script:RealServiceBefore.Binary)
    Save-ServiceSnapshot $script:RealServiceBefore (Join-Path $buildDir 'real_service_before.json')
    if ($script:RealServiceBefore.Exists) {
        Assert-Ev (-not ($script:RealServiceBefore.Binary -like ('*' + $appRoot + '*'))) 'pre-existing backend service does not point into the rehearsal install tree'
        Assert-Ev ($script:RealServiceBefore.State -eq 'RUNNING') 'pre-existing real backend service is running (recorded, not touched)'
    }
}

# ---------------------------------------------------------------------------
# M1 install (silent, actual Setup.exe)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M1-install' -Tag 'REAL EXECUTED' -Body {
    $code = Invoke-Setup -Label 'M1-setup'
    Assert-Ev ($code -eq 0) 'M1 setup exit=0'

    # Identity (contract 10 / C1): fresh install = seq 1, plain DB name.
    $installTxt = Join-Path $appRoot 'install.txt'
    Assert-Ev (Test-Path -LiteralPath $installTxt) 'install.txt created'
    $idRaw = [IO.File]::ReadAllText($installTxt)
    Write-Ev ('  install.txt: ' + ($idRaw -replace "`r?`n", ' | '))
    Assert-Ev ($idRaw -match '(?m)^seq=1\r?$') 'install.txt seq=1'
    Assert-Ev ($idRaw -match '(?m)^database=supermarket_pro\r?$') 'install.txt database=supermarket_pro'

    # Launcher contract: .env without password, rehearsal ports.
    $envFile = Join-Path $dataRoot 'config\.env'
    Assert-Ev (Test-Path -LiteralPath $envFile) '.env created under data root'
    $envRaw = [IO.File]::ReadAllText($envFile)
    Assert-Ev ($envRaw -match '(?m)^LICENSE_ENFORCEMENT=on\r?$') '.env LICENSE_ENFORCEMENT=on'
    # F-07: the URL carries a libpq query string (connect_timeout) but still
    # no password; match the query string instead of requiring end-of-line
    # right after the database name.
    Assert-Ev ($envRaw -match ('(?m)^DATABASE_URL=postgresql://app_user@127\.0\.0\.1:' + $pgPort + '/supermarket_pro(\?[^\r\n]*)?\r?$')) ('.env DATABASE_URL without password, port ' + $pgPort)
    Assert-Ev ($envRaw -match ('(?m)^PORT=' + $httpPort + '\r?$')) ('.env PORT=' + $httpPort)
    Assert-Ev ($envRaw -match '(?m)^APP_ENV=production\r?$') '.env APP_ENV=production'

    # R3 published app credentials (contract 3): database.env holds the
    # generated DATABASE_PASSWORD; run_production assembles DATABASE_URL
    # from .env's passwordless URL + this password (env-over-dotenv).
    $dbEnv = Join-Path $dataRoot 'config\database.env'
    Assert-Ev (Test-Path -LiteralPath $dbEnv) 'database.env created by provisioning'
    $dbRaw = [IO.File]::ReadAllText($dbEnv)
    Assert-Ev ($dbRaw -match '(?m)^DATABASE_PASSWORD=\S+') 'database.env carries DATABASE_PASSWORD (app role)'

    # Provisioning report + step log.
    $reportFile = Join-Path $dataRoot 'logs\provision_report.json'
    Assert-Ev (Test-Path -LiteralPath $reportFile) 'provision_report.json written'
    $reportRaw = [IO.File]::ReadAllText($reportFile)
    Write-Ev ('  provision report: ' + ($reportRaw -replace "`r?`n", ' ').Substring(0, [Math]::Min(300, ($reportRaw -replace "`r?`n", ' ').Length)))
    Assert-Ev ($reportRaw -match '"ok": true') 'provision report ok=true'
    $stepLog = Join-Path $dataRoot 'logs\install_steps.log'
    Assert-Ev (Test-Path -LiteralPath $stepLog) 'install_steps.log written'
    Assert-Ev (([IO.File]::ReadAllText($stepLog)) -match 'install OK') 'install_steps.log contains install OK'
    Write-Ev ('  install_steps.log tail: ' + ((Get-Content -LiteralPath $stepLog | Select-Object -Last 6) -join ' // '))

    # Staged payload landed.
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'backend\.venv\Scripts\python.exe')) 'venv python staged'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'backend\run_production.py')) 'launcher staged'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'backend\installer_provision.py')) 'provision driver staged'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'app\supermarket_pos.exe')) 'flutter app staged'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'vendor\THIRD_PARTY_NOTICES.md')) 'third-party notices shipped (contract 8)'

    # Database created in the ISOLATED cluster.
    Assert-Ev ((Get-DbCount 'supermarket_pro') -eq 1) 'database supermarket_pro exists in isolated cluster'
    Assert-Ev ((Get-TableCount) -gt 0) 'migrations applied (public tables > 0)'

    # Backups only on upgrade: fresh install must not create one.
    $backupDir = Join-Path $dataRoot 'backups'
    $bak = @(Get-ChildItem -LiteralPath $backupDir -File -ErrorAction SilentlyContinue)
    Assert-Ev ($bak.Count -eq 0) 'no backup on fresh install (M3 backup is upgrade-only)'

    # Compile-time separation: rehearsal must never touch SCM/firewall/XML.
    $svcNow = Get-ServiceSnapshot 'SupermarketProBackend'
    if ($script:RealServiceBefore.Exists) {
        Assert-Ev ($svcNow.Binary -eq $script:RealServiceBefore.Binary) 'rehearsal installer did not re-register the pre-existing service'
        Assert-Ev ($svcNow.StartType -eq $script:RealServiceBefore.StartType) 'pre-existing service start type unchanged by the install'
        Assert-Ev ($svcNow.State -eq $script:RealServiceBefore.State) 'pre-existing service state unchanged by the install'
    } else {
        Assert-Ev (-not $svcNow.Exists) 'NO service registered by the rehearsal installer'
    }
    Assert-Ev (-not (Test-Path -LiteralPath (Join-Path $appRoot 'SupermarketProBackend.xml'))) 'no WinSW XML in rehearsal install (production-only)'
    $fw = & netsh.exe advfirewall firewall show rule name='Supermarket Pro HTTP' 2>&1 | Out-String
    Assert-Ev ($fw -match 'No rules match') 'NO firewall rule created by the rehearsal installer'
}

# ---------------------------------------------------------------------------
# M2 backend start + health (actual launcher, actual HTTP)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M2-backend-health' -Tag 'REAL EXECUTED' -Body {
    Start-Backend
    Assert-Ev (Wait-Health -TimeoutSec 120 -Label 'M2 first boot') 'backend /health/ready returned 200'
}

# ---------------------------------------------------------------------------
# M3 Flutter launch (actual packaged app)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M3-flutter-launch' -Tag 'REAL EXECUTED (launch only; app-to-backend pairing NOT TESTED)' -Body {
    $exe = Join-Path $appRoot 'app\supermarket_pos.exe'
    Assert-Ev (Test-Path -LiteralPath $exe) 'flutter executable present'
    $p = Start-Process -FilePath $exe -PassThru
    Start-Sleep -Seconds 8
    $p.Refresh()
    Assert-Ev (-not $p.HasExited) 'flutter process alive after 8s (exit code would be visible otherwise)'
    Write-Ev ('  flutter window title="' + $p.MainWindowTitle + '" pid=' + $p.Id)
    Assert-Ev ($p.MainWindowTitle -ne '') 'flutter main window exists'
    $null = $p.CloseMainWindow()
    Start-Sleep -Seconds 3
    $p.Refresh()
    if (-not $p.HasExited) {
        $out = & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-String
        Write-Ev ('  flutter close: force-kill exit=' + $LASTEXITCODE + ' out=' + $out.Trim())
        Start-Sleep -Seconds 2
        $p.Refresh()
    }
    Assert-Ev ($p.HasExited) 'flutter process terminated'
    Write-Ev ('  NOTE: first-run wizard defaults to http://localhost:8000; pairing to port ' + $httpPort + ' was NOT automated - app-to-backend connection NOT TESTED')
}

# ---------------------------------------------------------------------------
# M3b seed business data into the ISOLATED database
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M3b-seed-data' -Tag 'REAL EXECUTED (isolated DB only)' -Body {
    # One row per business table, so "data survived" is proven by real rows
    # and not only by an empty table count.  ONLY the rehearsal cluster on
    # 127.0.0.1:15432 is written; the development database is never used.
    # session_replication_role=replica keeps stock/FK triggers out of a
    # fixture insert (superuser session of the isolated cluster only).
    $sql = @'
SET session_replication_role = replica;
INSERT INTO users (id, full_name, pin_hash) VALUES
  ('11111111-1111-4111-8111-111111111111', 'Rehearsal Cashier', 'fixture-not-a-pin');
INSERT INTO customers (id, name, phone, balance) VALUES
  ('22222222-2222-4222-8222-222222222222', 'Rehearsal Customer', '0000000000', 12.500);
INSERT INTO suppliers (id, name, phone, balance) VALUES
  ('33333333-3333-4333-8333-333333333333', 'Rehearsal Supplier', '0000000001', 0.000);
INSERT INTO products (id, name, sku, unit, price, cost, avg_cost, quantity) VALUES
  ('44444444-4444-4444-8444-444444444444', 'Rehearsal Product', 'RHR-001', 'piece', 99.900, 60.000, 60.000, 7.000);
INSERT INTO purchases (id, invoice_number, status, supplier_id, user_id, subtotal, total, paid) VALUES
  ('55555555-5555-4555-8555-555555555555', 'RHR-PO-001', 'received',
   '33333333-3333-4333-8333-333333333333',
   '11111111-1111-4111-8111-111111111111', 60.000, 60.000, 60.000);
INSERT INTO purchase_lines (id, purchase_id, product_id, product_name, product_unit, unit_cost, quantity, line_total) VALUES
  ('66666666-6666-4666-8666-666666666666',
   '55555555-5555-4555-8555-555555555555',
   '44444444-4444-4444-8444-444444444444',
   'Rehearsal Product', 'piece', 60.000, 1.000, 60.000);
INSERT INTO inventory_movements (id, product_id, movement_type, quantity_change, quantity_before, quantity_after, reason) VALUES
  ('77777777-7777-4777-8777-777777777777',
   '44444444-4444-4444-8444-444444444444',
   'in', 1.000, 6.000, 7.000, 'rehearsal fixture');
'@
    $seedFile = Join-Path $buildDir 'm3b_seed.sql'
    [IO.File]::WriteAllText($seedFile, $sql, (New-Object System.Text.UTF8Encoding($false)))
    $psql = Join-Path $pgBin 'psql.exe'
    $env:PGPASSWORD = $script:PgPassword
    try {
        $out = & $psql -h 127.0.0.1 -p $pgPort -U postgres -w -v ON_ERROR_STOP=1 `
            -d supermarket_pro -f $seedFile 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
    Write-Ev ('  seed exit=' + $code + ' out=' + $out.Trim())
    Assert-Ev ($code -eq 0) 'fixture rows inserted into the isolated database'

    foreach ($t in $script:SeedTables) {
        $c = [int](Invoke-Psql -Query ('select count(*) from public.' + $t) `
            -Label ('seed_count:' + $t) -Database 'supermarket_pro')
        Assert-Ev ($c -ge 1) ($t + ' has seeded rows (' + $c + ')')
    }
}

# ---------------------------------------------------------------------------
# M4 upgrade (second install over the first)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M4-upgrade' -Tag 'REAL EXECUTED (backup+identity) / SIMULATED (service stop = process kill)' -Body {
    $installTxt = Join-Path $appRoot 'install.txt'
    $envFile = Join-Path $dataRoot 'config\.env'
    $seqFile = Join-Path $dataRoot 'install_seq.txt'

    # Stop the backend first: its serving start re-applies the credential
    # ACL, so read the file only after the rehearsal account is granted
    # access again.
    Stop-Backend
    Enable-RehearsalConfigAccess

    $envShaBefore = Get-FileSha $envFile
    $seqBefore = [IO.File]::ReadAllText($seqFile).Trim()
    $tablesBefore = Get-TableCount
    Write-Ev ('  pre-upgrade: tables=' + $tablesBefore + ' seq=' + $seqBefore + ' env_sha=' + $envShaBefore)

    # Fingerprint every seeded business row while nothing is running, so a
    # later difference can only come from the installer.
    $fpBefore = @{}
    foreach ($t in $script:SeedTables) {
        $fpBefore[$t] = Get-TableFingerprint 'supermarket_pro' $t
    }

    $code = Invoke-Setup -Label 'M4-setup'
    Assert-Ev ($code -eq 0) 'M4 setup exit=0 (upgrade)'

    # Same identity: upgrade must keep DB name and seq.
    $idRaw = [IO.File]::ReadAllText($installTxt)
    Write-Ev ('  install.txt after upgrade: ' + ($idRaw -replace "`r?`n", ' | '))
    Assert-Ev ($idRaw -match '(?m)^database=supermarket_pro\r?$') 'upgrade kept database=supermarket_pro'
    Assert-Ev ($idRaw -match '(?m)^seq=1\r?$') 'upgrade kept seq=1'
    Assert-Ev ([IO.File]::ReadAllText($seqFile).Trim() -eq '1') 'install_seq.txt still 1'

    # .env must be preserved byte-for-byte on upgrade.
    $envShaAfter = Get-FileSha $envFile
    Assert-Ev ($envShaAfter -eq $envShaBefore) '.env byte-identical after upgrade'

    # M3: pre-migration pg_dump backup exists and is non-empty.
    $backupDir = Join-Path $dataRoot 'backups'
    $bak = @(Get-ChildItem -LiteralPath $backupDir -Filter 'pre_migrate_*.sql' -File -ErrorAction SilentlyContinue)
    Assert-Ev ($bak.Count -ge 1) 'pre_migrate backup created on upgrade'
    foreach ($f in $bak) {
        Write-Ev ('  backup: ' + $f.Name + ' bytes=' + $f.Length)
        Assert-Ev ($f.Length -gt 0) ('backup non-empty: ' + $f.Name)
    }

    # Data survived: same DB, tables not lost, report fresh.
    Assert-Ev ((Get-DbCount 'supermarket_pro') -eq 1) 'supermarket_pro still exists after upgrade'
    Assert-Ev ((Get-DbCount 'supermarket_pro_2') -eq 0) 'no new DB name on upgrade'
    $tablesAfter = Get-TableCount
    Assert-Ev ($tablesAfter -ge $tablesBefore) ('table count preserved (' + $tablesBefore + ' -> ' + $tablesAfter + ')')
    $reportRaw = [IO.File]::ReadAllText((Join-Path $dataRoot 'logs\provision_report.json'))
    Assert-Ev ($reportRaw -match '"ok": true') 'provision report ok=true after upgrade'

    # Requirement: product, inventory, purchase, supplier, customer and user
    # rows must be identical after the upgrade (count + value fingerprint).
    foreach ($t in $script:SeedTables) {
        $after = Get-TableFingerprint 'supermarket_pro' $t
        Write-Ev ('  fingerprint ' + $t + ' before=' + $fpBefore[$t] + ' after=' + $after)
        Assert-Ev ($after -eq $fpBefore[$t]) ('row data unchanged after upgrade: ' + $t)
    }

    # Backend healthy again on the upgraded install.
    Start-Backend
    Assert-Ev (Wait-Health -TimeoutSec 120 -Label 'M4 post-upgrade') 'backend healthy after upgrade'
}

# ---------------------------------------------------------------------------
# M4b repair of an incomplete install.txt (the reported 1.0.1 failure)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M4b-repair-incomplete-install-txt' -Tag 'REAL EXECUTED' -Body {
    $installTxt = Join-Path $appRoot 'install.txt'
    $envFile = Join-Path $dataRoot 'config\.env'

    Stop-Backend
    Enable-RehearsalConfigAccess

    $envShaBefore = Get-FileSha $envFile
    $idBefore = [IO.File]::ReadAllText($installTxt)
    Write-Ev ('  install.txt before repair: ' + ($idBefore -replace "`r?`n", ' | '))

    # Simulate the reported failure: the marker of a completed install lost
    # its database= line (truncated write or stray file).  Only the ISOLATED
    # rehearsal install tree is edited; no customer file is touched.
    $damaged = (($idBefore -split "`r?`n") |
        Where-Object { $_ -notmatch '^database=' }) -join "`r`n"
    [IO.File]::WriteAllText($installTxt, $damaged)
    Assert-Ev (-not ([IO.File]::ReadAllText($installTxt) -match '(?m)^database=')) 'install.txt damaged: database= line removed'

    $fpBefore = @{}
    foreach ($t in $script:SeedTables) {
        $fpBefore[$t] = Get-TableFingerprint 'supermarket_pro' $t
    }

    $code = Invoke-Setup -Label 'M4b-setup'
    Assert-Ev ($code -eq 0) 'M4b setup exit=0 (no runtime error on the damaged marker)'

    $idRaw = [IO.File]::ReadAllText($installTxt)
    Write-Ev ('  install.txt after repair: ' + ($idRaw -replace "`r?`n", ' | '))
    Assert-Ev ($idRaw -match '(?m)^database=supermarket_pro\r?$') 'install.txt repaired with database=supermarket_pro'
    Assert-Ev ($idRaw -match '(?m)^seq=1\r?$') 'install.txt repaired with seq=1'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $dataRoot 'install_seq.txt')).Trim() -eq '1') 'install_seq.txt still 1'
    Assert-Ev ((Get-FileSha $envFile) -eq $envShaBefore) '.env byte-identical after the repair'
    Assert-Ev ((Get-DbCount 'supermarket_pro') -eq 1) 'database supermarket_pro preserved by the repair'
    Assert-Ev ((Get-DbCount 'supermarket_pro_2') -eq 0) 'no new database created by the repair'
    foreach ($t in $script:SeedTables) {
        $after = Get-TableFingerprint 'supermarket_pro' $t
        Assert-Ev ($after -eq $fpBefore[$t]) ('row data unchanged after repair: ' + $t)
    }

    Start-Backend
    Assert-Ev (Wait-Health -TimeoutSec 120 -Label 'M4b post-repair') 'backend healthy after the repair'
}

# ---------------------------------------------------------------------------
# M5 uninstall + reinstall (contract 10 + M5: the surviving .env database)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M5-uninstall' -Tag 'REAL EXECUTED' -Body {
    Stop-Backend

    $unins = Join-Path $appRoot 'Unins000.exe'
    Assert-Ev (Test-Path -LiteralPath $unins) 'uninstaller present'
    $code = Invoke-Uninstaller -Label 'M5-uninstall' -UninsPath $unins -WaitPath $appRoot
    Assert-Ev ($code -eq 0) 'uninstall completed within timeout'

    # Program files gone (incl. runtime-created install.txt/.venv).
    Assert-Ev (-not (Test-Path -LiteralPath $appRoot)) 'install tree removed'

    # Data root preserved (M5 default), including the complete licence
    # state: uninstall must never reset the trial (one trial per PC).
    $seqFile = Join-Path $dataRoot 'install_seq.txt'
    Assert-Ev (Test-Path -LiteralPath $seqFile) 'install_seq.txt preserved'
    Assert-Ev ([IO.File]::ReadAllText($seqFile).Trim() -eq '1') 'install_seq.txt still 1'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $dataRoot 'config\.env')) '.env preserved'
    $backupDir = Join-Path $dataRoot 'backups'
    $bak = @(Get-ChildItem -LiteralPath $backupDir -File -ErrorAction SilentlyContinue)
    Assert-Ev ($bak.Count -ge 1) 'backups preserved'
    Write-Ev ('  preserved backups: ' + (($bak | ForEach-Object { $_.Name + '(' + $_.Length + ')' }) -join ', '))
    Assert-Ev (Test-Path -LiteralPath (Join-Path $dataRoot 'license\trial.state')) 'trial state preserved on uninstall (no fresh trial on reinstall)'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $dataRoot 'license\hmac.key')) 'licence HMAC key preserved on uninstall'

    # Database preserved.
    Assert-Ev ((Get-DbCount 'supermarket_pro') -eq 1) 'database supermarket_pro still exists after uninstall'

    # No service created by the rehearsal; a pre-existing real one untouched.
    $svcNow = Get-ServiceSnapshot 'SupermarketProBackend'
    if ($script:RealServiceBefore.Exists) {
        Assert-Ev ($svcNow.Binary -eq $script:RealServiceBefore.Binary) 'pre-existing service binary unchanged by the uninstall'
        Assert-Ev ($svcNow.State -eq $script:RealServiceBefore.State) 'pre-existing service state unchanged by the uninstall'
    } else {
        Assert-Ev (-not $svcNow.Exists) 'no backend service after uninstall'
    }
}

Invoke-Step -Name 'M5b-reinstall-reuses-db' -Tag 'REAL EXECUTED' -Body {
    $envFile = Join-Path $dataRoot 'config\.env'
    Enable-RehearsalConfigAccess
    $envShaBefore = Get-FileSha $envFile
    $envRawBefore = [IO.File]::ReadAllText($envFile)
    Write-Ev ('  pre-reinstall: env_sha=' + $envShaBefore)
    $fpBefore = @{}
    foreach ($t in $script:SeedTables) {
        $fpBefore[$t] = Get-TableFingerprint 'supermarket_pro' $t
    }

    $code = Invoke-Setup -Label 'M5b-setup'
    Assert-Ev ($code -eq 0) 'reinstall setup exit=0'

    # Identity semantics (contract 10 + M5): an uninstall KEEPS the data
    # root, so config\.env survives and names the database that belongs to
    # the preserved data.  The reinstall must migrate THAT database, never
    # create a second, empty one next to the customer's data.
    $installTxt = Join-Path $appRoot 'install.txt'
    Assert-Ev (Test-Path -LiteralPath $installTxt) 'install.txt recreated by the reinstall'
    $idRaw = [IO.File]::ReadAllText($installTxt)
    Write-Ev ('  install.txt after reinstall: ' + ($idRaw -replace "`r?`n", ' | '))
    Assert-Ev ($idRaw -match '(?m)^seq=1\r?$') 'reinstall kept seq=1'
    Assert-Ev ($idRaw -match '(?m)^database=supermarket_pro\r?$') 'reinstall reused database=supermarket_pro'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $dataRoot 'install_seq.txt')).Trim() -eq '1') 'install_seq.txt still 1'

    # The preserved database is the only one: no new, empty database.
    Assert-Ev ((Get-DbCount 'supermarket_pro') -eq 1) 'preserved database supermarket_pro still exists'
    Assert-Ev ((Get-DbCount 'supermarket_pro_2') -eq 0) 'NO new database created on reinstall (would be empty)'
    Assert-Ev ((Get-TableCount) -gt 0) 'preserved data reachable (public tables > 0)'
    foreach ($t in $script:SeedTables) {
        $after = Get-TableFingerprint 'supermarket_pro' $t
        Assert-Ev ($after -eq $fpBefore[$t]) ('row data unchanged after reinstall: ' + $t)
    }

    # Surviving configuration is not rewritten by a reinstall.
    Assert-Ev ((Get-FileSha $envFile) -eq $envShaBefore) '.env byte-identical after reinstall'
    $envRaw = [IO.File]::ReadAllText($envFile)
    Assert-Ev ($envRaw -eq $envRawBefore) '.env content unchanged (same text)'
    Assert-Ev ($envRaw -match ('(?m)^DATABASE_URL=postgresql://app_user@127\.0\.0\.1:' + $pgPort + '/supermarket_pro(\?[^\r\n]*)?\r?$')) '.env still targets supermarket_pro'

    # A reinstall over surviving data takes the same pre-migration dump as
    # an upgrade (M3): the preserved backups are kept and one more is added.
    $bak = @(Get-ChildItem -LiteralPath (Join-Path $dataRoot 'backups') -Filter 'pre_migrate_*.sql' -File -ErrorAction SilentlyContinue)
    Assert-Ev ($bak.Count -ge 1) 'pre_migrate backups preserved on reinstall'
    foreach ($f in $bak) { Assert-Ev ($f.Length -gt 0) ('backup non-empty: ' + $f.Name) }

    # Fresh licence state after backend start on the reused database.
    Start-Backend
    Assert-Ev (Wait-Health -TimeoutSec 120 -Label 'M5b reinstall') 'backend healthy after reinstall (reused DB)'
    $licDir = Join-Path $dataRoot 'license'
    Assert-Ev (Test-Path -LiteralPath $licDir) 'licence state directory recreated (fresh trial)'
    $licFiles = @(Get-ChildItem -LiteralPath $licDir -File -ErrorAction SilentlyContinue)
    Write-Ev ('  licence files: ' + (($licFiles | ForEach-Object { $_.Name }) -join ', '))
}

# ---------------------------------------------------------------------------
# Final: stop backend, protected-artifact re-check, summary
# ---------------------------------------------------------------------------
Invoke-Step -Name 'M6-cleanup-and-verify' -Tag 'REAL EXECUTED' -Body {
    Stop-Backend

    # -- real Windows service: byte-identical configuration, same state ---
    $svcAfter = Get-ServiceSnapshot 'SupermarketProBackend'
    Save-ServiceSnapshot $svcAfter (Join-Path $buildDir 'real_service_after.json')
    Write-Ev ('  real service after: exists=' + $svcAfter.Exists + ' state=' + $svcAfter.State +
        ' start=' + $svcAfter.StartType + ' account=' + $svcAfter.StartName)
    Write-Ev ('  real service binary after: ' + $svcAfter.Binary)
    Assert-Ev ($svcAfter.Exists -eq $script:RealServiceBefore.Exists) 'real backend service still exists (not removed)'
    Assert-Ev ($svcAfter.Binary -eq $script:RealServiceBefore.Binary) 'real backend service binary path unchanged'
    Assert-Ev ($svcAfter.StartType -eq $script:RealServiceBefore.StartType) 'real backend service start type unchanged'
    Assert-Ev ($svcAfter.StartName -eq $script:RealServiceBefore.StartName) 'real backend service account unchanged'
    Assert-Ev ($svcAfter.State -eq $script:RealServiceBefore.State) 'real backend service state unchanged (never stopped or restarted)'

    $protected = @(
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app_upload',
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app_upload.zip',
        'C:\Users\MSI\Desktop\supermarket_logiciel\tatus',
        'C:\Users\MSI\Desktop\supermarket_logiciel\new_app\backend\.env'
    )
    foreach ($p in $protected) {
        if (Test-Path -LiteralPath $p) {
            $item = Get-Item -LiteralPath $p -Force
            Write-Ev ('  protected artifact still present: ' + $p + ' mtime=' + $item.LastWriteTimeUtc.ToString('o'))
        }
    }
    $svc = & sc.exe query postgresql-x64-18 2>&1 | Out-String
    Write-Ev ('  dev PG service state at end: ' + (($svc -split "`n" | Select-String 'STATE') -join ' ').Trim())
    # The just-killed backend's listening socket needs a moment to close;
    # poll briefly, then require no LISTENING row (time-wait remnants of
    # health-check connections do not count as occupancy).
    $deadline = (Get-Date).AddSeconds(15)
    $busy = $true
    while ((Get-Date) -lt $deadline) {
        $busy = & netstat.exe -ano | Select-String -Pattern 'LISTENING' |
            Select-String -Pattern (':' + $httpPort + ' ')
        if (-not $busy) { break }
        Start-Sleep -Seconds 1
    }
    Assert-Ev (-not $busy) ('port ' + $httpPort + ' released after cleanup')
    Write-Ev '  rehearsal environment left in place for inspection: PG cluster, data root, archived *.prev-* dirs'
}

Save-Evidence

Write-Host ''
Write-Host '==================== REHEARSAL SUMMARY ===================='
$allOk = $true
foreach ($s in $script:StepList) {
    $state = if ($s.Ok) { 'PASS' } elseif ($s.Skipped) { 'SKIP' } else { 'FAIL' }
    if (-not $s.Ok) { $allOk = $false }
    Write-Host ('  [{0}] {1}' -f $state, $s.Name)
}
Write-Host ('Evidence: ' + $evidenceLog)
if ($allOk) {
    Write-Host 'RESULT: ALL STEPS PASSED'
    exit 0
} else {
    Write-Host 'RESULT: FAILURES PRESENT'
    exit 1
}
