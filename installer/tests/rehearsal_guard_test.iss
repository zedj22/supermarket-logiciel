; Minimal host that compiles and runs the REAL rehearsal process guard code
; (installer\rehearsal_process_guard.iss).  Installs nothing, touches no
; service, database or Program Files.  Used by test_rehearsal_process_guard.ps1.

#define ModeTag "GUARD-TEST"
#define MyAppName "Klick POS guard test"
#define MyAppVersion "1.0.6-test"

[Setup]
AppId={{B7F4D2A1-6E35-4C8F-9B42-1A7D5C3E9F60}
AppName=Klick POS process guard test
AppVersion=1.0.6-test
AppPublisher=Klick POS
DefaultDirName={tmp}\klickpos-guard-test-app
CreateAppDir=no
Uninstallable=no
OutputBaseFilename=rehearsal_guard_test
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
#include "..\rehearsal_process_guard.iss"

procedure RunTest;
var
  Mode, Pid, Root, Port, OutFile, Value: string;
  Rc: Integer;
begin
  Mode := ExpandConstant('{param:MODE|verify}');
  Pid := ExpandConstant('{param:PID|}');
  Root := ExpandConstant('{param:ROOT|}');
  Port := ExpandConstant('{param:PORT|18000}');
  OutFile := ExpandConstant('{param:OUT|}');
  if Mode = 'stop' then begin
    Rc := RehearsalStopVerifiedBackend(Port, Root);
    Value := 'rc=' + IntToStr(Rc);
  end else if Mode = 'portpid' then begin
    Value := 'pid=' + RehearsalPortPid(Port);
  end else begin
    Rc := RehearsalVerifyBackendPid(Pid, Root);
    Value := 'rc=' + IntToStr(Rc);
  end;
  if not SaveStringToFile(OutFile, Value, False) then
    RaiseException('could not write ' + OutFile);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
    RunTest;
end;
