; Floe Agent Setup (user-level, no elevation required)
; ----------------------------------------------------
; Packages the entire .NET publish directory (including FloeAgent.exe) into a
; versioned directory and exposes it through a stable "current" junction so
; the signed updater can switch versions atomically.
;
; Build (see tools/build_installer.ps1):
;   makensis /DAPP_VERSION=1.0.8 /DAPP_BUILD=17 ^
;            /DPUBLISH_DIR=<dotnet publish output> /DOUT_DIR=<output dir> ^
;            FloeAgent.nsi
;
; The default remains per-user. InstallLocation remembers custom paths.
; A move is a fresh install followed by validation and retirement of the old
; application files. The separate profile is never migrated or removed.

!ifndef APP_VERSION
  !define APP_VERSION "1.0.8"
!endif
!ifndef APP_BUILD
  !define APP_BUILD "17"
!endif
!ifndef PUBLISH_DIR
  !define PUBLISH_DIR "publish"
!endif
!ifndef OUT_DIR
  !define OUT_DIR "."
!endif

!define APP_NAME "Floe Agent"
!define APP_IDENTITY "Floe.Agent"
!define APP_CHANNEL "preview"
!define APP_ARCH "x64"
!define ENTRYPOINT "FloeAgent.exe"
!define VERSION_DIR "${APP_VERSION}+${APP_BUILD}"
!define MARKER_FILE ".floe-setup.json"
!define JUNCTION_EXE "$SYSDIR\cmd.exe"

!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}"
!define RUN_KEY "Software\Microsoft\Windows\CurrentVersion\Run"
Var Previous
Var Login
Var OldVersion
Var Moving
Var StartAtLogin
Var LoginCheckbox

RequestExecutionLevel user
Unicode true
SetCompressor /SOLID lzma
!include "x64.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "nsDialogs.nsh"
Icon "..\..\App\Floe.ico"
UninstallIcon "..\..\App\Floe.ico"

Name "${APP_NAME} ${APP_VERSION}"
OutFile "${OUT_DIR}\Floe-Agent-Setup-${APP_VERSION}-x64.exe"
InstallDir "$LOCALAPPDATA\${APP_NAME}"

InstallDirRegKey HKCU "${UNINSTALL_KEY}" "InstallLocation"

VIProductVersion "${APP_VERSION}.${APP_BUILD}"
VIFileVersion "${APP_VERSION}.${APP_BUILD}"
VIAddVersionKey "ProductName" "Floe Agent"
VIAddVersionKey "FileDescription" "Floe Agent for Windows"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}+${APP_BUILD}"
VIAddVersionKey "CompanyName" "Floe"
VIAddVersionKey "LegalCopyright" "Floe"

LoadLanguageFile "${NSISDIR}\Contrib\Language files\English.nlf"
LoadLanguageFile "${NSISDIR}\Contrib\Language files\SimpChinese.nlf"
!macro Text ID EN ZH
  LangString ${ID} ${LANG_ENGLISH} "${EN}"
  LangString ${ID} ${LANG_SIMPCHINESE} "${ZH}"
!macroend
!insertmacro Text Choose "Choose an empty local folder. To move Floe Agent, choose a new folder. Your conversations and settings stay in place." "请选择本机空文件夹。要迁移已安装的 Floe Agent，请选择新目录。会话和设置保留在原位置。"
!insertmacro Text Platform "Floe Agent requires 64-bit Windows." "Floe Agent 需要 64 位 Windows。"
!insertmacro Text Busy "Quit Floe Agent from the system tray and close other installers first." "请先从系统托盘退出 Floe Agent，并关闭其他安装程序。"
!insertmacro Text Unsafe "Choose a separate, writable local folder outside the current installation and user data." "请选择可写的本机独立目录，避开现有安装目录和用户数据目录。"
!insertmacro Text Occupied "This folder contains other files. Choose an empty folder." "此目录包含其他文件，请选择空目录。"
!insertmacro Text Version "This version is already installed or a newer version is in use." "已安装此版本或更新的版本。"
!insertmacro Text Failed "Could not verify the installation. Check the folder and available space." "无法验证安装，请检查目录权限和可用空间。"
!insertmacro Text Removed "Floe Agent was removed. Your conversations and settings were kept." "已卸载 Floe Agent，会话和设置已保留。"
!insertmacro Text Left "Floe Agent was moved. Some old files could not be removed from $Previous." "Floe Agent 已迁移，旧目录 $Previous 中有部分文件未能清理。"
!insertmacro Text Invalid "Could not verify this Floe Agent installation." "无法确认此目录属于 Floe Agent。"

!insertmacro Text LoginTitle "Start Floe when I sign in" "登录 Windows 时启动 Floe"
!insertmacro Text LoginHint "Floe requests administrator access at launch, including sign-in. Cancel the Windows prompt to run with standard permissions. You can change startup in Settings." "打开 Floe 时会申请管理员权限，包括登录自启。取消系统提示后将以普通权限运行。可在设置中更改启动选项。"

DirText "$(Choose)"
Page directory "" "" LeaveDirectory
Page custom ShowLogin SaveLogin
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles

!macro LockSetup
  System::Call 'kernel32::CreateMutexW(p 0,i 0,w "Local\FloeAgent.Setup")p.r0 ?e'
  Pop $1
  ${If} $0 == 0
  ${OrIf} $1 == 183
    MessageBox MB_ICONSTOP "$(Busy)" /SD IDOK
    Abort
  ${EndIf}
  System::Call 'kernel32::OpenMutexW(i 0x100000,i 0,w "Local\FloeAgent.Desktop.main")p.r0'
  ${If} $0 != 0
    MessageBox MB_ICONSTOP "$(Busy)" /SD IDOK
    Abort
  ${EndIf}
!macroend

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "$(Platform)" /SD IDOK
    Abort
  ${EndIf}
  !insertmacro LockSetup
  StrCpy $StartAtLogin 0
  ReadRegStr $Login HKCU "${RUN_KEY}" "FloeAgent"
  ReadRegStr $Previous HKCU "${UNINSTALL_KEY}" "InstallLocation"
  ; Older installers only registered the uninstaller.
  ${If} $Previous == ""
    IfFileExists "$LOCALAPPDATA\${APP_NAME}\${MARKER_FILE}" 0 +2
      StrCpy $Previous "$LOCALAPPDATA\${APP_NAME}"
  ${EndIf}
  ${If} $Previous != ""
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "UninstallString"
    StrCmp $0 '$\"$Previous\uninstall.exe$\"' 0 invalid
    IfFileExists "$Previous\${MARKER_FILE}" 0 invalid
    IfFileExists "$Previous\current\FloeAgent.dll" 0 invalid
    ReadRegStr $OldVersion HKCU "${UNINSTALL_KEY}" "DisplayVersion"
  ${ElseIf} $Login == ""
    StrCpy $StartAtLogin 1
  ${EndIf}
  Return
  invalid:
    MessageBox MB_ICONSTOP "$(Invalid)" /SD IDOK
    Abort
FunctionEnd

; Upgrades preserve the existing preference, including an explicit opt-out.
Function ShowLogin
  StrCmp $Previous "" +2
    Abort
  StrCmp $Login "" +2
    Abort
  nsDialogs::Create 1018
  Pop $0
  StrCmp $0 error 0 +3
    StrCpy $StartAtLogin 0
    Abort
  ${NSD_CreateCheckbox} 0 8u 100% 16u "$(LoginTitle)"
  Pop $LoginCheckbox
  ${NSD_SetState} $LoginCheckbox $StartAtLogin
  ${NSD_CreateLabel} 0 32u 100% 60u "$(LoginHint)"
  Pop $0
  nsDialogs::Show
FunctionEnd

Function SaveLogin
  ${NSD_GetState} $LoginCheckbox $StartAtLogin
FunctionEnd

; Reject redirected ancestors too, including moves into current or versions.
Function CheckDirectory
  ; NSIS GetFullPathName can clear the result for a folder that does not
  ; exist yet. Normalize the new path without requiring a directory entry.
  StrCpy $0 $INSTDIR 2 1
  StrCmp $0 ":\" 0 unsafe
  System::Call 'kernel32::GetFullPathNameW(w "$INSTDIR", i ${NSIS_MAX_STRLEN}, w .r0, p 0)i.r1'
  IntCmp $1 0 unsafe unsafe
  IntCmp $1 ${NSIS_MAX_STRLEN} unsafe +1 unsafe
  StrCpy $INSTDIR $0
  StrCpy $0 $INSTDIR 1 -1
  StrCmp $0 "\" 0 +2
    StrCpy $INSTDIR $INSTDIR -1
  StrCpy $0 $INSTDIR 2 1
  StrCmp $0 ":\" 0 unsafe
  StrCpy $0 $INSTDIR 3
  StrCmp $INSTDIR $0 unsafe
  System::Call 'kernel32::GetDriveTypeW(w r0)i.r1'
  StrCmp $1 3 0 unsafe
  StrCpy $Moving 0
  ${If} $Previous != ""
  ${AndIf} $Previous != $INSTDIR
    StrCpy $Moving 1
  ${EndIf}
  StrCpy $2 "$INSTDIR"
  parent:
    StrCmp $2 "$LOCALAPPDATA\FloeAgent" unsafe
    IfFileExists "$2\.floe-data" unsafe
    ${If} $Moving == 1
      StrCmp $2 "$Previous" unsafe
    ${EndIf}
    System::Call 'kernel32::GetFileAttributesW(w r2)i.r0'
    ${If} $0 != -1
      IntOp $0 $0 & 0x410
      IntCmp $0 16 +1 unsafe unsafe
    ${EndIf}
    ${GetParent} "$2" $2
    StrLen $1 $2
    IntCmp $1 2 checked checked parent
  checked:
    StrCmp $Previous $INSTDIR done
    IfFileExists "$INSTDIR\*.*" 0 done
    Call IsInstallRootEmpty
    Pop $R0
    StrCmp $R0 "1" done
      MessageBox MB_ICONSTOP "$(Occupied)" /SD IDOK
      Abort
  unsafe:
    MessageBox MB_ICONSTOP "$(Unsafe)" /SD IDOK
    Abort
  done:
FunctionEnd

Function LeaveDirectory
  Call CheckDirectory
FunctionEnd

; $0 = FindFirst handle, $1 = current entry name, $R0 = result flag
Function IsInstallRootEmpty
  Push $R0
  StrCpy $R0 "1"
  FindFirst $0 $1 "$INSTDIR\*.*"
  loop:
    StrCmp $1 "" done
    StrCmp $1 "." next
    StrCmp $1 ".." next
    StrCpy $R0 "0"
    Goto done
  next:
    FindNext $0 $1
    Goto loop
  done:
    FindClose $0
    Exch $R0
FunctionEnd

!macro CheckPlain DIR
  System::Call 'kernel32::GetFileAttributesW(w "${DIR}")i.r0'
  ${If} $0 != -1
    IntOp $0 $0 & 0x400
    ${If} $0 != 0
      Abort "$(Invalid)"
    ${EndIf}
  ${EndIf}
!macroend

Function un.onInit
  !insertmacro LockSetup
  ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
  StrCmp $0 "$INSTDIR" +2
    Abort "$(Invalid)"
  IfFileExists "$INSTDIR\${MARKER_FILE}" +2
    Abort "$(Invalid)"
FunctionEnd

!macro Register ROOT VERSION
  SetOutPath "${ROOT}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "Floe"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "${ROOT}\current\${ENTRYPOINT}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '$\"${ROOT}\uninstall.exe$\"'
  WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '$\"${ROOT}\uninstall.exe$\" /S'
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
  WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "${ROOT}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}.lnk" "${ROOT}\current\${ENTRYPOINT}" "" "${ROOT}\current\${ENTRYPOINT}" 0
  ${If} $Moving == 1
    ${If} $Login == '$\"$Previous\current\${ENTRYPOINT}$\" --tray'
      WriteRegStr HKCU "${RUN_KEY}" "FloeAgent" '$\"${ROOT}\current\${ENTRYPOINT}$\" --tray'
    ${EndIf}
    IfFileExists "$DESKTOP\${APP_NAME}.lnk" 0 +2
      CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "${ROOT}\current\${ENTRYPOINT}" "" "${ROOT}\current\${ENTRYPOINT}" 0
  ${EndIf}
!macroend

; Never recurse through current or through the install root.
!macro Retire ROOT
  !insertmacro CheckPlain "${ROOT}"
  !insertmacro CheckPlain "${ROOT}\versions"
  !insertmacro CheckPlain "${ROOT}\updates"
  RMDir "${ROOT}\current"
  RMDir /r "${ROOT}\versions"
  RMDir /r "${ROOT}\updates"
  Delete "${ROOT}\${MARKER_FILE}"
  Delete "${ROOT}\uninstall.exe"
  RMDir "${ROOT}"
!macroend

Section "Floe Agent" SecApp
  Call CheckDirectory
  StrCmp $Previous "" check_target
  !insertmacro CheckPlain "$Previous"
  !insertmacro CheckPlain "$Previous\versions"
  !insertmacro CheckPlain "$Previous\updates"
  ClearErrors
  GetDLLVersion "$Previous\current\FloeAgent.dll" $0 $1
  GetDLLVersion "$EXEPATH" $3 $4
  IfErrors refuse_version
  IntOp $2 $1 & 0xFFFF
  IntCmpU $2 ${APP_BUILD} same_build compare_version refuse_version
  same_build:
    ; Same-build relocation is allowed only with exactly the same version.
    StrCmp $Moving 1 0 refuse_version
    StrCmp $0 $3 0 refuse_version
    StrCmp $1 $4 check_target refuse_version
  compare_version:
    IntCmpU $0 $3 compare_patch check_target refuse_version
  compare_patch:
    IntOp $2 $1 & 0xFFFF0000
    IntOp $5 $4 & 0xFFFF0000
    IntCmpU $2 $5 check_target check_target refuse_version
  refuse_version:
    Abort "$(Version)"
  check_target:
    System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR\versions\${VERSION_DIR}")i.r0'
    IntCmp $0 -1 +2
      Abort "$(Occupied)"
    ClearErrors
    SetOutPath "$INSTDIR"
    IfErrors failed
    GetTempFileName $0 "$INSTDIR"
    IfErrors failed
    Delete "$0"
    IfErrors failed

  ; Extract the whole publish directory into the new version directory first.
  ; Until the junction swap below succeeds, the previous installation stays
  ; fully intact.
  SetOutPath "$INSTDIR\versions\${VERSION_DIR}"
  IfErrors failed
  File /r "${PUBLISH_DIR}\*.*"

  IfErrors failed

  ; Install manifest consumed by Floe.Windows.Updates.
  FileOpen $0 "$INSTDIR\versions\${VERSION_DIR}\.floe-install.json" w
  FileWrite $0 '{$\r$\n'
  FileWrite $0 '  "identity": "${APP_IDENTITY}",$\r$\n'
  FileWrite $0 '  "channel": "${APP_CHANNEL}",$\r$\n'
  FileWrite $0 '  "arch": "${APP_ARCH}",$\r$\n'
  FileWrite $0 '  "version": "${APP_VERSION}",$\r$\n'
  FileWrite $0 '  "build": ${APP_BUILD},$\r$\n'
  FileWrite $0 '  "entryPoint": "${ENTRYPOINT}"$\r$\n'
  FileWrite $0 '}$\r$\n'
  FileClose $0

  IfErrors failed
  ; Owned install marker proving this root belongs to the product.
  FileOpen $0 "$INSTDIR\${MARKER_FILE}.new" w
  FileWrite $0 '{$\r$\n'
  FileWrite $0 '  "identity": "${APP_IDENTITY}",$\r$\n'
  FileWrite $0 '  "channel": "${APP_CHANNEL}",$\r$\n'
  FileWrite $0 '  "arch": "${APP_ARCH}",$\r$\n'
  FileWrite $0 '  "version": "${APP_VERSION}",$\r$\n'
  FileWrite $0 '  "build": ${APP_BUILD},$\r$\n'
  FileWrite $0 '  "entryPoint": "${ENTRYPOINT}"$\r$\n'
  FileWrite $0 '}$\r$\n'
  FileClose $0

  IfErrors failed
  WriteUninstaller "$INSTDIR\uninstall.new.exe"
  IfErrors failed
  System::Call 'kernel32::SetEnvironmentVariableW(w "FLOE_SETUP_ROOT", w "$INSTDIR")i.r0'
  StrCmp $0 0 failed
  nsExec::Exec '"${JUNCTION_EXE}" /d /v:off /c mklink /J "%FLOE_SETUP_ROOT%\current.new" "%FLOE_SETUP_ROOT%\versions\${VERSION_DIR}"'
  Pop $0
  StrCmp $0 0 +2
    Abort "$(Failed)"
  ClearErrors
  ${If} $Previous == $INSTDIR
    Rename "$INSTDIR\current" "$INSTDIR\current.old"
    IfErrors failed
  ${EndIf}
  Rename "$INSTDIR\current.new" "$INSTDIR\current"
  IfErrors restore
  IfFileExists "$INSTDIR\current\${ENTRYPOINT}" 0 undo
  !ifdef PAYLOAD_INDEX
    InitPluginsDir
    File /oname=$PLUGINSDIR\files.json "${PAYLOAD_INDEX}"
    ExecWait '"$INSTDIR\current\${ENTRYPOINT}" --verify-install "$INSTDIR" "$PLUGINSDIR\files.json" "$Previous"' $0
    IfErrors undo
    StrCmp $0 0 0 undo
  !else
    ; Never retire the previous installation without verifying the payload.
    StrCmp $Moving 1 undo
  !endif
  ClearErrors
  ${If} $Previous == $INSTDIR
    Rename "$INSTDIR\uninstall.exe" "$INSTDIR\uninstall.old.exe"
    IfErrors undo
    Rename "$INSTDIR\${MARKER_FILE}" "$INSTDIR\${MARKER_FILE}.old"
    IfErrors undo_exe
  ${EndIf}
  Rename "$INSTDIR\uninstall.new.exe" "$INSTDIR\uninstall.exe"
  IfErrors undo_marker
  Rename "$INSTDIR\${MARKER_FILE}.new" "$INSTDIR\${MARKER_FILE}"
  IfErrors undo_new_exe
  !insertmacro Register "$INSTDIR" "${VERSION_DIR}"
  IfErrors rollback
  ${If} $StartAtLogin == 1
    WriteRegStr HKCU "${RUN_KEY}" "FloeAgent" '$\"$INSTDIR\current\${ENTRYPOINT}$\" --tray'
    IfErrors rollback
  ${EndIf}
  ${If} $Moving == 1
    !insertmacro Retire "$Previous"
    IfErrors 0 +2
      MessageBox MB_ICONEXCLAMATION "$(Left)" /SD IDOK
  ${ElseIf} $Previous == $INSTDIR
    RMDir "$INSTDIR\current.old"
    Delete "$INSTDIR\uninstall.old.exe"
    Delete "$INSTDIR\${MARKER_FILE}.old"
  ${EndIf}
  Goto ready

  rollback:
    ${If} $Previous != ""
      !insertmacro Register "$Previous" "$OldVersion"
    ${Else}
      DeleteRegKey HKCU "${UNINSTALL_KEY}"
    ${EndIf}
    Delete "$INSTDIR\${MARKER_FILE}"
  undo_new_exe:
    Delete "$INSTDIR\uninstall.exe"
  undo_marker:
    Rename "$INSTDIR\${MARKER_FILE}.old" "$INSTDIR\${MARKER_FILE}"
  undo_exe:
    Rename "$INSTDIR\uninstall.old.exe" "$INSTDIR\uninstall.exe"
  undo:
    RMDir "$INSTDIR\current"
  restore:
    ${If} $Previous == $INSTDIR
      Rename "$INSTDIR\current.old" "$INSTDIR\current"
    ${EndIf}
  failed:
    Abort "$(Failed)"
  ready:
SectionEnd

Section /o "Desktop shortcut" SecDesktop
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\current\${ENTRYPOINT}" "" "$INSTDIR\current\${ENTRYPOINT}" 0
SectionEnd

Section "Uninstall"
  SetOutPath "$TEMP"
  !insertmacro Retire "$INSTDIR"
  Delete "$SMPROGRAMS\${APP_NAME}.lnk"
  Delete "$DESKTOP\${APP_NAME}.lnk"
  ReadRegStr $0 HKCU "${RUN_KEY}" "FloeAgent"
  ${If} $0 == '$\"$INSTDIR\current\${ENTRYPOINT}$\" --tray'
    DeleteRegValue HKCU "${RUN_KEY}" "FloeAgent"
  ${EndIf}
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  DetailPrint "$(Removed)"
SectionEnd
