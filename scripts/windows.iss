[Setup]
AppId=com.anwar.Nearo
AppName=Nearo
AppVersion={#NearoVersion}
AppPublisher=Anwarul Islam
AppPublisherURL=https://github.com/anwarulislam/nearo
DefaultDirName={localappdata}\Programs\Nearo
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
ChangesEnvironment=yes
SetupIconFile=..\target\release\Nearo.ico
UninstallDisplayIcon={app}\Nearo.ico
OutputDir=..\dist
OutputBaseFilename=Nearo-Setup
WizardStyle=modern
Compression=lzma2
SolidCompression=yes

[Files]
Source: "..\target\release\nearo-desktop.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\target\release\nearo.exe"; DestDir: "{app}\bin"; Flags: ignoreversion
Source: "..\target\release\Nearo.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\Nearo"; Filename: "{app}\nearo-desktop.exe"; IconFilename: "{app}\Nearo.ico"

[Run]
Filename: "{app}\nearo-desktop.exe"; Description: "Launch Nearo"; Flags: nowait postinstall skipifsilent

[Registry]
; Only remove a PATH entry that this installer added.
Root: HKCU; Subkey: "Software\Nearo\Setup"; ValueType: string; ValueName: "AddedPath"; ValueData: "{app}\bin"; Check: NeedsCliPath; Flags: uninsdeletevalue uninsdeletekeyifempty
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{code:PathWithCli}"; Check: NeedsCliPath; Flags: preservestringtype

[Code]
function UserPath: String;
begin
  Result := '';
  if RegValueExists(HKCU, 'Environment', 'Path') then
    if not RegQueryStringValue(HKCU, 'Environment', 'Path', Result) then
      RaiseException('Could not read the user PATH.');
end;

function EntryPosition(Path, Entry: String): Integer;
begin
  Result := Pos(';' + Lowercase(Entry) + ';', ';' + Lowercase(Path) + ';');
end;

function NeedsCliPath: Boolean;
begin
  Result := EntryPosition(UserPath, ExpandConstant('{app}\bin')) = 0;
end;

function PathWithCli(Param: String): String;
begin
  Result := UserPath;
  if Result <> '' then
    if Result[Length(Result)] <> ';' then
      Result := Result + ';';
  Result := Result + ExpandConstant('{app}\bin');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Path, AddedPath: String;
  Start: Integer;
begin
  if CurUninstallStep <> usUninstall then Exit;
  if not RegQueryStringValue(HKCU, 'Software\Nearo\Setup', 'AddedPath', AddedPath) then Exit;
  if CompareText(AddedPath, ExpandConstant('{app}\bin')) <> 0 then Exit;

  Path := UserPath;
  Start := EntryPosition(Path, AddedPath);
  if Start = 0 then Exit;
  if (Start > 1) and (Start + Length(AddedPath) > Length(Path)) then
    Start := Start - 1;
  Delete(Path, Start, Length(AddedPath) + 1);
  if not RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Path) then
    Log('Could not remove the Nearo CLI directory from the user PATH.');
end;
