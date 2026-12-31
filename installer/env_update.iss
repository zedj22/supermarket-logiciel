{ ── .env update helper (byte-safe, atomic) ───────────────────────────────

  Included by setup.iss and by installer\tests\env_update_test.iss so the
  tests exercise the SAME code that ships in the installer.

  The installer used to append a missing setting with
      ReadAllText(EnvFile) + 'KEY=value' + CRLF
  ReadAllText trimmed the file, so when the existing .env did not end with a
  newline the appended assignment was glued onto the last existing line
  (2026-12-30 Production incident: LOG_LEVEL=INFORESTORE_HELPER_ENABLED=true).

  This unit reads the file as RAW BYTES (AnsiString):
    * keeps the UTF-8 BOM at the start only, and never re-encodes the bytes;
    * detects CRLF / LF / no final newline and inserts a line break only when
      needed before appending a new assignment;
    * updates an existing blank assignment in place, keeps an existing
      nonblank value, removes duplicate target-key lines, and preserves all
      unrelated lines byte-for-byte;
    * repairs a target-key assignment concatenated onto an earlier line by
      the old append logic (splits it without guessing or hardcoding another
      setting's value);
    * validates the complete resulting content before writing (UTF-8 BOM
      placement, KEY=VALUE syntax for non-comment lines, no embedded target
      assignment, exactly one nonblank target assignment);
    * writes a temporary file, verifies it, and replaces the original with
      PowerShell [IO.File]::Replace (atomic ReplaceFile, keeps the original
      file ACL).  Any failure leaves the original file unchanged;
    * returns only safe status/error text; values and secrets are never put
      into logs or error messages. }

const
  EnvKeyEqDefault = '=';

function EnvByteAt(const S: AnsiString; Index: Integer): Integer;
begin
  if (Index >= 1) and (Index <= Length(S)) then
    Result := Ord(S[Index])
  else
    Result := -1;
end;

function EnvBytesEqual(const A, B: AnsiString): Boolean;
var
  I: Integer;
begin
  Result := Length(A) = Length(B);
  if not Result then
    exit;
  for I := 1 to Length(A) do
    if Ord(A[I]) <> Ord(B[I]) then begin
      Result := False;
      exit;
    end;
end;

function EnvFindBytes(const Haystack, Needle: AnsiString; StartPos: Integer): Integer;
var
  I, J, NLen, LLen: Integer;
  Match: Boolean;
begin
  Result := 0;
  LLen := Length(Haystack);
  NLen := Length(Needle);
  if (NLen = 0) or (LLen < NLen) then
    exit;
  if StartPos < 1 then
    StartPos := 1;
  I := StartPos;
  while I <= LLen - NLen + 1 do begin
    Match := True;
    for J := 1 to NLen do
      if Ord(Haystack[I + J - 1]) <> Ord(Needle[J]) then begin
        Match := False;
        break;
      end;
    if Match then begin
      Result := I;
      exit;
    end;
    I := I + 1;
  end;
end;

function EnvStartsWith(const S, Prefix: AnsiString): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and
    EnvBytesEqual(Copy(S, 1, Length(Prefix)), Prefix);
end;

function EnvIsBlank(const S: AnsiString): Boolean;
var
  I, B: Integer;
begin
  Result := True;
  for I := 1 to Length(S) do begin
    B := Ord(S[I]);
    if (B <> 32) and (B <> 9) then begin
      Result := False;
      exit;
    end;
  end;
end;

function EnvIsValidKey(const K: AnsiString): Boolean;
var
  I, B: Integer;
begin
  Result := False;
  if Length(K) = 0 then
    exit;
  for I := 1 to Length(K) do begin
    B := Ord(K[I]);
    if I = 1 then begin
      if not (((B >= 65) and (B <= 90)) or ((B >= 97) and (B <= 122)) or
              (B = 95)) then
        exit;
    end else begin
      if not (((B >= 65) and (B <= 90)) or ((B >= 97) and (B <= 122)) or
              ((B >= 48) and (B <= 57)) or (B = 95)) then
        exit;
    end;
  end;
  Result := True;
end;

{ Splits CONTENT at the FIRST '=' into a syntactically valid KEY and VALUE. }
function EnvSplitAssignment(const Line: AnsiString; var Key, Value: AnsiString): Boolean;
var
  I, P: Integer;
begin
  Result := False;
  P := 0;
  for I := 1 to Length(Line) do
    if Ord(Line[I]) = 61 then begin
      P := I;
      break;
    end;
  if P = 0 then
    exit;
  Key := Copy(Line, 1, P - 1);
  Value := Copy(Line, P + 1, Length(Line) - P);
  Result := EnvIsValidKey(Key);
end;

function EnvIsCommentLine(const Line: AnsiString): Boolean;
var
  I, B: Integer;
begin
  Result := False;
  for I := 1 to Length(Line) do begin
    B := Ord(Line[I]);
    if (B = 32) or (B = 9) then
      continue;
    Result := (B = 35);
    exit;
  end;
end;

function EnvStartsWithBom(const S: AnsiString): Boolean;
begin
  Result := (Length(S) >= 3) and (Ord(S[1]) = $EF) and (Ord(S[2]) = $BB) and
    (Ord(S[3]) = $BF);
end;

function EnvChooseEol(const Body: AnsiString): AnsiString;
var
  Len: Integer;
  B1, B2: Integer;
begin
  Len := Length(Body);
  if Len >= 2 then begin
    B1 := Ord(Body[Len - 1]);
    B2 := Ord(Body[Len]);
    if (B1 = 13) and (B2 = 10) then begin
      Result := #13#10;
      exit;
    end;
  end;
  if Len >= 1 then begin
    B2 := Ord(Body[Len]);
    if B2 = 10 then begin
      Result := #10;
      exit;
    end;
    if B2 = 13 then begin
      Result := #13;
      exit;
    end;
  end;
  if EnvFindBytes(Body, #13#10, 1) > 0 then
    Result := #13#10
  else if EnvFindBytes(Body, #10, 1) > 0 then
    Result := #10
  else
    Result := #13#10;
end;

{ True when Prefix is a complete assignment that could be the line the old
  installer appended its setting onto.  Deliberately conservative: the value
  must be nonblank and contain no '=', '?' or '&', so URL/query values are
  not split by accident. }
function EnvIsRepairablePrefix(const Prefix: AnsiString): Boolean;
var
  K, V: AnsiString;
begin
  Result := EnvSplitAssignment(Prefix, K, V);
  if not Result then
    exit;
  if EnvIsBlank(V) then begin
    Result := False;
    exit;
  end;
  if (EnvFindBytes(V, '=', 1) > 0) or (EnvFindBytes(V, '?', 1) > 0) or
     (EnvFindBytes(V, '&', 1) > 0) then
    Result := False;
end;

{ Pre-scan: does a nonblank target assignment already exist (as a full line
  or as the suffix of a legacy concatenated line)? }
procedure EnvScanTarget(const Body, KeyEq: AnsiString;
  var ExistingAny, ExistingNonblank: Boolean);
var
  I, J, Len, P: Integer;
  Content, Prefix, Suffix, V: AnsiString;
begin
  ExistingAny := False;
  ExistingNonblank := False;
  I := 1;
  Len := Length(Body);
  while I <= Len do begin
    J := I;
    while (J <= Len) and (EnvByteAt(Body, J) <> 13) and
          (EnvByteAt(Body, J) <> 10) do
      J := J + 1;
    Content := Copy(Body, I, J - I);
    if J <= Len then begin
      if EnvByteAt(Body, J) = 13 then begin
        if (J < Len) and (EnvByteAt(Body, J + 1) = 10) then
          J := J + 2
        else
          J := J + 1;
      end else
        J := J + 1;
    end;

    if EnvStartsWith(Content, KeyEq) then begin
      ExistingAny := True;
      V := Copy(Content, Length(KeyEq) + 1, Length(Content) - Length(KeyEq));
      if not EnvIsBlank(V) then
        ExistingNonblank := True;
    end else begin
      P := EnvFindBytes(Content, KeyEq, 2);
      while P > 1 do begin
        Prefix := Copy(Content, 1, P - 1);
        if EnvIsRepairablePrefix(Prefix) then begin
          Suffix := Copy(Content, P, Length(Content) - P + 1);
          if EnvStartsWith(Suffix, KeyEq) then begin
            ExistingAny := True;
            V := Copy(Suffix, Length(KeyEq) + 1,
              Length(Suffix) - Length(KeyEq));
            if not EnvIsBlank(V) then
              ExistingNonblank := True;
          end;
        end;
        P := EnvFindBytes(Content, KeyEq, P + 1);
      end;
    end;

    I := J;
  end;
end;

{ Builds the updated raw bytes.  No file is touched here. }
function EnvBuildUpdate(const Raw: AnsiString; const Key, Value: string;
  var NewRaw: AnsiString; var Repaired, Changed: Boolean;
  var ErrorMsg: string): Boolean;
var
  HasBom, ExistingAny, ExistingNonblank, KeptTarget: Boolean;
  Body, BodyNew, Content, Ending, SplitEol, Eol, Prefix, Suffix, Val: AnsiString;
  KeyEq: AnsiString;
  I, J, Len, P: Integer;
begin
  Result := False;
  Repaired := False;
  Changed := False;
  ErrorMsg := '';
  NewRaw := '';
  KeyEq := Key + EnvKeyEqDefault;

  HasBom := EnvStartsWithBom(Raw);
  if HasBom then
    Body := Copy(Raw, 4, Length(Raw) - 3)
  else
    Body := Raw;

  Eol := EnvChooseEol(Body);
  EnvScanTarget(Body, KeyEq, ExistingAny, ExistingNonblank);

  BodyNew := '';
  KeptTarget := False;
  I := 1;
  Len := Length(Body);
  while I <= Len do begin
    J := I;
    while (J <= Len) and (EnvByteAt(Body, J) <> 13) and
          (EnvByteAt(Body, J) <> 10) do
      J := J + 1;
    Content := Copy(Body, I, J - I);
    Ending := '';
    if J <= Len then begin
      if EnvByteAt(Body, J) = 13 then begin
        if (J < Len) and (EnvByteAt(Body, J + 1) = 10) then begin
          Ending := Copy(Body, J, 2);
          J := J + 2;
        end else begin
          Ending := Copy(Body, J, 1);
          J := J + 1;
        end;
      end else begin
        Ending := Copy(Body, J, 1);
        J := J + 1;
      end;
    end;

    { Repair one legacy concatenation: <previous line><KeyEq><value> }
    if not EnvStartsWith(Content, KeyEq) then begin
      P := EnvFindBytes(Content, KeyEq, 2);
      while P > 1 do begin
        Prefix := Copy(Content, 1, P - 1);
        if EnvIsRepairablePrefix(Prefix) then begin
          Suffix := Copy(Content, P, Length(Content) - P + 1);
          if EnvStartsWith(Suffix, KeyEq) then begin
            SplitEol := Ending;
            if SplitEol = '' then
              SplitEol := Eol;
            BodyNew := BodyNew + Prefix + SplitEol;
            Content := Suffix;
            Repaired := True;
            break;
          end;
        end;
        P := EnvFindBytes(Content, KeyEq, P + 1);
      end;
    end;

    if EnvStartsWith(Content, KeyEq) then begin
      Val := Copy(Content, Length(KeyEq) + 1, Length(Content) - Length(KeyEq));
      if ExistingNonblank then begin
        { Preserve the first nonblank existing value; drop other duplicates. }
        if (not EnvIsBlank(Val)) and (not KeptTarget) then begin
          BodyNew := BodyNew + Content + Ending;
          KeptTarget := True;
        end;
      end else begin
        { Missing or blank: write the requested value once, in place. }
        if not KeptTarget then begin
          BodyNew := BodyNew + KeyEq + Value + Ending;
          KeptTarget := True;
        end;
      end;
    end else
      BodyNew := BodyNew + Content + Ending;

    I := J;
  end;

  if not KeptTarget then begin
    if Length(BodyNew) = 0 then
      BodyNew := KeyEq + Value + Eol
    else if (Ord(BodyNew[Length(BodyNew)]) = 13) or
            (Ord(BodyNew[Length(BodyNew)]) = 10) then
      BodyNew := BodyNew + KeyEq + Value + Eol
    else
      BodyNew := BodyNew + Eol + KeyEq + Value + Eol;
  end;

  if HasBom then
    NewRaw := Copy(Raw, 1, 3) + BodyNew
  else
    NewRaw := BodyNew;

  Changed := not EnvBytesEqual(Raw, NewRaw);
  Result := True;
end;

{ Validates the complete resulting content.  Lines that are not blank or
  comments must be valid KEY=VALUE assignments; the target assignment must
  appear exactly once, be nonblank, and must never be concatenated onto
  another line.  Error text contains line numbers only, never values. }
function EnvValidate(const Raw: AnsiString; const Key: string;
  var ErrorMsg: string): Boolean;
var
  Body, Content, KeyEq, K, V: AnsiString;
  I, J, Len, LineNo, TargetCount: Integer;
begin
  Result := False;
  ErrorMsg := '';
  KeyEq := Key + EnvKeyEqDefault;

  if EnvStartsWithBom(Raw) then
    Body := Copy(Raw, 4, Length(Raw) - 3)
  else
    Body := Raw;

  if EnvStartsWithBom(Body) then begin
    ErrorMsg := '.env validation failed: UTF-8 BOM appears inside the file';
    exit;
  end;

  I := 1;
  Len := Length(Body);
  LineNo := 0;
  TargetCount := 0;
  while I <= Len do begin
    LineNo := LineNo + 1;
    J := I;
    while (J <= Len) and (EnvByteAt(Body, J) <> 13) and
          (EnvByteAt(Body, J) <> 10) do
      J := J + 1;
    Content := Copy(Body, I, J - I);
    if J <= Len then begin
      if EnvByteAt(Body, J) = 13 then begin
        if (J < Len) and (EnvByteAt(Body, J + 1) = 10) then
          J := J + 2
        else
          J := J + 1;
      end else
        J := J + 1;
    end;

    if (not EnvIsBlank(Content)) and (not EnvIsCommentLine(Content)) then begin
      if not EnvSplitAssignment(Content, K, V) then begin
        ErrorMsg := Format('.env validation failed: line %d is not a valid ' +
          'KEY=VALUE assignment', [LineNo]);
        exit;
      end;
      if EnvFindBytes(Content, KeyEq, 2) > 0 then begin
        ErrorMsg := Format('.env validation failed: line %d contains a ' +
          'concatenated %s assignment', [LineNo, Key]);
        exit;
      end;
      if K = Key then begin
        TargetCount := TargetCount + 1;
        if EnvIsBlank(V) then begin
          ErrorMsg := '.env validation failed: ' + Key + ' is blank';
          exit;
        end;
      end;
    end;

    I := J;
  end;

  if TargetCount = 0 then begin
    ErrorMsg := '.env validation failed: missing ' + Key;
    exit;
  end;
  if TargetCount > 1 then begin
    ErrorMsg := '.env validation failed: duplicate ' + Key;
    exit;
  end;
  Result := True;
end;

function EnvPsQuote(const S: string): string;
var
  I: Integer;
  R: string;
begin
  R := '''';
  for I := 1 to Length(S) do begin
    if S[I] = '''' then
      R := R + ''''''
    else
      R := R + S[I];
  end;
  Result := R + '''';
end;

{ Temp file + atomic replace (PowerShell File.Replace -> Win32 ReplaceFile).
  File.Replace keeps the security descriptor/ACL of the replaced file.  On
  every failure path the original file is left in place. }
function EnvWriteFileAtomic(const EnvFile: string; const NewRaw: AnsiString;
  const Key: string; var ErrorMsg: string): Boolean;
var
  TempFile, BackupFile, Cmd: string;
  TempRaw: AnsiString;
  Rc: Integer;
  StartRc: Boolean;
begin
  Result := False;
  ErrorMsg := '';
  TempFile := EnvFile + '.envnew';
  BackupFile := EnvFile + '.envbak';

  if FileExists(TempFile) then
    DeleteFile(TempFile);
  if not SaveStringToFile(TempFile, NewRaw, False) then begin
    ErrorMsg := '.env update failed: cannot write temporary file; original unchanged';
    exit;
  end;

  if not LoadStringFromFile(TempFile, TempRaw) then begin
    DeleteFile(TempFile);
    ErrorMsg := '.env update failed: cannot read back temporary file; original unchanged';
    exit;
  end;
  if not EnvBytesEqual(NewRaw, TempRaw) then begin
    DeleteFile(TempFile);
    ErrorMsg := '.env update failed: temporary file verification mismatch; original unchanged';
    exit;
  end;
  if not EnvValidate(TempRaw, Key, ErrorMsg) then begin
    DeleteFile(TempFile);
    ErrorMsg := ErrorMsg + ' (temporary file rejected; original unchanged)';
    exit;
  end;

  if FileExists(BackupFile) then
    DeleteFile(BackupFile);

  Cmd := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' +
    'try { [IO.File]::Replace(' + EnvPsQuote(TempFile) + ', ' +
    EnvPsQuote(EnvFile) + ', ' + EnvPsQuote(BackupFile) +
    ', $true); exit 0 } catch { exit 1 }"';
  StartRc := Exec('powershell.exe', Cmd, '', SW_HIDE, ewWaitUntilTerminated, Rc);
  if (not StartRc) or (Rc <> 0) then begin
    DeleteFile(TempFile);
    ErrorMsg := '.env update failed: atomic replace could not complete; original unchanged';
    exit;
  end;

  if FileExists(BackupFile) then
    DeleteFile(BackupFile);
  Result := True;
end;

{ Public entry point.  Returns True on success; Changed/StatusText are safe
  to log.  On False, ErrorMsg is safe to log and EnvFile was not changed. }
function UpdateEnvFileSetting(const EnvFile, Key, Value: string;
  var Changed: Boolean; var StatusText, ErrorMsg: string): Boolean;
var
  Raw, NewRaw: AnsiString;
  Repaired: Boolean;
begin
  Result := False;
  Changed := False;
  StatusText := '';
  ErrorMsg := '';

  if not FileExists(EnvFile) then begin
    ErrorMsg := '.env update failed: file does not exist';
    exit;
  end;
  if not LoadStringFromFile(EnvFile, Raw) then begin
    ErrorMsg := '.env update failed: file cannot be read; original unchanged';
    exit;
  end;
  if not EnvBuildUpdate(Raw, Key, Value, NewRaw, Repaired, Changed, ErrorMsg) then
    exit;
  if not EnvValidate(NewRaw, Key, ErrorMsg) then begin
    Changed := False;
    exit;
  end;
  if Changed then begin
    if not EnvWriteFileAtomic(EnvFile, NewRaw, Key, ErrorMsg) then begin
      Changed := False;
      exit;
    end;
  end;

  if Repaired then
    StatusText := '.env repaired: split concatenated ' + Key + ' assignment'
  else if Changed then
    StatusText := '.env updated: ' + Key + '=' + Value;
  Result := True;
end;
