#define MyAppName "Pak Download Manager"
#define MyAppVersion "1.7.2"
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
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
AllowNoIcons=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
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
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.WebView2*,*.pdb,*.log"
Source: "..\..\extension\*"; DestDir: "{app}\extension"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "build_firefox.py,build_packages.py"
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
Root: HKCU; Subkey: "Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.chromium.json"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Mozilla\NativeMessagingHosts\com.pakdm.host"; ValueType: string; ValueData: "{app}\com.pakdm.host.firefox.json"; Flags: uninsdeletekey
; Official 1-click External Extension auto-prompt (Chrome, Brave, Microsoft Edge):
Root: HKCU; Subkey: "Software\Google\Chrome\Extensions\{#ChromeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://clients2.google.com/service/update2/crx"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\BraveSoftware\Brave-Browser\Extensions\{#ChromeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://clients2.google.com/service/update2/crx"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Microsoft\Edge\Extensions\{#EdgeStoreExtId}"; ValueType: string; ValueName: "update_url"; ValueData: "https://edge.microsoft.com/extensionwebstorebase/v1/crx"; Flags: uninsdeletekey

[Run]
#if FileExists("vc_redist.x64.exe")
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; StatusMsg: "Installing Microsoft Visual C++ 2015-2022 Redistributable (x64)..."; Flags: waituntilterminated; Check: NeedsVCRedist
#endif
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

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

procedure CurStepChanged(CurStep: TSetupStep);
var
  ErrorCode: Integer;
begin
  if CurStep = ssPostInstall then
  begin
    WriteNativeHostManifests;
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

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Mozilla\NativeMessagingHosts\com.pakdm.host');
  end;
end;
