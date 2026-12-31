; ── .env update test host ────────────────────────────────────────────────
;
; NOT a customer installer.  It compiles the REAL installer\env_update.iss,
; runs UpdateEnvFileSetting on the file named by /ENV=<path>, and writes the
; outcome to /OUT=<path>.  It changes nothing else.

#define ModeTag "TEST"
#define MyAppVersion "1.0.6-test"

[Setup]
AppId={{3F7D2B64-8C15-4A29-9B73-5E1A6C0D2F48}
AppName=Klick POS env update test
AppVersion=1.0.6
AppPublisher=Klick POS
DefaultDirName={tmp}\klickpos-env-update-test
CreateAppDir=no
Uninstallable=no
OutputBaseFilename=env_update_test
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
#include "..\env_update.iss"

function Flag(const B: Boolean): string;
begin
  if B then
    Result := '1'
  else
    Result := '0';
end;

procedure RunUpdate;
var
  EnvPath, OutPath, StatusText, ErrorMsg: string;
  Changed, Ok: Boolean;
begin
  EnvPath := ExpandConstant('{param:ENV}');
  OutPath := ExpandConstant('{param:OUT}');
  Ok := UpdateEnvFileSetting(EnvPath, 'RESTORE_HELPER_ENABLED', 'true',
    Changed, StatusText, ErrorMsg);
  if not SaveStringToFile(OutPath,
      'ok=' + Flag(Ok) + #13#10 +
      'changed=' + Flag(Changed) + #13#10 +
      'status=' + StatusText + #13#10 +
      'error=' + ErrorMsg + #13#10, False) then
    RaiseException('could not write result file');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
    RunUpdate;
end;
