; Claude Office Gateway - Inno Setup 6 installer
; Build: ISCC.exe /DMyAppVersion=0.1.0 installer.iss   (make-release.ps1 stages dist\stage first)

#ifndef MyAppVersion
  #define MyAppVersion "0.1.0"
#endif

#define MyAppName "Claude Office Gateway"
#define MyAppPublisher "Claude Office Gateway contributors"
#define MyAppURL "https://github.com/"
#define MyAppExeName "nginx.exe"

[Setup]
AppId={{8E2A4C1B-7F3D-4B9E-9C55-1D6E3B2A7C90}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
DefaultDirName={localappdata}\Programs\ClaudeOfficeGateway
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=admin
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName={#MyAppName}
OutputDir=..\..\dist
OutputBaseFilename=claude-office-gateway-{#MyAppVersion}-setup
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Files]
Source: "..\..\dist\stage\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\Change gateway port"; Filename: "{cmd}"; Parameters: "/c ""{app}\scripts\claude-office-gateway.cmd"" status"; WorkingDir: "{app}"
Name: "{group}\Uninstall {#MyAppName}"; Filename: "{uninstallexe}"

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Claude Office Gateway Tray"; ValueData: """{cmd}"" /c start """" ""{app}\scripts\start-tray.cmd"""; Flags: uninsdeletevalue

[Run]
; Configure, register and start the service (requires admin, the installer already runs elevated).
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\scripts\setup-windows.ps1"" -InstallDir ""{app}"""; StatusMsg: "Configuring gateway and starting service..."; Flags: waituntilterminated
Filename: "{app}\scripts\start-tray.cmd"; Description: "Show the tray status icon"; Flags: postinstall nowait skipifsilent

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\scripts\powershell\claude-office-gateway.ps1"" uninstall"; Flags: waituntilterminated

[UninstallDelete]
Type: filesandordirs; Name: "{app}\logs"
Type: filesandordirs; Name: "{app}\temp"
