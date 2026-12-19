; 松萝输入法 (Liana) Windows 图形化一键安装向导脚本（Inno Setup 6）
; 用法：iscc /DAppVersion=0.43.0 platforms\windows\liana_installer.iss
#ifndef AppVersion
  #define AppVersion "0.43.0"
#endif

[Setup]
AppId={{B8A9F9A0-1C2D-4E3F-9A5B-A1B2C3D4E5F6}
AppName=松萝输入法 (Liana)
AppVersion={#AppVersion}
AppPublisher=Liana Project
AppPublisherURL=https://github.com/sevenaaaaaaaaa/liana
DefaultDirName={autopf}\Liana
DefaultGroupName=松萝输入法
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
OutputDir=..\..\dist
OutputBaseFilename=Liana-Setup-{#AppVersion}-x64
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl"

[Files]
Source: "build\liana_tsf.dll"; DestDir: "{app}"; Flags: ignoreversion regserver 64bit
Source: "build\liana-settings.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\liana-pet.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\liana-tools.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\liana-ai.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\liana-link.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\base.ifd"; DestDir: "{app}"; Flags: ignoreversion
Source: "build\base.lm"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "build\liana-peer.exe"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "build\DictPacks\*.tsv"; DestDir: "{app}\DictPacks"; Flags: ignoreversion skipifsourcedoesntexist
Source: "build\README.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\松萝设置与词库管理"; Filename: "{app}\liana-settings.exe"
Name: "{group}\松萝桌宠"; Filename: "{app}\liana-pet.exe"
Name: "{group}\松萝快捷工具面板"; Filename: "{app}\liana-tools.exe"; Parameters: "--quick"
Name: "{group}\松萝 PetLink 跨端收件箱"; Filename: "{app}\liana-link.exe"; Parameters: "--petlink"
Name: "{group}\卸载松萝输入法"; Filename: "{uninstallexe}"

[Run]
Filename: "{app}\liana-pet.exe"; Description: "启动松萝桌面伴打桌宠"; Flags: nowait postinstall skipifsilent
Filename: "{app}\liana-settings.exe"; Description: "打开松萝设置与词库管理中心"; Flags: nowait postinstall skipifsilent unchecked

[UninstallRun]
Filename: "taskkill.exe"; Parameters: "/F /IM liana-pet.exe"; Flags: runhidden; RunOnceId: "KillLianaPet"
Filename: "taskkill.exe"; Parameters: "/F /IM liana-tools.exe"; Flags: runhidden; RunOnceId: "KillLianaTools"
Filename: "taskkill.exe"; Parameters: "/F /IM liana-ai.exe"; Flags: runhidden; RunOnceId: "KillLianaAi"
Filename: "taskkill.exe"; Parameters: "/F /IM liana-link.exe"; Flags: runhidden; RunOnceId: "KillLianaLink"
