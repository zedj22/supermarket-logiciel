; Klick POS — Windows Desktop installer (R5)
;
; Build modes — EXACTLY ONE of these is passed by build_installer.ps1:
;   ISCC /DREHEARSAL  /DSTAGE_DIR=... setup.iss   -> KlickPOS-Setup-REHEARSAL.exe
;   ISCC /DPRODUCTION /DSTAGE_DIR=... setup.iss   -> KlickPOS-Setup.exe
;
; The rehearsal behaviour is compiled OUT of a production build (design §6):
; a production installer cannot reach the isolated paths, ports or the
; --rehearse-instance provisioning shim even if someone edits .env.

#if Defined(REHEARSAL) && Defined(PRODUCTION)
  #error REHEARSAL and PRODUCTION are mutually exclusive
#endif
#if !Defined(REHEARSAL) && !Defined(PRODUCTION)
  #error a build mode must be selected explicitly (define REHEARSAL or PRODUCTION)
#endif
#ifndef STAGE_DIR
  #error STAGE_DIR must point at the staged payload directory
#endif

#define MyAppName "Klick POS"
#define MyAppVersion "1.0.6"
#define MyAppPublisher "Klick POS"
; F-09 single switch for the WinSW service account.  Change this ONE value
; to "LocalSystem" and rebuild to fall back to the account every build before
; F-09 actually ran as (the <serviceaccount> block is then removed, which is
; WinSW's documented LocalSystem default).  Nothing else has to move: the ACL
; scripts grant SYSTEM Full control as well as NetworkService Modify.
#define ServiceAccountMode "NetworkService"

#if Defined(REHEARSAL)
  #define ModeTag "REHEARSAL"
  #define OutName "KlickPOS-Setup-REHEARSAL"
  ; Phase 2.1: the rehearsal build registers its OWN service so the health
  ; gate and the service path can be exercised without touching the real
  ; Klick POS service.  Unique name, isolated binary, LocalSystem account
  ; (no stored password), isolated data root.
  #define ServiceName "SupermarketProBackendHelperRehearsal"
  #define ServiceAccountForInstall "LocalSystem"
  #define AppIdGuid "{{7C4E9B2A-5D1F-4A63-9E88-2B6D1F7A4C21}"
  #define HttpPort "18000"
  #define PgPort "15432"
  ; Isolated PostgreSQL service used only by the Rehearsal environment.
  ; The Rehearsal backend depends on it when that service exists.
  #define RehearsalPgServiceName "KlickPOSRehearsalPostgres"
  ; Optional build-time test variant: install the REHEARSAL build into the
  ; older R5Isolation rehearsal tree (used only for the actual 1.0.5 package
  ; upgrade test). Production builds ignore this define completely.
  #if Defined(REHEARSAL_ISO_ROOT)
    #define InstallDir "D:\R5Isolation\app"
    #define DataDir "D:\R5Isolation\data"
    #define PgBinDir "D:\R5Isolation\pg\pgsql\bin"
    #define AdminPwFile "D:\R5Isolation\pg\superuser_password.txt"
  #else
    #define InstallDir "D:\R5HelperRehearsal\app"
    #define DataDir "D:\R5HelperRehearsal\data"
    #define PgBinDir "D:\R5HelperRehearsal\pg\pgsql\bin"
    #define AdminPwFile "D:\R5HelperRehearsal\pg\superuser_password.txt"
  #endif
#else
  #define ModeTag "PRODUCTION"
  #define OutName "KlickPOS-Setup"
  #define ServiceName "SupermarketProBackend"
  #define ServiceAccountForInstall ServiceAccountMode
  #define AppIdGuid "{{9E41A7C2-5B3F-4D18-B6E9-0C5A2F7D3301}"
  #define InstallDir "{autopf}\Supermarket Pro"
  #define DataDir "{commonappdata}\SupermarketPro"
  #define HttpPort "8000"
  #define PgPort "5432"
  #define PgInstallDir "{autopf}\SupermarketPro\PostgreSQL\18"
  ; The Windows service name of the PostgreSQL instance THIS product
  ; installs (EDB derives it from the installation directory).  "Our own
  ; server" detection uses this name AND PgInstallDir above, by existence
  ; only — never localized service names or state words.
  #define PgServiceName "postgresql-supermarketpro-18"
  #define PgDataDir "{commonappdata}\SupermarketPro\postgres\data"
  #define PgInstallerName "postgresql-18.6-5-windows-x64.exe"
  #define PgInstallerSha "227e2bc08091b4c2b8338c7d61b11d057f895711480b006f90bfcfcd2410a58a"
  ; R6 contract 7: official Microsoft VC++ 2015-2022 x64 redistributable
  ; (aka.ms/vs/17/release/vc_redist.x64.exe, FileVersion 14.44.35211.0,
  ;  Authenticode Valid / CN=Microsoft Corporation).  See R6 evidence
  ;  D:\R5HelperRehearsal\R6\evidence\VC_RUNTIME_DECISION.md.
  #define VcRedistName "vc_redist.x64.exe"
  #define VcRedistSha "CC0FF0EB1DC3F5188AE6300FAEF32BF5BEEBA4BDD6E8E445A9184072096B713B"
#endif

[Setup]
AppId={#AppIdGuid}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={#InstallDir}
#if Defined(REHEARSAL)
  ; Rehearsal trees must never inherit an InstallLocation from the registry:
  ; another Rehearsal tree (R5Isolation test package, or an earlier tree)
  ; shares the Rehearsal AppId and would redirect this install into the wrong
  ; tree (observed 2027-01-01: D:\R5HelperRehearsal build went to
  ; D:\R5Isolation\app).  Always use the compiled isolated DefaultDirName.
  UsePreviousAppDir=no
#endif
DefaultGroupName={#MyAppName}
DisableDirPage=yes
DisableProgramGroupPage=yes
#if Defined(REHEARSAL)
PrivilegesRequired=lowest
#else
PrivilegesRequired=admin
#endif
OutputBaseFilename={#OutName}
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
SetupLogging=yes
UninstallDisplayName={#MyAppName}
UninstallDisplayIcon={app}\app\supermarket_pos.exe
; P10: pre-install information (80 mm receipt-printer driver, ports, data
; paths). Third-party licences stay staged in vendor\THIRD_PARTY_NOTICES.md.
InfoBeforeFile={#STAGE_DIR}\vendor\INSTALL_NOTES.txt
VersionInfoVersion={#MyAppVersion}
VersionInfoProductVersion={#MyAppVersion}

[Files]
Source: "{#STAGE_DIR}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Tasks]
; F-08: the desktop client is never started by anything today (no Startup
; entry, no Run key — verified on a real PC), so the operator has to find the
; icon after every logon while the backend is already starting.  This task is
; OPTIONAL and unchecked by default; it creates one shortcut in the shared
; Startup folder, never a Run-key entry.
Name: "autostart"; Description: "Start {#MyAppName} automatically when Windows starts (recommended on the till PC)"; GroupDescription: "Startup:"; Flags: unchecked

[Icons]
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\app\supermarket_pos.exe"; WorkingDir: "{app}\app"
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\app\supermarket_pos.exe"; WorkingDir: "{app}\app"
; Shared Startup folder (all users) — an admin install's per-user Startup
; folder would belong to the installing account, not the cashier's.
Name: "{commonstartup}\{#MyAppName}"; Filename: "{app}\app\supermarket_pos.exe"; WorkingDir: "{app}\app"; Tasks: autostart

[UninstallDelete]
; The uninstall log only knows the [Files] entries.  Runtime-created
; files inside the install tree (.venv, pip bytecode, install.txt,
; the WinSW XML copy) must go with it — install.txt in particular MUST
; leave, or a reinstall would be mistaken for an upgrade (contract 10).
; The whole install tree is program files by contract (R1): every
; writable state lives under the data root and survives uninstall (M5).
Type: filesandordirs; Name: "{app}"

[Code]
{ Inno has no built-in environment setter; Exec'd children (venv, pip,
  installer_provision, run_production --check) inherit whatever this
  process has, so DATA_DIR must land here first. }
function SetEnvironmentVariable(lpName: String; lpValue: String): Boolean;
external 'SetEnvironmentVariableW@kernel32.dll stdcall';

var
  StepLog: string;
  { Wizard page for the maintenance (superuser) password of a PostgreSQL
    server that already exists on this PC (reuse path). }
  { Inno Setup 7 still exposes the wizard page as TInputQueryWizardPage;
    the short TInputQueryPage alias is not defined by its Pascal Script. }
  PgAdminPage: TInputQueryWizardPage;
  PgAdminPassword: string;
  PgDbList: string;
  { Cached readiness detection (ShouldSkipPage is called repeatedly). }
  PgDetectDone: Boolean;
  PgDetectResult: Boolean;
  { True once the wizard authenticated against the existing server: the
    backend then plans from THAT endpoint instead of rediscovering. }
  PgAdminVerified: Boolean;
  { PostgresBinDir() cached before ProvisionArgs needs it (functions may
    only be called after their definition in this script). }
  PgBinDirRun: string;
  { True when the post-install self-check (ACLs or health) failed: the
    wizard must never then say the installation succeeded. }
  SelfCheckFailed: Boolean;
  SelfCheckReason: string;
  { Cached decision for the maintenance-password page: computed ONCE from
    the server itself (a real psql login), never from a stored guess. }
  PgPageNeededDone: Boolean;
  PgPageNeeded: Boolean;
  { True only when the server rejected the password stored in
    config\pg_admin.env: the single case in which this product's own
    PostgreSQL is ever asked about. }
  PgStoredRejected: Boolean;
  { Cached <depend> target (computed once: SCM/WMI queries are not free). }
  PgDepResolved: string;
  PgDepResolvedDone: Boolean;
  { H2: the last working payload, preserved across an upgrade. }
  RollbackDir: string;
  RollbackPrepared: Boolean;
  HelperStoppedForReplace: Boolean;
  { True once the migration completed: from then on the NEW binaries must
    stay active, because the database schema is already the new one. }
  MigrationSucceeded: Boolean;
  { Phase 3: the pre-migration step refused to run (for example an
    unverifiable backup).  Setup must then exit with a failure code even
    though the wizard's error box is suppressed. }
  MigrationBlocked: Boolean;
  { True only when identity was committed: the install is complete. }
  ActivationCommitted: Boolean;
  { True when a failed step already restored the previous payload, so the
    end-of-setup hook does not try twice. }
  RollbackDone: Boolean;
  { True when restoring the previous payload itself failed: the preserved
    copy is then the LAST good payload and must not be deleted. }
  RollbackFailed: Boolean;

function DataRoot: string;
begin
  Result := ExpandConstant('{#DataDir}');
end;

function AppRoot: string;
begin
  Result := ExpandConstant('{#InstallDir}');
end;

procedure LogStep(const Msg: string);
begin
  Log(Msg);
  if StepLog <> '' then
    SaveStringToFile(StepLog,
      GetDateTimeString('yyyy-mm-dd hh:nn:ss', '-', ':') + '  ' + Msg + #13#10, True);
end;

function RunExe(const StepName, Exe, Args, WorkDir: string): Integer;
var
  ResultCode: Integer;
begin
  LogStep(StepName + ' start: ' + Exe + ' ' + Args);
  if Exec(Exe, Args, WorkDir, SW_HIDE, ewWaitUntilTerminated, ResultCode) then begin
    LogStep(Format('%s exit=%d', [StepName, ResultCode]));
    Result := ResultCode;
  end else begin
    LogStep(StepName + ' launch failed (process could not be started)');
    Result := -1;
  end;
end;

procedure RequireOk(const StepName: string; Rc: Integer);
begin
  if Rc <> 0 then
    RaiseException(Format(
      'Step "%s" failed with exit code %d. See %s for details.', [StepName, Rc, StepLog]));
end;

function ReadAllText(const FileName: string): string;
var
  S: AnsiString;
begin
  Result := '';
  if LoadStringFromFile(FileName, S) then
    Result := Trim(String(S));
end;

function ReadKeyValue(const FileName, Key: string): string;
var
  Lines: TArrayOfString;
  I: Integer;
  Prefix: string;
begin
  Result := '';
  Prefix := Key + '=';
  if LoadStringsFromFile(FileName, Lines) then
    for I := 0 to GetArrayLength(Lines) - 1 do
      if Copy(Lines[I], 1, Length(Prefix)) = Prefix then begin
        Result := Copy(Lines[I], Length(Prefix) + 1,
          Length(Lines[I]) - Length(Prefix));
        exit;
      end;
end;

{ A line break assembled at run time.  A source line must never START
  with #13#10: ISPP reads a line beginning with "#" as a preprocessor
  directive, which is why every multi-line message goes through here. }
function LineBreak: string;
begin
  Result := #13#10;
end;

{ Installation identity (install.txt, install_seq.txt, config\.env) lives in
  identity.iss so that installer\tests\identity_test.iss can exercise the
  SAME code in an isolated environment.  It is included here, after the
  helpers it calls (AppRoot/DataRoot/ReadKeyValue/ReadAllText/LogStep) and
  before anything that uses UpgradeMode/PendingDbName/PgDbNameOverride. }
#include "identity.iss"

{ ── H2: safe activation on an upgrade ───────────────────────────────────

  Verified behaviour this is built on (do not assume more):

  * Inno Setup rolls installed files back only while its uninstall log is
    still open.  The log is finalised before the post-install step runs, so
    an error inside CurStepChanged(ssPostInstall) does NOT restore the
    files that [Files] already overwrote.  Its rollback therefore cannot be
    used as the payload rollback.
  * CurStepChanged(ssInstall) runs BEFORE [Files]; DeinitializeSetup runs
    once when Setup ends, on success, on failure and on cancel.  A flag set
    in ssPostInstall is the documented way to tell the two cases apart.
  * WinSW registers the backend service with <startmode>Automatic</startmode>
    and the SCM re-registers it only at winsw-install.  Setting the start
    type to demand with `sc config` stops the SCM from starting it on its
    own (including after a reboot) while the payload is being replaced.

  Order on an upgrade:

    ssInstall      stop service -> start type "demand" -> move
                   <app>\app and <app>\backend to <app>\previous\
    Files step     the new payload is copied into <app>
    ssPostInstall  backup, migrate; MigrationSucceeded := True
                   health check; CommitIdentity; CommitActivation
                   (deletes <app>\previous, service back to auto)
    end of Setup   no committed activation and no successful migration ->
                   the previous payload is moved back, service re-enabled
                   and started: the POS runs the OLD version on the OLD
                   schema again, and nothing is half-installed.

  The two directories are MOVED, not copied: the swap costs no disk space
  and the rollback is a rename.  The WinSW wrapper and its XML stay in
  place; they are version-neutral and their paths do not change. }

{ ── service identity ────────────────────────────────────────────────────

  A REHEARSAL install may share this PC with a real Klick POS installation.
  Every service command (start type, start, stop) must therefore prove that
  the named service is THIS installation's service, or do nothing at all.

  The proof is an EXACT path comparison, never a substring: a service at
  `D:\R5HelperRehearsal\app-old\SupermarketProBackend.exe` contains the install
  root as text but is a different program.  A junction / symbolic link in
  the install path is refused too: `D:\R5HelperRehearsal\app` could be a link to
  `C:\Program Files\Supermarket Pro` and the path text would still match.
  When the proof fails the installer fails closed. }

{ Upper-cased `sc qc <Name>` output, or '' when it could not be read. }
function ServiceQcText(const Name: string): string;
var
  TmpFile, CmdLine: string;
  Rc: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\sc-qc.txt');
  if FileExists(TmpFile) then DeleteFile(TmpFile);
  CmdLine := '/C sc qc "' + Name + '" > "' + TmpFile + '" 2>NUL';
  if not Exec(ExpandConstant('{cmd}'), CmdLine, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  Result := Uppercase(ReadAllText(TmpFile));
end;

{ The text after `Key:` on the same line, outer double quotes removed.
  The input is already upper-cased, so the result is too. }
function LineValueAfter(const Text, Key: string): string;
var
  P, Q: Integer;
begin
  Result := '';
  P := Pos(Key, Text);
  if P = 0 then
    exit;
  P := P + Length(Key);
  while (P <= Length(Text)) and (Text[P] <> ':') and (Text[P] <> #13) and
      (Text[P] <> #10) do
    P := P + 1;
  if (P > Length(Text)) or (Text[P] <> ':') then
    exit;
  Q := P + 1;
  while (Q <= Length(Text)) and (Text[Q] <> #13) and (Text[Q] <> #10) do
    Q := Q + 1;
  Result := Trim(Copy(Text, P + 1, Q - P - 1));
  if (Length(Result) >= 2) and (Result[1] = '"') and
     (Result[Length(Result)] = '"') then
    Result := Copy(Result, 2, Length(Result) - 2);
end;

{ Case- and trailing-backslash-insensitive form used for comparison only. }
function NormPath(const Path: string): string;
var
  S: string;
begin
  S := Uppercase(Trim(Path));
  while (Length(S) > 3) and (S[Length(S)] = '\') do
    Delete(S, Length(S), 1);
  Result := S;
end;

function SamePath(const A, B: string): Boolean;
begin
  Result := (A <> '') and (B <> '') and (NormPath(A) = NormPath(B));
end;

{ True when this path itself is a junction, symbolic link or mount point.
  fsutil exit 0 = it IS a reparse point; 4390 = it is not.  Any other result
  is treated as "unknown", which the caller treats as unsafe. }
function IsReparsePoint(const Path: string): Boolean;
var
  Rc: Integer;
begin
  Result := False;
  if (not DirExists(Path)) and (not FileExists(Path)) then
    exit;
  if not Exec(ExpandConstant('{cmd}'),
      '/C fsutil reparsepoint query "' + Path + '" >NUL 2>NUL', '',
      SW_HIDE, ewWaitUntilTerminated, Rc) then
    exit;
  Result := (Rc = 0);
end;

{ True when ANY component of the path is redirected. }
function PathChainIsRedirected(const Path: string): Boolean;
var
  P, Parent: string;
begin
  Result := True;
  P := NormPath(Path);
  { Stop AT the drive root: ExtractFileDir('D:\') is 'D:\' again, so a
    `while Length(P) > 2` loop never ends on a drive-letter path (observed:
    the installer spun at 100% CPU after the rehearsal health gate).  The
    root itself is still checked; a path that no longer shrinks also stops. }
  while Length(P) > 0 do begin
    if IsReparsePoint(P) then
      exit;
    if Length(P) <= 3 then
      break;                      { drive root, already checked }
    Parent := NormPath(ExtractFileDir(P));
    if Parent = P then
      break;                      { no progress possible: fail closed }
    P := Parent;
  end;
  Result := False;
end;

function ServiceBinaryPath(const Name: string): string;
begin
  Result := LineValueAfter(ServiceQcText(Name), 'BINARY_PATH_NAME');
end;

{ True when service Name really runs Exe (exact path, no substring). }
function ServiceRunsBinary(const Name, Exe: string): Boolean;
begin
  Result := SamePath(ServiceBinaryPath(Name), Exe);
end;

{ True only when the service of THIS build mode runs a binary from THIS
  install tree, reached without a reparse point.  A REHEARSAL build uses its
  own service name, so the production service can never match, and the
  production build can never match the rehearsal one. }
function ServiceBelongsToThisInstall: Boolean;
var
  Qc, Actual, Expected: string;
begin
  Result := False;
  Qc := ServiceQcText('{#ServiceName}');
  if Pos('SERVICE_NAME', Qc) = 0 then
    exit;                                   { no service of that name }
  Actual := LineValueAfter(Qc, 'BINARY_PATH_NAME');
  Expected := AppRoot + '\SupermarketProBackend.exe';
  if not SamePath(Actual, Expected) then begin
    LogStep('service identity: service "{#ServiceName}" runs "' + Actual +
      '", not "' + Expected + '"; it is not this installation''s service');
    exit;
  end;
  if not FileExists(Expected) then
    exit;
  if PathChainIsRedirected(AppRoot) then begin
    LogStep('service identity: the install path contains a reparse point ' +
      '(junction/link); service commands are refused');
    exit;
  end;
  Result := True;
end;

#if Defined(REHEARSAL)
{ Shared, self-contained process-identity guard (also compiled by the test
  host installer\tests\rehearsal_guard_test.iss).  No process is terminated by
  port alone: the listener PID must be the exact rehearsal backend binary of
  AppRoot, and the command line must start with that executable. }
#include "rehearsal_process_guard.iss"

{ Stop the rehearsal service when it is ours, then stop any listener on the
  rehearsal HTTP port ONLY after the shared guard proves its identity.
  Returns False when an unverified process holds the port; callers MUST abort
  safely and must NOT kill that process. }
function RehearsalStopBackend(const Context: string): Boolean;
var
  Rc, Waited: Integer;
begin
  if ServiceBelongsToThisInstall then begin
    RunExe('rehearsal-service-stop-' + Context, AppRoot + '\SupermarketProBackend.exe',
      'stop', AppRoot);
    { Give WinSW time to stop its child tree before inspecting the port. }
    Waited := 0;
    while (Waited < 80) and (RehearsalPortPid('{#HttpPort}') <> '') do begin
      Sleep(250);
      Waited := Waited + 1;
    end;
  end;
  Rc := RehearsalStopVerifiedBackend('{#HttpPort}', AppRoot);
  if Rc <> 0 then begin
    LogStep('REHEARSAL: safe backend stop REFUSED (' + Context +
      '): an unverified process holds port {#HttpPort} (code ' + IntToStr(Rc) +
      '); the process was NOT terminated');
    Result := False;
    exit;
  end;
  LogStep('REHEARSAL: backend stop OK (' + Context + ')');
  Result := True;
end;
#endif

{ A health-gate failure raises an exception; with /SILENT /VERYSILENT and
  /SUPPRESSMSGBOXES Inno dismisses the error box with its default button and
  still exits with 0 (observed: the gate failed, the payload and the service
  were left in the safe state, and the exit code said "success").  This is
  the documented way to turn that into a failure code. }
function GetCustomSetupExitCode: Integer;
begin
  if SelfCheckFailed or MigrationBlocked then
    Result := 1
  else
    Result := 0;
end;

procedure SetServiceStartType(const Mode: string);
var
  Rc: Integer;
begin
  if not ServiceBelongsToThisInstall then begin
    LogStep('service start type NOT changed: "{#ServiceName}" is not this ' +
      'installation''s service (or no service exists yet)');
    exit;
  end;
  Rc := RunExe('service-start-' + Mode, ExpandConstant('{cmd}'),
    '/C sc config "{#ServiceName}" start= ' + Mode + ' >NUL 2>NUL', '');
  LogStep(Format('service start type -> %s (exit %d)', [Mode, Rc]));
end;

function MovePath(const Src, Dst: string): Boolean;
begin
  { `move src dst` with an existing directory dst moves src INSIDE dst
    (dst\src) and still reports success.  That would hide a failed restore
    and leave a nested payload, so an existing destination is a refusal. }
  if DirExists(Dst) then begin
    LogStep('MOVE REFUSED: the destination already exists: ' + Dst);
    Result := False;
    exit;
  end;
  Result := RunExe('move ' + Src, ExpandConstant('{cmd}'),
    '/C move /Y "' + Src + '" "' + Dst + '" >NUL 2>NUL', AppRoot) = 0;
  if Result then
    LogStep('moved ' + Src + ' -> ' + Dst)
  else
    LogStep('MOVE FAILED: ' + Src + ' -> ' + Dst);
end;

{ Total size of the files under Path, in bytes.  Directories are walked; a
  file that cannot be read adds nothing (the preflight then just sees less
  and the real move reports the problem). }
function DirSizeBytes(const Path: string): Int64;
var
  FindRec: TFindRec;
begin
  Result := 0;
  if not FindFirst(Path + '\*', FindRec) then
    exit;
  try
    repeat
      if (FindRec.Name <> '.') and (FindRec.Name <> '..') then begin
        if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
          Result := Result + DirSizeBytes(Path + '\' + FindRec.Name)
        else
          Result := Result +
            (Int64(FindRec.SizeHigh) shl 32) + Int64(FindRec.SizeLow);
      end;
    until not FindNext(FindRec);
  finally
    FindClose(FindRec);
  end;
end;

{ Free bytes on the volume that holds Path, or -1 when Windows cannot say. }
function FreeBytesOn(const Path: string): Int64;
var
  Free, Total: Int64;
begin
  Result := -1;
  if GetSpaceOnDisk64(Path, Free, Total) then
    Result := Free;
end;

{ Fails the install BEFORE any file moves when the volume cannot hold the
  retained previous payload plus the incoming new payload.

  Required = (size of app + backend) + 20 % + 256 MB.  The old tree is moved
  (a rename, no copy), but the new payload is copied next to it, so the
  volume needs roughly one more payload plus working room. }
procedure RequireSpaceForRollback;
var
  Need, Required, Free, OverrideMb: Int64;
  OverrideText, Msg: string;
begin
  Need := DirSizeBytes(AppRoot + '\app') + DirSizeBytes(AppRoot + '\backend');
  Required := (Need + (Need div 5)) + (256 * 1024 * 1024);

#if Defined(REHEARSAL)
  { Test hook, rehearsal only: pretend the volume is smaller so the refusal
    path can be exercised without filling a real disk. }
  OverrideText := Trim(GetEnv('KLICKPOS_PREFLIGHT_FREE_MB'));
  if OverrideText <> '' then begin
    OverrideMb := StrToInt64Def(OverrideText, -1);
    if OverrideMb >= 0 then begin
      Free := OverrideMb * 1024 * 1024;
      LogStep('REHEARSAL test hook: free space reported as ' +
        IntToStr(OverrideMb) + ' MB (real value ignored)');
      if Free < Required then begin
        Msg := 'Not enough free disk space to upgrade safely: about ' +
          IntToStr(Required div (1024 * 1024)) + ' MB are needed on ' +
          AppRoot + ' but only ' + IntToStr(Free div (1024 * 1024)) +
          ' MB are available. Nothing has been changed. Free some disk ' +
          'space and run the installer again.';
        RaiseException(Msg);
      end;
      exit;
    end;
  end;
#endif

  Free := FreeBytesOn(AppRoot);
  if Free < 0 then begin
    LogStep('disk preflight: Windows did not report free space; continuing');
    exit;
  end;
  LogStep('disk preflight: need ' + IntToStr(Required div (1024 * 1024)) +
    ' MB, free ' + IntToStr(Free div (1024 * 1024)) + ' MB');
  if Free < Required then begin
    Msg := 'Not enough free disk space to upgrade safely: about ' +
      IntToStr(Required div (1024 * 1024)) + ' MB are needed on ' +
      AppRoot + ' but only ' + IntToStr(Free div (1024 * 1024)) +
      ' MB are available. Nothing has been changed. Free some disk ' +
      'space and run the installer again.';
    RaiseException(Msg);
  end;
end;

{ Runs in ssInstall, before any file is copied.  Leaves the previous
  payload in <app>\previous and a service that cannot auto-start. }
procedure PrepareRollbackPayload;
begin
  if RollbackPrepared then
    exit;
  if not UpgradeMode then
    exit;
  if (not DirExists(AppRoot + '\app')) and
     (not DirExists(AppRoot + '\backend')) then
    exit;  { nothing from an earlier installation to protect }
  RollbackDir := AppRoot + '\previous';

  { Disk-space preflight BEFORE anything moves.  While the new payload is
    copied, the volume holds BOTH payloads (the retained <app>\previous and
    the new files), so the old tree's size plus a margin must be free.  The
    preflight never deletes anything to make room. }
  RequireSpaceForRollback;

  { Phase 2.2: a RUNNING service keeps files of <app>\backend open and
    `move` then fails (observed: the backend move exited 1).  Stop THIS
    installation's service first - identity is proven exactly - then take
    away the automatic start.  REHEARSAL uses the shared guarded stop for
    both the service and any listener on the rehearsal port; an unverified
    listener aborts the operation before anything is moved. }
#if Defined(REHEARSAL)
  if not RehearsalStopBackend('reinstall-prep') then
    RaiseException('Cannot stop the rehearsal backend safely before ' +
      'replacing files: an unverified process holds port {#HttpPort} and was ' +
      'NOT terminated. Nothing has been changed.');
#else
  if ServiceBelongsToThisInstall then
    RunExe('stop-before-move', AppRoot + '\SupermarketProBackend.exe',
      'stop', AppRoot);
#endif

  { The Restore Helper service runs Python from <app>\backend too.  Stop
    THIS installation's helper wrapper before moving the payload; the
    helper step re-registers and starts it again when it stays enabled. }
  if FileExists(AppRoot + '\KlickPOSRestoreHelper.exe') then begin
    RunExe('restore-helper-stop-before-move',
      AppRoot + '\KlickPOSRestoreHelper.exe', 'stop', AppRoot);
    HelperStoppedForReplace := True;
  end;

  { No automatic start while <app> holds a half-replaced payload. }
  SetServiceStartType('demand');

  if not DirExists(RollbackDir) then
    ForceDirectories(RollbackDir);

  if DirExists(RollbackDir + '\app') then begin
    { a payload preserved by an earlier, failed attempt is the last
      KNOWN-WORKING one; the half-new tree is discarded instead of it }
    DelTree(AppRoot + '\app', True, True, True);
  end
  else if DirExists(AppRoot + '\app') then begin
    if not MovePath(AppRoot + '\app', RollbackDir + '\app') then begin
      { nothing was moved: give the working installation its auto-start
        back and stop here }
      SetServiceStartType('auto');
      if HelperStoppedForReplace and
         FileExists(AppRoot + '\KlickPOSRestoreHelper.exe') then begin
        RunExe('restore-helper-start-abort',
          AppRoot + '\KlickPOSRestoreHelper.exe', 'start', AppRoot);
        HelperStoppedForReplace := False;
      end;
      RaiseException('Cannot preserve the current application files (' +
        AppRoot + '\app). Nothing has been replaced. Close any running ' +
        'Klick POS window and run the installer again.');
    end;
  end;

  if DirExists(RollbackDir + '\backend') then begin
    DelTree(AppRoot + '\backend', True, True, True);
  end
  else if DirExists(AppRoot + '\backend') then begin
    if not MovePath(AppRoot + '\backend', RollbackDir + '\backend') then begin
      { undo the first move before giving up }
      if DirExists(RollbackDir + '\app') then
        MovePath(RollbackDir + '\app', AppRoot + '\app');
      SetServiceStartType('auto');
      if HelperStoppedForReplace and
         FileExists(AppRoot + '\KlickPOSRestoreHelper.exe') then begin
        RunExe('restore-helper-start-abort',
          AppRoot + '\KlickPOSRestoreHelper.exe', 'start', AppRoot);
        HelperStoppedForReplace := False;
      end;
      RaiseException('Cannot preserve the current backend files (' +
        AppRoot + '\backend). Nothing has been replaced. Stop the Klick POS ' +
        'service and run the installer again.');
    end;
  end;

  RollbackPrepared := True;
  LogStep('previous payload preserved in ' + RollbackDir);
end;

{ Puts the previous payload back.  Only called when the migration has NOT
  succeeded, so the old binaries always match the old schema. }
procedure RestorePreviousPayload;
var
  HadApp, HadBackend: Boolean;
begin
  if RollbackDone then
    exit;
  RollbackDone := True;
  if not RollbackPrepared then
    exit;
  HadApp := DirExists(RollbackDir + '\app');
  HadBackend := DirExists(RollbackDir + '\backend');
  if not HadApp and not HadBackend then
    exit;

  LogStep('ROLLBACK: restoring the previous payload from ' + RollbackDir);
#if Defined(REHEARSAL)
  if not RehearsalStopBackend('rollback') then begin
    RollbackFailed := True;
    LogStep('ROLLBACK REFUSED: an unverified process holds port {#HttpPort} ' +
      'and was NOT terminated; previous payload kept in ' + RollbackDir);
    RaiseException('The upgrade failed and the rehearsal backend could not ' +
      'be stopped safely for rollback: an unverified process holds port ' +
      '{#HttpPort} and was NOT terminated. The previous payload is kept in ' +
      RollbackDir + '.');
  end;
#else
  if ServiceBelongsToThisInstall then
    RunExe('rollback-stop', AppRoot + '\SupermarketProBackend.exe',
      'stop', AppRoot);
#endif
  SetServiceStartType('demand');

  { Each move is checked.  A failed move keeps <app>\previous intact: it is
    then the only working copy left, and the next run repairs from it.  The
    setup must NOT report success in that state. }
  if HadApp then begin
    DelTree(AppRoot + '\app', True, True, True);
    if not MovePath(RollbackDir + '\app', AppRoot + '\app') then begin
      RollbackFailed := True;
      LogStep('ROLLBACK FAILED: the application files could not be moved ' +
        'back; ' + RollbackDir + ' is kept');
      RaiseException('The upgrade failed and the previous application ' +
        'files could not be restored automatically. Nothing was deleted: ' +
        'the last working copy is kept in ' + RollbackDir + '. Close any ' +
        'running Klick POS window and run the installer again to repair ' +
        'the installation.');
    end;
  end;
  if HadBackend then begin
    DelTree(AppRoot + '\backend', True, True, True);
    if not MovePath(RollbackDir + '\backend', AppRoot + '\backend') then begin
      RollbackFailed := True;
      LogStep('ROLLBACK FAILED: the backend files could not be moved back; ' +
        RollbackDir + ' is kept');
      RaiseException('The upgrade failed and the previous backend files ' +
        'could not be restored automatically. Nothing was deleted: the ' +
        'last working copy is kept in ' + RollbackDir + '. Stop any Klick ' +
        'POS process and run the installer again to repair the ' +
        'installation.');
    end;
  end;
  DelTree(RollbackDir, True, True, True);

  { the restored payload matches the schema that is still in place }
  SetServiceStartType('auto');
  if ServiceBelongsToThisInstall then
    RunExe('rollback-start', AppRoot + '\SupermarketProBackend.exe',
      'start', AppRoot);
  if HelperStoppedForReplace and
     FileExists(AppRoot + '\KlickPOSRestoreHelper.exe') then begin
    RunExe('rollback-helper-start',
      AppRoot + '\KlickPOSRestoreHelper.exe', 'start', AppRoot);
    HelperStoppedForReplace := False;
  end;
  RollbackPrepared := False;
  LogStep('ROLLBACK: previous version restored; the database was not ' +
    'migrated');
end;

{ Runs only after the migration AND the health gate AND CommitIdentity. }
procedure CommitActivation;
begin
  ActivationCommitted := True;
  { Not `RollbackDir`: an interrupted earlier run can leave <app>\previous
    behind while THIS run had nothing to move (so RollbackDir was never
    set).  A committed activation makes the preserved copy worthless, and
    leaving it would make the next upgrade discard the live tree for a
    stale one. }
  if DirExists(AppRoot + '\previous') then
    DelTree(AppRoot + '\previous', True, True, True);
  SetServiceStartType('auto');
  LogStep('activation committed: previous payload removed');
end;

procedure DeinitializeSetup;
begin
  if (not RollbackPrepared) or ActivationCommitted or MigrationSucceeded or
     RollbackFailed then
    exit;
  LogStep('setup ended before a successful migration: rolling back the ' +
    'payload');
  RestorePreviousPayload;
end;

procedure CreateDataDirs;
begin
  ForceDirectories(DataRoot + '\config');
  ForceDirectories(DataRoot + '\license');
#if Defined(PRODUCTION)
  { Machine-wide Free Trial ledger: fixed path outside the data root and
    outside the installation tree, so ordinary uninstall, reinstall,
    repair and upgrade can never reset the 10-day trial. }
  ForceDirectories(ExpandConstant('{commonappdata}\KlickPOS\Licensing'));
#endif
  ForceDirectories(DataRoot + '\data');
  ForceDirectories(DataRoot + '\backups');
  ForceDirectories(DataRoot + '\logs');
  ForceDirectories(DataRoot + '\installers');
end;


{ Byte-safe .env update (shared with installer\tests\env_update_test.iss). }
#include "env_update.iss"

{ Owner policy A: Restore Helper is disabled by default.

  Explicit opt-in for a future installation is owner-controlled through
  the installer command line: /RESTOREHELPER=1 (also accepted: true,
  yes, on). Existing nonblank RESTORE_HELPER_ENABLED values in an existing
  .env are always preserved by EnsureEnvFile. A missing/blank setting is
  written as false unless the explicit option is present. }
function RestoreHelperRequested: Boolean;
var
  V: string;
begin
  V := Uppercase(Trim(ExpandConstant('{param:RESTOREHELPER|}')));
  Result := (V = '1') or (V = 'TRUE') or (V = 'YES') or (V = 'ON');
end;

function RestoreHelperDefaultValue: string;
begin
  if RestoreHelperRequested then
    Result := 'true'
  else
    Result := 'false';
end;

function EnvFileValue(const Key: string): string;
begin
  Result := ReadKeyValue(DataRoot + '\config\.env', Key);
end;

function RestoreHelperEnabledForInstall: Boolean;
var
  V: string;
begin
  V := Uppercase(Trim(EnvFileValue('RESTORE_HELPER_ENABLED')));
  Result := (V = 'TRUE') or (V = '1') or (V = 'YES') or (V = 'ON');
end;

function BuildEnvContent(const DbName: string): string;
begin
  { DATABASE_URL carries no password: the launcher assembles it from
    <DATA_DIR>\config\database.env (R4 §5 / R5 contract 3). }
  Result :=
    'APP_ENV=production' + #13#10 +
    { F-07: connect_timeout bounds every connection attempt at 5 s.  Without
      it a stopped/wedged postgres.exe parks the request in a connect that
      never returns and the client can only time out.  It is a plain libpq
      URI parameter, so the launcher's password substitution (which keeps the
      query string) carries it through untouched. }
    'DATABASE_URL=postgresql://app_user@127.0.0.1:{#PgPort}/' + DbName +
        '?connect_timeout=5' + #13#10 +
    'LICENSE_ENFORCEMENT=on' + #13#10 +
    'TRIAL_DAYS=10' + #13#10 +
    'LICENSE_STATE_DIR=' + #13#10 +
    { Machine-wide trial history (one trial per PC, preserved by
      uninstall).  REHEARSAL pins it inside the isolated rehearsal root so
      no rehearsal install can ever read or write the live machine ledger. }
#if Defined(REHEARSAL)
    'MACHINE_LICENSE_LEDGER_DIR=' + DataRoot + '\machine-licensing' + #13#10 +
#else
    'MACHINE_LICENSE_LEDGER_DIR=' + #13#10 +
#endif
    'LICENSE_VERIFICATION_KEYS_FILE=' + #13#10 +
    'LOG_DIR=' + #13#10 +
    'LOG_FILE_ENABLED=' + #13#10 +
    'LOG_FILE_NAME=backend.log' + #13#10 +
    'LOG_MAX_BYTES=5242880' + #13#10 +
    'LOG_BACKUP_COUNT=10' + #13#10 +
    'LAN_MODE=0' + #13#10 +
    'RESTORE_HELPER_ENABLED=' + RestoreHelperDefaultValue + #13#10 +
    'DISCOVERY_ENABLED=0' + #13#10 +
    'DISCOVERY_PORT={#HttpPort}' + #13#10 +
    'PG_INSTALL_DIR=' + #13#10 +
    'PG_BIN_DIR=' + #13#10 +
    'PG_DATA_DIR=' + #13#10 +
    'PG_SERVICE_NAME=' + #13#10 +
    'PG_PORT={#PgPort}' + #13#10 +
    'SERVER_ID=' + #13#10 +
    'SERVER_ID_FILE=data/server_id' + #13#10 +
    'STORE_NAME=Klick POS' + #13#10 +
    'HOST=127.0.0.1' + #13#10 +
    'PORT={#HttpPort}' + #13#10 +
    'LOG_LEVEL=INFO' + #13#10;
end;

procedure EnsureEnvFile(const DbName: string);
var
  EnvFile, BackupFile, TempFile, StatusText, ErrorMsg, HelperDefault: string;
  Changed: Boolean;
begin
  EnvFile := DataRoot + '\config\.env';
  BackupFile := EnvFile + '.envbak';
  TempFile := EnvFile + '.envnew';
  { Recover the original if an earlier atomic replace was interrupted between
    the two renames. }
  if (not FileExists(EnvFile)) and FileExists(BackupFile) then begin
    if RenameFile(BackupFile, EnvFile) then
      LogStep('.env recovered: restored previous file from atomic update backup')
    else
      RaiseException('failed to recover ' + EnvFile + ' from ' + BackupFile);
  end;
  if FileExists(EnvFile) and FileExists(TempFile) then
    DeleteFile(TempFile);
  { .env is configuration (database name, ports, LAN mode), not an
    installer artefact: a surviving file is never replaced by defaults on
    an upgrade or on a reinstall over kept data.  Only a missing/blank
    RESTORE_HELPER_ENABLED setting is added or updated; the default is
    false unless the operator passed /RESTOREHELPER=1.  An existing
    nonblank value (true or false) is always preserved. }
  if FileExists(EnvFile) then begin
    HelperDefault := RestoreHelperDefaultValue;
    if not UpdateEnvFileSetting(EnvFile, 'RESTORE_HELPER_ENABLED', HelperDefault,
        Changed, StatusText, ErrorMsg) then
      RaiseException('failed to update RESTORE_HELPER_ENABLED in ' + EnvFile +
        ': ' + ErrorMsg);
    if Changed and (StatusText <> '') then
      LogStep(StatusText);
#if Defined(REHEARSAL)
    { REHEARSAL only: an older isolated .env has no MACHINE_LICENSE_LEDGER_DIR
      and would fall back to the live ProgramData ledger.  Pin it inside the
      rehearsal root (existing nonblank values are preserved).  Production
      keeps the OS default ProgramData path untouched. }
    if not UpdateEnvFileSetting(EnvFile, 'MACHINE_LICENSE_LEDGER_DIR',
        DataRoot + '\machine-licensing', Changed, StatusText, ErrorMsg) then
      RaiseException('failed to pin MACHINE_LICENSE_LEDGER_DIR in ' + EnvFile +
        ': ' + ErrorMsg);
    if Changed and (StatusText <> '') then
      LogStep(StatusText);
#endif
    LogStep('.env preserved: ' + EnvFile);
    exit;
  end;
  if SaveStringToFile(EnvFile, BuildEnvContent(DbName), False) then
    LogStep('.env written: ' + EnvFile)
  else
    RaiseException('failed to write ' + EnvFile);
end;

function PgAdminPasswordFile: string;
begin
  Result := ExpandConstant('{tmp}\pg_admin_password.txt');
end;

function ProvisionArgs(const DbName: string): string;
begin
  Result :=
    '"' + AppRoot + '\backend\installer_provision.py"' +
    ' --data-dir "' + DataRoot + '"' +
    ' --db-name ' + DbName +
    ' --db-port {#PgPort}';
  { A reinstall over surviving data migrates that database too, so it
    needs the same pre-migration dump as an upgrade (M3). }
  if UpgradeMode or IdentityReused then
    Result := Result + ' --backup-dir "' + DataRoot + '\backups"';
  // Inno constants are only expanded in [Files]/[Icons] and by
  // ExpandConstant(). A bare define expands at COMPILE time to its literal
  // text (autopf plus a backslash path), which the backend then received
  // verbatim on the second install attempt -- the reported bug.
  if PgAdminPassword <> '' then
    Result := Result +
      ' --admin-password-file "' + PgAdminPasswordFile + '"' +
      ' --save-admin-password';
  { Plan from the endpoint the wizard authenticated against, never from a
    fresh discovery pass. }
  if PgAdminVerified then
    Result := Result + ' --admin-host 127.0.0.1 --verified-server';
  if PgBinDirRun <> '' then
    Result := Result + ' --pg-bin-dir "' + PgBinDirRun + '"';
#if Defined(REHEARSAL)
  { contract 14: the explicit-instance shim exists ONLY in this branch;
    the production build never passes it. }
  Result := Result +
    ' --rehearse-instance 127.0.0.1:{#PgPort}' +
    ' --rehearse-major 18' +
    ' --rehearse-pg-bin "{#PgBinDir}"' +
    ' --admin-password-file "{#AdminPwFile}"';
#else
  if (not UpgradeMode) and (not IdentityReused) then
    Result := Result + ' --fresh-install';
  Result := Result +
    ' --installer-path "' + AppRoot + '\vendor\{#PgInstallerName}"' +
    ' --installer-sha256 {#PgInstallerSha}' +
    ' --pg-install-dir "' + ExpandConstant('{#PgInstallDir}') + '"' +
    ' --pg-data-dir "' + ExpandConstant('{#PgDataDir}') + '"';
#endif
end;

procedure WritePgAdminPasswordFile;
begin
  if PgAdminPassword = '' then
    exit;
  { Written into the installer's temporary folder, passed by path only, and
    deleted as soon as the provisioning pass returns. The password is never
    logged and never appears on a command line an operator can screenshot. }
  if not SaveStringToFile(PgAdminPasswordFile, PgAdminPassword, False) then
    RaiseException('could not write the maintenance password file');
  LogStep('maintenance password captured from the wizard (value not logged)');
end;

#if Defined(PRODUCTION)
{ R6 contract 7: guarantee the VC++ 2015-2022 runtime BEFORE the Flutter app
  can ever be launched and before the service registers.  Runs AFTER the R3
  provisioning step (whose EDB --install_runtimes 1 runs first on a clean
  machine).  Exit 0 = success; 3010 = success, reboot requested (files are
  already usable on a clean machine); 1638 = a version is already present
  (runtime guaranteed).  Any other code aborts the install — no assumption
  is ever made about the EDB runtime step. }
procedure ProductionVcRedist;
var
  Rc: Integer;
  Redist: string;
  Actual: string;
begin
  Redist := AppRoot + '\vendor\{#VcRedistName}';
  if not FileExists(Redist) then
    RaiseException('missing ' + Redist);
  Actual := GetSHA256OfFile(Redist);
  if CompareText(Actual, '{#VcRedistSha}') <> 0 then
    RaiseException(Format('SHA-256 mismatch for %s: %s', [Redist, Actual]));
  LogStep('vc-redist sha256 verified: ' + Actual);
  Rc := RunExe('vc-redist', Redist, '/install /quiet /norestart', AppRoot);
  if (Rc <> 0) and (Rc <> 3010) and (Rc <> 1638) then
    RequireOk('vc-redist', Rc);
  LogStep(Format('vc-redist accepted exit=%d', [Rc]));
end;

procedure ProductionFirewall;
var
  Rc: Integer;
begin
  { Gate G-FW: only when the operator enabled LAN_MODE; this procedure
    does not exist in a REHEARSAL build. }
  if EnvFileValue('LAN_MODE') <> '1' then begin
    LogStep('firewall skipped (LAN_MODE=0)');
    exit;
  end;
  Rc := RunExe('firewall-tcp', 'netsh.exe',
    'advfirewall firewall add rule name="Supermarket Pro HTTP" dir=in ' +
    'action=allow protocol=TCP localport={#HttpPort}', AppRoot);
  RequireOk('firewall-tcp', Rc);
  Rc := RunExe('firewall-udp', 'netsh.exe',
    'advfirewall firewall add rule name="Supermarket Pro Discovery" dir=in ' +
    'action=allow protocol=UDP localport={#HttpPort}', AppRoot);
  RequireOk('firewall-udp', Rc);
end;

{ Locale-proof service existence: the exit code of `sc query`, never its
  text.  0 = the service exists (running OR stopped), 1060 = no such
  service.  French Windows localizes the state words, not the code. }
function ServiceExists(const Name: string): Boolean;
var
  Rc: Integer;
begin
  Result := False;
  if Exec(ExpandConstant('{cmd}'),
      '/C sc query "' + Name + '" >NUL 2>NUL', '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    Result := (Rc = 0);
end;

{ True when the PostgreSQL server on this PC was installed BY THIS
  PRODUCT: our own Windows service name AND our own installation
  directory both exist.  A foreign server (the developer PC, a
  customer-owned PostgreSQL) matches neither, so it can never be taken
  for ours.  No localized text is involved. }
function OurPostgresServerPresent: Boolean;
begin
  Result := ServiceExists('{#PgServiceName}') and
    DirExists(ExpandConstant('{#PgInstallDir}'));
end;

{ PID listening on Port, or '' — same locale-proof rule as PortOwner: a
  listener is recognised by its FOREIGN address being the wildcard port 0,
  never by netstat's (localized) state column. }
function PortListenerPid(const Port: string): string;
var
  TmpFile, CmdLine, Line, Tail: string;
  Lines: TArrayOfString;
  I, Rc, P: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\netstat-depend.txt');
  if FileExists(TmpFile) then DeleteFile(TmpFile);
  CmdLine := '/C netstat -ano -p tcp > "' + TmpFile + '" 2>NUL';
  if not Exec(ExpandConstant('{cmd}'), CmdLine, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  if not LoadStringsFromFile(TmpFile, Lines) then
    exit;
  for I := 0 to GetArrayLength(Lines) - 1 do begin
    Line := Lines[I];
    if (Pos(':' + Port + ' ', Line) > 0) and (Pos(':0 ', Line) > 0) then begin
      Tail := Trim(Line);
      P := Length(Tail);
      while (P > 0) and (Tail[P] <> ' ') do
        P := P - 1;
      Result := Trim(Copy(Tail, P + 1, Length(Tail) - P));
      exit;
    end;
  end;
end;

{ Windows service that owns the PostgreSQL listener on Port, or '' when it
  cannot be determined.  WMI's Win32_Service.ProcessId is an integer key, so
  no localized service state/description text is ever parsed. }
function PgServiceForPort(const Port: string): string;
var
  Pid: string;
  Locator, Wmi, Rows: Variant;
begin
  Result := '';
  Pid := PortListenerPid(Port);
  if Pid = '' then
    exit;
  try
    Locator := CreateOleObject('WbemScripting.SWbemLocator');
    Wmi := Locator.ConnectServer('.', 'root\cimv2');
    Rows := Wmi.ExecQuery(
      'SELECT Name FROM Win32_Service WHERE ProcessId = ' + Pid);
    if Rows.Count > 0 then
      Result := Rows.Item(0).Name;
  except
    { WMI unavailable / access denied: no dependency rather than a guess. }
    Result := '';
  end;
end;

{ The <depend> value for this install: our own provisioned service when we
  installed PostgreSQL, otherwise the service that owns the reused server
  (detected by port + ImagePath/ProcessId, never by localized text).  Empty
  means "no dependency" — the launcher's own bounded DB retry covers it. }
function ResolvedPgService: string;
begin
  if PgDepResolvedDone then begin
    Result := PgDepResolved;
    exit;
  end;
  PgDepResolvedDone := True;
  if OurPostgresServerPresent then
    PgDepResolved := '{#PgServiceName}'
  else
    PgDepResolved := PgServiceForPort('{#PgPort}');
  LogStep('winsw service dependency: "' + PgDepResolved + '"');
  Result := PgDepResolved;
end;
#endif

{ Least-privilege restore helper (KlickPOSRestoreHelper).

  Installs/repairs the local named-pipe helper service and its protected
  configuration.  Best effort by design: a helper failure must never stop
  the POS from installing or starting.  Restores fail closed with a clear
  message when the helper is unavailable.  Idempotent on upgrade/repair:
  existing helper password, key and service settings are preserved.
  Owner policy A: this procedure does nothing unless the effective .env
  explicitly enables the helper (RESTORE_HELPER_ENABLED=true). }
procedure InstallRestoreHelper(const VenvPy, BackendDir, DbName: string);
var
  Rc, WaitI: Integer;
  PgDep, AccountArgs, HelperExe, BasePy, SecretsFile, AppSecret, JwtSecret: string;
begin
  if not RestoreHelperEnabledForInstall then begin
    LogStep('restore-helper skipped: disabled (RESTORE_HELPER_ENABLED is not true)');
    exit;
  end;
  HelperExe := BackendDir + '\.venv\Scripts\python.exe';
  BasePy := BackendDir + '\python\python.exe';
  if not FileExists(HelperExe) then begin
    LogStep('restore-helper skipped: helper runtime not found: ' + HelperExe);
    exit;
  end;
  { helper_provision imports the backend settings, which rejects the
    shipped placeholder secrets in production.  The backend service was
    just started and creates the per-install secrets.env on first start;
    wait for those values (bounded) and pass them to the child process.
    They are never logged and are cleared again after the step. }
  SecretsFile := DataRoot + '\config\secrets.env';
  AppSecret := '';
  JwtSecret := '';
  for WaitI := 1 to 30 do begin
    if FileExists(SecretsFile) then begin
      AppSecret := Trim(ReadKeyValue(SecretsFile, 'APP_SECRET_KEY'));
      JwtSecret := Trim(ReadKeyValue(SecretsFile, 'JWT_SECRET_KEY'));
    end;
    if (AppSecret <> '') and (JwtSecret <> '') then
      break;
    Sleep(1000);
  end;
  if (AppSecret = '') or (JwtSecret = '') then begin
    LogStep('restore-helper skipped: per-install application secrets are not available yet');
    exit;
  end;
#if Defined(PRODUCTION)
  PgDep := ResolvedPgService;
  AccountArgs := '';
#else
  PgDep := '';
  { The Rehearsal backend service runs as LocalSystem, while Production
    runs as NetworkService.  Tell helper_provision the real backend SID so
    the Rehearsal helper authenticates its own backend and the service ACL
    is least-privilege for this branch. }
  AccountArgs := ' --backend-account S-1-5-18';
#endif
  SetEnvironmentVariable('APP_SECRET_KEY', AppSecret);
  SetEnvironmentVariable('JWT_SECRET_KEY', JwtSecret);
  Rc := RunExe('restore-helper', VenvPy,
    '-m app.business_backup.helper_provision --action configure' +
    ' --data-dir "' + DataRoot + '"' +
    ' --install-dir "' + AppRoot + '"' +
    ' --backend-exe "' + BasePy + '"' +
    ' --helper-exe "' + BasePy + '"' +
    ' --wrapper-source "' + AppRoot + '\SupermarketProBackend.exe"' +
    ' --xml-script "' + BackendDir + '\winsw\render_helper_service_xml.ps1"' +
    ' --pg-port {#PgPort} --pg-service "' + PgDep + '"' + AccountArgs,
    BackendDir);
  SetEnvironmentVariable('APP_SECRET_KEY', '');
  SetEnvironmentVariable('JWT_SECRET_KEY', '');
  if Rc <> 0 then
    LogStep('restore-helper setup failed (exit ' + IntToStr(Rc) +
      '); POS continues without online restore helper')
  else
    LogStep('restore-helper configured and service registered');
end;

#if Defined(PRODUCTION)
procedure ProductionServiceRegister;
var
  Rc: Integer;
  PgDep, AccountArg: string;
begin
  { P6: never copy the XML verbatim — its paths are the template defaults.
    Render it for THIS install (install dir + data root, validated XML)
    so a non-default installation location still produces a working
    service definition.

    QW-06/F-06: also pass the PostgreSQL service as -PgService so WinSW
    writes a real <depend> — without it the backend and PG start
    independently and a DB-backed endpoint can wait on a stopped server.

    F-09: -ServiceAccount is the single account switch
    ({#ServiceAccountMode}); the rendered XML is validated against it. }
  PgDep := ResolvedPgService;
  AccountArg := ' -ServiceAccount "{#ServiceAccountMode}"';
  if PgDep <> '' then
    AccountArg := AccountArg + ' -PgService "' + PgDep + '"';
  Rc := RunExe('winsw-xml', 'powershell.exe',
    '-NoProfile -ExecutionPolicy Bypass -File "' +
    AppRoot + '\backend\winsw\render_service_xml.ps1" -OutFile "' +
    AppRoot + '\SupermarketProBackend.xml" -InstallDir "' + AppRoot +
    '" -DataDir "' + DataRoot + '"' + AccountArg, AppRoot);
  RequireOk('winsw-xml', Rc);

  Rc := RunExe('acl', 'powershell.exe',
    '-NoProfile -ExecutionPolicy Bypass -File "' +
    AppRoot + '\backend\winsw\grant_data_dir_acl.ps1" -DataDir "' +
    DataRoot + '" -InstallDir "' + AppRoot + '"', AppRoot);
  RequireOk('acl', Rc);

  { Re-register when upgrading over an existing install: stop and remove
    are best-effort (fresh machine: no service yet), install/start must
    succeed.  An UPGRADE always re-renders and re-registers, so the new
    start mode (no delayed auto-start, QW-05), the <depend> and the account
    switch take effect on existing installs, not only on fresh ones.  The
    stop is bounded by the wrapper's own <stoptimeout>30 sec</stoptimeout>:
    WinSW Ctrl+C's python, waits for it, then terminates.  Data and config
    are untouched (they live under the data root, outside the install tree). }
  RunExe('winsw-stop-pre', AppRoot + '\SupermarketProBackend.exe',
    'stop', AppRoot);
  RunExe('winsw-uninstall-pre', AppRoot + '\SupermarketProBackend.exe',
    'uninstall', AppRoot);

  Rc := RunExe('winsw-install', AppRoot + '\SupermarketProBackend.exe',
    'install', AppRoot);
  RequireOk('winsw-install', Rc);

  Rc := RunExe('winsw-start', AppRoot + '\SupermarketProBackend.exe',
    'start', AppRoot);
  RequireOk('winsw-start', Rc);
end;
#endif

{ ── P5: port pre-flight ──────────────────────────────────────────────
  Runs BEFORE anything is written.  Two very different situations:

    * 5432 already owned by postgres.exe -> the supported "reuse the
      existing server" path; nothing is installed or touched there.
    * 8000 owned by our own service -> upgrade; the service is stopped at
      ssInstall before files are replaced.

  Anything else is a real conflict, and the operator gets the offending
  process name on screen instead of a failed service start 6 minutes later. }

function ServiceQueryText: string;
var
  TmpFile, CmdLine: string;
  Rc: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\sc-query.txt');
  if FileExists(TmpFile) then DeleteFile(TmpFile);
  CmdLine := '/C sc query "{#ServiceName}" > "' + TmpFile + '" 2>NUL';
  if not Exec(ExpandConstant('{cmd}'), CmdLine, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  Result := Uppercase(ReadAllText(TmpFile));
end;

function OurServiceExists: Boolean;
begin
  Result := Pos('SERVICE_NAME', ServiceQueryText) > 0;
end;

function ProcessNameForPid(const Pid: string): string;
var
  TmpFile, CmdLine, Output: string;
  Rc, P: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\tasklist.txt');
  if FileExists(TmpFile) then DeleteFile(TmpFile);
  CmdLine := '/C tasklist /FI "PID eq ' + Pid + '" /FO CSV /NH > "' +
    TmpFile + '" 2>NUL';
  if not Exec(ExpandConstant('{cmd}'), CmdLine, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  Output := ReadAllText(TmpFile);
  if (Output = '') or (Copy(Output, 1, 1) <> '"') then
    exit;
  Delete(Output, 1, 1);
  P := Pos('"', Output);
  if P > 0 then
    Result := Copy(Output, 1, P - 1);
end;

{ Name of the process LISTENING on Port ('' when the port is free). }
function PortOwner(const Port: string): string;
var
  TmpFile, CmdLine, Line, Tail, Pid: string;
  Lines: TArrayOfString;
  I, Rc, P: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\netstat.txt');
  if FileExists(TmpFile) then DeleteFile(TmpFile);
  CmdLine := '/C netstat -ano -p tcp > "' + TmpFile + '" 2>NUL';
  if not Exec(ExpandConstant('{cmd}'), CmdLine, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  if not LoadStringsFromFile(TmpFile, Lines) then
    exit;
  for I := 0 to GetArrayLength(Lines) - 1 do begin
    Line := Lines[I];
    { Locale-proof: netstat localizes its state column (LISTENING / ÉCOUTE /
      ABHÖREN), so a listener is recognised by its FOREIGN address being the
      wildcard port 0, never by the state word. ":8000 " cannot match
      ":18000 " because of the trailing space. }
    if (Pos(':' + Port + ' ', Line) > 0) and (Pos(':0 ', Line) > 0) then begin
      Tail := Trim(Line);
      P := Length(Tail);
      while (P > 0) and (Tail[P] <> ' ') do
        P := P - 1;
      Pid := Trim(Copy(Tail, P + 1, Length(Tail) - P));
      Result := ProcessNameForPid(Pid);
      if Result = '' then
        Result := 'unknown process (pid ' + Pid + ')'
      else
        Result := Result + ' (pid ' + Pid + ')';
      exit;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Owner: string;
begin
  Result := '';
  NeedsRestart := False;
  { Identity first: an install.txt without a valid database key, or data
    that cannot be identified, stops the wizard BEFORE any file is written.
    ResolveIdentity only reads; its message is shown by Inno as a normal
    message box (it is never a runtime exception), and nothing on this PC
    has been changed. }
  Result := ResolveIdentity;
  if Result <> '' then
    exit;
#if Defined(PRODUCTION)
  { M5 recovery path: our own PostgreSQL exists but its maintenance
    password is not on disk.  Nothing is guessed and nothing is created —
    a new, empty database next to the surviving data would be worse than
    stopping here.  Nothing has been written at this point. }
  if OurPostgresServerPresent and
     (ReadKeyValue(DataRoot + '\config\pg_admin.env',
        'PG_ADMIN_PASSWORD') = '') then begin
    Result :=
      'This PC already runs the PostgreSQL server that Klick POS ' +
      'installed (Windows service {#PgServiceName}), but the ' +
      'maintenance password file is missing or empty:' + LineBreak +
      DataRoot + '\config\pg_admin.env' + LineBreak + LineBreak +
      'Without that password the installer cannot open the existing ' +
      'database, and it will NOT create a new, empty database next to ' +
      'your data.' + LineBreak + LineBreak +
      'Recovery: restore that file from a backup of ' + DataRoot +
      '\config (uninstall and upgrade never delete it), then run this ' +
      'installer again. If no copy exists, reset the "postgres" ' +
      'superuser password of that server (pg_ctl / psql) and write a ' +
      'single line into that file:' + LineBreak +
      '  PG_ADMIN_PASSWORD=<the password you just set>' +
      LineBreak + LineBreak +
      'Nothing has been changed on this PC.';
    exit;
  end;
  Owner := PortOwner('{#HttpPort}');
  if Owner <> '' then begin
    if (Pos('SupermarketProBackend.exe', Owner) = 1) or
       ((Pos('python.exe', Owner) = 1) and OurServiceExists) then
      Log('P5: port {#HttpPort} held by this installation (' + Owner +
        ') — upgrade path, the service is stopped before files are copied')
    else begin
      Result := 'Port {#HttpPort} (used by the Klick POS service) is ' +
        'already in use by: ' + Owner + '.' + #13#10#13#10 +
        'Close that programme (or stop its service), then run this ' +
        'installer again. If you are not sure which programme it is, open ' +
        'Task Manager, find it in the Details tab and end it.';
      exit;
    end;
  end;

  Owner := PortOwner('{#PgPort}');
  if Owner <> '' then begin
    if Pos('postgres.exe', Owner) = 1 then
      Log('P5: an existing PostgreSQL already owns {#PgPort} (' + Owner +
        ') — the installer will REUSE that server and will not touch its ' +
        'databases')
    else begin
      Result := 'Port {#PgPort} (the database port) is already in use by: ' +
        Owner + ', which is not PostgreSQL.' + #13#10#13#10 +
        'Free that port (or stop that programme) and run this installer ' +
        'again. Klick POS cannot share the database port with an ' +
        'unrelated programme.';
      exit;
    end;
  end;
#endif
end;

{ ── Existing-PostgreSQL wizard page (reuse path) ─────────────────────
  A reused server is somebody else's PostgreSQL: creating our role and
  database needs its superuser credentials. Without them the pass can only
  fail with "password authentication failed for user app_user", which tells
  an operator nothing. Ask, explain, and pass it by file. }

{ ISPP treats a line that starts with '#' as a directive, so a Pascal
  '#13#10' continuation must never begin a line: use this constant. }
function NL: string;
begin
  Result := #13#10;
end;

function PostgresRegistryPresent: Boolean;
var
  Names: TArrayOfString;
begin
  Result := RegGetSubkeyNames(HKLM, 'SOFTWARE\PostgreSQL\Installations', Names);
end;

{ Directory holding psql.exe of an installed PostgreSQL (EDB writes
  "Base Directory" per registered installation). Used only to TEST the
  superuser password before it is accepted. }
function PostgresBinDir: string;
var
  Names: TArrayOfString;
  Base: string;
  I: Integer;
begin
  Result := '';
#if Defined(PRODUCTION)
  { The server this product installed lives in a directory we know, so its
    psql is used even if the registry key is missing (a repaired or moved
    installation) — the password test must reach the server we are about
    to talk to. }
  if FileExists(ExpandConstant('{#PgInstallDir}') + '\bin\psql.exe') then begin
    Result := ExpandConstant('{#PgInstallDir}') + '\bin';
    exit;
  end;
#endif
  if not RegGetSubkeyNames(HKLM, 'SOFTWARE\PostgreSQL\Installations', Names) then
    exit;
  for I := 0 to GetArrayLength(Names) - 1 do begin
    if RegQueryStringValue(HKLM,
        'SOFTWARE\PostgreSQL\Installations\' + Names[I],
        'Base Directory', Base) then
      if FileExists(Base + '\bin\psql.exe') then begin
        Result := Base + '\bin';
        exit;
      end;
  end;
end;

{ One pg_isready attempt: 0 means the server ACCEPTS connections on our
  port. -1 when no pg_isready is available (nothing can be concluded). }
function PgIsReadyOnce: Integer;
var
  Bin: string;
begin
  Bin := PostgresBinDir();
  if Bin = '' then begin
    Result := -1;
    exit;
  end;
  Result := RunExe('pg-isready', Bin + '\pg_isready.exe',
    '-h 127.0.0.1 -p {#PgPort} -q -t 3', ExpandConstant('{tmp}'));
end;

{ Waits for a server that is still starting: a RUNNING service can still
  refuse connections for a few seconds (postmaster replay/recovery), which
  is exactly how the previous check raced a healthy PostgreSQL. }
function WaitForPostgres(const Attempts: Integer): Boolean;
var
  I, Rc: Integer;
begin
  Result := False;
  if PostgresBinDir() = '' then
    exit;
  for I := 1 to Attempts do begin
    Rc := PgIsReadyOnce;
    if Rc = 0 then begin
      if I > 1 then
        Log(Format('PostgreSQL accepted connections after %d attempt(s)', [I]));
      Result := True;
      exit;
    end;
    { The array must stay on one line: a line beginning with `[` is read
      as a section tag by the Inno preprocessor. }
    Log(Format('pg_isready attempt %d/%d: not accepting yet (exit %d)', [I, Attempts, Rc]));
    if I < Attempts then
      Sleep(1500);
  end;
end;

function ExistingPostgresDetected: Boolean;
var
  Owner: string;
begin
  if PgDetectDone then begin
    Result := PgDetectResult;
    exit;
  end;
  { Service state alone is not proof: `sc query` may report RUNNING while
    the postmaster still refuses connections, and a healthy server may be
    reported as anything by a localized netstat. Ask the server itself, and
    give a starting one a few seconds. }
  Result := WaitForPostgres(5);
  if not Result then begin
    Owner := PortOwner('{#PgPort}');
    if Pos('postgres.exe', Owner) = 1 then begin
      Log('{#PgPort} is owned by ' + Owner +
        ' but pg_isready did not accept yet: the password test decides');
      Result := True;
    end;
  end;
  if (not Result) and PostgresRegistryPresent then
    Log('a PostgreSQL installation is registered but nothing accepts ' +
      'connections on {#PgPort}: provisioning will consider a dedicated ' +
      'instance');
  if PostgresBinDir() = '' then
    Log('pg_isready/psql not found: password verification and readiness ' +
      'checks are unavailable, the backend will verify');
  PgDetectDone := True;
  PgDetectResult := Result;
end;

{ Connects as the maintenance user to `postgres` on 127.0.0.1:{#PgPort}.
  Returns True when the password is accepted; on failure [ErrorText] holds
  psql's own message. When no psql can be found the check cannot run: it
  reports success (verified=False) and the backend still refuses to persist
  anything until provisioning itself has succeeded. }
function VerifyPgAdminPassword(const Password: string; var ErrorText: string;
  var Checked: Boolean): Boolean;
var
  Bin, Bat, OutFile, CmdLine: string;
  Rc: Integer;
begin
  Result := True;
  Checked := False;
  ErrorText := '';
  Bin := PostgresBinDir();
  if Bin = '' then begin
    Log('password test skipped: no psql.exe found');
    exit;
  end;

  Bat := ExpandConstant('{tmp}\pg_admin_check.bat');
  OutFile := ExpandConstant('{tmp}\pg_admin_check.txt');
  DeleteFile(OutFile);
  { The password travels in the environment, never on a command line and
    never in this .bat file, so neither can leak into a log. The redirect
    lives inside the .bat so cmd needs no nested quoting. }
  if not SaveStringToFile(Bat,
      '@echo off' + NL +
      '"' + Bin + '\psql.exe" -h 127.0.0.1 -p {#PgPort} -U postgres ' +
      '-d postgres -w -tAc "select 1" > "' + OutFile + '" 2>&1' + NL +
      'exit /b %ERRORLEVEL%' + NL, False) then begin
    Log('password test skipped: could not write ' + Bat);
    exit;
  end;

  SetEnvironmentVariable('PGPASSWORD', Password);
  SetEnvironmentVariable('PGCONNECT_TIMEOUT', '5');
  SetEnvironmentVariable('PGCLIENTENCODING', 'UTF8');
  CmdLine := '/C "' + Bat + '"';
  Rc := RunExe('pg-password-test', ExpandConstant('{cmd}'), CmdLine,
    ExpandConstant('{tmp}'));
  SetEnvironmentVariable('PGPASSWORD', '');
  DeleteFile(Bat);

  Checked := True;
  if Rc = 0 then begin
    Log('password test: accepted');
    LogStep('maintenance password verified against 127.0.0.1:{#PgPort}');
    exit;
  end;
  Result := False;
  ErrorText := Trim(ReadAllText(OutFile));
  if ErrorText = '' then
    ErrorText := Format('psql exited with code %d', [Rc]);
  { Never log psql's stderr verbatim: it can quote the user name and host,
    which is harmless, but the password itself is never echoed by psql. }
  Log('password test: REJECTED - ' + ErrorText);
end;

#if Defined(PRODUCTION)
{ Does the wizard have to ask for the maintenance password at all?

  The rule: ask ONLY when the server itself rejects the credential stored
  in <DATA_DIR>\config\pg_admin.env, or when there is no stored
  credential for a PostgreSQL server that this product did not install.
  A server installed BY this product is never asked about (its password
  was generated here and lives in pg_admin.env); its missing file is
  refused earlier, in PrepareToInstall, with a recovery path.

  The stored value is TESTED with a real psql login before it is trusted,
  and the password is never logged.  Cached: ShouldSkipPage is called
  several times per wizard page change. }
function PasswordPageNeeded: Boolean;
var
  Stored, ErrorText: string;
  Checked: Boolean;
begin
  if PgPageNeededDone then begin
    Result := PgPageNeeded;
    exit;
  end;
  PgPageNeededDone := True;
  PgPageNeeded := False;
  if not ExistingPostgresDetected then begin
    LogStep('no PostgreSQL accepts connections: dedicated install, no password page');
    exit;
  end;

  Stored := ReadKeyValue(DataRoot + '\config\pg_admin.env',
    'PG_ADMIN_PASSWORD');
  if Stored <> '' then begin
    if VerifyPgAdminPassword(Stored, ErrorText, Checked) then begin
      { Verified against the server: hand it to provisioning exactly like a
        typed password (temporary file, never a command line, never a log)
        and plan from THIS endpoint. }
      PgAdminPassword := Stored;
      PgAdminVerified := True;
      LogStep('stored maintenance password accepted; the wizard will not ask');
      exit;
    end;
    if Checked then begin
      PgStoredRejected := True;
      PgPageNeeded := True;
      LogStep('stored maintenance password REJECTED by the server: asking once');
      exit;
    end;
  end;

  if OurPostgresServerPresent then begin
    { Ours: the page is never shown, whatever the stored state is.  A
      missing file was already refused with a recovery path; a password
      that could not be tested (no psql) is re-verified by provisioning,
      which fails with the exit code that explains it. }
    LogStep('server installed by this product: the password page is never shown');
    exit;
  end;

  { A PostgreSQL server that is not ours and has no usable stored
    credential: its own superuser password has to be asked for. }
  PgPageNeeded := True;
end;
#endif

{ Existing database names on the server that owns {#PgPort}, one per line.
  Empty when the list cannot be read (then no name is auto-chosen). }
function PgQueryDatabases(const Password: string): string;
var
  Bin, Bat, OutFile, CmdLine: string;
  Rc: Integer;
begin
  Result := '';
  Bin := PostgresBinDir();
  if Bin = '' then
    exit;
  Bat := ExpandConstant('{tmp}\pg_db_list.bat');
  OutFile := ExpandConstant('{tmp}\pg_db_list.txt');
  DeleteFile(OutFile);
  if not SaveStringToFile(Bat,
      '@echo off' + NL +
      '"' + Bin + '\psql.exe" -h 127.0.0.1 -p {#PgPort} -U postgres ' +
      '-d postgres -w -tA -c "select datname from pg_database" > "' +
      OutFile + '" 2>&1' + NL +
      'exit /b %ERRORLEVEL%' + NL, False) then begin
    Log('database list skipped: could not write ' + Bat);
    exit;
  end;
  SetEnvironmentVariable('PGPASSWORD', Password);
  SetEnvironmentVariable('PGCONNECT_TIMEOUT', '5');
  CmdLine := '/C "' + Bat + '"';
  Rc := RunExe('pg-db-list', ExpandConstant('{cmd}'), CmdLine,
    ExpandConstant('{tmp}'));
  SetEnvironmentVariable('PGPASSWORD', '');
  DeleteFile(Bat);
  if Rc <> 0 then begin
    Log(Format('database list failed (psql exit %d)', [Rc]));
    exit;
  end;
  Result := ReadAllText(OutFile);
end;

function DbNameInList(const DbName, List: string): Boolean;
begin
  Result := List <> '';
  if Result then
    Result := Pos(NL + DbName + NL, NL + List + NL) > 0;
end;

function PickFreeDbName(const Base, List: string): string;
var
  I: Integer;
  Candidate: string;
begin
  Result := Base;
  if not DbNameInList(Result, List) then
    exit;
  for I := 2 to 50 do begin
    Candidate := Base + '_' + IntToStr(I);
    if not DbNameInList(Candidate, List) then begin
      Result := Candidate;
      exit;
    end;
  end;
end;

{ Fresh install on a shared server: never let the default name collide with
  a database that is not ours. Picks a free name for the operator, explains
  why, and honours /DBNAME. Returns False only when an explicitly requested
  name is already taken (the operator must choose another). }
function CheckFreshDatabaseName(const Password: string): Boolean;
var
  Requested, Candidate: string;
begin
  Result := True;
  PgDbNameOverride := '';
  if HasValidInstallMarker then begin
    Log('database name check skipped: upgrade keeps its database');
    exit;
  end;
  if DatabaseNameFromEnv() <> '' then begin
    Log('database name check skipped: the surviving configuration already '
      + 'names this installation''s database');
    exit;
  end;
  PgDbList := PgQueryDatabases(Password);
  if PgDbList = '' then begin
    Log('database name check skipped: could not list databases');
    exit;
  end;

  Requested := Trim(ExpandConstant('{param:DBNAME|}'));
  if Requested <> '' then begin
    if DbNameInList(Requested, PgDbList) then begin
      Result := False;
      LogStep('requested database already exists on the server: ' + Requested +
        ' (nothing created; the operator must choose another name)');
      MsgBox('The database "' + Requested + '" already exists on this ' +
        'PostgreSQL server. Klick POS never reuses or modifies a ' +
        'database it did not create.' + NL + NL +
        'Choose another name, e.g. /DBNAME=' + Requested + '_install, ' +
        'or leave /DBNAME out and the installer will pick one for you.',
        mbError, MB_OK);
    end;
    exit;
  end;

  if not DbNameInList('supermarket_pro', PgDbList) then
    exit;

  Candidate := PickFreeDbName('supermarket_pro_install', PgDbList);
  PgDbNameOverride := Candidate;
  LogStep('database name switched: supermarket_pro belongs to another ' +
    'installation; this install will use ' + Candidate);
  MsgBox('This PostgreSQL server already has a database named ' +
    '"supermarket_pro". It does not belong to this installation and will ' +
    'NOT be touched.' + NL + NL +
    'Klick POS will create and use its own database "' + Candidate +
    '" instead (plus its own login role).' + NL + NL +
    'To use a different name, re-run the installer with /DBNAME=<name>.',
    mbInformation, MB_OK);
end;

procedure InitializeWizard;
begin
  PgBinDirRun := PostgresBinDir();
#if Defined(PRODUCTION)
  PgAdminPage := CreateInputQueryPage(wpInfoBefore,
    'Existing PostgreSQL server',
    'This PC already has PostgreSQL',
    'Klick POS will REUSE the PostgreSQL server that is already installed ' +
    'and running on this PC instead of installing a second copy. It ' +
    'creates only its own role and its own database and never reads, ' +
    'alters or drops any other database.' + NL + NL +
    'Enter the password of that server''s superuser account (usually ' +
    '"postgres"). Next TESTS the connection: a wrong password is refused ' +
    'here, not in the middle of the installation.' + NL + NL +
    'This page is SKIPPED when Klick POS installed the PostgreSQL server ' +
    'itself (its password is kept in ' + DataRoot + '\config) and when the ' +
    'password stored by a previous installation is still accepted by the ' +
    'server. It appears only when that stored password is rejected, or ' +
    'when the PostgreSQL on this PC belongs to another product.' + NL + NL +
    'The password is stored (and then only after it has been verified) in ' +
    DataRoot + '\config for upgrades and backups.' + NL +
    'New PC with no PostgreSQL? This page is skipped.');
  PgAdminPage.Add('Superuser (postgres) password:', True);
#endif
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := False;
#if Defined(PRODUCTION)
  if (PgAdminPage <> nil) and (PageID = PgAdminPage.ID) then
    Result := not PasswordPageNeeded;
#endif
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Entered, Stored, ErrorText, PwUsed: string;
  Checked: Boolean;
begin
  Result := True;
#if Defined(PRODUCTION)
  if (PgAdminPage <> nil) and (CurPageID = PgAdminPage.ID) then begin
    { Never Trim() the password: a trailing space or '@' is part of the
      credential the operator typed, psql already verified it exactly, and
      the file handoff must carry the same bytes. Trim() is used only to
      decide whether the field is empty. }
    Entered := PgAdminPage.Values[0];
    if Trim(Entered) = '' then begin
      { Upgrade path: reuse the stored password, but only if it still works. }
      Stored := ReadKeyValue(DataRoot + '\config\pg_admin.env',
        'PG_ADMIN_PASSWORD');
      if Stored = '' then begin
        Result := False;
        MsgBox('Enter the password of the PostgreSQL server on this PC (user ' +
          '"postgres"). It is needed once, to create Klick POS''s own ' +
          'role and database.', mbError, MB_OK);
        exit;
      end;
      if VerifyPgAdminPassword(Stored, ErrorText, Checked) then begin
        PgAdminPassword := '';
        PgAdminVerified := True;
        if not CheckFreshDatabaseName(Stored) then
          Result := False;
        exit;
      end;
      { The stored credential was rejected by the server: ASK ONCE for the
        current one.  The stored file is neither moved aside nor overwritten
        here — the new value replaces it only after provisioning has
        verified it (--save-admin-password). }
      Result := False;
      MsgBox('The PostgreSQL password stored by the previous installation ' +
        'was rejected by the server:' + NL + NL + ErrorText + NL + NL +
        'Type the CURRENT superuser password of that server. It replaces ' +
        'the stored value only after it has been verified.',
        mbError, MB_OK);
      exit;
    end;

    if VerifyPgAdminPassword(Entered, ErrorText, Checked) then begin
      PgAdminPassword := Entered;
      PgAdminVerified := True;
      PwUsed := Entered;
      if not CheckFreshDatabaseName(PwUsed) then
        Result := False;
      exit;
    end;
    Result := False;
    MsgBox('Cannot connect to the PostgreSQL server on port {#PgPort} as ' +
      '"postgres" with that password:' + NL + NL + ErrorText + NL + NL +
      'Check the password (and that the server is running) and try again.',
      mbError, MB_OK);
  end;
#endif
end;

{ The provision step's stdout cannot be captured by Exec, so the backend
  writes the real reason to provision_error.txt / provision_report.json;
  copy it into install_steps.log before failing. }
procedure LogProvisionFailure(const Rc: Integer);
var
  ErrPath, ReportPath, Detail: string;
begin
  ErrPath := DataRoot + '\logs\provision_error.txt';
  ReportPath := DataRoot + '\logs\provision_report.json';
  Detail := '';
  if FileExists(ErrPath) then
    Detail := ReadAllText(ErrPath);
  if Detail <> '' then
    LogStep('provision reason: ' + Detail)
  else if FileExists(ReportPath) then
    LogStep('provision report (truncated): ' +
      Copy(ReadAllText(ReportPath), 1, 1500))
  else
    LogStep('provision produced no report; see the backend log');
  LogStep(Format('provision FAILED exit=%d (reason above; details in %s)', [Rc, ReportPath]));
end;

{ Appends a whole file to install_steps.log (bounded: the installer log
  is what a technician reads first). }
procedure AppendLogFile(const Path, Title: string);
var
  Lines: TArrayOfString;
  I: Integer;
begin
  if not FileExists(Path) then begin
    LogStep('--- ' + Title + ': file missing: ' + Path + ' ---');
    exit;
  end;
  if not LoadStringsFromFile(Path, Lines) then begin
    LogStep('--- ' + Title + ': unreadable: ' + Path + ' ---');
    exit;
  end;
  LogStep('--- ' + Title + ': ' + Path + ' ---');
  for I := 0 to GetArrayLength(Lines) - 1 do
    if I < 200 then
      LogStep('  ' + Lines[I]);
  if GetArrayLength(Lines) > 200 then
    LogStep('  ... (' + IntToStr(GetArrayLength(Lines) - 200) + ' more lines)');
end;

#if Defined(PRODUCTION)
{ P7: ACLs applied LAST, immediately before the service starts, by SID and
  per file.  In the sandbox the config files ended up with a DACL that
  granted nothing and the NetworkService backend crash-looped on
  PermissionError, while the installer reported success.

  Service-only: the credential files (config\.env, secrets.env,
  database.env) are made readable by the NetworkService account that runs
  the backend service.  A REHEARSAL build registers no service and runs as
  the logged-on user, so this step would only lock that user out of its own
  configuration (observed: run_production.py --check exit 4, PermissionError
  on config\.env).  It is therefore compiled out of REHEARSAL. }
procedure HardenConfigAcls(const VenvPy, BackendDir: string);
var
  Rc: Integer;
begin
  Rc := RunExe('config-acl', VenvPy,
    '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
    '" --phase pre-service', BackendDir);
  if Rc <> 0 then begin
    SelfCheckFailed := True;
    SelfCheckReason := 'the configuration files could not be secured for the ' +
      'service account (ACL self-check failed)';  
    AppendLogFile(DataRoot + '\logs\selfcheck.txt', 'ACL self-check');
    LogStep(Format('config ACL self-check FAILED (exit %d) - see above', [Rc]));
    RaiseException(SelfCheckReason + '.' + #13#10#13#10 +
      'Diagnostics were written to ' + DataRoot + '\logs\install_steps.log');
  end;
  LogStep('config ACL self-check OK');
end;
#endif

{ P7: the installation is only a success when the API answers with the
  database connected.  A failed start keeps the files in place (a retry
  resumes) but the wizard says so and never claims success. }
procedure WaitBackendHealth(const VenvPy, BackendDir: string);
var
  Rc: Integer;
begin
  Rc := RunExe('health', VenvPy,
    '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
    '" --phase post-service --url "http://127.0.0.1:{#HttpPort}/api/v1/health"' +
    ' --health-timeout 60', BackendDir);
  if Rc <> 0 then begin
    SelfCheckFailed := True;
    SelfCheckReason := 'the backend did not report a connected database on ' +
      'http://127.0.0.1:{#HttpPort}/api/v1/health within 60 seconds';
    AppendLogFile(DataRoot + '\logs\selfcheck.txt', 'health self-check');
    AppendLogFile(DataRoot + '\logs\backend.log', 'backend.log');
    AppendLogFile(DataRoot + '\logs\SupermarketProBackend.err.log',
      'WinSW error log');
    LogStep('=== health self-check FAILED ===');
    LogStep(SelfCheckReason);
    { A failed gate must not end with exit code 0: the caller (service
      manager, script, operator) has to see that this install is not
      working.  The files stay in place and the next run resumes. }
    RaiseException(SelfCheckReason + '.' + NL + NL +
      'The installation is not working yet. Diagnostics: ' + DataRoot +
      '\logs\install_steps.log and ' + DataRoot + '\logs\selfcheck.txt. ' +
      'Run the installer again once the cause is fixed; the database and ' +
      'the PostgreSQL instance are reused.');
  end else
    LogStep('health self-check OK (database connected)');
end;

#if Defined(REHEARSAL)
{ ── Phase 2.1: the service + post-service health gate, REHEARSAL edition ──

  The production path is guarded because it would otherwise touch the real
  Klick POS service.  This path reaches the same code shapes with isolated
  facts, so the gate can be tested for real:

    * service name  {#ServiceName}  (SupermarketProBackendHelperRehearsal)
    * binary        <isolated app>\SupermarketProBackend.exe
    * data root     D:\R5HelperRehearsal\data
    * account       LocalSystem (no stored password, no ACL lock-out)
    * port          18000

  Creating a service needs administrator rights.  Without them the installer
  says so once and runs the SAME health gate against a supervised backend
  process, so the gate is never silently skipped. }
{ True only when both authoritative REHEARSAL identity sources agree with
  this install's mode, database and isolated paths.  Called BEFORE the
  first backend process starts; a missing or conflicting pair aborts the
  install instead of letting the backend fall back to PRODUCTION. }
function RehearsalPreServiceIdentityOk: Boolean;
var
  MarkerFile, InstallFile: string;
begin
  MarkerFile := DataRoot + '\config\install_mode.txt';
  InstallFile := AppRoot + '\install.txt';
  Result :=
    (ReadKeyValue(MarkerFile, 'mode') = '{#ModeTag}') and
    SamePath(ReadKeyValue(MarkerFile, 'data_dir'), DataRoot) and
    SamePath(ReadKeyValue(MarkerFile, 'install_root'), AppRoot) and
    (ReadKeyValue(InstallFile, 'mode') = '{#ModeTag}') and
    (ReadKeyValue(InstallFile, 'database') = PendingDbName);
end;

function IsElevatedSession: Boolean;
var
  Rc: Integer;
begin
  Result := Exec(ExpandConstant('{cmd}'), '/C net session >NUL 2>NUL', '',
    SW_HIDE, ewWaitUntilTerminated, Rc) and (Rc = 0);
end;

{ REHEARSAL only (Phase 2.2): the practice tree has no service account.
  A Production build - or an earlier rehearsal that ran the backend as a
  service - can leave the Production credential DACL
  (SYSTEM/Administrators/NetworkService) on the config files and the logs
  directory.  That locks the logged-on user out of its own .env, and the
  rehearsal harness then cannot read the installation it just made.
  Restoring inheritance is safe here because the tree is isolated; the
  PRODUCTION build keeps HardenConfigAcls and is not touched. }
procedure RehearsalResetConfigAcls;
var
  Rc: Integer;
begin
  { The explicit mode marker the backend reads.  Production never writes it,
    so Production keeps the full ACL contract.  Phase 3D: the marker carries
    the two paths it is valid for, and the backend also cross-checks the
    independent identity record (install.txt, mode=REHEARSAL).  A copied or
    edited marker therefore keeps the Production hardening in place. }
  if not SaveStringToFile(DataRoot + '\config\install_mode.txt',
      'mode={#ModeTag}' + #13#10 +
      'data_dir=' + DataRoot + #13#10 +
      'install_root=' + AppRoot + #13#10 +
      'written=' + GetDateTimeString('yyyy-mm-dd hh:nn:ss', '-', ':') + #13#10,
      False) then begin
    LogStep('REHEARSAL: install_mode.txt could not be written');
    RaiseException('REHEARSAL: the install mode marker ' + DataRoot +
      '\config\install_mode.txt could not be written; refusing to start ' +
      'the backend without an authoritative mode.');
  end;
  if (ReadKeyValue(DataRoot + '\config\install_mode.txt', 'mode') <>
        '{#ModeTag}') or
     not SamePath(ReadKeyValue(DataRoot + '\config\install_mode.txt',
        'data_dir'), DataRoot) or
     not SamePath(ReadKeyValue(DataRoot + '\config\install_mode.txt',
        'install_root'), AppRoot) then
    RaiseException('REHEARSAL: install_mode.txt did not read back with ' +
      'the expected mode and isolated paths; refusing to start the backend.');
  LogStep('REHEARSAL: install mode marker written and verified: {#ModeTag}');
  Rc := RunExe('rehearsal-config-acl-reset', ExpandConstant('{cmd}'),
    '/C icacls "' + DataRoot + '\config" /reset /T /C >NUL 2>NUL', '');
  LogStep('REHEARSAL: config ACLs reset to inherited (exit ' + IntToStr(Rc) + ')');
  Rc := RunExe('rehearsal-logs-acl-reset', ExpandConstant('{cmd}'),
    '/C icacls "' + DataRoot + '\logs" /reset /T /C >NUL 2>NUL', '');
  LogStep('REHEARSAL: log ACLs reset to inherited (exit ' + IntToStr(Rc) + ')');
  { The Production contract also covers backups\ (Phase 3C) and license\
    (the licence/trial state).  REHEARSAL identity is now persisted BEFORE
    the first backend process starts, so the backend never applies that
    contract here; this reset still guarantees inherited ACLs in the
    isolated tree (backup/trial writes by the rehearsal user).  REHEARSAL
    only: Production never runs this. }
  Rc := RunExe('rehearsal-backups-acl-reset', ExpandConstant('{cmd}'),
    '/C icacls "' + DataRoot + '\backups" /reset /T /C >NUL 2>NUL', '');
  LogStep('REHEARSAL: backup ACLs reset to inherited (exit ' + IntToStr(Rc) + ')');
  Rc := RunExe('rehearsal-license-acl-reset', ExpandConstant('{cmd}'),
    '/C icacls "' + DataRoot + '\license" /reset /T /C >NUL 2>NUL', '');
  LogStep('REHEARSAL: licence ACLs reset to inherited (exit ' + IntToStr(Rc) + ')');
end;

function RehearsalPgServiceExists: Boolean;
var
  Rc: Integer;
begin
  Result := False;
  if Exec(ExpandConstant('{cmd}'),
      '/C sc query "{#RehearsalPgServiceName}" >NUL 2>NUL', '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    Result := (Rc = 0);
end;

procedure RehearsalServiceRegister;
var
  Rc: Integer;
  PgArg: string;
begin
  if not IsElevatedSession then begin
    LogStep('REHEARSAL: not elevated; the service could not be registered. ' +
      'The health gate runs against a supervised backend process instead.');
    exit;
  end;
  PgArg := '';
  if RehearsalPgServiceExists then begin
    PgArg := ' -PgService "' + '{#RehearsalPgServiceName}' + '"';
    LogStep('REHEARSAL: isolated PostgreSQL service dependency: ' +
      '{#RehearsalPgServiceName}');
  end;
  Rc := RunExe('rehearsal-xml', 'powershell.exe',
    '-NoProfile -ExecutionPolicy Bypass -File "' +
    AppRoot + '\backend\winsw\render_service_xml.ps1" -OutFile "' +
    AppRoot + '\SupermarketProBackend.xml" -InstallDir "' + AppRoot +
    '" -DataDir "' + DataRoot + '" -ServiceAccount ' +
    '{#ServiceAccountForInstall} -ServiceName "{#ServiceName}"' +
    ' -ServiceDisplayName "Klick POS Backend (REHEARSAL)"' + PgArg, AppRoot);
  if Rc <> 0 then begin
    SelfCheckFailed := True;
    SelfCheckReason := 'the rehearsal service XML could not be rendered ' +
      '(exit ' + IntToStr(Rc) + ')';
    LogStep('REHEARSAL: service XML render FAILED (exit ' +
      IntToStr(Rc) + ')');
    RequireOk('rehearsal-xml', Rc);
  end;
  { Idempotent pre-registration cleanup.  The service normally does not
    exist yet; WinSW logs 'The specified service does not exist as an
    installed service' and its stop returns 1060 (ERROR_SERVICE_DOES_NOT_
    EXIST).  That is expected here and is NOT suppressed from the wrapper
    log; real registration/start failures below are fatal. }
  RunExe('rehearsal-winsw-stop', AppRoot + '\SupermarketProBackend.exe',
    'stop', AppRoot);
  RunExe('rehearsal-winsw-uninstall', AppRoot + '\SupermarketProBackend.exe',
    'uninstall', AppRoot);
  Rc := RunExe('rehearsal-winsw-install', AppRoot + '\SupermarketProBackend.exe',
    'install', AppRoot);
  if Rc <> 0 then begin
    SelfCheckFailed := True;
    SelfCheckReason := 'the rehearsal backend service could not be ' +
      'registered (WinSW install exit ' + IntToStr(Rc) + ')';
    LogStep('REHEARSAL: service registration FAILED (exit ' +
      IntToStr(Rc) + ')');
    RequireOk('rehearsal-winsw-install', Rc);
  end;
  Rc := RunExe('rehearsal-winsw-start', AppRoot + '\SupermarketProBackend.exe',
    'start', AppRoot);
  if Rc <> 0 then begin
    LogStep('REHEARSAL: service start FAILED (exit ' + IntToStr(Rc) + ')');
    { A registered but not starting service must not stay behind with
      Automatic start.  Only our own verified binary is touched. }
    if ServiceBelongsToThisInstall then begin
      SetServiceStartType('demand');
      RunExe('rehearsal-winsw-stop-failed',
        AppRoot + '\SupermarketProBackend.exe', 'stop', AppRoot);
      RunExe('rehearsal-winsw-uninstall-failed',
        AppRoot + '\SupermarketProBackend.exe', 'uninstall', AppRoot);
    end;
    SelfCheckFailed := True;
    SelfCheckReason := 'the rehearsal backend service could not be started ' +
      '(WinSW start exit ' + IntToStr(Rc) + ')';
    RequireOk('rehearsal-winsw-start', Rc);
  end;
  LogStep('REHEARSAL service "{#ServiceName}" registered and started');
end;

procedure RehearsalStartBackendProcess;
var
  Rc: Integer;
begin
  { The setup process inherits the caller's environment.  A PORT left over
    from a shell would make the backend bind the wrong port (observed:
    port_in_use on 58161), so the isolated values are set explicitly. }
  SetEnvironmentVariable('PORT', '{#HttpPort}');
  SetEnvironmentVariable('HOST', '127.0.0.1');
  if not Exec(AppRoot + '\backend\.venv\Scripts\python.exe',
      'run_production.py', AppRoot + '\backend', SW_HIDE, ewNoWait, Rc) then
    RaiseException('The rehearsal backend could not be started for the ' +
      'health gate.');
  LogStep('REHEARSAL: backend started as a supervised process');
end;

{ RehearsalPortPid and the guarded process-stop logic live in
  rehearsal_process_guard.iss.  RehearsalStopBackend is defined near the
  service-identity helpers so rollback/reinstall paths can use it too. }
procedure RehearsalHealthGate(const VenvPy, BackendDir: string);
var
  Rc: Integer;
  Url, Timeout: string;
begin
  Url := 'http://127.0.0.1:{#HttpPort}/api/v1/health';
  Timeout := '60';
  if Uppercase(Trim(GetEnv('KLICKPOS_REHEARSAL_HEALTHFAIL'))) = '1' then begin
    { Rehearsal-only test hook: a path the API does not serve makes the gate
      fail deterministically AFTER a successful migration.  It cannot be
      passed on the command line of a production build (compiled out). }
    Url := 'http://127.0.0.1:{#HttpPort}/api/v1/health-rehearsal-fail';
    Timeout := '8';
    LogStep('REHEARSAL test hook /REHEARSALHEALTHFAIL: the health gate is ' +
      'expected to FAIL');
  end;
  if not IsElevatedSession then
    RehearsalStartBackendProcess;
  Rc := RunExe('health', VenvPy,
    '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
    '" --phase post-service --url "' + Url + '" --health-timeout ' + Timeout,
    BackendDir);
  if Rc <> 0 then begin
    SelfCheckFailed := True;
    SelfCheckReason := 'the backend did not report a connected database on ' +
      Url + ' within ' + Timeout + ' seconds';
    AppendLogFile(DataRoot + '\logs\selfcheck.txt', 'health self-check');
    AppendLogFile(DataRoot + '\logs\backend.log', 'backend.log');
    LogStep('=== health self-check FAILED (rehearsal) ===');
    LogStep(SelfCheckReason);
    { A failed gate must never leave an automatically starting service and
      a running backend behind.  THIS happens BEFORE the exception: once
      RaiseException runs, no later statement is executed. }
    SetServiceStartType('demand');
    if not RehearsalStopBackend('health-failure') then
      SelfCheckReason := SelfCheckReason + '; cleanup refused: an unverified ' +
        'process holds port {#HttpPort} and was NOT terminated';
    RaiseException(SelfCheckReason + '.' + NL + NL +
      'The installation is not working yet. Diagnostics: ' + DataRoot +
      '\logs\install_steps.log and ' + DataRoot + '\logs\selfcheck.txt. ' +
      'Run the installer again once the cause is fixed; the database is ' +
      'reused and the previous payload is kept.');
  end else begin
    { Phase 2.2: a PASSING gate leaves the rehearsal SERVICE running.  The
      commit step then writes start type AUTO, so the rehearsal ends in the
      same state a Production install reaches (RUNNING + AUTO_START). }
    LogStep('health self-check OK (database connected)');
    { A supervised process, however, belongs to this setup process.  If it
      outlived the install it would hold <app>\backend open and the NEXT
      upgrade's move would fail (observed in the M4 harness upgrade).  The
      same guarded stop is used here (reinstall cleanup); an unverified
      listener is never killed and the install aborts safely instead. }
    if not ServiceBelongsToThisInstall then
      if not RehearsalStopBackend('reinstall-cleanup') then begin
        SelfCheckFailed := True;
        SelfCheckReason := 'the backend passed the health check, but cleanup ' +
          'refused to stop an unverified process on port {#HttpPort}; it was ' +
          'NOT terminated';
        LogStep('=== reinstall cleanup REFUSED safely ===');
        RaiseException(SelfCheckReason + '.' + NL + NL +
          'Stop the process that owns port {#HttpPort} and run the installer ' +
          'again.');
      end;
  end;
end;
#endif

#if Defined(PRODUCTION)
{ pg-recovery (D2/D7): record the EXACT service name of the PostgreSQL
  instance THIS product provisioned in <DATA_DIR>\config\.env as
  PG_SERVICE_NAME.

  The edit is done by installer_selfcheck.py --phase pg-service-env, a
  byte-level patch: only that one line can change, the encoding and the
  line endings are kept, and the file is NOT written when the value is
  already correct (so an upgrade of a working install leaves .env
  byte-for-byte identical).  A missing or empty line is filled in (that is
  the upgrade from a release that predates recovery); a line naming a
  different service is corrected.  No other setting is ever touched.

  When the server is not ours the procedure does nothing at all: the
  backend uses this value to decide which service it may start, and an
  external/shared server must never appear here. }
procedure EnsurePgServiceName(const VenvPy, BackendDir: string);
var
  Rc: Integer;
begin
  if not OurPostgresServerPresent then begin
    LogStep('pg-recovery: no KlickPOS-owned PostgreSQL service; ' +
      'PG_SERVICE_NAME left empty (externally managed servers are never ' +
      'started by the backend)');
    exit;
  end;
  if not FileExists(DataRoot + '\config\.env') then begin
    LogStep('pg-recovery: .env missing; PG_SERVICE_NAME not written');
    exit;
  end;
  Rc := RunExe('pg-service-env', VenvPy,
    '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
    '" --phase pg-service-env --service "{#PgServiceName}"', BackendDir);
  if Rc <> 0 then
    LogStep('pg-recovery: PG_SERVICE_NAME not written (see the line above); ' +
      'automatic PostgreSQL recovery will need an administrator')
  else
    LogStep('pg-recovery: PG_SERVICE_NAME={#PgServiceName}');
end;
#endif

#if Defined(PRODUCTION)
{ pg-recovery: grant SERVICE_START + SERVICE_QUERY_STATUS to the backend
  service account — and ONLY that, on ONLY our own PostgreSQL service.

  The Python self-check performs the ownership proof (sc qc data dir must be
  our own), the idempotent single-ACE add and the post-change verification.
  This procedure never runs for a reused/external server.

  A refusal (locked-down DACL, group policy) is logged but does NOT fail the
  installation: the POS works, only auto-recovery degrades to a clear
  "needs an administrator" message. }
procedure RunPgRecoveryAcl(const VenvPy, BackendDir: string);
var
  Rc: Integer;
begin
  if not OurPostgresServerPresent then begin
    LogStep('pg-recovery-acl skipped (externally managed PostgreSQL; ' +
      'service DACL not modified)');
    exit;
  end;
  Rc := RunExe('pg-recovery-acl', VenvPy,
    '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
    '" --phase recovery-acl --service "{#PgServiceName}"' +
    ' --pg-data-dir "' + ExpandConstant('{#PgDataDir}') + '"' +
    ' --pg-port "{#PgPort}"', BackendDir);
  if Rc <> 0 then
    LogStep(Format('pg-recovery-acl FAILED (exit %d) — automatic PostgreSQL ' +
      'recovery will need an administrator; see the line above', [Rc]))
  else
    LogStep('pg-recovery-acl OK');
end;
#endif

procedure CurPageChanged(CurPageID: Integer);
var
  Message: string;
begin
  if (CurPageID = wpFinished) and SelfCheckFailed then begin
    { A line beginning with '#' would be read as a preprocessor directive,
      so the line breaks come from NL instead of inline #13#10 codes. }
    Message := 'The files were installed, but the installation is NOT working yet.';
    Message := Message + NL + NL + SelfCheckReason + '.';
    Message := Message + NL + NL + 'Diagnostics: ' + DataRoot +
      '\logs\install_steps.log, ' + DataRoot + '\logs\selfcheck.txt, ' +
      DataRoot + '\logsackend.log.';
    Message := Message + NL + 'Run this installer again once the cause is ' +
      'fixed; the database and the PostgreSQL instance are reused.';
    WizardForm.FinishedLabel.Caption := Message;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  VenvPy, BackendDir: string;
  Rc: Integer;
  IdentityMsg: string;
begin
  if CurStep = ssInstall then begin
#if Defined(PRODUCTION)
    { M3: stop the service BEFORE files are replaced (python.exe is
      locked while the service runs). Ignore failures: a fresh machine
      has no service yet. }
    if FileExists(AppRoot + '\SupermarketProBackend.exe') and
       ServiceBelongsToThisInstall then begin
      RunExe('winsw-stop-precopy', AppRoot + '\SupermarketProBackend.exe',
        'stop', AppRoot);
    end;
#endif
    { H2: keep the working payload and stop any automatic start BEFORE
      the file copy replaces it.  A failure here aborts before anything
      has changed. }
    PrepareRollbackPayload;
    exit;
  end;

  if CurStep <> ssPostInstall then
    exit;

  CreateDataDirs;
  StepLog := DataRoot + '\logs\install_steps.log';
  LogStep('=== install begin ({#ModeTag} {#MyAppVersion}) ===');

  { Cached from PrepareToInstall: an unexpected identity error still stops
    here before the database is touched, with the readable message. }
  IdentityMsg := ResolveIdentity;
  if IdentityMsg <> '' then
    RaiseException(IdentityMsg);
  EnsureEnvFile(PendingDbName);

  { Child-process environment: DATA_DIR is what makes every backend
    process resolve <DATA_DIR>\config (R1/R2/R3). }
  SetEnvironmentVariable('DATA_DIR', DataRoot);
  SetEnvironmentVariable('PYTHONUTF8', '1');
  SetEnvironmentVariable('PIP_DISABLE_PIP_VERSION_CHECK', '1');
#if Defined(PRODUCTION)
  { Second R3 execution gate — production only, never in rehearsal. }
  SetEnvironmentVariable('R3_ALLOW_POSTGRESQL_INSTALL', '1');
#endif

  BackendDir := AppRoot + '\backend';
  VenvPy := BackendDir + '\.venv\Scripts\python.exe';

  { The wizard stays on the progress page during these long steps: tell the
    operator what is happening instead of leaving a frozen bar. }
  WizardForm.StatusLabel.Caption :=
    'Preparing the application runtime (first run only, a few minutes)...';

  { Step 1: venv from the staged runtime (idempotent). }
  Rc := RunExe('venv', BackendDir + '\python\python.exe',
    '-m venv "' + BackendDir + '\.venv"', BackendDir);
  RequireOk('venv', Rc);

  { Step 2: offline wheelhouse (contract 13). }
  Rc := RunExe('pip', VenvPy,
    '-m pip install --disable-pip-version-check --no-index ' +
    '--find-links "' + BackendDir + '\wheelhouse" ' +
    '-r "' + BackendDir + '\requirements.lock.txt"', BackendDir);
  RequireOk('pip', Rc);

  { Step 3: R3 provisioning pass (create-if-absent, migrate, RBAC,
    database.env; M3 backup first when upgrading). }
  WizardForm.StatusLabel.Caption :=
    'Setting up the database. If PostgreSQL has to be installed this can ' +
    'take 10-20 minutes; the installer writes a log to ' +
    DataRoot + '\logs\install_steps.log';
  WritePgAdminPasswordFile;
  Rc := RunExe('provision', VenvPy, ProvisionArgs(PendingDbName), BackendDir);
  DeleteFile(PgAdminPasswordFile);
  if Rc <> 0 then begin
    MigrationBlocked := True;
    LogProvisionFailure(Rc);
    RequireOk('provision', Rc);
  end;

  { H2: the schema is now the NEW one.  From here the new binaries must stay
    in place; only a failure BEFORE this line rolls the payload back. }
  MigrationSucceeded := True;
  LogStep('migration succeeded: the new payload is now the active one');

#if Defined(REHEARSAL)
  { Audit correction 2026-12-29: persist the authoritative REHEARSAL mode
    marker and install.txt identity BEFORE the first backend process starts
    (`--check`, the service and the health gate all read the same pair).
    An upgrade that already carries a matching REHEARSAL identity keeps it
    unchanged until the final CommitIdentity; a fresh/repaired install
    writes it now.  Missing or conflicting markers abort before startup. }
  RehearsalResetConfigAcls;
  if (ReadKeyValue(AppRoot + '\install.txt', 'mode') <> '{#ModeTag}') or
     (ReadKeyValue(AppRoot + '\install.txt', 'database') <> PendingDbName) then
    CommitIdentity;
  if not RehearsalPreServiceIdentityOk then begin
    LogStep('REHEARSAL: REFUSED - mode marker or install.txt identity is ' +
      'missing or conflicting; no backend process was started');
    RaiseException('REHEARSAL identity is missing or conflicting: ' + DataRoot +
      '\config\install_mode.txt and ' + AppRoot + '\install.txt must both ' +
      'record mode={#ModeTag} for this install. No backend process was ' +
      'started. Run the installer again after checking those files.');
  end;
  LogStep('REHEARSAL: mode marker and install.txt identity verified ' +
    'before the first backend process');
#endif

#if Defined(PRODUCTION)
  { Step 3b: VC++ runtime guarantee (R6 contract 7) — after EDB provisioning,
    before the health gate and before service registration. }
  ProductionVcRedist;
#endif

  WizardForm.StatusLabel.Caption := 'Starting the service and checking the API...';

#if Defined(PRODUCTION)
  { Step 3b-bis (pg-recovery): record the EXACT owned service name so the
    backend watchdog knows what it may start.  Runs after provisioning (the
    service exists only from then on) and only for our own server. }
  EnsurePgServiceName(VenvPy, BackendDir);
#endif

  { Step 3c: ACLs for the credential files and logs — last step that
    touches config, immediately before the service is registered.
    PRODUCTION only (see the procedure): the rehearsal has no service. }
#if Defined(PRODUCTION)
  HardenConfigAcls(VenvPy, BackendDir);
#endif

  { Step 4: launcher health gate — --check must exit 0 (R2). }
  Rc := RunExe('check', VenvPy,
    '"' + BackendDir + '\run_production.py" --check', BackendDir);
  RequireOk('check', Rc);

#if Defined(PRODUCTION)
  ProductionServiceRegister;
  InstallRestoreHelper(VenvPy, BackendDir, PendingDbName);
  RunPgRecoveryAcl(VenvPy, BackendDir);
  ProductionFirewall;
  { Step 5: prove the installation works, not just that files were copied. }
  WaitBackendHealth(VenvPy, BackendDir);
#else
  { Phase 2.1: the rehearsal build registers its own uniquely named service
    and runs the same post-service health gate.  The REHEARSAL marker and
    install.txt identity were already verified above, before `--check`, so
    the service and health gate both resolve install_mode=REHEARSAL. }
  RehearsalServiceRegister;
  { Policy A: the helper is provisioned only when the preserved/written
    .env explicitly enables it; default fresh installs skip this path. }
  InstallRestoreHelper(VenvPy, BackendDir, PendingDbName);
  RehearsalHealthGate(VenvPy, BackendDir);
#endif

  if not SelfCheckFailed then begin
    CommitIdentity;
    { Full success (migration + health + identity): the previous payload is
      no longer needed.  This is also what tells DeinitializeSetup not to
      roll anything back. }
    CommitActivation;
    LogStep('=== install OK ===');
  end else
    LogStep('=== install FAILED: self-check (see above) ===');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  { Never declare a local `AppRoot`: it is a unit-level function (line 180)
    and Inno Setup rejects the duplicate identifier. }
  UninstallRoot, BackendDir, VenvPy: string;
  Rc: Integer;
begin
  if CurUninstallStep <> usUninstall then
    exit;

  UninstallRoot := ExpandConstant('{app}');
  BackendDir := UninstallRoot + '\backend';
  VenvPy := BackendDir + '\.venv\Scripts\python.exe';

#if Defined(PRODUCTION)
  { pg-recovery: remove ONLY the access-control entry this product added.

    NOT a restore of a saved SDDL — an administrator or third-party tooling
    may legitimately have changed the service DACL since installation, and
    blowing that away would be a security regression.  The Python self-check
    re-proves ownership (sc qc data dir) and strips exactly
    (A;;LCRP;;;S-1-5-20), preserving every other entry. }
  if FileExists(VenvPy) and ServiceExists('{#PgServiceName}') then begin
    Rc := RunExe('pg-recovery-acl-remove', VenvPy,
      '"' + BackendDir + '\installer_selfcheck.py" --data-dir "' + DataRoot +
      '" --phase recovery-acl --remove --service "{#PgServiceName}"' +
      ' --pg-data-dir "' + ExpandConstant('{#PgDataDir}') + '"', BackendDir);
    if Rc <> 0 then
      Log('pg-recovery-acl: ACE not removed (exit ' + IntToStr(Rc) +
        '); service DACL left unchanged')
    else
      Log('pg-recovery-acl: KlickPOS ACE removed; unrelated entries kept');
  end;
#endif

  { Owner policy B: ordinary uninstall preserves the complete data root:
    the Production database, all business records, license.state, hmac.key,
    trial.state, activation identity, backups and recovery evidence.  The
    machine-wide trial ledger (commonappdata\KlickPOS\Licensing) is
    outside the data root and is never touched either, so a reinstall
    cannot start a second 10-day trial.  Only program files and this
    installation's own service registrations are removed.  A complete
    removal is an explicit manual owner operation and is never performed
    by the ordinary uninstaller. }
  Log('license, database, backups and business data preserved by policy: ' +
    DataRoot);
  Log('machine-wide trial ledger preserved by policy: ' +
    ExpandConstant('{commonappdata}\KlickPOS\Licensing'));

  { Remove the restore helper service only when it was provisioned from
    this install tree (its wrapper exists there).  Helper config, role and
    audit files stay under the preserved data root.  Best effort. }
  if FileExists(VenvPy) and
     FileExists(UninstallRoot + '\KlickPOSRestoreHelper.exe') then
    RunExe('uninstall-restore-helper', VenvPy,
      '-m app.business_backup.helper_provision --action uninstall' +
      ' --data-dir "' + DataRoot + '" --install-dir "' + UninstallRoot + '"',
      UninstallRoot + '\backend');

#if Defined(REHEARSAL)
  { Phase 2.1: remove the uniquely named rehearsal service.  Removing it
    itself needs administrator rights; when the uninstaller is not elevated
    the service stays and is reported, never silently left behind. }
  if DirExists(UninstallRoot) then begin
    if ServiceRunsBinary('{#ServiceName}',
        UninstallRoot + '\SupermarketProBackend.exe') then begin
      RunExe('uninstall-rehearsal-stop', UninstallRoot + '\SupermarketProBackend.exe',
        'stop', UninstallRoot);
      RunExe('uninstall-rehearsal-winsw', UninstallRoot + '\SupermarketProBackend.exe',
        'uninstall', UninstallRoot);
    end;
  end;
#endif
#if Defined(PRODUCTION)
  if FileExists(UninstallRoot + '\SupermarketProBackend.exe') then begin
    RunExe('uninstall-winsw-stop', UninstallRoot + '\SupermarketProBackend.exe',
      'stop', UninstallRoot);
    RunExe('uninstall-winsw', UninstallRoot + '\SupermarketProBackend.exe',
      'uninstall', UninstallRoot);
  end;
  { Best effort: rules only exist when LAN_MODE=1 created them. }
  RunExe('uninstall-fw-tcp', 'netsh.exe',
    'advfirewall firewall delete rule name="Supermarket Pro HTTP"', UninstallRoot);
  RunExe('uninstall-fw-udp', 'netsh.exe',
    'advfirewall firewall delete rule name="Supermarket Pro Discovery"',
    UninstallRoot);
#endif
end;
