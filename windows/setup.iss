#define MyAppName "KluxDO"
#define MyAppExeName "fluxdo.exe"
#define MyAppPublisher "Mokidor"
#define MyAppURL "https://github.com/Mokidor/fluxdo"

[Setup]
AppId={{DA061FFC-AF13-4A20-AC23-E8477AAA7B84}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputDir=..\dist
OutputBaseFilename=fluxdo-windows-x86_64-setup
Compression=lzma
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
SetupIconFile=runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
ArchitecturesInstallIn64BitMode=x64compatible
ArchitecturesAllowed=x64compatible
CloseApplications=yes
RestartApplications=no
ChangesAssociations=yes

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Registry]
Root: HKA; Subkey: "Software\Classes\.fluxplugin\OpenWithProgids"; ValueType: string; ValueName: "KluxDO.Plugin"; ValueData: ""; Flags: uninsdeletevalue
Root: HKA; Subkey: "Software\Classes\KluxDO.Plugin"; ValueType: string; ValueName: ""; ValueData: "KluxDO Plugin"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\KluxDO.Plugin\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\{#MyAppExeName},0"
Root: HKA; Subkey: "Software\Classes\KluxDO.Plugin\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#MyAppExeName}"" ""%1"""

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent; Check: not IsAppUpdate
Filename: "{app}\{#MyAppExeName}"; Flags: nowait runasoriginaluser; Check: IsAppUpdate

[Code]
function OpenProcess(Access: LongWord; Inherit: Boolean; ProcessId: LongWord): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: LongWord): LongWord;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): Boolean;
  external 'CloseHandle@kernel32.dll stdcall';
function GetWindowThreadProcessId(Window: HWND; var ProcessId: LongWord): LongWord;
  external 'GetWindowThreadProcessId@user32.dll stdcall';

function IsAppUpdate: Boolean;
begin
  Result := ExpandConstant('{param:UPDATE|0}') = '1';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ProcessId, WindowProcessId: LongWord;
  ProcessHandle: THandle;
  AppWindow: HWND;
begin
  Result := '';
  if not IsAppUpdate then Exit;

  ProcessId := StrToIntDef(ExpandConstant('{param:UPDATEPID|0}'), 0);
  AppWindow := StrToInt64Def(ExpandConstant('{param:UPDATEHWND|0}'), 0);
  WindowProcessId := 0;
  GetWindowThreadProcessId(AppWindow, WindowProcessId);
  if (ProcessId = 0) or (WindowProcessId <> ProcessId) then begin
    Result := 'Cannot find the KluxDO window. Close KluxDO and run the installer again.';
    Exit;
  end;
  ProcessHandle := OpenProcess($00100000, False, ProcessId);
  if ProcessHandle = 0 then begin
    Result := 'Cannot wait for KluxDO to exit. Close KluxDO and run the installer again.';
    Exit;
  end;
  try
    // UAC 和安装准备成功后才请求退出；让 Flutter 保存窗口状态并正常销毁插件。
    PostMessage(AppWindow, $0010, 0, 0);
    if WaitForSingleObject(ProcessHandle, 30000) <> 0 then
      Result := 'KluxDO did not exit in time. Close KluxDO and retry the update.';
  finally
    CloseHandle(ProcessHandle);
  end;
end;

procedure KillProcesses;
var
  ResultCode: Integer;
begin
  Exec('taskkill', '/f /im {#MyAppExeName}', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function InitializeUninstall(): Boolean;
begin
  KillProcesses;
  Result := True;
end;
