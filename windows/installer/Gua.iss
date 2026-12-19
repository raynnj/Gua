#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\dist\Gua-win-x64"
#endif
#ifndef OutputDir
  #define OutputDir "..\dist"
#endif

[Setup]
AppId={{8F6C4B2D-7B6E-4C1A-9D8E-2F4A7B1C9E01}
AppName=Gua
AppVersion={#AppVersion}
AppVerName=Gua {#AppVersion}
AppPublisher=Gua
DefaultDirName={autopf}\Gua
DefaultGroupName=Gua
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.22000
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir={#OutputDir}
OutputBaseFilename=Gua-v{#AppVersion}-win11-x64-setup
SetupIconFile=..\Gua.App\Assets\Gua.ico
UninstallDisplayIcon={app}\Gua.exe
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式 (Create a desktop shortcut)"; GroupDescription: "快捷方式 (Shortcuts):"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Gua"; Filename: "{app}\Gua.exe"
Name: "{autodesktop}\Gua"; Filename: "{app}\Gua.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Gua.exe"; Description: "立即启动 Gua (Launch Gua)"; Flags: nowait postinstall skipifsilent
