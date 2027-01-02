<#
.SYNOPSIS
  Render the restore helper WinSW service definition for this install.

.DESCRIPTION
  Reads KlickPOSRestoreHelper.xml (canonical defaults), replaces the
  install/data paths and the Python executable, optionally adds a
  <depend> on the PostgreSQL service, and validates the XML before
  writing.  Never edits the repository template.

  The service account is LocalService (or a dedicated account name passed
  as domain\user); the backend stays on its own account so the named-pipe
  ACL can name exactly one client SID.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutFile,
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [Parameter(Mandatory = $true)][string]$DataDir,
    [string]$PythonExe = '',
    [string]$Template = '',
    [string]$PgService = '',
    [string]$ServiceName = 'KlickPOSRestoreHelper',
    [string]$ServiceAccount = 'NT AUTHORITY\LocalService'
)

$ErrorActionPreference = 'Stop'

if (-not $Template) {
    $Template = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'KlickPOSRestoreHelper.xml'
}
$TEMPLATE_INSTALL = 'C:\Program Files\Supermarket Pro'
$TEMPLATE_DATA = 'C:\ProgramData\SupermarketPro'

if (-not (Test-Path -LiteralPath $Template)) {
    throw "render_helper_service_xml: template not found: $Template"
}
foreach ($p in @($InstallDir, $DataDir)) {
    if (-not $p -or -not [System.IO.Path]::IsPathRooted($p)) {
        throw "render_helper_service_xml: '$p' is not an absolute path"
    }
}
if ($DataDir.TrimEnd('\').StartsWith($InstallDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "render_helper_service_xml: the data root must not live inside the installation tree"
}
if ($ServiceName -notmatch '^[A-Za-z0-9_.-]{1,64}$') {
    throw "render_helper_service_xml: invalid service name '$ServiceName'"
}
if ($ServiceAccount -notmatch '^(NT AUTHORITY\\[A-Za-z]+|[A-Za-z0-9_.-]+\\[A-Za-z0-9_.$-]+)$') {
    throw "render_helper_service_xml: invalid service account '$ServiceAccount'"
}

$install = $InstallDir.TrimEnd('\')
$data = $DataDir.TrimEnd('\')
$python = if ($PythonExe) { $PythonExe } else { Join-Path $install 'backend\.venv\Scripts\python.exe' }

$xml = [System.IO.File]::ReadAllText($Template, [System.Text.Encoding]::UTF8)
$before = $xml
$xml = $xml.Replace($TEMPLATE_INSTALL, $install)
$xml = $xml.Replace($TEMPLATE_DATA, $data)
if ($xml -eq $before) {
    throw 'render_helper_service_xml: no template path was substituted (template drifted)'
}

$exeMatch = [regex]::Match($xml, '<executable>[^<]*</executable>')
if (-not $exeMatch.Success) { throw 'render_helper_service_xml: template has no <executable>' }
$xml = $xml.Remove($exeMatch.Index, $exeMatch.Length).Insert(
    $exeMatch.Index, "<executable>$python</executable>")

$idMatch = [regex]::Match($xml, '<id>[^<]*</id>')
if (-not $idMatch.Success) { throw 'render_helper_service_xml: template has no <id>' }
$xml = $xml.Remove($idMatch.Index, $idMatch.Length).Insert($idMatch.Index, "<id>$ServiceName</id>")

$domain = 'NT AUTHORITY'
$user = $ServiceAccount
if ($ServiceAccount.Contains('\')) {
    $parts = $ServiceAccount.Split('\', 2)
    $domain = $parts[0]
    $user = $parts[1]
}
$accountMatch = [regex]::Match($xml, '(?s)<serviceaccount>.*?</serviceaccount>')
if ($accountMatch.Success) {
    $xml = $xml.Remove($accountMatch.Index, $accountMatch.Length).Insert(
        $accountMatch.Index,
        "<serviceaccount><domain>$domain</domain><user>$user</user></serviceaccount>")
}

if ($PgService) {
    if ($xml -notmatch '</service>') { throw 'render_helper_service_xml: no </service>' }
    $xml = $xml.Replace('</service>', "  <depend>$PgService</depend>`r`n</service>")
}

$doc = New-Object System.Xml.XmlDocument
$doc.LoadXml($xml)
$parent = Split-Path -Parent $OutFile
if (-not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
}
[System.IO.File]::WriteAllText($OutFile, $xml, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "[helper] rendered $OutFile (service=$ServiceName account=$ServiceAccount)"
exit 0
