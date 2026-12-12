#Requires -Version 5.1
<#
  Installation-identity tests (the six required installation scenarios plus
  three safety cases).  Runs the REAL installer identity logic from
  installer\identity.iss, compiled by Inno Setup into a tiny test host
  (identity_test.iss) that installs nothing.

  Everything happens in a temporary folder:
    * no Program Files, no service, no PostgreSQL, no customer database;
    * no .env or licence key of a real installation is read or written.

  Scenarios
    1  fresh PC                          -> fresh, seq=1, supermarket_pro
    2  app folder exists, no install.txt -> fresh, seq=1
    3  install.txt with valid metadata   -> upgrade, database + seq kept
    4  install.txt without database key  -> reuse the database named by
                                            config\.env, repair install.txt
    5  upgrade from an earlier version   -> upgrade, seq + database kept
    6  interrupted install (.env, no marker) -> reinstall over that database
    4b unidentifiable data               -> STOP with a clear message
    7  install.txt and .env disagree     -> STOP with a clear message

  It also compiles the real setup.iss against a dummy payload, so a broken
  include or Pascal error in the installer script fails this test.

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass `
        -File installer\tests\test_identity.ps1 [-Iscc <path>] [-KeepWork]

  Exit codes: 0 all scenarios passed, 1 a scenario failed, 2 setup error.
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
        'D:\R5Isolation\tools\innosetup-7\ISCC.exe',
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 7\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 7\ISCC.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return ''
}

$isccPath = Find-Iscc
if (-not $isccPath) {
    Write-Host 'SETUP_FAILED: ISCC.exe (Inno Setup compiler) not found; pass -Iscc <path>' -ForegroundColor Red
    exit 2
}
if (-not (Test-Path -LiteralPath $isccPath)) {
    Write-Host ('SETUP_FAILED: ISCC.exe not found: ' + $isccPath) -ForegroundColor Red
    exit 2
}

$here = $PSScriptRoot
$installerDir = Split-Path -Parent $here
$testIss = Join-Path $here 'identity_test.iss'
$setupIss = Join-Path $installerDir 'setup.iss'
$identityIss = Join-Path $installerDir 'identity.iss'
foreach ($p in @($testIss, $setupIss, $identityIss)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host ('SETUP_FAILED: missing ' + $p) -ForegroundColor Red
        exit 2
    }
}

$work = Join-Path $env:TEMP ('klickpos-identity-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
if ($work -match '\s') {
    Write-Host ('SETUP_FAILED: temp path contains a space (ISCC /D values break): ' + $work) -ForegroundColor Red
    exit 2
}
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Passed = 0
$script:Scenarios = 0

function Assert-That([bool]$Cond, [string]$Msg) {
    if ($Cond) {
        $script:Passed++
        Write-Host ('  PASS  ' + $Msg) -ForegroundColor Green
    } else {
        $script:Failures.Add($Msg)
        Write-Host ('  FAIL  ' + $Msg) -ForegroundColor Red
    }
}

function New-Dir([string]$Path) {
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    return $Path
}

function Write-EnvFile([string]$DataRoot, [string]$DbName) {
    $cfg = New-Dir (Join-Path $DataRoot 'config')
    $text = "APP_ENV=production`r`nDATABASE_URL=postgresql://app_user@127.0.0.1:5432/${DbName}?connect_timeout=5`r`n"
    [IO.File]::WriteAllText((Join-Path $cfg '.env'), $text)
}

function Read-Result([string]$Path) {
    $map = @{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            $i = $line.IndexOf('=')
            if ($i -gt 0) { $map[$line.Substring(0, $i)] = $line.Substring($i + 1) }
        }
    }
    return $map
}

# Native compilers write to stderr on failure; that must be reported, not
# turned into a terminating error by $ErrorActionPreference = 'Stop'.
function Invoke-Iscc([string[]]$Arguments) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $text = & $isccPath @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Code = $code; Output = $text }
}

# ── compile the test host ────────────────────────────────────────────────────
Write-Host ('[identity] ISCC: ' + $isccPath)
Write-Host ('[identity] work: ' + $work)
$compiled = Invoke-Iscc @(('/O' + $work), '/Q', $testIss)
if ($compiled.Code -ne 0) {
    Write-Host $compiled.Output
    Write-Host 'SETUP_FAILED: identity_test.iss did not compile (see above)' -ForegroundColor Red
    exit 2
}
$setupExe = Join-Path $work 'identity_test.exe'
if (-not (Test-Path -LiteralPath $setupExe)) {
    Write-Host 'SETUP_FAILED: identity_test.exe was not produced' -ForegroundColor Red
    exit 2
}

# ── scenario runner ──────────────────────────────────────────────────────────
function Invoke-Scenario {
    param(
        [string]$Name,
        [hashtable]$Setup,          # files/dirs to create first
        [hashtable]$Expect,
        [string[]]$ErrorContains = @(),
        [string[]]$MarkerMustContain = @(),
        [string]$MarkerMustNotChange = ''
    )
    $script:Scenarios++
    Write-Host ''
    Write-Host ('==== ' + $Name + ' ====') -ForegroundColor Cyan
    $root = New-Dir (Join-Path $work ('s-' + [guid]::NewGuid().ToString('N').Substring(0, 6)))
    $app = Join-Path $root 'app'
    $data = New-Dir (Join-Path $root 'data')
    $out = Join-Path $root 'result.txt'

    if ($Setup.ContainsKey('Marker')) {
        New-Dir $app | Out-Null
        [IO.File]::WriteAllText((Join-Path $app 'install.txt'), $Setup['Marker'])
    }
    if ($Setup.ContainsKey('AppDir')) { New-Dir $app | Out-Null }
    if ($Setup.ContainsKey('EnvDb')) { Write-EnvFile $data $Setup['EnvDb'] }
    if ($Setup.ContainsKey('PgAdmin')) {
        $cfg = New-Dir (Join-Path $data 'config')
        [IO.File]::WriteAllText((Join-Path $cfg 'pg_admin.env'), "PG_ADMIN_PASSWORD=secret`r`n")
    }
    if ($Setup.ContainsKey('SeqFile')) {
        [IO.File]::WriteAllText((Join-Path $data 'install_seq.txt'), [string]$Setup['SeqFile'])
    }
    if ($Setup.ContainsKey('DataDir')) { New-Dir (Join-Path $data 'data') | Out-Null }

    $markerPath = Join-Path $app 'install.txt'
    $markerBefore = ''
    if (Test-Path -LiteralPath $markerPath) { $markerBefore = [IO.File]::ReadAllText($markerPath) }

    # Existing installations: a surviving .env and customer data must come out
    # of the installer byte-for-byte unchanged (upgrade and refusal alike).
    $envPath = Join-Path $data 'config\.env'
    $envBefore = $null
    if (Test-Path -LiteralPath $envPath) { $envBefore = [IO.File]::ReadAllBytes($envPath) }
    $backupFile = Join-Path $data 'backups\customer_backup.dump'
    if ($Setup.ContainsKey('EnvDb') -or $Setup.ContainsKey('Marker')) {
        New-Dir (Join-Path $data 'backups') | Out-Null
        [IO.File]::WriteAllText($backupFile, 'customer data must survive')
    }

    $argList = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART',
        ('/APPROOT=' + $app), ('/DATAROOT=' + $data), ('/OUT=' + $out))
    & $setupExe @argList | Out-Null
    $code = $LASTEXITCODE

    $r = Read-Result $out
    if ($r.Count -eq 0) {
        Assert-That $false ('test host produced no result (exit ' + $code + ')')
        if (-not $KeepWork) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
        return
    }

    foreach ($k in $Expect.Keys) {
        Assert-That ($r[$k] -eq $Expect[$k]) ($k + '=' + $Expect[$k] + ' (got ' + $r[$k] + ')')
    }
    Assert-That ($r['stable'] -eq '1') 'resolution is idempotent (called twice, same answer)'

    if ($ErrorContains.Count -gt 0) {
        $err = ''
            if (Test-Path -LiteralPath ($out + '.error')) { $err = [IO.File]::ReadAllText($out + '.error') }
        foreach ($needle in $ErrorContains) {
            Assert-That ($err -like ('*' + $needle + '*')) ('message contains: ' + $needle)
        }
        Assert-That ($code -ne 0 -or $r['error'] -eq '1') 'scenario stops instead of installing'
    }

    if ($r['error'] -eq '0') {
        Assert-That (Test-Path -LiteralPath $markerPath) 'install.txt written'
        $marker = ''
        if (Test-Path -LiteralPath $markerPath) { $marker = [IO.File]::ReadAllText($markerPath) }
        foreach ($key in @('seq=', 'database=', 'mode=', 'version=', 'installed=')) {
            # A key that exists with an EMPTY value is still an incomplete
            # marker, so require at least one character after the '='.
            Assert-That ($marker -match ('(?m)^' + [regex]::Escape($key) + '.+$')) ('install.txt has a value for ' + $key)
        }
        foreach ($needle in $MarkerMustContain) {
            Assert-That ($marker -match ('(?m)^' + [regex]::Escape($needle) + '\r?$')) ('install.txt has ' + $needle)
        }
        $seqFile = Join-Path $data 'install_seq.txt'
        Assert-That (Test-Path -LiteralPath $seqFile) 'install_seq.txt written'
        if (Test-Path -LiteralPath $seqFile) {
            Assert-That (([IO.File]::ReadAllText($seqFile)).Trim() -eq $r['seq']) 'install_seq.txt matches seq'
        }
        if ($r['error'] -ne '0') {
            $errText = ''
            if (Test-Path -LiteralPath ($out + '.error')) { $errText = [IO.File]::ReadAllText($out + '.error') }
            Write-Host ('  message: ' + ($errText -replace "`r?`n", ' | '))
        }
    } else {
        Assert-That (-not (Test-Path -LiteralPath ($data + '\install_seq.txt'))) 'nothing committed on a refused install'
        $after = ''
        if (Test-Path -LiteralPath $markerPath) { $after = [IO.File]::ReadAllText($markerPath) }
        Assert-That ($after -eq $markerBefore) 'existing install.txt left untouched'
    }

    if ($MarkerMustNotChange -and (Test-Path -LiteralPath $markerPath)) {
        Assert-That ([IO.File]::ReadAllText($markerPath) -eq $MarkerMustNotChange) 'install.txt unchanged'
    }

    if ($null -ne $envBefore) {
        $envAfter = [IO.File]::ReadAllBytes($envPath)
        $same = ($envAfter.Length -eq $envBefore.Length)
        if ($same) {
            for ($i = 0; $i -lt $envBefore.Length; $i++) {
                if ($envAfter[$i] -ne $envBefore[$i]) { $same = $false; break }
            }
        }
        Assert-That $same 'config\.env left byte-for-byte unchanged'
    }
    if (Test-Path -LiteralPath $backupFile) {
        Assert-That (([IO.File]::ReadAllText($backupFile)) -eq 'customer data must survive') 'existing backup file unchanged'
    } elseif ($Setup.ContainsKey('EnvDb') -or $Setup.ContainsKey('Marker')) {
        Assert-That $false 'existing backup file was deleted'
    }

    if (-not $KeepWork) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

# ── 1. fresh PC ─────────────────────────────────────────────────────────────
Invoke-Scenario -Name '1-fresh-pc (no app folder, no data)' -Setup @{} `
    -Expect @{ error = '0'; upgrade = '0'; reused = '0'; db = 'supermarket_pro'; seq = '1' } `
    -MarkerMustContain @('database=supermarket_pro', 'seq=1', 'mode=TEST')

# ── 2. app folder exists, install.txt missing ───────────────────────────────
Invoke-Scenario -Name '2-app-folder-exists-no-marker' -Setup @{ AppDir = $true } `
    -Expect @{ error = '0'; upgrade = '0'; reused = '0'; db = 'supermarket_pro'; seq = '1' }

# ── 2b. app folder + surviving .env, no marker ──────────────────────────────
Invoke-Scenario -Name '2b-app-folder-and-surviving-env' -Setup @{ AppDir = $true; EnvDb = 'supermarket_pro_5' } `
    -Expect @{ error = '0'; upgrade = '0'; reused = '1'; db = 'supermarket_pro_5'; seq = '1' } `
    -MarkerMustContain @('database=supermarket_pro_5')

# ── 3. valid install.txt ────────────────────────────────────────────────────
$validMarker = "seq=4`r`ndatabase=supermarket_pro_4`r`nmode=PRODUCTION`r`nversion=1.0.0`r`ninstalled=2026-01-01 10:00:00`r`n"
Invoke-Scenario -Name '3-valid-marker (upgrade)' -Setup @{ Marker = $validMarker; EnvDb = 'supermarket_pro_4'; SeqFile = '4' } `
    -Expect @{ error = '0'; upgrade = '1'; reused = '0'; db = 'supermarket_pro_4'; seq = '4' } `
    -MarkerMustContain @('database=supermarket_pro_4', 'seq=4')

# ── 4. install.txt without database key (the reported failure) ──────────────
$brokenMarker = "seq=2`r`nversion=1.0.0`r`nmode=PRODUCTION`r`n"
Invoke-Scenario -Name '4-marker-without-database-key + surviving .env' `
    -Setup @{ Marker = $brokenMarker; EnvDb = 'supermarket_pro_2' } `
    -Expect @{ error = '0'; upgrade = '0'; reused = '1'; db = 'supermarket_pro_2'; seq = '2' } `
    -MarkerMustContain @('database=supermarket_pro_2', 'seq=2')

# ── 5. upgrade from an earlier version (older marker, extra keys) ───────────
$oldMarker = "seq=1`r`ndatabase=supermarket_pro`r`nmode=PRODUCTION`r`nversion=0.9.7`r`ninstalled=2025-11-02 09:00:00`r`nlicence=abc`r`n"
Invoke-Scenario -Name '5-upgrade-from-earlier-version' -Setup @{ Marker = $oldMarker; EnvDb = 'supermarket_pro'; SeqFile = '1' } `
    -Expect @{ error = '0'; upgrade = '1'; reused = '0'; db = 'supermarket_pro'; seq = '1' }

# ── 6. interrupted install: .env written, no marker, no seq file ────────────
Invoke-Scenario -Name '6-interrupted-install (.env only)' -Setup @{ AppDir = $true; EnvDb = 'supermarket_pro_7'; DataDir = $true } `
    -Expect @{ error = '0'; upgrade = '0'; reused = '1'; db = 'supermarket_pro_7'; seq = '1' }

# ── 6b. retry after an early failure: only empty installer folders ──────────
#     CreateDataDirs made data/backups/logs before the first database call,
#     so these folders must NOT block a retry as a fresh install.
Invoke-Scenario -Name '6b-retry-after-early-failure (empty data folders only)' `
    -Setup @{ AppDir = $true; DataDir = $true } `
    -Expect @{ error = '0'; upgrade = '0'; reused = '0'; db = 'supermarket_pro'; seq = '1' }

# ── 4b. unknown metadata + surviving data: refuse, write nothing ────────────
Invoke-Scenario -Name '4b-marker-without-database-key, no database identifiable' `
    -Setup @{ Marker = $brokenMarker; PgAdmin = $true } `
    -Expect @{ error = '1' } `
    -ErrorContains @('install.txt', 'Nothing has been changed on this PC', 'Recovery')

# ── 7. install.txt and .env disagree: refuse, do not choose ─────────────────
Invoke-Scenario -Name '7-marker-and-env-disagree' -Setup @{ Marker = $validMarker; EnvDb = 'supermarket_pro_9' } `
    -Expect @{ error = '1' } `
    -ErrorContains @('cannot continue safely', 'Nothing has been changed on this PC')

# ── compile check of the real setup.iss (dummy payload) ─────────────────────
Write-Host ''
Write-Host '==== 8-setup.iss compiles (dummy payload, no installer kept) ====' -ForegroundColor Cyan
$stage = New-Dir (Join-Path $work 'dummy-stage')
New-Dir (Join-Path $stage 'vendor') | Out-Null
[IO.File]::WriteAllText((Join-Path $stage 'vendor\INSTALL_NOTES.txt'), 'identity test payload')
[IO.File]::WriteAllText((Join-Path $stage 'dummy.txt'), 'identity test payload')
foreach ($mode in @('PRODUCTION', 'REHEARSAL')) {
    $compileDir = New-Dir (Join-Path $work ('setup-compile-' + $mode))
    $r = Invoke-Iscc @(('/D' + $mode), ('/DSTAGE_DIR=' + $stage), ('/O' + $compileDir), '/Q', $setupIss)
    Assert-That ($r.Code -eq 0) ('setup.iss compiles with identity.iss included (' + $mode + ')')
    if ($r.Code -ne 0) { Write-Host $r.Output }
}

# ── summary ─────────────────────────────────────────────────────────────────
Write-Host ''
if ($script:Failures.Count -eq 0) {
    Write-Host ('IDENTITY_TESTS_PASS: ' + $script:Passed + ' checks over ' +
        $script:Scenarios + ' scenario runs (+ 2 setup.iss compile checks)') -ForegroundColor Green
    $result = 0
} else {
    Write-Host ('IDENTITY_TESTS_FAIL: ' + $script:Failures.Count + ' failed check(s)') -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host ('  - ' + $f) -ForegroundColor Red }
    $result = 1
}

if ($KeepWork) {
    Write-Host ('work folder kept: ' + $work)
} else {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
