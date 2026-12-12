<#
  Phase 2 helper: bring the isolated rehearsal install back to a committed
  state after an interrupted run, then hand over to failure_rehearsal.ps1.

  Only D:\R5Isolation is touched.  The real Windows service is never used.
#>
[CmdletBinding()]
param([string]$IsolationRoot = 'D:\R5Isolation')

$ErrorActionPreference = 'Stop'
$setupExe = Join-Path $IsolationRoot 'build\KlickPOS-Setup-REHEARSAL.exe'
$innoLog  = Join-Path $IsolationRoot 'build\phase2_bootstrap_inno.log'
$pgBin    = Join-Path $IsolationRoot 'pg\pgsql\bin'
$pwFile   = Join-Path $IsolationRoot 'pg\superuser_password.txt'
$pw       = [IO.File]::ReadAllText($pwFile).Trim()

function Get-Revision {
    $env:PGPASSWORD = $pw
    try {
        $out = & (Join-Path $pgBin 'psql.exe') -h 127.0.0.1 -p 15432 -U postgres -w -tA `
            -d supermarket_pro -c 'select version_num from alembic_version' 2>&1 | Out-String
    } finally { Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue }
    return $out.Trim()
}

# A killed harness run can leave a setup process behind; stop only setups
# that live inside the isolation root.
$stale = @(Get-CimInstance Win32_Process -Filter "Name='KlickPOS-Setup-REHEARSAL.exe'" |
    Where-Object { $_.ExecutablePath -like 'D:\R5Isolation\*' })
foreach ($p in $stale) {
    Write-Host ('stopping stale setup pid=' + $p.ProcessId)
    $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1
}

Write-Host ('revision before: ' + (Get-Revision))
Remove-Item -LiteralPath $innoLog -Force -ErrorAction SilentlyContinue
Write-Host 'running the installer to reach a committed state...'
Start-Process -FilePath $setupExe -ArgumentList @(
    '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', ('/LOG=' + $innoLog)) `
    -PassThru -WindowStyle Hidden | Out-Null
$deadline = (Get-Date).AddMinutes(30)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    if (Test-Path -LiteralPath $innoLog) {
        try {
            if ([IO.File]::ReadAllText($innoLog) -match 'Log closed') { break }
        } catch { }   # Inno keeps its log locked while it runs
    }
}
$text = ''
for ($i = 0; $i -lt 10 -and $text -eq ''; $i++) {
    try { $text = [IO.File]::ReadAllText($innoLog) } catch { Start-Sleep -Seconds 2 }
}
if ($text -notmatch 'Installation process succeeded') {
    Write-Host 'BOOTSTRAP_FAILED: installer did not succeed'
    Write-Host (($text -split "`r?`n") | Select-Object -Last 12)
    exit 1
}
Write-Host ('revision after: ' + (Get-Revision))
Write-Host ('previous payload present: ' + (Test-Path -LiteralPath (Join-Path $IsolationRoot 'app\previous')))
exit 0
