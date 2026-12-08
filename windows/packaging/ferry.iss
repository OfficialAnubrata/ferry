; Builds the Windows installer: one file, dist\ferry-<version>-windows-x64-setup.exe,
; that carries the whole release bundle (ferry.exe, its DLLs, the MSVC runtime
; and data\). Running it installs Ferry, adds Start menu and desktop shortcuts,
; registers an uninstaller under Settings > Apps, and lets Ferry through
; Windows Firewall so other devices can find it and send to it.
;
; Usage, from the app directory, after `flutter build windows --release`:
;   iscc /DAppVersion=2.0.0 windows\packaging\ferry.iss
; Without /DAppVersion the version is read from ferry.exe.

#define AppName "Ferry"
#define AppExeName "ferry.exe"
#define AppPublisher "devMonkRahul"
#define AppURL "https://github.com/devMonkRahul/ferry"
#define RootDir SourcePath + "..\.."
#define BundleDir RootDir + "\build\windows\x64\runner\Release"

#if !FileExists(BundleDir + "\" + AppExeName)
  #error build\windows\x64\runner\Release\ferry.exe not found. Run flutter build windows --release first.
#endif

#ifndef AppVersion
  #define AppVersion GetVersionNumbersString(BundleDir + "\" + AppExeName)
#endif

[Setup]
; AppId identifies Ferry to Windows across upgrades. Never change it: a new
; value would install a second copy instead of upgrading the existing one.
AppId={{405CC8B4-2DD1-4BCE-A760-A246E5E47305}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppURL}/issues
AppUpdatesURL={#AppURL}/releases
DefaultDirName={autopf}\{#AppName}
DisableProgramGroupPage=yes
; Installs for all users by default (needed for the firewall rule); the user
; can still choose "only for me", which needs no administrator rights.
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir={#RootDir}\dist
OutputBaseFilename=ferry-{#AppVersion}-windows-x64-setup
SetupIconFile={#RootDir}\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExeName}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[InstallDelete]
; Flutter assets are replaced wholesale on upgrade so no stale files remain.
Type: filesandordirs; Name: "{app}\data\flutter_assets"

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; Excludes: "*.pdb,*.lib,*.exp,*.ilk"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
; Ferry accepts incoming connections from the user's other devices. Allow it on
; private and public networks: Windows usually treats a phone hotspot as
; public. The old rule is removed first so upgrades don't stack duplicates.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#AppName}"" program=""{app}\{#AppExeName}"""; Flags: runhidden; Check: IsAdminInstallMode
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""{#AppName}"" dir=in action=allow program=""{app}\{#AppExeName}"" enable=yes profile=private,public"; Flags: runhidden; Check: IsAdminInstallMode; StatusMsg: "Allowing {#AppName} through Windows Firewall..."
Filename: "{app}\{#AppExeName}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""{#AppName}"" program=""{app}\{#AppExeName}"""; Flags: runhidden; Check: IsAdminInstallMode; RunOnceId: "RemoveFirewallRule"
