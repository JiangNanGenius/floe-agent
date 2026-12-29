; Floe Agent Setup (user-level, no elevation required)
; ----------------------------------------------------
; Packages the entire .NET publish directory (including FloeAgent.exe) into a
; versioned directory and exposes it through a stable "current" junction so
; the signed updater can switch versions atomically.
;
; Build (see tools/build_installer.ps1):
;   makensis /DAPP_VERSION=1.0.3 /DAPP_BUILD=12 ^
;            /DPUBLISH_DIR=<dotnet publish output> /DOUT_DIR=<output dir> ^
;            FloeAgent.nsi
;
; Behaviour:
;   * Fixed per-user root: %LOCALAppData%\Floe Agent (no directory page; any
;     /D override is neutralised so the app and updater always agree).
;   * Overinstall only proceeds when the owned install marker is present.
;   * The previous version is never removed during install; the new junction
;     is swapped in only after all files are on disk.
;   * Uninstall removes only owned files and shortcuts/registry entries,
;     preserves user data (including %LOCALAPPDATA%\FloeAgent\Data) and never
;     recurses through the current junction.

!ifndef APP_VERSION
  !define APP_VERSION "1.0.3"
!endif
!ifndef APP_BUILD
  !define APP_BUILD "12"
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
!define USERDATA_HINT "%LOCALAPPDATA%\FloeAgent\Data"

RequestExecutionLevel user
Unicode true
SetCompressor /SOLID lzma
!include "x64.nsh"
!include "LogicLib.nsh"
Icon "..\..\App\Floe.ico"
UninstallIcon "..\..\App\Floe.ico"

Name "${APP_NAME} ${APP_VERSION}"
OutFile "${OUT_DIR}\Floe-Agent-Setup-${APP_VERSION}-x64.exe"
InstallDir "$LOCALAPPDATA\${APP_NAME}"

VIProductVersion "${APP_VERSION}.${APP_BUILD}"
VIFileVersion "${APP_VERSION}.${APP_BUILD}"
VIAddVersionKey "ProductName" "Floe Agent"
VIAddVersionKey "FileDescription" "Floe Agent for Windows"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}+${APP_BUILD}"
VIAddVersionKey "CompanyName" "Floe"
VIAddVersionKey "LegalCopyright" "Floe"

Page instfiles

UninstPage uninstConfirm
UninstPage instfiles

; Neutralise the built-in /D install-dir override: the root is fixed so the
; application and the updater always resolve the same installation.
Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "Floe Agent requires 64-bit Windows." /SD IDOK
    Abort
  ${EndIf}
  StrCpy $INSTDIR "$LOCALAPPDATA\${APP_NAME}"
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

Function un.onInit
  StrCpy $INSTDIR "$LOCALAPPDATA\${APP_NAME}"
  IfFileExists "$INSTDIR\${MARKER_FILE}" +2 0
    Abort "Floe Agent installation marker missing."
FunctionEnd

Section "Floe Agent" SecApp
  StrCpy $INSTDIR "$LOCALAPPDATA\${APP_NAME}"
  SetOutPath "$INSTDIR"

  System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR")i.r0'
  IntOp $0 $0 & 0x400
  StrCmp $0 0 +2
    Abort "Installation folder must not be a reparse point."
  ; Overinstall policy: only an installation carrying our marker is replaced.
  ; Anything else at the fixed root is left untouched and reported.
  IfFileExists "$INSTDIR\${MARKER_FILE}" owned 0
    Call IsInstallRootEmpty
    Pop $R0
    StrCmp $R0 "1" fresh
      Abort "The installation directory $INSTDIR contains data not created by this installer. Aborting to keep your files safe."
  owned:
    DetailPrint "Existing Floe Agent installation found; adding ${VERSION_DIR} alongside previous versions."

    ; FloeAgent.dll carries major.minor.patch.build. Check the active junction, not a
    ; stale registry entry. A larger build may not lower the version.
    ClearErrors
    GetDLLVersion "$INSTDIR\current\FloeAgent.dll" $0 $1
    IfErrors refuse_version
    IntOp $2 $1 & 0xFFFF
    IntCmpU $2 ${APP_BUILD} refuse_version compare_version refuse_version
  compare_version:
    ; Compare against the actual setup version, including future patch releases.
    ClearErrors
    GetDLLVersion "$EXEPATH" $3 $4
    IfErrors refuse_version
    IntOp $5 $4 & 0xFFFF
    IntCmpU $5 ${APP_BUILD} compare_major_minor refuse_version refuse_version
  compare_major_minor:
    IntCmpU $0 $3 compare_patch check_target refuse_version
  compare_patch:
    IntOp $2 $1 & 0xFFFF0000
    IntOp $5 $4 & 0xFFFF0000
    IntCmpU $2 $5 check_target check_target refuse_version
  refuse_version:
    Abort "Cannot verify a strictly older Floe Agent installation."
  check_target:
    ; Never reinstall an identical build; the updater handles real updates.
    IfFileExists "$INSTDIR\versions\${VERSION_DIR}\${ENTRYPOINT}" 0 target_free
      Abort "${APP_NAME} ${APP_VERSION}+${APP_BUILD} is already installed. Use the in-app updater for updates."
  target_free:
  fresh:

  ; Extract the whole publish directory into the new version directory first.
  ; Until the junction swap below succeeds, the previous installation stays
  ; fully intact.
  SetOutPath "$INSTDIR\versions\${VERSION_DIR}"
  File /r "${PUBLISH_DIR}\*.*"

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

  ; Owned install marker proving this root belongs to the product.
  FileOpen $0 "$INSTDIR\${MARKER_FILE}" w
  FileWrite $0 '{$\r$\n'
  FileWrite $0 '  "identity": "${APP_IDENTITY}",$\r$\n'
  FileWrite $0 '  "channel": "${APP_CHANNEL}",$\r$\n'
  FileWrite $0 '  "arch": "${APP_ARCH}",$\r$\n'
  FileWrite $0 '  "version": "${APP_VERSION}",$\r$\n'
  FileWrite $0 '  "build": ${APP_BUILD},$\r$\n'
  FileWrite $0 '  "entryPoint": "${ENTRYPOINT}",$\r$\n'
  FileWrite $0 '  "userData": "${USERDATA_HINT}"$\r$\n'
  FileWrite $0 '}$\r$\n'
  FileClose $0

  ; Swap the current junction: build the new link under a temporary name,
  ; retire the old one, promote, then drop the old link. The previous version
  ; directory remains on disk for the updater to prune later.
  nsExec::ExecToLog '"${JUNCTION_EXE}" /d /c mklink /J "$INSTDIR\current.new" "$INSTDIR\versions\${VERSION_DIR}"'
  Pop $0
  IntCmp $0 0 +3
    DetailPrint "Failed to stage the current link (exit $0)."
    Abort "Installation failed while creating the current link."
  IfFileExists "$INSTDIR\current\*.*" 0 promote
    ClearErrors
    Rename "$INSTDIR\current" "$INSTDIR\current.old"
    IfErrors failed
  promote:
    ClearErrors
    Rename "$INSTDIR\current.new" "$INSTDIR\current"
    IfErrors restore
    IfFileExists "$INSTDIR\current\${ENTRYPOINT}" ready restore
  restore:
    IfFileExists "$INSTDIR\current.old\*.*" 0 failed
    Rename "$INSTDIR\current.old" "$INSTDIR\current"
  failed:
    Abort "Could not activate Floe Agent."
  ready:
    IfFileExists "$INSTDIR\current.old\*.*" 0 +3
    nsExec::ExecToLog '"${JUNCTION_EXE}" /d /c rmdir "$INSTDIR\current.old"'
    Pop $0

  WriteUninstaller "$INSTDIR\uninstall.exe"

  CreateShortcut "$SMPROGRAMS\${APP_NAME}.lnk" "$INSTDIR\current\${ENTRYPOINT}" "" "$INSTDIR\current\${ENTRYPOINT}" 0

  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "DisplayVersion" "${APP_VERSION}+${APP_BUILD}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "Publisher" "Floe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "DisplayIcon" "$INSTDIR\current\${ENTRYPOINT}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "UninstallString" "$\"$INSTDIR\uninstall.exe$\""
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "QuietUninstallString" "$\"$INSTDIR\uninstall.exe$\" /S"
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}" "NoRepair" 1

  DetailPrint "Installed ${APP_NAME} ${APP_VERSION}+${APP_BUILD} to $INSTDIR"
  DetailPrint "User data stays at ${USERDATA_HINT} and is never touched by setup or uninstall."
SectionEnd

Section /o "Desktop shortcut" SecDesktop
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\current\${ENTRYPOINT}" "" "$INSTDIR\current\${ENTRYPOINT}" 0
SectionEnd

Section "Uninstall"
  StrCpy $INSTDIR "$LOCALAPPDATA\${APP_NAME}"
  IfFileExists "$INSTDIR\${MARKER_FILE}" +2 0
    Abort "Missing installation marker."
  !macro CheckUninstallDir DIR
    System::Call 'kernel32::GetFileAttributesW(w "${DIR}")i.r0'
    IntCmp $0 -1 +4
    IntOp $0 $0 & 0x400
    StrCmp $0 0 +2
    Abort "Refusing to remove a redirected directory."
  !macroend
  !insertmacro CheckUninstallDir "$INSTDIR"
  !insertmacro CheckUninstallDir "$INSTDIR\versions"
  !insertmacro CheckUninstallDir "$INSTDIR\updates"
  ; Move out of the installation root so it can be removed entirely.
  SetOutPath "$TEMP"

  Delete "$SMPROGRAMS\${APP_NAME}.lnk"
  Delete "$DESKTOP\${APP_NAME}.lnk"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "FloeAgent"

  ; Remove the current junction WITHOUT recursing into its target.
  IfFileExists "$INSTDIR\current\*.*" 0 +3
    nsExec::ExecToLog '"${JUNCTION_EXE}" /d /c rmdir "$INSTDIR\current"'
    Pop $0

  ; Application files only, all of them owned by this installer. User data
  ; (including ${USERDATA_HINT}) is deliberately preserved.
  RMDir /r "$INSTDIR\versions"
  RMDir /r "$INSTDIR\updates"
  Delete "$INSTDIR\${MARKER_FILE}"

  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_NAME}"

  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR"

  DetailPrint "Uninstalled ${APP_NAME}. User data was preserved."
SectionEnd
