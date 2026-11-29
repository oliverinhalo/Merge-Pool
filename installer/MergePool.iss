; MergePool installer (Inno Setup 6).
;
; Layout installed on the machine:
;   {app}\versions\{version}\   the binaries for one version, never modified after install
;   {app}\current               a directory junction pointing at the active version
;   {commonappdata}\MergePool\  config.json and logs, deliberately outside {app}
;
; An upgrade therefore only ever adds a version directory and repoints the junction, which is what
; lets MergePool.Updater roll back by pointing it at the previous version again.

#define AppName "MergePool"
#define AppPublisher "MergePool"
#ifndef AppVersion
  ; build.ps1 passes /DAppVersion from Directory.Build.props. This is only the fallback for
  ; compiling the script straight from the Inno Setup IDE.
  #define AppVersion "0.13.0"
#endif
#define AppGuid "{6F0B2A1C-4E9D-4E6A-9E4F-3D1F1D4E7C21}"
#define ServiceName "MergePool"
#define WinFspUrl "https://github.com/winfsp/winfsp/releases/download/v2.0/winfsp-2.0.23075.msi"
; Microsoft's evergreen link for the newest 8.0 Desktop Runtime, so this installer does not go out
; of date every time they ship a patch. MergePool is framework-dependent and targets net8.0: .NET 9
; or 10 being present does not help, because framework-dependent apps do not roll forward across a
; major version by default.
#define DotNetUrl "https://aka.ms/dotnet/8.0/windowsdesktop-runtime-win-x64.exe"

[Setup]
AppId={{#AppGuid}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputBaseFilename=MergePool-{#AppVersion}-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
ArchitecturesAllowed=x64compatible
; Registering a service and writing under Program Files both need administrator rights.
PrivilegesRequired=admin
UninstallDisplayName={#AppName}
SetupLogging=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "startservice"; Description: "Start the MergePool service when setup finishes"; GroupDescription: "Service"
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts"; Flags: unchecked
Name: "startup"; Description: "Open MergePool in the notification area when I sign in"; GroupDescription: "Shortcuts"

[Files]
; Everything lands in a version directory. 'current' is created afterwards as a junction.
Source: "..\artifacts\publish\service\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\artifacts\publish\ui\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\artifacts\publish\updater\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\CHANGELOG.md"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion

[Dirs]
Name: "{commonappdata}\{#AppName}"; Permissions: users-modify

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\current\MergePool.exe"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\current\MergePool.exe"; Tasks: desktopicon
; Started with --tray so signing in does not throw a window in the user's face. The pools are
; mounted by the service regardless; this is only about having the window within reach.
Name: "{userstartup}\{#AppName}"; Filename: "{app}\current\MergePool.exe"; Parameters: "--tray"; Tasks: startup

[Run]
; The two things MergePool cannot run without, installed before the service is registered. Neither
; is bundled: both are downloaded from their vendor at install time, so this installer stays small
; and always fetches the current build rather than one frozen at release.

; .NET first: the service and the window are both .NET 8 applications, so without it nothing we
; install afterwards will start at all.
Filename: "{tmp}\windowsdesktop-runtime.exe"; Parameters: "/install /quiet /norestart"; \
  StatusMsg: "Installing the .NET 8 Desktop Runtime…"; Check: NeedsDotNet; Flags: waituntilterminated

; WinFsp next: without it the service starts but cannot mount anything.
Filename: "msiexec.exe"; Parameters: "/i ""{tmp}\winfsp.msi"" /qn /norestart"; \
  StatusMsg: "Installing WinFsp…"; Check: NeedsWinFsp; Flags: waituntilterminated

; The service is registered from [Code], not here. [Run] entries execute before ssPostInstall, and
; ssPostInstall is where {app}\current is created — so a [Run] entry would register the service
; against a path that does not exist yet and then fail to start it, on every fresh install.

; Opened through the Start menu shortcut, with shellexec, rather than by starting the executable
; directly. Setup is elevated and the window is asInvoker by design, so starting it directly means
; CreateProcessAsUser against the signed-in user's token — which fails with "CreateProcess failed:
; code 5" on machines where that token cannot be used that way, and turns a convenience into an
; error dialog at the end of an install that actually worked. ShellExecute on the shortcut is what
; Explorer itself does when the user clicks it.
Filename: "{group}\{#AppName}.lnk"; Description: "Open MergePool"; \
  Flags: postinstall nowait skipifsilent shellexec runasoriginaluser

[UninstallRun]
; Stop and remove the service. Pool parts and their files are deliberately left on the drives.
Filename: "{sys}\sc.exe"; Parameters: "stop {#ServiceName}"; Flags: runhidden waituntilterminated; RunOnceId: "StopService"
Filename: "{sys}\sc.exe"; Parameters: "delete {#ServiceName}"; Flags: runhidden waituntilterminated; RunOnceId: "DeleteService"

[UninstallDelete]
Type: filesandordirs; Name: "{app}\current"
Type: filesandordirs; Name: "{app}\.staging"
Type: filesandordirs; Name: "{app}\versions"
Type: files; Name: "{userstartup}\{#AppName}.lnk"

[Code]
var
  DownloadPage: TDownloadWizardPage;
  // Set while installing: true when MergePool was already installed, i.e. this is an upgrade and
  // PrepareToInstall stopped a service that has to be put back.
  UpgradingExistingInstall: Boolean;
  // The version already on the machine, read before anything is installed. Empty on a first install.
  PreviousVersion: String;

// Where an existing install keeps its files, taken from the uninstall entry Setup itself wrote.
//
// {app} is deliberately not read here. Setup does not initialize that constant until it has settled
// on an install directory, which happens after InitializeWizard has run — and expanding it before
// then is a fatal "An attempt was made to expand the {app} constant before it was initialized",
// which took Setup down before it drew its first page on every run that reached the disk fallback
// below, i.e. every machine with no uninstall entry to read. /DIR= does not help: it sets the
// directory Setup will offer, not the constant, and InitializeWizard still runs first.
//
// InstallLocation is written by Setup next to DisplayVersion and holds the same directory {app}
// resolves to later, so it can be read at any point in an install, including this one.
function InstalledRoot: String;
var
  Key, Found: String;
begin
  Key := 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{#AppGuid}_is1';

  if RegQueryStringValue(HKLM64, Key, 'InstallLocation', Found) and (Found <> '') then
    Result := Found
  else if RegQueryStringValue(HKLM32, Key, 'InstallLocation', Found) and (Found <> '') then
    Result := Found
  else
    // Nothing recorded. Look where Setup would have put it: an install whose uninstall entry was
    // removed by hand still has its version directories, and those are what MergePool runs from.
    Result := ExpandConstant('{autopf}\{#AppName}');
end;

// The newest version directory under Root, or '' when there is none. The filesystem is the fallback
// for the registry: what is on disk is what MergePool actually runs.
function NewestInstalledVersionOnDisk(Root: String): String;
var
  Versions: String;
  FindRec: TFindRec;
begin
  Result := '';

  if Root = '' then
    Exit;

  Versions := AddBackslash(Root) + 'versions\';

  if not FindFirst(Versions + '*', FindRec) then
    Exit;

  try
    repeat
      if ((FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0)
         and (FindRec.Name <> '.') and (FindRec.Name <> '..')
         and (CompareStr(FindRec.Name, Result) > 0) then
        Result := FindRec.Name;
    until not FindNext(FindRec);
  finally
    FindClose(FindRec);
  end;
end;

// The version recorded by whichever MergePool installed last. Setup is told what it is replacing
// rather than guessing, so it can say so instead of calling every run an install.
//
// The 64-bit view is read first and explicitly. Setup installs in 64-bit mode, so that is where its
// own uninstall entry goes — while a plain HKLM read from Pascal Script lands in the 32-bit view,
// which is the long-standing way to look straight past it.
function InstalledVersion: String;
var
  Key, Found: String;
begin
  Key := 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{#AppGuid}_is1';

  if RegQueryStringValue(HKLM64, Key, 'DisplayVersion', Found) and (Found <> '') then
  begin
    Result := Found;
    Exit;
  end;

  if RegQueryStringValue(HKLM32, Key, 'DisplayVersion', Found) and (Found <> '') then
  begin
    Result := Found;
    Exit;
  end;

  Result := NewestInstalledVersionOnDisk(InstalledRoot);
end;

function IsUpdate: Boolean;
begin
  Result := PreviousVersion <> '';
end;

// What this run is actually doing, in one sentence, for the wizard to show.
function WhatThisRunDoes: String;
begin
  if not IsUpdate then
    Result := 'MergePool {#AppVersion} will be installed.'
  else if CompareText(PreviousVersion, '{#AppVersion}') = 0 then
    Result := 'MergePool {#AppVersion} is already installed. This will reinstall it.'
  else
    Result := 'MergePool ' + PreviousVersion + ' is installed. This will update it to {#AppVersion}.';
end;

function WinFspInstalled: Boolean;
begin
  // WinFsp registers its install directory; the driver DLL next to it is what we actually need.
  Result :=
    RegKeyExists(HKEY_LOCAL_MACHINE, 'SOFTWARE\WOW6432Node\WinFsp') or
    RegKeyExists(HKEY_LOCAL_MACHINE, 'SOFTWARE\WinFsp') or
    FileExists(ExpandConstant('{commonpf32}\WinFsp\bin\winfsp-x64.dll')) or
    FileExists(ExpandConstant('{commonpf}\WinFsp\bin\winfsp-x64.dll'));
end;

function NeedsWinFsp: Boolean;
begin
  Result := not WinFspInstalled;
end;

// Whether a .NET 8 Desktop Runtime is on the machine.
//
// Looks for the shared framework directory rather than asking `dotnet --list-runtimes`: the muxer
// is not always on PATH for the account setup runs as, and launching a process to answer a
// question the filesystem already answers is slower and has more ways to go wrong. The registry
// key is the fallback for an install that put the shared framework somewhere unusual.
//
// Specifically 8.x: MergePool is framework-dependent and targets net8.0, and a framework-dependent
// app does not roll forward onto .NET 9 or 10 by default. A machine with only .NET 10 needs this
// as much as a machine with no .NET at all.
function DotNetDesktopInstalled: Boolean;
var
  SharedRoot: String;
  FindRec: TFindRec;
begin
  Result := False;
  SharedRoot := ExpandConstant('{commonpf}\dotnet\shared\Microsoft.WindowsDesktop.App');

  if DirExists(SharedRoot) then
  begin
    if FindFirst(SharedRoot + '\*', FindRec) then
    begin
      try
        repeat
          if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
          begin
            if Copy(FindRec.Name, 1, 2) = '8.' then
            begin
              Result := True;
              Exit;
            end;
          end;
        until not FindNext(FindRec);
      finally
        FindClose(FindRec);
      end;
    end;
  end;

  if not Result then
    Result := RegKeyExists(
      HKEY_LOCAL_MACHINE,
      'SOFTWARE\WOW6432Node\dotnet\Setup\InstalledVersions\x64\sharedfx\Microsoft.WindowsDesktop.App');
end;

function NeedsDotNet: Boolean;
begin
  Result := not DotNetDesktopInstalled;
end;

function ServiceExists: Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{sys}\sc.exe'), 'query {#ServiceName}', '',
                 SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

procedure StopServiceIfRunning;
var
  ResultCode: Integer;
begin
  UpgradingExistingInstall := ServiceExists;
  if not UpgradingExistingInstall then
    Exit;

  // Stopping unmounts the pools cleanly. Nothing on the drives is touched.
  Exec(ExpandConstant('{sys}\sc.exe'), 'stop {#ServiceName}', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);

  // sc only asks the service to stop; give it time to release the files about to be replaced.
  Sleep(5000);
end;

// An upgrade must put back the service it stopped. Leaving that to the task checkbox meant an
// upgrade could stop the engine and never start it again, which looks exactly like MergePool
// being broken: the UI comes up and says the service cannot be reached.
function ShouldStartService: Boolean;
begin
  Result := UpgradingExistingInstall or WizardIsTaskSelected('startservice');
end;

// Repoints {app}\current at the version just installed. The service's binary path goes through
// this link, so if it does not end up resolving, MergePool is dead on the next start.
// Note: these are // comments on purpose. A Pascal { } comment would end at the } in {app}.

// rmdir without /S removes a junction itself and never the directory it points at.
procedure RemoveLink(LinkPath: String);
var
  ResultCode: Integer;
begin
  if DirExists(LinkPath) then
    Exec(ExpandConstant('{cmd}'), '/c rmdir "' + LinkPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function CreateJunction(LinkPath, TargetPath: String): Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{cmd}'), '/c mklink /J "' + LinkPath + '" "' + TargetPath + '"',
                 '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

function PointCurrentAt(Version: String): Boolean;
var
  CurrentPath, StagingPath, TargetPath: String;
begin
  CurrentPath := ExpandConstant('{app}\current');
  StagingPath := CurrentPath + '.new';
  TargetPath := ExpandConstant('{app}\versions\') + Version;

  // Build the new link beside the old one and swap, so a crash part-way leaves one or the other.
  RemoveLink(StagingPath);

  if CreateJunction(StagingPath, TargetPath) then
  begin
    RemoveLink(CurrentPath);

    if not RenameFile(StagingPath, CurrentPath) then
    begin
      // The swap failed with the old link already gone, which would leave the service pointing at
      // nothing. Put a working link back directly rather than leave it missing.
      RemoveLink(StagingPath);
      CreateJunction(CurrentPath, TargetPath);
    end;
  end
  else
  begin
    RemoveLink(CurrentPath);
    CreateJunction(CurrentPath, TargetPath);
  end;

  // Whether the link resolves to runnable binaries is the only thing that actually matters. Both
  // are checked: the service is started through it and the shortcuts point at it, and a link that
  // resolves for one and not the other is not a working install.
  Result := FileExists(AddBackslash(CurrentPath) + 'MergePool.Service.exe') and
            FileExists(AddBackslash(CurrentPath) + 'MergePool.exe');
end;

function RunHidden(Command, Arguments: String): Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(Command, Arguments, '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

// Registers the service against ServiceBinary and starts it. Called from ssPostInstall rather than
// [Run] because [Run] happens first, before {app}\current exists.
procedure RegisterService(ServiceBinary: String);
var
  Sc: String;
begin
  Sc := ExpandConstant('{sys}\sc.exe');

  if ServiceExists then
    // An upgrade may be moving the service onto a different path than it was registered with.
    RunHidden(Sc, 'config {#ServiceName} binPath= "' + ServiceBinary + '" start= auto')
  else
    RunHidden(Sc, 'create {#ServiceName} binPath= "' + ServiceBinary + '" start= auto DisplayName= "MergePool Pool Engine"');

  RunHidden(Sc, 'description {#ServiceName} "Serves MergePool''s pooled drives. Stopping this service unmounts the pools; the files stay on their drives."');
  RunHidden(Sc, 'failure {#ServiceName} reset= 86400 actions= restart/5000/restart/10000/restart/30000');

  if ShouldStartService then
    RunHidden(Sc, 'start {#ServiceName}');
end;

// sc start returns as soon as the request is accepted, so RUNNING has to be waited for. Whether the
// service actually came up decides whether the previous version can be removed.
function ServiceIsRunning: Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{cmd}'), '/c sc query {#ServiceName} | find "RUNNING"', '',
                 SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

function WaitForServiceRunning(Seconds: Integer): Boolean;
var
  Waited: Integer;
begin
  Waited := 0;
  Result := ServiceIsRunning;

  while (not Result) and (Waited < Seconds * 1000) do
  begin
    Sleep(500);
    Waited := Waited + 500;
    Result := ServiceIsRunning;
  end;
end;

// Removes every version directory but the one just installed. Only ever called once the new version
// is running, so what goes is genuinely dead weight; and DelTree failing on a file some other
// process still has open is fine, because housekeeping must never fail an install.
procedure RemoveOtherVersions(KeepVersion: String);
var
  Root: String;
  FindRec: TFindRec;
begin
  Root := ExpandConstant('{app}\versions\');

  if not FindFirst(Root + '*', FindRec) then
    Exit;

  try
    repeat
      if ((FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0)
         and (FindRec.Name <> '.') and (FindRec.Name <> '..')
         and (CompareText(FindRec.Name, KeepVersion) <> 0) then
        DelTree(Root + FindRec.Name, True, True, True);
    until not FindNext(FindRec);
  finally
    FindClose(FindRec);
  end;
end;

procedure InitializeWizard;
begin
  PreviousVersion := InstalledVersion;

  DownloadPage := CreateDownloadPage(SetupMessage(msgWizardPreparing), SetupMessage(msgPreparingDesc), nil);

  if IsUpdate then
  begin
    // Every page that would otherwise say "install" says what is really happening. An update keeps
    // the pools, the files on the drives and every setting, and saying so is the point.
    WizardForm.Caption := 'Update MergePool';
    WizardForm.SelectDirLabel.Caption :=
      WhatThisRunDoes + #13#10#13#10 +
      'It is installed here. Your pools, the files on your drives and your settings are kept — an ' +
      'update only adds the new version alongside and switches which one runs.';
  end;
end;

function UpdateReadyMemo(Space, NewLine, MemoUserInfoInfo, MemoDirInfo, MemoTypeInfo,
  MemoComponentsInfo, MemoGroupInfo, MemoTasksInfo: String): String;
begin
  Result := WhatThisRunDoes + NewLine;

  if IsUpdate then
    Result := Result + Space + 'Your pools, your files and your settings are kept.' + NewLine +
              Space + 'The previous version is removed once the new one is running.' + NewLine;

  Result := Result + NewLine;

  if MemoDirInfo <> '' then
    Result := Result + MemoDirInfo + NewLine + NewLine;

  if MemoGroupInfo <> '' then
    Result := Result + MemoGroupInfo + NewLine + NewLine;

  if MemoTasksInfo <> '' then
    Result := Result + MemoTasksInfo + NewLine;
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if (CurPageID = wpFinished) and IsUpdate then
    WizardForm.FinishedLabel.Caption :=
      'MergePool has been updated to {#AppVersion}.' + #13#10#13#10 +
      'Your pools are mounted again by the service, your files were never touched, and your ' +
      'settings carried over. The previous version has been removed.';
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;

  if (CurPageID = wpReady) and (NeedsWinFsp or NeedsDotNet) then
  begin
    DownloadPage.Clear;

    // Only what is actually missing: on a machine that already has both, nothing is downloaded and
    // this page never appears.
    if NeedsDotNet then
      DownloadPage.Add('{#DotNetUrl}', 'windowsdesktop-runtime.exe', '');
    if NeedsWinFsp then
      DownloadPage.Add('{#WinFspUrl}', 'winfsp.msi', '');

    DownloadPage.Show;
    try
      try
        DownloadPage.Download;
      except
        SuppressibleMsgBox(
          'MergePool could not download what it needs:' + #13#10 + GetExceptionMessage + #13#10#13#10 +
          'MergePool needs the .NET 8 Desktop Runtime (x64) and WinFsp. Install them from' + #13#10 +
          'https://dotnet.microsoft.com/download/dotnet/8.0 and https://winfsp.dev,' + #13#10 +
          'then run this installer again.',
          mbCriticalError, MB_OK, IDOK);
        Result := False;
      end;
    finally
      DownloadPage.Hide;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  // An upgrade must not overwrite files the running service has open.
  StopServiceIfRunning;
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep <> ssPostInstall then
    Exit;

  // The runtime install is a [Run] entry, and Inno does not check a [Run] entry's exit code, so a
  // silent failure there would surface as a service that registers and will not start — with
  // nothing on screen to say why. Checked here instead, before anything depends on it.
  if not DotNetDesktopInstalled then
    SuppressibleMsgBox(
      'The .NET 8 Desktop Runtime is still not installed, so MergePool cannot start.' + #13#10#13#10 +
      'Install it from https://dotnet.microsoft.com/download/dotnet/8.0 (the Desktop Runtime, ' +
      'x64), then start the MergePool service from Services, or run this installer again.',
      mbCriticalError, MB_OK, IDOK);

  // Permissions first. A version staged by an updater before 0.8.0 was unpacked in the service's own
  // temp directory and moved here, and a move keeps the permissions it had there: LocalSystem and
  // administrators, nobody else. The window runs as whoever is signed in and cannot start from such
  // a directory at all — that is the "CreateProcess failed: code 5" people hit on a copy that had
  // updated itself. Putting the install root back to inheriting repairs every version at once.
  RunHidden(ExpandConstant('{sys}\icacls.exe'),
            '"' + ExpandConstant('{app}') + '" /reset /T /C /Q');

  if PointCurrentAt('{#AppVersion}') then
  begin
    // Through the link, so an upgrade only has to repoint it.
    RegisterService(ExpandConstant('{app}\current\MergePool.Service.exe'));

    // Only once this version is actually running is the one it replaced safe to remove. If it did
    // not come up, every older version stays exactly where it is to fall back to.
    if (not ShouldStartService) or WaitForServiceRunning(30) then
      RemoveOtherVersions('{#AppVersion}');

    Exit;
  end;

  // The link did not resolve. Rather than leave a service pointing at nothing, register this
  // version directly: MergePool works, it just cannot switch versions until the link is repaired.
  RegisterService(ExpandConstant('{app}\versions\{#AppVersion}\MergePool.Service.exe'));

  SuppressibleMsgBox(
    'MergePool could not create ' + ExpandConstant('{app}\current') + '.' + #13#10#13#10 +
    'It has been set up to run version {#AppVersion} directly instead, so MergePool works — but ' +
    'the Start menu shortcut will not, and updates cannot switch versions until this is repaired. ' +
    'Open ' + ExpandConstant('{app}\versions\{#AppVersion}\MergePool.exe') + ' to use it.',
    mbError, MB_OK, IDOK);
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    SuppressibleMsgBox(
      'MergePool has been removed.' + #13#10#13#10 +
      'Your pooled files were not touched: each drive still holds them in its .PoolPart-{GUID} ' +
      'folder, in the same subfolders, readable without MergePool.',
      mbInformation, MB_OK, IDOK);
end;
