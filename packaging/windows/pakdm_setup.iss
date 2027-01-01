#define MyAppName "Pak Download Manager"
#define MyAppVersion "1.7.4"
#define MyAppPublisher "Muhammad Adrees (madreesdigipro)"
#define MyAppURL "https://madreesdigipro.blogspot.com/"
#define MyAppExeName "pak_download_manager.exe"
; Deterministic Extension ID for bundled Full Power Chromium extension (zero manual pairing):
#define BundledFullExtId "kcjjckkgkokekimlblhlkkenahlifnpk"
; Official Chrome Web Store Companion Extension ID (auto-connects with zero manual pairing):
#define ChromeStoreExtId "bcpicljackaecniooofmfemkpndmodkb"
#define EdgeStoreExtId "nfedpliaohoipmcjbbfmokdbkjljgckl"

[Setup]
AppId={{8F3B9A12-4D7E-4C1A-9E2B-1A2B3C4D5E6F}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL=https://madreesdigipro.blogspot.com/p/support.html
AppUpdatesURL={#MyAppURL}
; INVARIANT (#01): Install to 64-bit Program Files with standard Windows UAC
; elevation and unchecked License Agreement acceptance on fresh install.
; App itself runs as the normal desktop user (`runasoriginaluser`) and stores
; queue/settings/caches in per-user writable directories.
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
AllowNoIcons=yes
PrivilegesRequired=admin
UsedUserAreasWarning=no
LicenseFile=..\..\LICENSE
CloseApplications=yes
RestartApplications=no
CloseApplicationsFilter=pak_download_manager.exe,pak-nmhost.exe
OutputDir=..\..\build
OutputBaseFilename=PakDownloadManager-Setup-v{#MyAppVersion}
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"
Name: "autostart"; Description: "Start Pak Download Manager automatically when Windows starts"; GroupDescription: "Startup Options:"

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.WebView2*,*.pdb,*.log,kernel_blob.bin"
; Extension is distributed via official browser stores (1-click auto-prompt keys below).
#if FileExists("vc_redist.x64.exe")
Source: "vc_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall; Check: NeedsVCRedist
#endif

[UninstallDelete]
Type: files; Name: "{app}\com.pakdm.host.chromium.json"
Type: files; Name: "{app}\com.pakdm.host.firefox.json"

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{group}\{cm:UninstallProgram,{#MyAppName}}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "PakDownloadManager"; ValueData: """{app}\{#MyAppExeName}"" --minimized"; Flags: uninsdeletevalue; Tasks: autostart
; System-wide HKLM Native Messaging Host registrations (works for both admin and standard accounts):
Root: HKLM; Subkey: "Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKLM; Subkey: "Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKLM; Subkey: "Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKLM; Subkey: "Software\Mozilla\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.firefox.json"; Flags: uninsdeletekey
; Official 1-click External Extension auto-prompt (HKLM 32-bit view per Chrome/Edge Windows 64-bit docs):
Root: HKLM32; Subkey: "Software\Google\Chrome\Extensions\{#ChromeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://clients2.google.com/service/update2/crx"; Flags: uninsdeletekey
Root: HKLM32; Subkey: "Software\BraveSoftware\Brave-Browser\Extensions\{#ChromeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://clients2.google.com/service/update2/crx"; Flags: uninsdeletekey
Root: HKLM32; Subkey: "Software\Microsoft\Edge\Extensions\{#EdgeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://edge.microsoft.com/extensionwebstorebase/v1/crx"; Flags: uninsdeletekey

[Run]
#if FileExists("vc_redist.x64.exe")
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; StatusMsg: "Installing Microsoft Visual C++ 2015-2022 Redistributable (x64)..."; Flags: waituntilterminated; Check: NeedsVCRedist
#endif
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent runasoriginaluser

[Code]
function IsVCRedistInstalled: Boolean;
var
  Installed: Cardinal;
begin
  Result := False;
  if RegQueryDWordValue(HKLM, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Installed', Installed) then
  begin
    if Installed = 1 then
    begin
      Result := True;
      Exit;
    end;
  end;
  if RegQueryDWordValue(HKLM, 'SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Installed', Installed) then
  begin
    if Installed = 1 then
      Result := True;
  end;
end;

function NeedsVCRedist: Boolean;
begin
  Result := not IsVCRedistInstalled;
end;

function IsWebView2Installed: Boolean;
var
  Version: String;
begin
  Result := False;
  if RegQueryStringValue(HKLM, 'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}', 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0') then
  begin
    Result := True;
    Exit;
  end;
  if RegQueryStringValue(HKCU, 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}', 'pv', Version) and (Version <> '') and (Version <> '0.0.0.0') then
  begin
    Result := True;
  end;
end;

function EscapeJsonPath(const S: String): String;
begin
  Result := S;
  StringChangeEx(Result, '\', '\\', True);
end;

procedure WriteNativeHostManifests;
var
  HostPathEsc: String;
  FirefoxJson: String;
  ChromiumJson: String;
  Origins: String;
begin
  HostPathEsc := EscapeJsonPath(ExpandConstant('{app}\pak-nmhost.exe'));

  FirefoxJson :=
    '{' + #13#10 +
    '  "name": "com.pakdm.host",' + #13#10 +
    '  "description": "Pak Download Manager Native Messaging Host (Firefox)",' + #13#10 +
    '  "path": "' + HostPathEsc + '",' + #13#10 +
    '  "type": "stdio",' + #13#10 +
    '  "allowed_extensions": ["pakdm@madreesdigipro.com"]' + #13#10 +
    '}' + #13#10;
  SaveStringToFile(ExpandConstant('{app}\com.pakdm.host.firefox.json'), FirefoxJson, False);

  Origins := '"chrome-extension://{#BundledFullExtId}/"';
#if ChromeStoreExtId != ""
  Origins := Origins + ', "chrome-extension://{#ChromeStoreExtId}/"';
#endif
#if EdgeStoreExtId != ""
  Origins := Origins + ', "chrome-extension://{#EdgeStoreExtId}/"';
#endif
  ChromiumJson :=
    '{' + #13#10 +
    '  "name": "com.pakdm.host",' + #13#10 +
    '  "description": "Pak Download Manager Native Messaging Host (Chromium)",' + #13#10 +
    '  "path": "' + HostPathEsc + '",' + #13#10 +
    '  "type": "stdio",' + #13#10 +
    '  "allowed_origins": [' + Origins + ']' + #13#10 +
    '}' + #13#10;
  SaveStringToFile(ExpandConstant('{app}\com.pakdm.host.chromium.json'), ChromiumJson, False);
end;

var
  CleanUninstallRequested: Boolean;

procedure StopPakDmProcesses;
var
  ResultCode: Integer;
  AppDir: String;
  PsCmd: String;
begin
  // SAFETY (#01): Stop ONLY PakDM processes whose ExecutablePath lives inside
  // THIS installation directory `{app}` — never kill isolated debug copies or
  // unrelated processes.
  AppDir := RemoveBackslashUnlessRoot(ExpandConstant('{app}'));
  StringChangeEx(AppDir, '''', '''''', True);
  PsCmd := '-NoProfile -NonInteractive -WindowStyle Hidden -Command "' +
    '$p=''' + AppDir + '''; ' +
    'Get-CimInstance Win32_Process | Where-Object { ' +
    '$_.ExecutablePath -and $_.ExecutablePath.StartsWith($p, [System.StringComparison]::OrdinalIgnoreCase) ' +
    '} | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"';
  Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'), PsCmd, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

procedure CleanupLegacyAppDataUninstallEntry;
var
  LegacySubkey: String;
  LegacyDir: String;
begin
  // Migrate from pre-v1.7.4 per-user AppData installs cleanly so Add/Remove
  // Programs shows a single unified entry while preserving user data & downloads.
  LegacySubkey := 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{8F3B9A12-4D7E-4C1A-9E2B-1A2B3C4D5E6F}_is1';
  if RegQueryStringValue(HKCU, LegacySubkey, 'InstallLocation', LegacyDir) then
  begin
    if CompareText(RemoveBackslashUnlessRoot(LegacyDir), RemoveBackslashUnlessRoot(ExpandConstant('{app}'))) <> 0 then
    begin
      RegDeleteKeyIncludingSubkeys(HKCU, LegacySubkey);
    end;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ErrorCode: Integer;
begin
  if CurStep = ssInstall then
  begin
    StopPakDmProcesses;
  end;
  if CurStep = ssPostInstall then
  begin
    WriteNativeHostManifests;
    CleanupLegacyAppDataUninstallEntry;
#if !FileExists("vc_redist.x64.exe")
    if NeedsVCRedist and (not WizardSilent) then
    begin
      if MsgBox('Microsoft Visual C++ 2015-2022 Redistributable (x64) was not detected on this PC. Pak Download Manager requires it to run.' + #13#10#13#10 + 'Open the official Microsoft download page now?', mbConfirmation, MB_YESNO) = IDYES then
      begin
        ShellExec('open', 'https://aka.ms/vs/17/release/vc_redist.x64.exe', '', '', SW_SHOWNORMAL, ewNoWait, ErrorCode);
      end;
    end;
#endif
    if (not IsWebView2Installed) and (not WizardSilent) then
    begin
      if MsgBox('Microsoft Edge WebView2 Runtime was not detected. The built-in browser needs WebView2 on Windows 10.' + #13#10#13#10 + 'Open the official Microsoft WebView2 download page?', mbConfirmation, MB_YESNO) = IDYES then
      begin
        ShellExec('open', 'https://go.microsoft.com/fwlink/p/?LinkId=2124703', '', '', SW_SHOWNORMAL, ewNoWait, ErrorCode);
      end;
    end;
  end;
end;

function InitializeUninstall(): Boolean;
begin
  CleanUninstallRequested := False;
  Result := True;
  if not UninstallSilent then
  begin
    // SAFETY (#01): Standard Uninstall is the safe default (NO). Clean Uninstall
    // is explicit opt-in (YES) with clear warning; downloaded files are ALWAYS safe.
    if MsgBox(
      'Do you also want a Clean Uninstall (remove PakDM settings, pending queue, caches, and temporary files)?' + #13#10#13#10 +
      '• Click NO for Standard Uninstall (recommended — keeps your settings & history for reinstall).' + #13#10 +
      '• Click YES for Clean Uninstall (incomplete download progress will be lost).' + #13#10#13#10 +
      'Note: Your completed downloaded files in Downloads are ALWAYS kept safe in both modes.',
      mbConfirmation,
      MB_YESNO or MB_DEFBUTTON2
    ) = IDYES then
    begin
      CleanUninstallRequested := True;
    end;
  end;
  StopPakDmProcesses;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteKeyIncludingSubkeys(HKLM, 'Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKLM, 'Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKLM, 'Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKLM, 'Software\Mozilla\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Mozilla\NativeMessagingHosts\com.pakdm.host');

    if CleanUninstallRequested then
    begin
      // SAFETY (#01): Only remove PakDM-owned per-user app-data & cache dirs
      // (including production `%APPDATA%\pak_download_manager`).
      // NEVER touch user Downloads, Documents, or other users' profiles.
      DelTree(ExpandConstant('{localappdata}\Pak Download Manager'), True, True, True);
      DelTree(ExpandConstant('{userappdata}\pak_download_manager'), True, True, True);
      DelTree(ExpandConstant('{userappdata}\com.madreesdigipro\pak_download_manager'), True, True, True);
      DelTree(ExpandConstant('{localappdata}\com.madreesdigipro\pak_download_manager'), True, True, True);
    end;
  end;
end;
