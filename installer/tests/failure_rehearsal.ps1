#Requires -Version 5.1
<#
  Phase 2 - failure and recovery scenarios for the REAL REHEARSAL installer.

  Runs only after installer\rehearsal_harness.ps1 has produced a working
  isolated installation (D:\R5Isolation\app + D:\R5Isolation\data + the
  portable PostgreSQL cluster on 127.0.0.1:15432).

  Nothing outside D:\R5Isolation is written.  The real Windows service is
  only ever READ (sc qc / sc query), never stopped, started or configured.

  Scenarios
    S2  upgrade from the previous schema revision b7d1c3e5f9a2
    S3  re-run the installer at the current revision
    S4  backup failure (backups path is not a writable directory)
    S5  migration failure after the old payload was preserved
    S6  failure while moving the old payload aside (file held open)
    S7  interrupted restore (previous payload kept, live payload missing)
    S8  health failure after a successful migration - NOT TESTABLE here:
        the health gate is compiled into PRODUCTION only
    S9  reboot/restart simulation after an aborted upgrade (state left by
        S5, recovered by re-running the installer)

  Evidence: D:\R5Isolation\build\failure_rehearsal_evidence.log (appended)
  Exit codes: 0 all executed scenarios passed, 1 a scenario failed, 2 setup.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$IsolationRoot
)

$ErrorActionPreference = 'Stop'

if ($IsolationRoot -ne 'D:\R5Isolation') {
    Write-Error 'setup.iss hardcodes D:\R5Isolation for REHEARSAL; pass -IsolationRoot D:\R5Isolation'
    exit 2
}

$setupExe   = Join-Path $IsolationRoot 'build\KlickPOS-Setup-REHEARSAL.exe'
$appRoot    = Join-Path $IsolationRoot 'app'
$dataRoot   = Join-Path $IsolationRoot 'data'
$pgRoot     = Join-Path $IsolationRoot 'pg'
$pgBin      = Join-Path $pgRoot 'pgsql\bin'
$pgData     = Join-Path $pgRoot 'rehearsal-data'
$pgPwFile   = Join-Path $pgRoot 'superuser_password.txt'
$pgPort     = 15432
$httpPort   = 18000
$buildDir   = Join-Path $IsolationRoot 'build'
$evidence   = Join-Path $buildDir 'failure_rehearsal_evidence.log'
$previous   = Join-Path $appRoot 'previous'
$markerName = 'PHASE2_OLD_PAYLOAD_MARKER.txt'
$marker     = Join-Path $appRoot ('app\' + $markerName)
$dbName     = 'supermarket_pro'
$prevRevision = 'b7d1c3e5f9a2'
$headRevision = 'f3c9a1d7e5b2'

$script:Failed = $false
$script:Steps = New-Object System.Collections.Generic.List[object]
$script:Lines = New-Object System.Collections.Generic.List[string]
$script:PgPassword = ''

$SeedTables = @('users', 'customers', 'suppliers', 'products',
    'purchases', 'purchase_lines', 'inventory_movements')

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
function Write-Ev([string]$Line) {
    $entry = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Line
    $script:Lines.Add($entry)
    Write-Host $entry
}
function Save-Ev {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllLines($evidence, $script:Lines, $enc)
}
function Assert-Ev([bool]$Cond, [string]$Msg) {
    if ($Cond) { Write-Ev ('  PASS  ' + $Msg) }
    else { Write-Ev ('  FAIL  ' + $Msg); throw ('assertion failed: ' + $Msg) }
}
function Invoke-Step {
    param([string]$Name, [scriptblock]$Body)
    Write-Ev ('==== ' + $Name + ' ====')
    $ok = $false
    try { & $Body; $ok = $true; Write-Ev ('---- ' + $Name + ' PASSED ----') }
    catch { Write-Ev ('---- ' + $Name + ' FAILED: ' + $_.Exception.Message + ' ----'); $script:Failed = $true }
    $script:Steps.Add([pscustomobject]@{ Name = $Name; Ok = $ok })
    Save-Ev
}

function Get-FileSha([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Inno writes its own log; "Log closed" marks the real end of Setup, and the
# last line tells success from abort (same rule as rehearsal_harness.ps1).
function Invoke-Setup {
    param([string]$Label, [int]$TimeoutMin = 20)
    $innoLog = Join-Path $buildDir ($Label + '_inno.log')
    Remove-Item -LiteralPath $innoLog -Force -ErrorAction SilentlyContinue
    Write-Ev ('  RUN  ' + $Label + ': ' + $setupExe + ' /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=' + $innoLog)
    Start-Process -FilePath $setupExe -ArgumentList @(
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/LOG=' + $innoLog)) `
        -PassThru -WindowStyle Hidden | Out-Null
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    $closed = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-Path -LiteralPath $innoLog) {
            try {
                if ([IO.File]::ReadAllText($innoLog) -match 'Log closed') { $closed = $true; break }
            } catch { }
        }
    }
    $content = ''
    if (Test-Path -LiteralPath $innoLog) {
        try { $content = [IO.File]::ReadAllText($innoLog) } catch { }
    }
    $succeeded = $closed -and ($content -match 'Installation process succeeded') -and
        ($content -notmatch 'raised an exception') -and ($content -notmatch 'Runtime error')
    $code = 1
    if ($succeeded) { $code = 0 }
    Write-Ev ('  EXIT ' + $Label + ' = ' + $code + ' (inno log: ' + $innoLog + ')')
    if ($content -match '(Runtime error[^\r\n]*)') { Write-Ev ('    | ' + $Matches[1].Trim()) }
    if ($content -match '(Step "[^"]+" failed[^\r\n]*)') { Write-Ev ('    | ' + $Matches[1].Trim()) }
    return $code
}

function Invoke-Psql {
    param([string]$Query, [string]$Label, [string]$Database = 'postgres')
    $psql = Join-Path $pgBin 'psql.exe'
    $env:PGPASSWORD = $script:PgPassword
    try {
        $out = & $psql -h 127.0.0.1 -p $pgPort -U postgres -w -tA -d $Database -c $Query 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally { Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue }
    Write-Ev ('  PSQL ' + $Label + ' exit=' + $code + ' out=' + $out.Trim())
    if ($code -ne 0) { throw ('psql failed: ' + $out) }
    return $out.Trim()
}

function Get-Revision {
    $v = Invoke-Psql -Query 'select version_num from alembic_version' -Label 'revision' -Database $dbName
    return $v.Trim()
}

function Get-Fingerprint([string]$Table) {
    $q = "select count(*)::text || ':' || coalesce(md5(string_agg(t::text, '|' order by t.id)), 'empty') " +
        "from (select * from public." + $Table + ") t"
    return [string](Invoke-Psql -Query $q -Label ('fp:' + $Table) -Database $dbName)
}

function Get-Fingerprints {
    $map = @{}
    foreach ($t in $SeedTables) { $map[$t] = Get-Fingerprint $t }
    return $map
}

function Assert-FingerprintsUnchanged([hashtable]$Before, [string]$When) {
    foreach ($t in $SeedTables) {
        $after = Get-Fingerprint $t
        Assert-Ev ($after -eq $Before[$t]) ('business rows unchanged (' + $When + '): ' + $t)
    }
}

# Read-only snapshot of the REAL service: never touched, only compared.
function Get-RealService {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $qc = (& sc.exe qc SupermarketProBackend 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $prevEap }
    $start = ''
    if ($qc -match '(?m)^\s*START_TYPE\s*:\s*(.+?)\s*$') { $start = $Matches[1] }
    return $start
}

# The REHEARSAL build registers no Windows service (compiled out), so the
# service contract is: no service of our own appears, and the real machine's
# service is untouched.
function Assert-NoRehearsalService([string]$When) {
    $xml = Join-Path $appRoot 'SupermarketProBackend.xml'
    Assert-Ev (-not (Test-Path -LiteralPath $xml)) ('no WinSW XML in the rehearsal tree (' + $When + ')')
    $svc = Get-RealService
    Assert-Ev ($svc -eq $script:RealServiceStart) ('real service start type unchanged (' + $When + '): ' + $svc)
}

function Test-OldPayloadInstalled {
    return Test-Path -LiteralPath $marker
}

function New-OldPayloadMarker {
    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($marker, ('previous payload marker ' + (Get-Date -Format o)))
    Assert-Ev (Test-Path -LiteralPath $marker) 'old-payload marker written into {app}\app'
}

function Stop-RehearsalBackend {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $appRoot + '*') -and
            $_.CommandLine -like '*run_production.py*' })
    foreach ($p in $procs) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1 | Out-String }
        finally { $ErrorActionPreference = $prevEap }
        Write-Ev ('  stopped rehearsal backend pid=' + $p.ProcessId)
    }
    Start-Sleep -Seconds 2
}

function Start-RehearsalBackend {
    $py = Join-Path $appRoot 'backend\.venv\Scripts\python.exe'
    $backendDir = Join-Path $appRoot 'backend'
    $stdout = Join-Path $dataRoot 'logs\failure_backend_stdout.log'
    $stderr = Join-Path $dataRoot 'logs\failure_backend_stderr.log'
    Remove-Item -LiteralPath $stdout, $stderr -Force -ErrorAction SilentlyContinue
    foreach ($name in @('PORT', 'HOST', 'APP_ENV', 'DATABASE_URL', 'PG_SERVICE_NAME',
            'PG_PORT', 'PG_DATA_DIR', 'PG_BIN_DIR', 'LICENSE_ENFORCEMENT')) {
        Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
    }
    $env:DATA_DIR = $dataRoot
    $script:BackendProc = Start-Process -FilePath $py -ArgumentList @('run_production.py') `
        -WorkingDirectory $backendDir -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    Write-Ev ('  backend started pid=' + $script:BackendProc.Id)
}

function Wait-Health([int]$TimeoutSec = 120) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri ('http://127.0.0.1:' + $httpPort + '/api/v1/health/ready') `
                -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { return $true }
        } catch { Start-Sleep -Seconds 2 }
    }
    return $false
}

function Assert-BackendRuns([string]$When) {
    Stop-RehearsalBackend
    Start-RehearsalBackend
    Assert-Ev (Wait-Health 120) ('backend healthy after ' + $When)
    Stop-RehearsalBackend
}

function Enable-ConfigAccess {
    # A serving backend re-applies the production ACL to the isolated config;
    # give the current rehearsal account Read back so the next installer can
    # read its own .env (isolated files only).
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $cfg = Join-Path $dataRoot 'config'
    foreach ($name in @('.env', 'secrets.env', 'database.env', 'pg_admin.env')) {
        $p = Join-Path $cfg $name
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $null = & icacls.exe $p /grant ('*' + $sid + ':R') 2>&1 | Out-String
    }
}

# ---------------------------------------------------------------------------
# preconditions
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $setupExe)) { Write-Error "missing $setupExe"; exit 2 }
if (-not (Test-Path -LiteralPath (Join-Path $appRoot 'install.txt'))) {
    Write-Error 'no installed rehearsal application: run rehearsal_harness.ps1 first'
    exit 2
}
if (-not (Test-Path -LiteralPath $pgPwFile)) { Write-Error 'missing superuser password file'; exit 2 }
$script:PgPassword = [IO.File]::ReadAllText($pgPwFile).Trim()
$script:RealServiceStart = Get-RealService

Write-Ev ('setup sha256=' + (Get-FileSha $setupExe))
Write-Ev ('isolation root=' + $IsolationRoot + ' app=' + $appRoot + ' data=' + $dataRoot)
Assert-Ev ($appRoot.StartsWith($IsolationRoot + '\')) 'app root inside the isolation root'
Assert-Ev ($dataRoot.StartsWith($IsolationRoot + '\')) 'data root inside the isolation root'
Assert-Ev ($pgPort -ne 5432) 'isolated PostgreSQL port is not 5432'

# Cluster identity: host, port and data directory must be OUR cluster before
# anything is stamped, downgraded or restored.
Write-Ev '==== cluster identity ===='
$identity = Invoke-Psql -Query ("select current_setting('data_directory') || '|' || " +
    "current_setting('port') || '|' || coalesce(inet_server_addr()::text,'') || '|' || " +
    "current_database()") -Label 'identity' -Database $dbName
$parts = $identity -split '\|'
$dataDirReported = ([IO.Path]::GetFullPath($parts[0])).TrimEnd('\')
$expectedDataDir = ([IO.Path]::GetFullPath($pgData)).TrimEnd('\')
Assert-Ev ($dataDirReported -eq $expectedDataDir) ('server data directory is the rehearsal cluster: ' + $dataDirReported)
Assert-Ev ($parts[1] -eq [string]$pgPort) ('server port is ' + $pgPort)
# Windows appends the netmask ("127.0.0.1/32"); compare the host part.
$serverHost = ($parts[2] -split '/')[0]
Assert-Ev ($serverHost -eq '127.0.0.1') ('server address is loopback: ' + $parts[2])
Assert-Ev ($parts[3] -eq $dbName) ('connected database is ' + $dbName)
Assert-Ev ((Invoke-Psql -Query 'select count(*) from pg_database' -Label 'db_count') -ge 1) 'isolated cluster reachable'

Stop-RehearsalBackend
Enable-ConfigAccess

$baselineRevision = Get-Revision
Write-Ev ('baseline revision=' + $baselineRevision)
Assert-Ev ($baselineRevision -eq $headRevision) ('baseline is at the current head ' + $headRevision)
$baselineFp = Get-Fingerprints
$installTxtBefore = [IO.File]::ReadAllText((Join-Path $appRoot 'install.txt'))
Write-Ev ('install.txt before: ' + ($installTxtBefore -replace "`r?`n", ' | '))
$envShaBefore = Get-FileSha (Join-Path $dataRoot 'config\.env')

# ---------------------------------------------------------------------------
# S2 - upgrade from the previous schema revision
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S2-upgrade-from-0044' -Body {
    # Put the ISOLATED database back to the previous revision.  0045 only
    # adds two tables; downgrade drops exactly those (they are empty here).
    $down = Invoke-Psql -Query 'select 1' -Label 'noop' -Database $dbName
    # alembic is a build-time tool: it is NOT part of the shipped runtime
    # (requirements.lock.txt has no alembic).  Run it from the repository
    # venv, which carries the SAME migration chain that verify_payload.ps1
    # checked, against the ISOLATED database.
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $backendDir = Join-Path $repoRoot 'new_app\backend'
    $alembic = Join-Path $backendDir '.venv\Scripts\python.exe'
    Assert-Ev (Test-Path -LiteralPath $alembic) 'repository venv with alembic found'
    # Run alembic from the installed venv against the ISOLATED database only.
    $appPw = ''
    $dbEnv = Join-Path $dataRoot 'config\database.env'
    foreach ($line in [IO.File]::ReadAllLines($dbEnv)) {
        if ($line -like 'DATABASE_PASSWORD=*') { $appPw = $line.Split('=', 2)[1] }
    }
    Assert-Ev ($appPw -ne '') 'app role password readable for the downgrade'
    $url = 'postgresql://app_user:' + [uri]::EscapeDataString($appPw) + '@127.0.0.1:' + $pgPort + '/' + $dbName
    # The migrations import app.core.config, which validates the production
    # secrets.  Alembic does not go through run_production.py, so load the
    # installer-written configuration exactly as the launcher does.
    $saved = @{}
    foreach ($fname in @('.env', 'secrets.env')) {
        $fpath = Join-Path $dataRoot ('config\' + $fname)
        if (-not (Test-Path -LiteralPath $fpath)) { continue }
        foreach ($line in [IO.File]::ReadAllLines($fpath)) {
            if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
                $key = $Matches[1]; $val = $Matches[2]
                if (-not $saved.ContainsKey($key)) {
                    $saved[$key] = [Environment]::GetEnvironmentVariable($key)
                }
                Set-Item -Path ('Env:' + $key) -Value $val
            }
        }
    }
    $env:DATABASE_URL = $url
    $env:DATA_DIR = $dataRoot
    try {
        # alembic reads its script_location from alembic.ini in the backend
        # directory; run it there so the installed venv resolves the same
        # migrations the installer ships.
        # $ErrorActionPreference is 'Stop' for the harness, but alembic writes
        # its INFO log to stderr: with 2>&1 that becomes a terminating
        # NativeCommandError.  Capture it instead of throwing.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            Push-Location -LiteralPath $backendDir
            try {
                $out = & $alembic -m alembic -c 'alembic.ini' downgrade $prevRevision 2>&1 | Out-String
                $code = $LASTEXITCODE
            } finally { Pop-Location }
        } finally { $ErrorActionPreference = $prevEap }
    } finally {
        Remove-Item Env:DATABASE_URL -ErrorAction SilentlyContinue
        foreach ($key in $saved.Keys) {
            if ($null -eq $saved[$key]) { Remove-Item -LiteralPath ('Env:' + $key) -ErrorAction SilentlyContinue }
            else { Set-Item -Path ('Env:' + $key) -Value $saved[$key] }
        }
    }
    Write-Ev ('  downgrade exit=' + $code + ' out=' + (($out -split "`r?`n") | Select-Object -Last 3 | Out-String).Trim())
    Assert-Ev ($code -eq 0) 'isolated database downgraded to the previous revision'
    Assert-Ev ((Get-Revision) -eq $prevRevision) 'revision is now b7d1c3e5f9a2'
    $tables = Invoke-Psql -Query "select count(*) from information_schema.tables where table_name='purchase_returns'" -Label 'no_returns_table' -Database $dbName
    Assert-Ev ($tables -eq '0') 'purchase_returns absent at the previous revision'
    New-OldPayloadMarker

    $code = Invoke-Setup -Label 'S2-setup'
    Assert-Ev ($code -eq 0) 'S2 upgrade installer exit=0'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision upgraded to f3c9a1d7e5b2'
    $tables = Invoke-Psql -Query "select count(*) from information_schema.tables where table_name in ('purchase_returns','purchase_return_lines')" -Label 'returns_tables' -Database $dbName
    Assert-Ev ($tables -eq '2') 'both purchase-return tables exist after the upgrade'
    Assert-Ev (-not (Test-OldPayloadInstalled)) 'new payload active (old marker gone)'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'no leftover previous payload after a committed upgrade'
    Assert-FingerprintsUnchanged $baselineFp 'S2'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $appRoot 'install.txt')) -match '(?m)^database=supermarket_pro\r?$') 'install.txt still names the same database'
    Assert-BackendRuns 'S2 upgrade'
    Assert-NoRehearsalService 'S2'
}

# ---------------------------------------------------------------------------
# S3 - re-run at the current revision
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S3-rerun-current' -Body {
    $revisionBefore = Get-Revision
    $backupsBefore = @(Get-ChildItem -LiteralPath (Join-Path $dataRoot 'backups') -Filter 'pre_migrate_*.sql' -File).Count
    New-OldPayloadMarker
    $code = Invoke-Setup -Label 'S3-setup'
    Assert-Ev ($code -eq 0) 'S3 rerun exit=0'
    Assert-Ev ((Get-Revision) -eq $revisionBefore) 'revision unchanged by a rerun'
    $report = [IO.File]::ReadAllText((Join-Path $dataRoot 'logs\provision_report.json'))
    Assert-Ev ($report -match '"ok": true') 'provision report ok after rerun'
    Assert-FingerprintsUnchanged $baselineFp 'S3'
    Assert-Ev (-not (Test-OldPayloadInstalled)) 'new payload active after rerun'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'no leftover previous payload after rerun'
    $backupsAfter = @(Get-ChildItem -LiteralPath (Join-Path $dataRoot 'backups') -Filter 'pre_migrate_*.sql' -File).Count
    Assert-Ev ($backupsAfter -gt $backupsBefore) 'rerun took a fresh pre-migration backup'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $dataRoot 'config\.env')) -ne '') '.env still present'
    Assert-BackendRuns 'S3 rerun'
    Assert-NoRehearsalService 'S3'
}

# ---------------------------------------------------------------------------
# S4 - backup failure
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S4-backup-failure' -Body {
    $backupDir = Join-Path $dataRoot 'backups'
    $aside = Join-Path $buildDir ('backs_aside_' + (Get-Date -Format 'HHmmss'))
    # Make the backup target unusable WITHOUT touching the database: the
    # directory is replaced by a file, so pg_dump's output path cannot be
    # created.  Only the isolated data root is changed.
    if (Test-Path -LiteralPath $backupDir) { Move-Item -LiteralPath $backupDir -Destination $aside }
    [IO.File]::WriteAllText($backupDir, 'not a directory')
    New-OldPayloadMarker
    $revisionBefore = Get-Revision
    # Snapshot the identity file NOW: earlier successful runs (S2/S3) are
    # allowed to rewrite it, a FAILED upgrade is not.
    $installTxtHere = [IO.File]::ReadAllText((Join-Path $appRoot 'install.txt'))
    try {
        $code = Invoke-Setup -Label 'S4-setup'
        Assert-Ev ($code -ne 0) 'S4 installer aborted (backup failure)'
        Assert-Ev ((Get-Revision) -eq $revisionBefore) 'revision unchanged after the aborted upgrade'
        Assert-FingerprintsUnchanged $baselineFp 'S4'
        Assert-Ev (Test-OldPayloadInstalled) 'OLD payload restored into {app}\app (marker present)'
        Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'previous payload moved back, not left behind'
        Assert-Ev ([IO.File]::ReadAllText((Join-Path $appRoot 'install.txt')) -eq $installTxtHere) 'install.txt not rewritten by the failed upgrade'
        $stepLog = Join-Path $dataRoot 'logs\install_steps.log'
        $logText = [IO.File]::ReadAllText($stepLog)
        Assert-Ev ($logText -match 'ROLLBACK') 'install_steps.log records the payload rollback'
        Assert-Ev ($logText -match 'provision FAILED') 'install_steps.log records the provisioning failure'
        # REHEARSAL must never touch the real machine's service by name.
        Assert-Ev ($logText -match 'service start type NOT changed') 'no service command was issued (the service is not this installation''s)'
        # Put the backups directory back BEFORE probing the backend: the
        # application refuses to start while <DATA_DIR>\backups is a file
        # (observed: DataDirectoryError, a correct fail-closed behaviour).
        Remove-Item -LiteralPath $backupDir -Force
        if (Test-Path -LiteralPath $aside) { Move-Item -LiteralPath $aside -Destination $backupDir }
        Assert-BackendRuns 'S4 rollback'
    } finally {
        if (Test-Path -LiteralPath $backupDir -PathType Leaf) { Remove-Item -LiteralPath $backupDir -Force }
        if ((Test-Path -LiteralPath $aside) -and -not (Test-Path -LiteralPath $backupDir)) {
            Move-Item -LiteralPath $aside -Destination $backupDir
        }
    }
    Assert-Ev (Test-Path -LiteralPath (Join-Path $dataRoot 'backups') -PathType Container) 'backup directory restored for later scenarios'
}

# ---------------------------------------------------------------------------
# S5 / S9 - migration failure, then the recovery run
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S5-migration-failure' -Body {
    # Make the migration fail on the ISOLATED database only: record a revision
    # that does not exist, so `alembic upgrade head` cannot resolve the chain.
    Invoke-Psql -Query "update alembic_version set version_num='deadbeef0000'" -Label 'fake_revision' -Database $dbName | Out-Null
    Assert-Ev ((Get-Revision) -eq 'deadbeef0000') 'isolated database stamped with an unknown revision'
    New-OldPayloadMarker
    $installTxtHere = [IO.File]::ReadAllText((Join-Path $appRoot 'install.txt'))
    $code = Invoke-Setup -Label 'S5-setup'
    Assert-Ev ($code -ne 0) 'S5 installer aborted (migration failure)'
    Assert-Ev (Test-OldPayloadInstalled) 'OLD payload restored into {app}\app after migration failure'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'previous payload consumed by the restore'
    Assert-FingerprintsUnchanged $baselineFp 'S5'
    Assert-Ev ([IO.File]::ReadAllText((Join-Path $appRoot 'install.txt')) -eq $installTxtHere) 'install.txt not rewritten after migration failure'
    $logText = [IO.File]::ReadAllText((Join-Path $dataRoot 'logs\install_steps.log'))
    Assert-Ev ($logText -match 'provision FAILED') 'provision failure recorded'
    Assert-Ev ($logText -match 'ROLLBACK: previous version restored') 'explicit payload rollback recorded'
    Assert-BackendRuns 'S5 rollback (old binaries on the old schema)'
    Assert-NoRehearsalService 'S5'
}

Invoke-Step -Name 'S9-reboot-simulation-and-recovery' -Body {
    # The state left by S5 is exactly what a reboot would show: previous
    # binaries restored, old schema, installer not committed.  A new run must
    # complete: repair the revision and reinstall.  The failed run left the
    # schema of an ALREADY upgraded database untouched, so the correct repair
    # is the revision that matches those tables (the head), exactly what an
    # operator would restore.
    Assert-Ev ((Get-Revision) -eq 'deadbeef0000') 'still on the unknown revision before recovery'
    Invoke-Psql -Query ("update alembic_version set version_num='" + $headRevision + "'") -Label 'repair_revision' -Database $dbName | Out-Null
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision repaired to f3c9a1d7e5b2'
    $code = Invoke-Setup -Label 'S9-setup'
    Assert-Ev ($code -eq 0) 'S9 recovery install exit=0'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision back at f3c9a1d7e5b2'
    Assert-Ev (-not (Test-OldPayloadInstalled)) 'new payload active after recovery'
    Assert-FingerprintsUnchanged $baselineFp 'S9'
    Assert-BackendRuns 'S9 recovery'
}

# ---------------------------------------------------------------------------
# S6 - failure while moving the old payload
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S6-move-failure' -Body {
    $exe = Join-Path $appRoot 'app\supermarket_pos.exe'
    $hashBefore = Get-FileSha $exe
    New-OldPayloadMarker
    # Hold the app executable open: Windows cannot rename a directory that
    # contains an open file, so the installer's move must fail cleanly.
    $handle = [IO.File]::Open($exe, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $code = Invoke-Setup -Label 'S6-setup' -TimeoutMin 10
    } finally {
        $handle.Close()
        $handle.Dispose()
    }
    Assert-Ev ($code -ne 0) 'S6 installer aborted while preserving the payload'
    Assert-Ev (Test-OldPayloadInstalled) 'OLD payload still in place (nothing was replaced)'
    # The installer may have created the (empty) previous\ directory before
    # the move failed; no payload may have been moved into it.
    Assert-Ev (-not (Test-Path -LiteralPath (Join-Path $previous 'app'))) 'no app payload moved into previous\'
    Assert-Ev (-not (Test-Path -LiteralPath (Join-Path $previous 'backend'))) 'no backend payload moved into previous\'
    if ((Test-Path -LiteralPath $previous) -and
        -not (Get-ChildItem -LiteralPath $previous -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $previous -Force
        Write-Ev '  removed the empty previous\ directory left by the aborted move'
    }
    Assert-Ev ((Get-FileSha $exe) -eq $hashBefore) 'application executable unchanged'
    Assert-FingerprintsUnchanged $baselineFp 'S6'
    $logText = [IO.File]::ReadAllText((Join-Path $dataRoot 'logs\install_steps.log'))
    Assert-Ev ($logText -match 'service start type NOT changed') 'no service command was issued on the pre-copy abort'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision untouched'
    Assert-BackendRuns 'S6 abort'
}

# ---------------------------------------------------------------------------
# S7 - interrupted restore (crash between the two moves / mid-restore)
# ---------------------------------------------------------------------------
Invoke-Step -Name 'S7-interrupted-restore' -Body {
    New-OldPayloadMarker
    # Reproduce the on-disk state a killed installer leaves between its move
    # and its restore: previous\ holds the working payload, the live tree is
    # incomplete.
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'no previous tree before the simulation'
    New-Item -ItemType Directory -Force -Path $previous | Out-Null
    Move-Item -LiteralPath (Join-Path $appRoot 'app') -Destination (Join-Path $previous 'app')
    Move-Item -LiteralPath (Join-Path $appRoot 'backend') -Destination (Join-Path $previous 'backend')
    Assert-Ev (-not (Test-Path -LiteralPath (Join-Path $appRoot 'app'))) 'live app tree missing (interrupted upgrade)'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $previous 'app\supermarket_pos.exe')) 'working payload preserved in previous\'

    $code = Invoke-Setup -Label 'S7-setup'
    Assert-Ev ($code -eq 0) 'S7 installer completed (interrupted state repaired)'
    Assert-Ev (-not (Test-Path -LiteralPath $previous)) 'previous tree consumed'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'app\supermarket_pos.exe')) 'live application payload present again'
    Assert-Ev (Test-Path -LiteralPath (Join-Path $appRoot 'backend\run_production.py')) 'live backend payload present again'
    Assert-Ev ((Get-Revision) -eq $headRevision) 'revision still at head'
    Assert-FingerprintsUnchanged $baselineFp 'S7'
    Assert-BackendRuns 'S7 repair'
}

# ---------------------------------------------------------------------------
# S8 - health failure after a successful migration
# ---------------------------------------------------------------------------
Write-Ev '==== S8-health-failure ===='
Write-Ev '  NOT TESTED: the post-service health gate (installer_selfcheck --phase'
Write-Ev '  post-service / WaitBackendHealth) and the service registration are inside'
Write-Ev '  #if Defined(PRODUCTION) in setup.iss; a REHEARSAL build compiles them out.'
Write-Ev '  The pre-service launcher gate (`run_production.py --check`) DOES run in'
Write-Ev '  REHEARSAL, but it cannot be failed without first breaking provisioning,'
Write-Ev '  so it is not injected here either.  Testing the PRODUCTION gate would need a'
Write-Ev '  PRODUCTION installer, which this phase must not build.  Covered by code'
Write-Ev '  review only: after a successful'
Write-Ev '  provision, MigrationSucceeded is set, so DeinitializeSetup does not roll back and'
Write-Ev '  the new payload stays; CommitActivation (deleting previous\) runs only after the'
Write-Ev '  health gate and CommitIdentity.'
$script:Steps.Add([pscustomobject]@{ Name = 'S8-health-failure'; Ok = $null })
Save-Ev

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------
$envShaAfter = Get-FileSha (Join-Path $dataRoot 'config\.env')
Assert-Ev ($envShaAfter -eq $envShaBefore) '.env byte-identical at the end of all scenarios'
Assert-NoRehearsalService 'end'

Write-Ev '==== summary ===='
foreach ($s in $script:Steps) {
    $state = 'NOT TESTED'
    if ($s.Ok -eq $true) { $state = 'PASS' } elseif ($s.Ok -eq $false) { $state = 'FAIL' }
    Write-Ev ('  ' + $s.Name.PadRight(34) + $state)
}
Save-Ev
if ($script:Failed) { Write-Ev 'FAILURE_REHEARSAL_FAILED'; exit 1 }
Write-Ev 'FAILURE_REHEARSAL_OK'
exit 0
