; The installer, made with Inno Setup from an unpacked Windows archive:
;   iscc /DVersion=0.2.0 /DArch=amd64 /DSource=<folder> /O<folder> /F<name> zatrix.iss
#if Arch == "arm64"
  #define Processors "arm64"
#else
  #define Processors "x64compatible"
#endif

[Setup]
; Tells an update from another program, so it never changes.
AppId={{7922F6EF-A647-4C46-AAC8-E01BC788F37F}
AppName=Zatrix
AppVersion={#Version}
AppVerName=Zatrix {#Version}
AppPublisher=akiidjk
AppPublisherURL=https://github.com/akiidjk/zatrix
AppSupportURL=https://github.com/akiidjk/zatrix/issues
ArchitecturesAllowed={#Processors}
ArchitecturesInstallIn64BitMode={#Processors}
; Only for the current user, which needs no administrator.
PrivilegesRequired=lowest
DefaultDirName={autopf}\Zatrix
DisableProgramGroupPage=yes
DisableDirPage=auto
MinVersion=10.0.17763
SetupIconFile=zatrix.ico
UninstallDisplayIcon={app}\zatrix.exe
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
; So that Windows learns of the link type at once.
ChangesAssociations=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "it"; MessagesFile: "compiler:Languages\Italian.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; Flags: unchecked

[Files]
Source: "{#Source}\zatrix.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Source}\*.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Source}\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Source}\licenses\*"; DestDir: "{app}\licenses"; Flags: ignoreversion recursesubdirs

[Icons]
Name: "{autoprograms}\Zatrix"; Filename: "{app}\zatrix.exe"
Name: "{autodesktop}\Zatrix"; Filename: "{app}\zatrix.exe"; Tasks: desktopicon

[Registry]
; Offers Zatrix for matrix: links in the settings of Windows, and takes them from no other program.
Root: HKA; Subkey: "Software\Classes\matrix"; ValueType: string; ValueName: "URL Protocol"; Flags: createvalueifdoesntexist
Root: HKA; Subkey: "Software\Classes\Zatrix.matrix"; ValueType: string; ValueData: "Matrix link"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\Zatrix.matrix"; ValueType: string; ValueName: "URL Protocol"
Root: HKA; Subkey: "Software\Classes\Zatrix.matrix\shell\open\command"; ValueType: string; ValueData: """{app}\zatrix.exe"" ""%1"""
Root: HKA; Subkey: "Software\Zatrix\Capabilities"; ValueType: string; ValueName: "ApplicationName"; ValueData: "Zatrix"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Zatrix\Capabilities"; ValueType: string; ValueName: "ApplicationDescription"; ValueData: "Client for the Matrix network"
Root: HKA; Subkey: "Software\Zatrix\Capabilities\URLAssociations"; ValueType: string; ValueName: "matrix"; ValueData: "Zatrix.matrix"
Root: HKA; Subkey: "Software\Zatrix"; Flags: uninsdeletekeyifempty
Root: HKA; Subkey: "Software\RegisteredApplications"; ValueType: string; ValueName: "Zatrix"; ValueData: "Software\Zatrix\Capabilities"; Flags: uninsdeletevalue

; Messages and keys stay in %LOCALAPPDATA%\zatrix after an uninstall.
[Run]
Filename: "{app}\zatrix.exe"; Description: "{cm:LaunchProgram,Zatrix}"; Flags: nowait postinstall skipifsilent
