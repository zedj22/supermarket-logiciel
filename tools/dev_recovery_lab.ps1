<#
.SYNOPSIS
    THROWAWAY development lab for the KlickPOS PostgreSQL recovery watchdog.

.DESCRIPTION
    Creates a completely isolated PostgreSQL 18 instance and Windows service
    so the automatic-recovery code can be exercised end to end WITHOUT ever
    touching the machine's real PostgreSQL service (`postgresql-x64-18`) or
    the production backend on port 8000.

    Hard-coded, enforced invariants (the script refuses to run otherwise):

        service name   klickpos-lab-pg
        port           55432            (never 5432, never 8000)
        data dir       %TEMP%\klickpos_recovery_lab\
        database       klickpos_lab

    It only ever runs StartServiceW against the lab service and only ever
    grants ONE ACE, `(A;;LCRP;;;<SID>)` - SERVICE_START + SERVICE_QUERY_STATUS
    - on that lab service.

    YOU run this yourself, elevated, and only when you intend to test:

        powershell -NoProfile -ExecutionPolicy Bypass `
            -File tools\dev_recovery_lab.ps1 -Action Setup
        ...
        powershell -NoProfile -ExecutionPolicy Bypass `
            -File tools\dev_recovery_lab.ps1 -Action Teardown

    Actions: Setup | Teardown | Status | Stop | Kill

        Stop   graceful `sc stop` of the lab service (the normal outage)
        Kill   force-kill postgres.exe of the LAB data dir only, leaving a
               stale postmaster.pid (simulates a crash)
        Status service / port / ACE / process overview (read-only)

    The development backend must then be started with the environment block
    printed by Setup (process environment only - never edit .env).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Setup', 'Teardown', 'Status', 'Stop', 'Kill')]
    [string]$Action,

    # PostgreSQL 18 binaries. Auto-detected from Program Files when omitted.
    [string]$PgBinDir,

    # SID that receives the LCRP ACE. Defaults to the current interactive
    # user, because the development backend runs as that user (unelevated).
    [string]$AccountSid,

    # Run the throwaway service as Network Service instead of LocalSystem.
    # NOTE: the data directory is then unreadable (it lives in your profile);
    # prefer the default LocalSystem for the lab.
    [switch]$RunAsNetworkService,

    # Print the exact commands and do nothing (no elevation needed).
    [switch]$DryRun,

    # Alias of -DryRun for familiarity.
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'

# -- Enforced constants --
$ServiceName = 'klickpos-lab-pg'
$LabPort = 55432
$LabDb = 'klickpos_lab'
$LabRoot = Join-Path $env:TEMP 'klickpos_recovery_lab'
$DataDir = Join-Path $LabRoot 'data'
$LogDir = Join-Path $LabRoot 'logs'
$AcePattern = '(A;;LCRP;;;'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$BackendDir = Join-Path $RepoRoot 'new_app\backend'

# -- Safety guards --

function Assert-LabServiceName {
    if ($ServiceName -ne 'klickpos-lab-pg') {
        throw "Refusing to act: service name '$ServiceName' is not the lab service."
    }
    if ($ServiceName -eq 'postgresql-x64-18') {
        throw 'Refusing to act: the shared development PostgreSQL is out of scope.'
    }
}

function Test-NoReparsePoint([string]$Path, [string]$Root) {
    # Walk from the target up to the lab root; a junction/symlink anywhere on
    # the way could redirect a delete outside the lab.
    $current = [IO.Path]::GetFullPath($Path)
    $stop = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    while ($true) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                return $false
            }
        }
        if ([string]::Equals($current.TrimEnd('\', '/'), $stop, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $current) { break }
        $current = $parent
    }
    return $true
}

function Test-LabPath([string]$Path, [string]$Root = $LabRoot) {
    # True for the lab root itself and anything below it; false for siblings
    # with the same prefix (klickpos_recovery_lab2), traversal and reparse
    # points.  Comparison is on normalized full paths, case-insensitive.
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Root)) {
        return $false
    }
    foreach ($segment in ($Path -split '[\\/]')) {
        if ($segment -eq '..') { return $false }
    }
    try {
        $full = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
        $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    } catch {
        return $false
    }
    $inside = [string]::Equals($full, $rootFull, [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
    if (-not $inside) { return $false }
    try {
        return (Test-NoReparsePoint -Path $full -Root $rootFull)
    } catch {
        return $false
    }
}

function Assert-LabPath([string]$Path, [string]$Root = $LabRoot) {
    if (-not (Test-LabPath -Path $Path -Root $Root)) {
        $full = try { [IO.Path]::GetFullPath($Path) } catch { $Path }
        throw "Refusing to touch '$full': outside the lab directory '$Root'."
    }
}

function Assert-LabRoot {
    # The lab can only ever live directly under this session's TEMP.
    $expected = [IO.Path]::GetFullPath((Join-Path $env:TEMP 'klickpos_recovery_lab'))
    $actual = [IO.Path]::GetFullPath($LabRoot)
    if (-not [string]::Equals($actual, $expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to act outside the lab root: '$actual' != '$expected'."
    }
}

function Assert-LabPort {
    if ($LabPort -in @(5432, 8000)) {
        throw "Refusing to use protected port $LabPort."
    }
}

function Assert-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This action needs an elevated PowerShell (Run as administrator). The script itself never elevates.'
    }
}

function Test-ServiceExists {
    return $null -ne (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)
}

function Wait-ServiceState([string]$Desired, [int]$TimeoutSeconds = 40) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($null -eq $svc) { return $true }
        if ($svc.Status.ToString() -eq $Desired) { return $true }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Get-ServiceDacl {
    $sd = (sc.exe sdshow $ServiceName) -join ''
    if ([string]::IsNullOrWhiteSpace($sd)) { throw "Could not read the DACL of $ServiceName." }
    return $sd
}

function Add-LabAce([string]$Sid) {
    # Returns True only when this call actually changed the DACL.
    $sd = Get-ServiceDacl
    if ($sd.Contains("(A;;LCRP;;;$Sid)")) {
        Write-Host "ACE already present for $Sid (idempotent)."
        return $false
    }
    $sIndex = $sd.IndexOf('S:')
    $dacl = if ($sIndex -ge 0) { $sd.Substring(0, $sIndex) } else { $sd }
    $sacl = if ($sIndex -ge 0) { $sd.Substring($sIndex) } else { '' }
    if (-not $dacl.StartsWith('D:')) { throw 'Unexpected SDDL: no DACL section.' }
    $newSd = $dacl + "(A;;LCRP;;;$Sid)" + $sacl
    sc.exe sdset $ServiceName $newSd | Out-Null
    $check = Get-ServiceDacl
    if (-not $check.Contains("(A;;LCRP;;;$Sid)")) {
        throw 'ACE verification failed: the descriptor does not contain the expected entry.'
    }
    Write-Host "Granted (A;;LCRP;;;$Sid) on $ServiceName only."
    return $true
}

function Remove-LabAce([string]$Sid) {
    if (-not (Test-ServiceExists)) { return }
    $sd = Get-ServiceDacl
    $entry = "(A;;LCRP;;;$Sid)"
    if (-not $sd.Contains($entry)) { return }
    $newSd = $sd.Replace($entry, '')
    sc.exe sdset $ServiceName $newSd | Out-Null
    Write-Host "Removed $entry from $ServiceName."
}

function Resolve-PgBin {
    if ($PgBinDir) {
        if (-not (Test-Path (Join-Path $PgBinDir 'initdb.exe'))) {
            throw "initdb.exe not found in '$PgBinDir'."
        }
        return $PgBinDir
    }
    $candidates = @()
    $installRoot = 'C:\Program Files\PostgreSQL'
    if (Test-Path $installRoot) {
        $candidates += Get-ChildItem $installRoot -Directory |
            Sort-Object { [int]($_.Name -replace '\D', '0') } -Descending |
            ForEach-Object { Join-Path $_.FullName 'bin' }
    }
    $candidates += Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin' -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { $_.FullName }
    foreach ($candidate in $candidates) {
        if (Test-Path (Join-Path $candidate 'initdb.exe')) { return $candidate }
    }
    throw 'PostgreSQL 18 bin directory not found. Pass -PgBinDir "C:\Program Files\PostgreSQL\18\bin".'
}

function Get-CurrentUserSid {
    return ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
}

function Assert-PortFree {
    $busy = Get-NetTCPConnection -LocalPort $LabPort -State Listen -ErrorAction SilentlyContinue
    if ($busy) {
        throw "Port $LabPort is already in use (PID $($busy[0].OwningProcess)). Refusing to continue."
    }
}

function Get-InitdbArguments([string]$DataDir) {
    # Argument ARRAYS, never one assembled string: PowerShell quotes each
    # element for the native call, so spaces in %TEMP% paths are safe.
    return ,@('-D', $DataDir, '-U', 'postgres', '--encoding=UTF8', '--locale=C', '--auth=trust')
}

function Get-RegisterArguments([string]$ServiceName, [string]$DataDir, [switch]$RunAsNetworkService) {
    # PostgreSQL owns the service layout (`pg_ctl runservice -D ...`); let its
    # own registration tool build the binPath instead of hand-assembling one
    # for sc.exe (that produced ERROR_INVALID_COMMAND_LINE 1639).
    $arguments = @('register', '-N', $ServiceName, '-D', $DataDir, '-S', 'demand', '-w')
    if ($RunAsNetworkService) {
        $arguments += @('-U', 'NT AUTHORITY\NetworkService')
    }
    return ,$arguments
}

function Format-CommandLine([string]$Exe, [string[]]$Arguments) {
    $parts = @($Exe) + @($Arguments)
    $quoted = foreach ($part in $parts) {
        if ($part -match '[\s"]') { '"' + ($part -replace '"', '\"') + '"' } else { $part }
    }
    return ($quoted -join ' ')
}

function Remove-LabService {
    if (-not (Test-ServiceExists)) { return }
    sc.exe stop $ServiceName 2>$null | Out-Null
    [void](Wait-ServiceState 'Stopped' 20)
    sc.exe delete $ServiceName 2>$null | Out-Null
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline -and (Test-ServiceExists)) { Start-Sleep -Milliseconds 400 }
}

function Show-EnvBlock {
    Write-Host ''
    Write-Host '-- Start the development backend with these PROCESS environment variables --'
    Write-Host '   (do NOT edit .env; copy/paste into the same PowerShell window)'
    Write-Host ''
    Write-Host "`$env:DATABASE_URL      = 'postgresql+psycopg2://postgres@127.0.0.1:$LabPort/$LabDb'"
    Write-Host "`$env:APP_ENV           = 'development'"
    Write-Host "`$env:PORT              = '8010'"
    Write-Host "`$env:PG_SERVICE_NAME   = '$ServiceName'"
    Write-Host "`$env:PG_DATA_DIR       = '$DataDir'"
    Write-Host '   (copy this verbatim: the elevated window may see another TEMP)'
    Write-Host "`$env:PG_PORT           = '$LabPort'"
    Write-Host "`$env:DEV_RECOVERY_LAB  = '1'"
    Write-Host ''
    Write-Host ('   cd ' + $BackendDir)
    Write-Host '   .venv\Scripts\python.exe -m uvicorn app.main:app --host 127.0.0.1 --port 8010'
    Write-Host ''
    Write-Host '   The watchdog refuses to start unless PG_SERVICE_NAME is in the PROCESS'
    Write-Host '   environment, starts with klickpos-lab-, DEV_RECOVERY_LAB=1 and PORT != 8000.'
    Write-Host ''
}

# -- Actions --

function Invoke-Setup {
    Assert-LabServiceName
    Assert-LabPort
    Assert-LabRoot
    Assert-LabPath $DataDir
    # -DryRun touches nothing, so it does not require elevation.
    if (-not ($DryRun -or $WhatIf)) { Assert-Elevated }
    $serviceExisted = Test-ServiceExists
    $clusterInitialized = Test-Path (Join-Path $DataDir 'PG_VERSION')
    # A re-run over an existing lab already listens on the lab port.
    if (-not $clusterInitialized) { Assert-PortFree }

    $pgBin = Resolve-PgBin
    $initdb = Join-Path $pgBin 'initdb.exe'
    $pgCtl = Join-Path $pgBin 'pg_ctl.exe'
    $initdbArgs = Get-InitdbArguments -DataDir $DataDir
    $registerArgs = Get-RegisterArguments -ServiceName $ServiceName -DataDir $DataDir `
        -RunAsNetworkService:$RunAsNetworkService

    if ($DryRun -or $WhatIf) {
        Write-Host "PostgreSQL binaries: $pgBin"
        Write-Host "Lab root           : $LabRoot"
        Write-Host ''
        Write-Host 'DRY RUN - nothing is created, modified, started or stopped.' -ForegroundColor Yellow
        Write-Host ('  ' + (Format-CommandLine $initdb $initdbArgs))
        Write-Host ('  ' + (Format-CommandLine $pgCtl $registerArgs))
        Write-Host (Format-CommandLine 'sc.exe' @('description', $ServiceName, 'KlickPOS recovery LAB (throwaway)'))
        Write-Host "  grant (A;;LCRP;;;<SID>) on $ServiceName only"
        Write-Host (Format-CommandLine 'sc.exe' @('start', $ServiceName))
        Write-Host "  createdb -h 127.0.0.1 -p $LabPort -U postgres $LabDb"
        Write-Host "  alembic upgrade head  (DATABASE_URL on port $LabPort)"
        Write-Host '  python -m app.core.rbac_bootstrap --apply  (RBAC seed; users untouched)'
        Write-Host ''
        Write-Host 'Service registration uses pg_ctl register, never a hand-built sc create binPath.'
        Show-EnvBlock
        return
    }

    $accountSidToUse = if ($AccountSid) { $AccountSid } else { Get-CurrentUserSid }
    $createdService = $false
    $createdDataDir = $false
    $aceAdded = $false

    Write-Host "PostgreSQL binaries: $pgBin"
    Write-Host "Lab root           : $LabRoot"

    try {
        if (-not (Test-Path (Join-Path $DataDir 'PG_VERSION'))) {
            if ((Test-Path $DataDir) -and
                (@(Get-ChildItem -LiteralPath $DataDir -Force | Select-Object -First 1).Count -gt 0)) {
                throw "Data directory $DataDir exists but is not an initialized cluster. Run -Action Teardown first."
            }
            if (-not (Test-Path $DataDir)) {
                New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
            }
            Write-Host 'initdb (trust auth, local-only, port 55432)...'
            & $initdb @initdbArgs
            if ($LASTEXITCODE -ne 0) { throw "initdb failed with exit code $LASTEXITCODE." }
            $createdDataDir = $true
            Add-Content -Path (Join-Path $DataDir 'postgresql.conf') -Value @"
# KlickPOS recovery lab (throwaway)
port = $LabPort
listen_addresses = '127.0.0.1'
logging_collector = off
"@
        }

        if ($serviceExisted) {
            Write-Host "Service $ServiceName already registered (idempotent); reusing it."
        } else {
            Write-Host 'Registering the service with pg_ctl (LocalSystem unless -RunAsNetworkService)...'
            & $pgCtl @registerArgs
            if ($LASTEXITCODE -ne 0) {
                throw "pg_ctl register failed with exit code $LASTEXITCODE."
            }
            $createdService = $true
        }
        sc.exe description $ServiceName 'KlickPOS recovery LAB (throwaway, remove with dev_recovery_lab.ps1 -Action Teardown)' | Out-Null

        $aceAdded = Add-LabAce $accountSidToUse

        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($null -eq $svc) { throw "Service $ServiceName disappeared after registration." }
        if ($svc.Status.ToString() -ne 'Running') {
            Write-Host 'Starting the lab service...'
            Start-Service -Name $ServiceName
        } else {
            Write-Host 'The lab service is already running (idempotent).'
        }
        if (-not (Wait-ServiceState 'Running' 40)) { throw 'The lab service did not reach Running.' }

        $ready = $false
        for ($i = 0; $i -lt 30; $i++) {
            & (Join-Path $pgBin 'pg_isready.exe') -h 127.0.0.1 -p $LabPort -U postgres *> $null
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $ready) { throw 'The lab PostgreSQL is not accepting connections.' }

        $dbExists = & (Join-Path $pgBin 'psql.exe') -h 127.0.0.1 -p $LabPort -U postgres -tAc `
            "SELECT 1 FROM pg_database WHERE datname = '$LabDb'"
        if ($dbExists -ne '1') {
            & (Join-Path $pgBin 'createdb.exe') -h 127.0.0.1 -p $LabPort -U postgres $LabDb
            if ($LASTEXITCODE -ne 0) { throw 'createdb failed.' }
        }

        Write-Host 'Running the application migrations against the lab database...'
        $env:DATABASE_URL = "postgresql+psycopg2://postgres@127.0.0.1:$LabPort/$LabDb"
        Push-Location $BackendDir
        try {
            & '.venv\Scripts\python.exe' -m alembic upgrade head
            if ($LASTEXITCODE -ne 0) { throw "alembic failed with exit code $LASTEXITCODE." }
        } finally {
            Pop-Location
        }

        # A freshly migrated database has NO roles and NO permissions: the
        # migrations create the tables, the seed fills them.  Without this
        # the first administrator can log in but every page is denied.
        # --apply writes only roles/permissions/role_permissions; the users
        # table (and therefore every pin_hash) is never touched.
        Write-Host 'Seeding the RBAC catalog (roles/permissions; users untouched)...'
        Push-Location $BackendDir
        try {
            & '.venv\Scripts\python.exe' -m app.core.rbac_bootstrap --apply
            if ($LASTEXITCODE -ne 0) { throw "rbac_bootstrap failed with exit code $LASTEXITCODE." }
        } finally {
            Pop-Location
        }
    } catch {
        Write-Host ''
        Write-Host "Setup failed: $($_.Exception.Message)" -ForegroundColor Red
        if ($aceAdded) {
            try { Remove-LabAce $accountSidToUse; Write-Host 'Rollback: removed the lab ACE.' } catch { Write-Host "Rollback: ACE removal failed: $($_.Exception.Message)" }
        }
        if ($createdService) {
            try { Remove-LabService; Write-Host 'Rollback: removed the lab service.' } catch { Write-Host "Rollback: service removal failed: $($_.Exception.Message)" }
        }
        if ($createdDataDir -and (Test-Path $DataDir)) {
            try {
                Assert-LabPath $DataDir
                Remove-Item -LiteralPath $LabRoot -Recurse -Force
                Write-Host 'Rollback: removed the lab data directory.'
            } catch { Write-Host "Rollback: data removal failed: $($_.Exception.Message)" }
        }
        throw
    }

    Write-Host ''
    Write-Host 'Lab is ready.' -ForegroundColor Green
    Write-Host "  service : $ServiceName (LocalSystem unless -RunAsNetworkService)"
    Write-Host "  data    : $DataDir"
    Write-Host "  port    : $LabPort"
    Show-EnvBlock
}

function Invoke-Teardown {
    Assert-LabServiceName
    Assert-LabRoot
    if ($DryRun -or $WhatIf) {
        Write-Host 'DRY RUN - nothing is stopped, deleted or modified.' -ForegroundColor Yellow
        Write-Host "  stop and delete service $ServiceName (if registered)"
        Write-Host "  remove the (A;;LCRP;;;<SID>) entry from $ServiceName only"
        Write-Host "  remove $LabRoot (root allowed; nothing outside it)"
        return
    }
    Assert-Elevated
    if (Test-ServiceExists) {
        if ($AccountSid) { Remove-LabAce $AccountSid }
        Remove-LabService
        if (Test-ServiceExists) { throw 'The lab service is still registered; close any handle and retry.' }
        Write-Host "Service $ServiceName removed."
    } else {
        Write-Host "Service $ServiceName is not registered."
    }

    if (Test-Path $LabRoot) {
        Assert-LabPath $LabRoot
        Remove-Item -LiteralPath $LabRoot -Recurse -Force
        Write-Host "Removed $LabRoot."
    }
    # The temporary DATABASE_URL never leaves this process.
    Remove-Item Env:\DATABASE_URL -ErrorAction SilentlyContinue
    Write-Host 'Teardown complete: no lab service, no lab data, no lab ACE.' -ForegroundColor Green
}

function Invoke-Status {
    Assert-LabServiceName
    Assert-LabRoot
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($null -eq $svc) {
        Write-Host "Service ${ServiceName}: not registered."
    } else {
        Write-Host ("Service {0}: {1}" -f $ServiceName, $svc.Status)
        $sd = Get-ServiceDacl
        $sid = if ($AccountSid) { $AccountSid } else { Get-CurrentUserSid }
        Write-Host ("LCRP ACE for {0}: {1}" -f $sid, $sd.Contains("(A;;LCRP;;;$sid)"))
    }
    $listener = Get-NetTCPConnection -LocalPort $LabPort -State Listen -ErrorAction SilentlyContinue
    Write-Host ("Port {0}: {1}" -f $LabPort, $(if ($listener) { "LISTENING (PID $($listener[0].OwningProcess))" } else { 'free' }))
    $procs = Get-CimInstance Win32_Process -Filter "Name='postgres.exe'" |
        Where-Object { $_.CommandLine -like "*$DataDir*" }
    Write-Host ("Lab postgres.exe processes: {0}" -f @($procs).Count)
    foreach ($p in $procs) { Write-Host ("  PID {0}" -f $p.ProcessId) }
    Write-Host ("Data dir: {0} (exists: {1})" -f $DataDir, (Test-Path $DataDir))
    $pidFile = Join-Path $DataDir 'postmaster.pid'
    Write-Host ("Stale postmaster.pid present: {0}" -f (Test-Path $pidFile))
}

function Invoke-Stop {
    Assert-LabServiceName
    Assert-LabRoot
    if ($DryRun -or $WhatIf) {
        Write-Host "DRY RUN - would stop service $ServiceName only." -ForegroundColor Yellow
        return
    }
    Assert-Elevated
    if (-not (Test-ServiceExists)) { throw "Service $ServiceName is not registered." }
    sc.exe stop $ServiceName | Out-Null
    if (-not (Wait-ServiceState 'Stopped' 40)) { throw 'The lab service did not stop.' }
    Write-Host "Service $ServiceName stopped (graceful)."
}

function Invoke-Kill {
    Assert-LabServiceName
    Assert-LabRoot
    Assert-LabPath $DataDir
    if ($DryRun -or $WhatIf) {
        Write-Host "DRY RUN - would force-kill postgres.exe processes whose command line contains $DataDir." -ForegroundColor Yellow
        return
    }
    Assert-Elevated
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='postgres.exe'" |
        Where-Object { $_.CommandLine -like "*$DataDir*" })
    if ($procs.Count -eq 0) { throw 'No lab postgres.exe process found (is the service running?).' }
    foreach ($p in $procs) {
        Write-Host ("Killing lab postgres.exe PID {0}" -f $p.ProcessId)
        Stop-Process -Id $p.ProcessId -Force
    }
    Write-Host 'Killed. A stale postmaster.pid usually remains - this is the crash scenario.'
}

# Library mode for tests: dot-source the functions, never run an action.
if ($env:KLICKPOS_LAB_LIB -eq '1') { return }

switch ($Action) {
    'Setup'    { Invoke-Setup }
    'Teardown' { Invoke-Teardown }
    'Status'   { Invoke-Status }
    'Stop'     { Invoke-Stop }
    'Kill'     { Invoke-Kill }
}

