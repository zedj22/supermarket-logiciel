#Requires -Version 5.1
<#
  Regression tests for the installer's .env update helper (env_update.iss).

  Compiles the REAL installer\env_update.iss into a tiny test host
  (env_update_test.iss) and exercises it on disposable files only.  It never
  reads or writes a real installation's .env, credentials or database.

  Cases
    1  existing .env ending with CRLF
    2  existing .env ending with LF
    3  existing .env without a final newline
    4  existing file with UTF-8 BOM and non-ASCII text
    5  existing nonblank RESTORE_HELPER_ENABLED value (preserved)
    6  existing blank RESTORE_HELPER_ENABLED value (updated, no duplicate)
    7  missing RESTORE_HELPER_ENABLED (appended, comments/blanks kept)
    8  duplicate keys (target and unrelated)
    9  malformed environment lines (refused, original preserved, no secret leak)
   10  atomic write failure (temporary/backup obstacle; original preserved)
   11  repeated installer runs (idempotent, no duplicate)
   12  full Pydantic Settings validation after the update
       + exact 2026-12-30 incident regression (LOG_LEVEL=INFO / separate helper line)

  Usage:
    powershell -NoProfile -ExecutionPolicy Bypass `
        -File installer\tests\test_env_update.ps1 [-Iscc <path>] [-KeepWork]

  Exit codes: 0 all cases passed, 1 a case failed, 2 setup error.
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
if (-not $isccPath -or -not (Test-Path -LiteralPath $isccPath)) {
    Write-Host 'SETUP_FAILED: ISCC.exe (Inno Setup compiler) not found; pass -Iscc <path>' -ForegroundColor Red
    exit 2
}

$here = $PSScriptRoot
$installerDir = Split-Path -Parent $here
$testIss = Join-Path $here 'env_update_test.iss'
$envUpdateIss = Join-Path $installerDir 'env_update.iss'
$setupIss = Join-Path $installerDir 'setup.iss'
foreach ($p in @($testIss, $envUpdateIss, $setupIss)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host ('SETUP_FAILED: missing ' + $p) -ForegroundColor Red
        exit 2
    }
}

$work = Join-Path $env:TEMP ('klickpos-envtest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
if ($work -match '\s') {
    Write-Host ('SETUP_FAILED: temp path contains a space: ' + $work) -ForegroundColor Red
    exit 2
}
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Passed = 0
$script:Cases = 0

function Assert-That([bool]$Cond, [string]$Msg) {
    if ($Cond) {
        $script:Passed++
        Write-Host ('  PASS  ' + $Msg) -ForegroundColor Green
    } else {
        $script:Failures.Add($Msg)
        Write-Host ('  FAIL  ' + $Msg) -ForegroundColor Red
    }
}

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
$compiled = Invoke-Iscc @(('/O' + $work), '/Q', $testIss)
if ($compiled.Code -ne 0) {
    Write-Host $compiled.Output
    Write-Host 'SETUP_FAILED: env_update_test.iss did not compile' -ForegroundColor Red
    exit 2
}
$hostExe = Join-Path $work 'env_update_test.exe'
if (-not (Test-Path -LiteralPath $hostExe)) {
    Write-Host 'SETUP_FAILED: env_update_test.exe was not produced' -ForegroundColor Red
    exit 2
}

function New-CaseDir([string]$Name) {
    $dir = Join-Path $work ('c-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '-' + $Name)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

function Write-EnvBytes([string]$Path, [byte[]]$Bytes) {
    [IO.File]::WriteAllBytes($Path, $Bytes)
}

function Get-Bytes([string]$Text, [bool]$Bom = $false) {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $body = $utf8.GetBytes($Text)
    if (-not $Bom) { return $body }
    $all = New-Object byte[] ($body.Length + 3)
    $all[0] = 0xEF; $all[1] = 0xBB; $all[2] = 0xBF
    [Array]::Copy($body, 0, $all, 3, $body.Length)
    return $all
}

function Invoke-Host([string]$EnvPath, [string]$OutPath) {
    $args = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART',
        ('/ENV=' + $EnvPath), ('/OUT=' + $OutPath))
    $p = Start-Process -FilePath $hostExe -ArgumentList $args -Wait -PassThru
    $map = @{}
    if (Test-Path -LiteralPath $OutPath) {
        foreach ($line in [IO.File]::ReadAllLines($OutPath)) {
            $i = $line.IndexOf('=')
            if ($i -ge 0) { $map[$line.Substring(0, $i)] = $line.Substring($i + 1) }
        }
    }
    $map['__exit'] = [string]$p.ExitCode
    return $map
}

function Read-Text([string]$Path) {
    return (New-Object System.Text.UTF8Encoding($false)).GetString([IO.File]::ReadAllBytes($Path))
}

function Get-Lines([string]$Path) {
    return [IO.File]::ReadAllText($Path).TrimEnd("`r", "`n") -split "`r`n|`n|`r"
}

function Get-Assignments([string]$Path, [string]$Key) {
    $out = @()
    foreach ($l in (Get-Lines $Path)) {
        if ($l.StartsWith($Key + '=')) { $out += $l.Substring($Key.Length + 1) }
    }
    return $out
}

function Assert-EnvSanity([string]$Path, [string]$Key, [string]$ExpectedValue) {
    $text = Read-Text $Path
    $lines = Get-Lines $Path
    $bad = @($lines | Where-Object { $_ -match ('[A-Z0-9_]+=' + [regex]::Escape($Key) + '=') })
    Assert-That ($bad.Count -eq 0) ('no assignment is concatenated with ' + $Key)
    $vals = @(Get-Assignments $Path $Key)
    Assert-That ($vals.Count -eq 1) ($Key + ' appears exactly once')
    if ($ExpectedValue -ne '') {
        Assert-That ($vals.Count -eq 1 -and $vals[0] -eq $ExpectedValue) ($Key + '=' + $ExpectedValue)
    }
}

# ── 1. CRLF ──────────────────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 1 existing .env ending with CRLF ====' -ForegroundColor Cyan
$d = New-CaseDir 'crlf'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nLOG_LEVEL=INFO`r`n"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'update succeeded and changed file'
Assert-That ((Read-Text $e) -eq ($before + "RESTORE_HELPER_ENABLED=true`r`n")) 'CRLF preserved, new line appended'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'
Assert-EnvSanity $e 'LOG_LEVEL' 'INFO'

# ── 2. LF ────────────────────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 2 existing .env ending with LF ====' -ForegroundColor Cyan
$d = New-CaseDir 'lf'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`nLOG_LEVEL=INFO`n"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'update succeeded and changed file'
Assert-That ((Read-Text $e) -eq ($before + "RESTORE_HELPER_ENABLED=true`n")) 'LF preserved (no CR inserted)'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'
Assert-EnvSanity $e 'LOG_LEVEL' 'INFO'

# ── 3. no final newline ──────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 3 existing .env without a final newline ====' -ForegroundColor Cyan
$d = New-CaseDir 'nonewline'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nLOG_LEVEL=INFO"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'update succeeded and changed file'
Assert-That ((Read-Text $e) -eq ($before + "`r`nRESTORE_HELPER_ENABLED=true`r`n")) 'newline inserted before appended assignment'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'
Assert-EnvSanity $e 'LOG_LEVEL' 'INFO'
# LF-only file without final newline
$e2 = Join-Path $d '.env.lf'; $o2 = Join-Path $d 'out2.txt'
$before2 = "APP_ENV=production`nLOG_LEVEL=INFO"
Write-EnvBytes $e2 (Get-Bytes $before2)
$r2 = Invoke-Host $e2 $o2
Assert-That ($r2['ok'] -eq '1' -and (Read-Text $e2) -eq ($before2 + "`nRESTORE_HELPER_ENABLED=true`n")) 'LF-only file without final newline handled with LF'

# ── 4. UTF-8 BOM + non-ASCII ─────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 4 existing file with UTF-8 BOM ====' -ForegroundColor Cyan
$d = New-CaseDir 'bom'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nSTORE_NAME=Café 東京`r`nLOG_LEVEL=INFO"
Write-EnvBytes $e (Get-Bytes $before $true)
$r = Invoke-Host $e $o
$raw = [IO.File]::ReadAllBytes($e)
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'update succeeded with BOM'
Assert-That ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB -and $raw[2] -eq 0xBF) 'BOM kept at start'
$bomCount = 0
for ($i = 3; $i -lt $raw.Length; $i++) {
    if ($raw[$i - 2] -eq 0xEF -and $raw[$i - 1] -eq 0xBB -and $raw[$i] -eq 0xBF) { $bomCount++ }
}
Assert-That ($bomCount -eq 0) 'no BOM in the middle of the file'
$expected = Get-Bytes ($before + "`r`nRESTORE_HELPER_ENABLED=true`r`n") $true
$same = ($raw.Length -eq $expected.Length)
if ($same) { for ($i = 0; $i -lt $raw.Length; $i++) { if ($raw[$i] -ne $expected[$i]) { $same = $false; break } } }
Assert-That $same 'non-ASCII bytes and BOM preserved exactly'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'

# ── 5. existing nonblank value ───────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 5 existing nonblank RESTORE_HELPER_ENABLED ====' -ForegroundColor Cyan
$d = New-CaseDir 'nonblank'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nRESTORE_HELPER_ENABLED=false`r`nLOG_LEVEL=INFO`r`n"
$beforeBytes = Get-Bytes $before
Write-EnvBytes $e $beforeBytes
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '0') 'update succeeded without change'
$after = [IO.File]::ReadAllBytes($e)
Assert-That ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($beforeBytes)) 'file left byte-for-byte unchanged'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'false'

# ── 6. existing blank value ──────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 6 existing blank RESTORE_HELPER_ENABLED ====' -ForegroundColor Cyan
$d = New-CaseDir 'blank'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nRESTORE_HELPER_ENABLED=`r`nOTHER=keep`r`nLOG_LEVEL=INFO`r`n"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'blank value updated'
Assert-That ((Read-Text $e) -eq "APP_ENV=production`r`nRESTORE_HELPER_ENABLED=true`r`nOTHER=keep`r`nLOG_LEVEL=INFO`r`n") 'value set in place, order preserved'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'

# ── 7. missing key with comments/blanks ──────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 7 missing RESTORE_HELPER_ENABLED ====' -ForegroundColor Cyan
$d = New-CaseDir 'missing'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "# store config`r`n`r`nAPP_ENV=production`r`nLOG_LEVEL=INFO`r`n"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'missing key appended'
Assert-That ((Read-Text $e) -eq ($before + "RESTORE_HELPER_ENABLED=true`r`n")) 'comments and blank line preserved'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'

# ── 8. duplicate keys ────────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 8 duplicate keys ====' -ForegroundColor Cyan
$d = New-CaseDir 'dup'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nRESTORE_HELPER_ENABLED=`r`nOTHER=1`r`nRESTORE_HELPER_ENABLED=false`r`nRESTORE_HELPER_ENABLED=`r`nLOG_LEVEL=INFO`r`n"
Write-EnvBytes $e (Get-Bytes $before)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1' -and $r['changed'] -eq '1') 'duplicate target keys normalised'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'false'
Assert-That ([string]::Join("`n", (Get-Lines $e)) -match 'OTHER=1' -and (Read-Text $e) -match 'LOG_LEVEL=INFO') 'other lines preserved'
$e2 = Join-Path $d '.env2'; $o2 = Join-Path $d 'out2.txt'
$before2 = "APP_ENV=production`r`nFOO=1`r`nFOO=2`r`nLOG_LEVEL=INFO`r`n"
Write-EnvBytes $e2 (Get-Bytes $before2)
$r2 = Invoke-Host $e2 $o2
Assert-That ($r2['ok'] -eq '1') 'unrelated duplicates accepted'
Assert-That (([regex]::Matches((Read-Text $e2), '(?m)^FOO=1\r?$').Count -eq 1) -and ([regex]::Matches((Read-Text $e2), '(?m)^FOO=2\r?$').Count -eq 1)) 'unrelated duplicate lines preserved'
Assert-EnvSanity $e2 'RESTORE_HELPER_ENABLED' 'true'

# ── 9. malformed lines ───────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 9 malformed environment lines ====' -ForegroundColor Cyan
$d = New-CaseDir 'malformed'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nSECRET_TOKEN=TOPSECRETVALUE123`r`nTHIS_IS_NOT_AN_ASSIGNMENT`r`nLOG_LEVEL=INFO`r`n"
$beforeBytes = Get-Bytes $before
Write-EnvBytes $e $beforeBytes
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '0' -and $r['changed'] -eq '0') 'malformed file refused'
Assert-That ($r['error'] -match 'line 3' -and $r['error'] -match 'not a valid') 'error names line 3 without content'
Assert-That ($r['error'] -notmatch 'TOPSECRET') 'error does not leak values/secrets'
$after = [IO.File]::ReadAllBytes($e)
Assert-That ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($beforeBytes)) 'original file left byte-for-byte unchanged'
Assert-That (-not (Test-Path -LiteralPath ($e + '.envnew'))) 'no temporary file left behind'

# ── 10. atomic write failure ─────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 10 atomic write failure ====' -ForegroundColor Cyan
$d = New-CaseDir 'atomic'; $e = Join-Path $d '.env'; $o = Join-Path $d 'out.txt'
$before = "APP_ENV=production`r`nLOG_LEVEL=INFO`r`n"
$beforeBytes = Get-Bytes $before
Write-EnvBytes $e $beforeBytes
New-Item -ItemType Directory -Force -Path ($e + '.envnew') | Out-Null
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '0') 'temporary-file failure reported'
$after = [IO.File]::ReadAllBytes($e)
Assert-That ([Convert]::ToBase64String($after) -eq [Convert]::ToBase64String($beforeBytes)) 'original preserved after temporary-file failure'
Remove-Item -LiteralPath ($e + '.envnew') -Force
New-Item -ItemType Directory -Force -Path ($e + '.envbak') | Out-Null
$r2 = Invoke-Host $e $o
Assert-That ($r2['ok'] -eq '0') 'replace failure reported when backup path is blocked'
$after2 = [IO.File]::ReadAllBytes($e)
Assert-That ([Convert]::ToBase64String($after2) -eq [Convert]::ToBase64String($beforeBytes)) 'original preserved after replace failure'
Assert-That (-not (Test-Path -LiteralPath ($e + '.envnew'))) 'temporary file cleaned after replace failure'

# ── 11. repeated runs ────────────────────────────────────────────────────────
$script:Cases++
Write-Host ''
Write-Host '==== 11 repeated installer runs ====' -ForegroundColor Cyan
$d = New-CaseDir 'repeat'; $e = Join-Path $d '.env'; $o1 = Join-Path $d 'out1.txt'; $o2 = Join-Path $d 'out2.txt'
Write-EnvBytes $e (Get-Bytes "APP_ENV=production`r`nLOG_LEVEL=INFO")
$r1 = Invoke-Host $e $o1
$after1 = [IO.File]::ReadAllBytes($e)
$r2 = Invoke-Host $e $o2
$after2 = [IO.File]::ReadAllBytes($e)
Assert-That ($r1['ok'] -eq '1' -and $r1['changed'] -eq '1') 'first run updates'
Assert-That ($r2['ok'] -eq '1' -and $r2['changed'] -eq '0') 'second run makes no change'
Assert-That ([Convert]::ToBase64String($after1) -eq [Convert]::ToBase64String($after2)) 'second run leaves file identical'
Assert-EnvSanity $e 'RESTORE_HELPER_ENABLED' 'true'

# ── 12. Pydantic Settings validation + exact incident regression ─────────────
$script:Cases++
Write-Host ''
Write-Host '==== 12 Pydantic Settings validation + exact incident ====' -ForegroundColor Cyan
# $installerDir = ...\source\installer -> backend = ...\source\new_app\backend
$backend = Join-Path (Split-Path -Parent $installerDir) 'new_app\backend'
$py = Join-Path $work 'validate_settings.py'
$pyText = @'
import json
from app.core.config import Settings
s = Settings()
print(json.dumps({
    "LOG_LEVEL": s.LOG_LEVEL,
    "RESTORE_HELPER_ENABLED": bool(s.RESTORE_HELPER_ENABLED),
}))
'@
[IO.File]::WriteAllText($py, $pyText, (New-Object System.Text.UTF8Encoding($false)))

function Invoke-SettingsValidation([string]$DataDir) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'python'
    $psi.Arguments = '"' + $py + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $drop = @('APP_ENV','APP_SECRET_KEY','JWT_SECRET_KEY','DATABASE_URL','LICENSE_STATE_DIR',
              'LICENSE_ENFORCEMENT','LICENSE_VERIFICATION_KEYS_FILE','LICENSE_TRUST_PROFILE',
              'TRIAL_DAYS','DATA_DIR','LOG_DIR','LOG_LEVEL','LOG_FILE_ENABLED','HOST','PORT',
              'LAN_MODE','DISCOVERY_ENABLED','RESTORE_HELPER_ENABLED','SERVER_ID')
    foreach ($k in @($psi.EnvironmentVariables.Keys)) {
        if ($drop -contains $k) { $psi.EnvironmentVariables.Remove($k) }
    }
    $psi.EnvironmentVariables['DATA_DIR'] = $DataDir
    $psi.EnvironmentVariables['PYTHONPATH'] = $backend
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    $json = $null
    try { $json = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $p.ExitCode; Stdout = $out; Stderr = $err; Json = $json }
}

# 12a normal no-final-newline fixture
$dataRoot = New-CaseDir 'pydantic'; $cfg = Join-Path $dataRoot 'config'
New-Item -ItemType Directory -Force -Path $cfg | Out-Null
$e = Join-Path $cfg '.env'; $o = Join-Path $dataRoot 'out.txt'
$fixture = @(
    'APP_ENV=production',
    'DATABASE_URL=postgresql://app_user@127.0.0.1:5432/supermarket_pro_envtest?connect_timeout=5',
    'APP_SECRET_KEY=env-test-secret-key-0123456789abcdef',
    'JWT_SECRET_KEY=env-test-jwt-key-0123456789abcdef',
    'LICENSE_ENFORCEMENT=on',
    'TRIAL_DAYS=10',
    'LOG_LEVEL=INFO'
) -join "`r`n"
Write-EnvBytes $e (Get-Bytes $fixture)
$r = Invoke-Host $e $o
Assert-That ($r['ok'] -eq '1') 'fixture updated'
$v = Invoke-SettingsValidation $dataRoot
Assert-That ($v.Code -eq 0) ('Settings() validates after update (exit ' + $v.Code + ')')
if ($v.Code -ne 0) { Write-Host $v.Stderr }
Assert-That ($null -ne $v.Json -and $v.Json.LOG_LEVEL -eq 'INFO') 'Settings parsed LOG_LEVEL=INFO'
Assert-That ($null -ne $v.Json -and $v.Json.RESTORE_HELPER_ENABLED -eq $true) 'Settings parsed RESTORE_HELPER_ENABLED=true'

# 12b exact incident: ValueError input was LOG_LEVEL='INFORESTORE_HELPER_ENABLED=true'
$dataRoot2 = New-CaseDir 'incident'; $cfg2 = Join-Path $dataRoot2 'config'
New-Item -ItemType Directory -Force -Path $cfg2 | Out-Null
$e2 = Join-Path $cfg2 '.env'; $o2 = Join-Path $dataRoot2 'out.txt'
$incident = @(
    'APP_ENV=production',
    'DATABASE_URL=postgresql://app_user@127.0.0.1:5432/supermarket_pro_envtest?connect_timeout=5',
    'APP_SECRET_KEY=env-test-secret-key-0123456789abcdef',
    'JWT_SECRET_KEY=env-test-jwt-key-0123456789abcdef',
    'LICENSE_ENFORCEMENT=on',
    'TRIAL_DAYS=10',
    'LOG_LEVEL=INFORESTORE_HELPER_ENABLED=true'
) -join "`r`n"
Write-EnvBytes $e2 (Get-Bytes ($incident + "`r`n"))
$r2 = Invoke-Host $e2 $o2
Assert-That ($r2['ok'] -eq '1') 'incident .env repaired'
Assert-That ($r2['status'] -match 'repaired') 'repair is logged'
$text2 = Read-Text $e2
Assert-That ($text2 -match '(?m)^LOG_LEVEL=INFO\r?$') 'incident file now has LOG_LEVEL=INFO on its own line'
Assert-That ($text2 -match '(?m)^RESTORE_HELPER_ENABLED=true\r?$') 'incident file now has RESTORE_HELPER_ENABLED=true on its own line'
Assert-That ($text2 -notmatch 'INFORESTORE') 'concatenated token no longer present'
Assert-EnvSanity $e2 'RESTORE_HELPER_ENABLED' 'true'
Assert-EnvSanity $e2 'LOG_LEVEL' 'INFO'
$v2 = Invoke-SettingsValidation $dataRoot2
Assert-That ($v2.Code -eq 0) ('Settings() validates repaired incident file (exit ' + $v2.Code + ')')
if ($v2.Code -ne 0) { Write-Host $v2.Stderr }
Assert-That ($null -ne $v2.Json -and $v2.Json.LOG_LEVEL -eq 'INFO' -and $v2.Json.RESTORE_HELPER_ENABLED -eq $true) 'incident parsed: LOG_LEVEL=INFO, RESTORE_HELPER_ENABLED=true'

# ── summary ──────────────────────────────────────────────────────────────────
Write-Host ''
if ($script:Failures.Count -eq 0) {
    Write-Host ('ENV_UPDATE_TESTS_PASS: ' + $script:Passed + ' checks over ' + $script:Cases + ' cases') -ForegroundColor Green
    $result = 0
} else {
    Write-Host ('ENV_UPDATE_TESTS_FAIL: ' + $script:Failures.Count + ' failed check(s)') -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host ('  - ' + $f) -ForegroundColor Red }
    $result = 1
}

if ($KeepWork) {
    Write-Host ('work folder kept: ' + $work)
} else {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
