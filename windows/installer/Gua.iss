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
UninstallDisplayName=Gua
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

; 覆盖安装旧版 Electron 客户端时，清理残留目录与动态库，避免目录杂乱或旧卸载器残留
[InstallDelete]
Type: filesandordirs; Name: "{app}\resources"
Type: filesandordirs; Name: "{app}\locales"
Type: filesandordirs; Name: "{app}\swiftshader"
Type: files; Name: "{app}\Uninstall Gua.exe"
Type: files; Name: "{app}\ffmpeg.dll"
Type: files; Name: "{app}\d3dcompiler_47.dll"
Type: files; Name: "{app}\libEGL.dll"
Type: files; Name: "{app}\libGLESv2.dll"
Type: files; Name: "{app}\vk_swiftshader.dll"
Type: files; Name: "{app}\vulkan-1.dll"
Type: files; Name: "{app}\vk_swiftshader_icd.json"
Type: files; Name: "{app}\icudtl.dat"
Type: files; Name: "{app}\*.pak"
Type: files; Name: "{app}\*.bin"
Type: files; Name: "{app}\LICENSE.electron.txt"
Type: files; Name: "{app}\LICENSES.chromium.html"
Type: files; Name: "{app}\debug.log"
Type: files; Name: "{autoprograms}\Gua.lnk"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Gua\Gua"; Filename: "{app}\Gua.exe"
Name: "{autoprograms}\Gua\卸载 Gua"; Filename: "{uninstallexe}"
Name: "{autodesktop}\Gua"; Filename: "{app}\Gua.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\Gua.exe"; Description: "立即启动 Gua (Launch Gua)"; Flags: nowait postinstall skipifsilent

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  InstallDir: String;
  OldElectronUninstaller: String;
  ResultCode: Integer;
begin
  Result := '';
  InstallDir := RemoveBackslashUnlessRoot(WizardDirValue);
  OldElectronUninstaller := AddBackslash(InstallDir) + 'Uninstall Gua.exe';
  if FileExists(OldElectronUninstaller) then
  begin
    // 使用 _?= 让 NSIS 卸载器在原地同步执行，避免异步删除覆盖掉新安装的文件
    Exec(OldElectronUninstaller, '/S _?=' + InstallDir, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;
