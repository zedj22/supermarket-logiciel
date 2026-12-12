; ── Installation-identity test host ─────────────────────────────────────────
;
; NOT a customer installer.  It compiles the REAL installer/tests/..\identity.iss
; with stubbed AppRoot/DataRoot/LogStep/Read* helpers, feeds it a scenario
; built by test_identity.ps1 in a temporary folder, and writes the decision to
; the file named by /OUT=<path>.
;
; It installs nothing, touches no Program Files, no service, no database.

#define ModeTag "TEST"
#define MyAppVersion "1.0.1-test"

[Setup]
AppId={{2E6C1A55-9D43-4C7B-8F21-6A0D9E4B7C31}
AppName=Klick POS identity test
AppVersion=1.0.1
AppPublisher=Klick POS
DefaultDirName={tmp}\klickpos-identity-test-app
CreateAppDir=no
Uninstallable=no
OutputBaseFilename=identity_test
PrivilegesRequired=lowest
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableWelcomePage=yes
DisableReadyPage=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0

[Code]
var
  TestError: string;

function AppRoot: string;
begin
  Result := ExpandConstant('{param:APPROOT}');
end;

function DataRoot: string;
begin
  Result := ExpandConstant('{param:DATAROOT}');
end;

procedure LogStep(const Msg: string);
begin
  Log(Msg);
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

{ The code under test. }
#include "..\identity.iss"

function Flag(const B: Boolean): string;
begin
  if B then
    Result := '1'
  else
    Result := '0';
end;

procedure ReportIdentity;
var
  OutFile, Fields: string;
  Err2, Db1: string;
  Seq1: Integer;
  Stable: Boolean;
begin
  TestError := ResolveIdentity;
  Db1 := PendingDbName;
  Seq1 := PendingSeq;
  Err2 := ResolveIdentity;
  Stable := (Err2 = TestError) and (PendingDbName = Db1) and
    (PendingSeq = Seq1);

  if (TestError = '') and (not Stable) then
    TestError := 'identity resolution is not idempotent (internal error)';

  if TestError = '' then begin
    { In the real installer the file copy has already created AppRoot. }
    ForceDirectories(AppRoot);
    CommitIdentity;
  end;

  OutFile := ExpandConstant('{param:OUT}');
  Fields :=
    'error=' + Flag(TestError <> '') + IdNL +
    'stable=' + Flag(Stable) + IdNL +
    'upgrade=' + Flag(UpgradeMode) + IdNL +
    'reused=' + Flag(IdentityReused) + IdNL +
    'db=' + PendingDbName + IdNL +
    'seq=' + IntToStr(PendingSeq) + IdNL;
  if not SaveStringToFile(OutFile, Fields, False) then
    RaiseException('could not write ' + OutFile);
  if not SaveStringToFile(OutFile + '.error', TestError, False) then
    RaiseException('could not write ' + OutFile + '.error');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
    ReportIdentity;
end;
