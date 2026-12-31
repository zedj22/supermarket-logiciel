//  REHEARSAL process-identity guard.
// ;
// ; Included by setup.iss (REHEARSAL build only) and by the isolated test host
// ; installer\tests\rehearsal_guard_test.iss.  All functions are self-contained
// ; so the SAME code is compiled into the installer and exercised by the tests.
// ;
// ; Safety rule: a process is never terminated because of its port alone.
// ; Before any taskkill, the listener PID is looked up, its executable path must
// ; resolve exactly to <expected-root>\SupermarketProBackend.exe, the install
// ; root must not contain a junction/symlink, the file must exist, and the
// ; process command line must start with that exact executable path.  When any
// ; check cannot be established the function returns a non-zero code and the
// ; caller aborts without terminating the process.
// ;
// ; Return codes from RehearsalVerifyBackendPid:
// ;   0  identity established
// ;   1  process identity lookup failed (bad PID, WMI error, not found)
// ;   2  executable path is not the expected install binary
// ;   3  process does not belong to the expected installation (command line)
// ;   4  installation root/path is missing or redirected (unsafe)
// ;   5  termination failed after a verified identity match
// 
function GuardIsDigits(const S: string): Boolean;
var
  I: Integer;
begin
  Result := S <> '';
  if not Result then
    exit;
  for I := 1 to Length(S) do
    if (S[I] < '0') or (S[I] > '9') then begin
      Result := False;
      exit;
    end;
end;

function GuardNormPath(const Path: string): string;
var
  S: string;
begin
  S := Uppercase(Trim(Path));
  while (Length(S) > 3) and (S[Length(S)] = '\') do
    Delete(S, Length(S), 1);
  Result := S;
end;

function GuardReadText(const FileName: string): string;
var
  S: AnsiString;
begin
  Result := '';
  if LoadStringFromFile(FileName, S) then
    Result := Trim(String(S));
end;

function GuardSamePath(const A, B: string): Boolean;
begin
  Result := (A <> '') and (B <> '') and (GuardNormPath(A) = GuardNormPath(B));
end;

{ True when this path itself is a junction, symbolic link or mount point.
  fsutil exit 0 = it IS a reparse point; 4390 = it is not.  Any other result
  is treated as unsafe (unknown). }
function GuardIsReparsePoint(const Path: string): Boolean;
var
  Rc: Integer;
begin
  Result := True;
  if (not DirExists(Path)) and (not FileExists(Path)) then
    exit;
  if not Exec(ExpandConstant('{cmd}'),
      '/C fsutil reparsepoint query "' + Path + '" >NUL 2>NUL', '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  Result := (Rc = 0);
end;

{ True when ANY component of the path is redirected.  Fails closed when the
  path does not exist or a component cannot be inspected. }
function GuardPathChainIsRedirected(const Path: string): Boolean;
var
  P, Parent: string;
begin
  Result := True;
  P := GuardNormPath(Path);
  if (P = '') or (not DirExists(Path)) then
    exit;
  while Length(P) > 0 do begin
    if GuardIsReparsePoint(P) then
      exit;
    if Length(P) <= 3 then
      break;
    Parent := GuardNormPath(ExtractFileDir(P));
    if (Parent = P) or (Parent = '') then
      break;
    P := Parent;
  end;
  Result := False;
end;

{ First token of a Windows command line (quoted or unquoted). }
function GuardFirstToken(const CmdLine: string): string;
var
  S: string;
  I: Integer;
begin
  Result := '';
  S := Trim(CmdLine);
  if S = '' then
    exit;
  if S[1] = '"' then begin
    I := 2;
    while (I <= Length(S)) and (S[I] <> '"') do
      I := I + 1;
    if I <= Length(S) then
      Result := Copy(S, 2, I - 2);
  end else begin
    I := 1;
    while (I <= Length(S)) and (S[I] <> ' ') and (S[I] <> #9) do
      I := I + 1;
    Result := Copy(S, 1, I - 1);
  end;
end;

{ PID of the listener on Port, or ''.  A listener is found by its FOREIGN
  address being wildcard port 0, never by localized text. }
function RehearsalPortPid(const Port: string): string;
var
  TmpFile, CmdLine, Line, Tail: string;
  Lines: TArrayOfString;
  I, Rc, P: Integer;
begin
  Result := '';
  TmpFile := ExpandConstant('{tmp}\rehearsal-netstat.txt');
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
      if GuardIsDigits(Result) then
        exit;
      Result := '';
    end;
  end;
end;

{ Read ExecutablePath and CommandLine for Pid through CIM/WMI.  Returns False
  for an invalid PID, an absent process, or any lookup error. }
function GuardReadProcessInfo(const Pid: string; var ExePath, CmdLine: string): Boolean;
var
  PathFile, CmdFile, Command: string;
  Rc: Integer;
begin
  Result := False;
  ExePath := '';
  CmdLine := '';
  if not GuardIsDigits(Pid) then
    exit;
  PathFile := ExpandConstant('{tmp}\rehearsal-pid-path.txt');
  CmdFile := ExpandConstant('{tmp}\rehearsal-pid-cmd.txt');
  if FileExists(PathFile) then DeleteFile(PathFile);
  if FileExists(CmdFile) then DeleteFile(CmdFile);
  Command := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' +
    '$ErrorActionPreference=''Stop''; try { ' +
    '$p = Get-CimInstance Win32_Process -Filter ''ProcessId=' + Pid + '''; ' +
    'if ($null -eq $p) { exit 2 }; ' +
    '[IO.File]::WriteAllText(''' + PathFile + ''', [string]$p.ExecutablePath); ' +
    '[IO.File]::WriteAllText(''' + CmdFile + ''', [string]$p.CommandLine); ' +
    'exit 0 } catch { exit 3 }"';
  if not Exec('powershell.exe', Command, '', SW_HIDE,
      ewWaitUntilTerminated, Rc) then
    exit;
  if Rc <> 0 then
    exit;
  if (not FileExists(PathFile)) or (not FileExists(CmdFile)) then
    exit;
  ExePath := GuardReadText(PathFile);
  CmdLine := GuardReadText(CmdFile);
  if ExePath = '' then
    exit;
  Result := True;
end;

{ Verify that Pid is exactly the rehearsal backend binary of ExpectedRoot and
  that the process belongs to that installation.  Never terminates anything. }
function RehearsalVerifyBackendPid(const Pid, ExpectedRoot: string): Integer;
var
  Root, ExpectedExe, ExePath, CmdLine, FirstToken: string;
begin
  Result := 1;
  Root := Trim(ExpectedRoot);
  while (Length(Root) > 3) and (Root[Length(Root)] = '\') do
    Delete(Root, Length(Root), 1);
  if (Length(Root) < 3) or (Root[2] <> ':') then begin
    Result := 4;
    exit;
  end;
  ExpectedExe := Root + '\SupermarketProBackend.exe';
  if (not FileExists(ExpectedExe)) or GuardIsReparsePoint(ExpectedExe) then begin
    Result := 4;
    exit;
  end;
  if GuardPathChainIsRedirected(Root) then begin
    Result := 4;
    exit;
  end;
  if not GuardReadProcessInfo(Pid, ExePath, CmdLine) then begin
    Result := 1;
    exit;
  end;
  if not GuardSamePath(ExePath, ExpectedExe) then begin
    Result := 2;
    exit;
  end;
  FirstToken := GuardFirstToken(CmdLine);
  if not GuardSamePath(FirstToken, ExpectedExe) then begin
    Result := 3;
    exit;
  end;
  Result := 0;
end;

{ Stop the listener on Port only after identity is proven.  Returns 0 when
  nothing is listening or the verified process was stopped.  Non-zero means
  the caller MUST abort and MUST NOT kill the process.
    rc from verify = refusal; 5 = verified process could not be terminated. }
function RehearsalStopVerifiedBackend(const Port, ExpectedRoot: string): Integer;
var
  Pid: string;
  Rc: Integer;
begin
  Pid := RehearsalPortPid(Port);
  if Pid = '' then begin
    Result := 0;
    exit;
  end;
  Rc := RehearsalVerifyBackendPid(Pid, ExpectedRoot);
  if Rc <> 0 then begin
    Log('REHEARSAL process guard REFUSED stop on port ' + Port +
      ' (pid ' + Pid + ', code ' + IntToStr(Rc) + '); process not terminated');
    Result := Rc;
    exit;
  end;
  { Re-check immediately before termination to narrow the PID-reuse window. }
  Rc := RehearsalVerifyBackendPid(Pid, ExpectedRoot);
  if Rc <> 0 then begin
    Log('REHEARSAL process guard REFUSED stop on port ' + Port +
      ' after re-check (pid ' + Pid + ', code ' + IntToStr(Rc) +
      '); process not terminated');
    Result := Rc;
    exit;
  end;
  if (not Exec(ExpandConstant('{cmd}'),
      '/C taskkill /PID ' + Pid + ' /T /F >NUL 2>NUL', '', SW_HIDE,
      ewWaitUntilTerminated, Rc)) or (Rc <> 0) then begin
    Log('REHEARSAL process guard: verified pid ' + Pid +
      ' could not be terminated (exit ' + IntToStr(Rc) + ')');
    Result := 5;
    exit;
  end;
  Log('REHEARSAL process guard: verified rehearsal backend pid ' + Pid +
    ' on port ' + Port + ' terminated');
  Result := 0;
end;
