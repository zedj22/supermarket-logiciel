{ ── Installation identity ────────────────────────────────────────────────

  This file is included from setup.iss ([Code], after the helpers it calls)
  and from installer\tests\identity_test.iss, so the tests exercise THIS code
  and not a copy of it.

  The host script provides: AppRoot, DataRoot, ReadAllText, ReadKeyValue,
  LogStep.  The ISPP defines ModeTag and MyAppVersion must be known.

  Rules implemented here (R5 contracts 10 / C1 / M5):
    * install.txt is the record of a COMPLETED installation.  A file that
      does not carry a valid database= key is NOT proof of an installation:
      it can be a stray file, a truncated write from an interrupted run, or
      a file from an older/foreign build.  It is never trusted and never
      raises a runtime exception.
    * the database this installation uses is taken from, in order:
        1. install.txt database=      (completed install -> upgrade)
        2. <DATA_DIR>\config\.env DATABASE_URL (the surviving configuration
           of an uninstalled/interrupted install -> reinstall on that DB)
        3. a fresh name derived from install_seq.txt (no prior data at all)
    * when neither record is trustworthy but data from a previous install
      survives, the installer STOPS with a readable message.  It never
      creates a new, empty database next to surviving data and never
      overwrites the surviving configuration.

  Nothing in this file writes before CommitIdentity. }

var
  { True when install.txt names a database: files are replaced, the database
    is kept and migrated (M1/M3). }
  UpgradeMode: Boolean;
  { M5: no install.txt, but <DATA_DIR>\config\.env names a database. }
  IdentityReused: Boolean;
  PendingDbName: string;
  PendingSeq: Integer;
  { Fresh-install database name chosen by the wizard when the default name
    is already taken on a reused server (wins over the /DBNAME default). }
  PgDbNameOverride: string;
  IdentityResolved: Boolean;
  IdentityErrorText: string;

function IdNL: string;
begin
  Result := #13#10;
end;

{ A plain PostgreSQL identifier we are willing to put into a marker file and
  on a provisioning command line.  The backend validates it again. }
function ValidDbName(const S: string): Boolean;
var
  I: Integer;
  C: string;
begin
  Result := False;
  if (S = '') or (Length(S) > 63) then
    exit;
  for I := 1 to Length(S) do begin
    C := S[I];
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
            ((C >= '0') and (C <= '9')) or (C = '_') or (C = '-')) then
      exit;
  end;
  Result := True;
end;

{ Database name recorded by a previous installation in
  <DATA_DIR>\config\.env (DATABASE_URL=.../<dbname>).  Empty when there is
  none.  This is what makes an uninstall+reinstall keep the SAME database
  instead of creating a second, EMPTY one next to the data that survived
  (M5: the data root is never deleted by uninstall). }
function DatabaseNameFromEnv: string;
var
  Url, Tail: string;
  P: Integer;
begin
  Result := '';
  Url := ReadKeyValue(DataRoot + '\config\.env', 'DATABASE_URL');
  if Url = '' then
    exit;
  Tail := Url;
  P := Length(Tail);
  while (P > 0) and (Tail[P] <> '/') do
    P := P - 1;
  if P = 0 then
    exit;
  Tail := Copy(Tail, P + 1, Length(Tail) - P);
  P := Pos('?', Tail);
  if P > 0 then
    Tail := Copy(Tail, 1, P - 1);
  Tail := Trim(Tail);
  { Only a plain identifier: a name with a space or a quote is never trusted
    from a file. }
  if not ValidDbName(Tail) then
    exit;
  Result := Tail;
end;

{ True only for a marker written by a COMPLETED installation. }
function HasValidInstallMarker: Boolean;
var
  InstallFile: string;
begin
  InstallFile := AppRoot + '\install.txt';
  Result := FileExists(InstallFile) and
    ValidDbName(ReadKeyValue(InstallFile, 'database'));
end;

{ Read-only evidence that an earlier installation (or one of its attempts)
  left data on this PC.  Used only to refuse an unsafe "fresh" install; it
  never creates or changes anything. }
function ExistingInstallEvidence: string;
begin
  Result := '';
  if FileExists(DataRoot + '\config\.env') then
    Result := Result + '  - ' + DataRoot + '\config\.env' + IdNL;
  if FileExists(DataRoot + '\config\pg_admin.env') then
    Result := Result + '  - ' + DataRoot + '\config\pg_admin.env' + IdNL;
  if FileExists(DataRoot + '\config\database.env') then
    Result := Result + '  - ' + DataRoot + '\config\database.env' + IdNL;
  if FileExists(DataRoot + '\install_seq.txt') then
    Result := Result + '  - ' + DataRoot + '\install_seq.txt' + IdNL;
  { Empty data/backups/logs folders are NOT evidence: CreateDataDirs makes
    them before the first database call, so an install that failed early
    must be retryable as a fresh install.  A database can only exist when
    config\.env was written first, and that file IS evidence above. }
end;

{ Decides UpgradeMode/IdentityReused/PendingDbName/PendingSeq.  Read-only.
  Returns '' when the installation may continue, or the complete message to
  show the operator.  Cached: PrepareToInstall and ssPostInstall both call it. }
function ResolveIdentity: string;
var
  InstallFile, SeqFile, MarkerDb, EnvDb, RequestedDb, SeqText: string;
  Seq, MarkerSeq: Integer;
  Evidence: string;
begin
  if IdentityResolved then begin
    Result := IdentityErrorText;
    exit;
  end;
  IdentityResolved := True;
  Result := '';
  IdentityErrorText := '';
  UpgradeMode := False;
  IdentityReused := False;
  PendingDbName := '';
  PendingSeq := 0;

  InstallFile := AppRoot + '\install.txt';
  SeqFile := DataRoot + '\install_seq.txt';
  SeqText := ReadAllText(SeqFile);
  EnvDb := DatabaseNameFromEnv();
  MarkerDb := '';
  if FileExists(InstallFile) then
    MarkerDb := ReadKeyValue(InstallFile, 'database');

  { ── 1. completed installation: upgrade in place, keep its database ────── }
  if ValidDbName(MarkerDb) then begin
    if (EnvDb <> '') and (CompareText(EnvDb, MarkerDb) <> 0) then begin
      { Two different databases claim this installation.  Choosing one
        silently would either migrate the wrong database or point the app at
        a database this upgrade did not prepare.  Stop before any change. }
      IdentityErrorText :=
        'This PC holds two different records of the Klick POS database, so ' +
        'the installer cannot continue safely.' + IdNL + IdNL +
        '  - ' + InstallFile + ' says: ' + MarkerDb + IdNL +
        '  - ' + DataRoot + '\config\.env says: ' + EnvDb + IdNL + IdNL +
        'Nothing has been changed on this PC.' + IdNL + IdNL +
        'Recovery: restore the configuration that belongs to the database ' +
        'you use (backup of ' + DataRoot + '\config), or correct the ' +
        'database= line in ' + InstallFile + ', then run this installer ' +
        'again.';
      Result := IdentityErrorText;
      LogStep('identity: REFUSED - install.txt and .env name different ' +
        'databases (' + MarkerDb + ' / ' + EnvDb + ')');
      exit;
    end;
    UpgradeMode := True;
    PendingDbName := MarkerDb;
    MarkerSeq := StrToIntDef(ReadKeyValue(InstallFile, 'seq'), 0);
    PendingSeq := MarkerSeq;
    if PendingSeq < 1 then
      PendingSeq := StrToIntDef(SeqText, 1);
    if PendingSeq < 1 then
      PendingSeq := 1;
    LogStep('identity: upgrade, database=' + PendingDbName +
      ' seq=' + IntToStr(PendingSeq));
    exit;
  end;

  if FileExists(InstallFile) then
    LogStep('identity: ' + InstallFile + ' has no valid "database" key; ' +
      'it is not used as proof of a previous installation');

  { ── 2. surviving configuration names the database: reuse it, repair ───── }
  if ValidDbName(EnvDb) then begin
    IdentityReused := True;
    PendingDbName := EnvDb;
    PendingSeq := StrToIntDef(SeqText, 0);
    if PendingSeq < 1 then
      PendingSeq := StrToIntDef(ReadKeyValue(InstallFile, 'seq'), 1);
    if PendingSeq < 1 then
      PendingSeq := 1;
    LogStep('identity: reinstall/upgrade over surviving configuration, ' +
      'database=' + PendingDbName + ' seq=' + IntToStr(PendingSeq) +
      ' (install.txt is rewritten with all keys when the install succeeds)');
    exit;
  end;

  { ── 3. data exists but no database can be identified: stop, change nothing }
  Evidence := ExistingInstallEvidence();
  if Evidence <> '' then begin
    IdentityErrorText :=
      'This PC has files from an earlier Klick POS installation, but the ' +
      'installer cannot identify the database that belongs to them, so it ' +
      'will not touch them.' + IdNL + IdNL +
      '  - ' + InstallFile + ' exists but has no valid "database" key.' + IdNL +
      '  - ' + DataRoot + '\config\.env does not name a database.' + IdNL +
      IdNL + 'Files found:' + IdNL + Evidence + IdNL +
      'Nothing has been changed on this PC.' + IdNL + IdNL +
      'Recovery:' + IdNL +
      '  1. Restore ' + DataRoot + '\config from a backup (uninstall and ' +
      'upgrade never delete it), then run this installer again.' + IdNL +
      '  2. Or open ' + InstallFile + ' and add this single line, using the ' +
      'database name recorded in your notes or backups:' + IdNL +
      '       database=<database name>' + IdNL +
      '     then run this installer again. The line is checked and the file ' +
      'is rewritten completely after the upgrade succeeds.' + IdNL + IdNL +
      'Klick POS never guesses a database name and never creates a new, ' +
      'empty database next to existing data.';
    Result := IdentityErrorText;
    LogStep('identity: REFUSED - earlier data exists but no database name ' +
      'can be read (see above)');
    exit;
  end;

  { ── 4. no trace of an earlier installation: fresh install ─────────────── }
  Seq := StrToIntDef(SeqText, 0) + 1;
  if Seq < 1 then
    Seq := 1;
  PendingSeq := Seq;
  if Seq = 1 then
    PendingDbName := 'supermarket_pro'
  else
    PendingDbName := Format('supermarket_pro_%d', [Seq]);

  { Escape hatch for a shared PostgreSQL server: when the default name
    already belongs to another database, provisioning refuses to touch it.
    Only a plain identifier is accepted here; the backend validates it again. }
  RequestedDb := Trim(ExpandConstant('{param:DBNAME|}'));
  if RequestedDb <> '' then begin
    if not ValidDbName(RequestedDb) then begin
      IdentityErrorText :=
        '/DBNAME must be a plain database name: letters, digits, underscore ' +
        'or hyphen, at most 63 characters. Got: ' + RequestedDb + IdNL + IdNL +
        'Nothing has been changed on this PC.';
      Result := IdentityErrorText;
      LogStep('identity: REFUSED - invalid /DBNAME value');
      exit;
    end;
    PendingDbName := RequestedDb;
  end;
  if PgDbNameOverride <> '' then
    PendingDbName := PgDbNameOverride;
  LogStep(Format('identity: fresh install seq=%d database=%s', [PendingSeq, PendingDbName]));
end;

{ Writes BOTH identity files, with every required key, and verifies the
  result by reading it back.  A failure here is a real installation failure
  (the next run would otherwise not recognise this installation). }
procedure CommitIdentity;
var
  InstallFile, Content, ReadBack: string;
begin
  if not ValidDbName(PendingDbName) then
    RaiseException('refusing to write install.txt without a valid database ' +
      'name (internal error)');
  InstallFile := AppRoot + '\install.txt';
  Content :=
    'seq=' + IntToStr(PendingSeq) + IdNL +
    'database=' + PendingDbName + IdNL +
    'mode={#ModeTag}' + IdNL +
    'version={#MyAppVersion}' + IdNL +
    'installed=' + GetDateTimeString('yyyy-mm-dd hh:nn:ss', '-', ':') + IdNL;

  if not SaveStringToFile(DataRoot + '\install_seq.txt',
      IntToStr(PendingSeq), False) then
    RaiseException('could not write ' + DataRoot + '\install_seq.txt. ' +
      'Check that the data folder is writable, then run this installer again.');
  if not SaveStringToFile(InstallFile, Content, False) then
    RaiseException('could not write ' + InstallFile + '. Check that the ' +
      'install folder is writable, then run this installer again.');

  { Read EVERY required key back: a truncated write (disk full, antivirus
    lock) must fail the installation now, not leave a marker that the next
    run cannot trust. }
  ReadBack := ReadKeyValue(InstallFile, 'database');
  if ReadBack <> PendingDbName then
    RaiseException('install.txt was written but reads back as "' + ReadBack +
      '" instead of "' + PendingDbName + '". Run this installer again.');
  if ReadKeyValue(InstallFile, 'seq') <> IntToStr(PendingSeq) then
    RaiseException('install.txt was written but its seq key reads back ' +
      'wrong. Run this installer again.');
  if ReadKeyValue(InstallFile, 'mode') <> '{#ModeTag}' then
    RaiseException('install.txt was written but its mode key reads back ' +
      'wrong. Run this installer again.');
  if ReadKeyValue(InstallFile, 'version') <> '{#MyAppVersion}' then
    RaiseException('install.txt was written but its version key reads back ' +
      'wrong. Run this installer again.');
  if ReadKeyValue(InstallFile, 'installed') = '' then
    RaiseException('install.txt was written but its installed key is ' +
      'missing. Run this installer again.');
  LogStep('identity committed: ' + InstallFile + ' (database=' +
    PendingDbName + ', seq=' + IntToStr(PendingSeq) + ')');
end;
