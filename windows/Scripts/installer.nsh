; AniSub for Windows — Custom NSIS Installer & Uninstaller Script
; Saved as UTF-8 with BOM so Unicode NSIS renders Traditional Chinese dialogs cleanly.
; Identifiers MUST remain in sync with package.json and src/main/app-management.ts.

!include "LogicLib.nsh"

!define ANISUB_APP_NAME "AniSub"
!define ANISUB_PUBLISHER "Jason"
!define ANISUB_APP_ID "com.jason.AniSub.Windows"
!define ANISUB_UNINSTALL_GUID "8b5d2b3c-6d7a-4f3b-9e6c-1f2a4c7d8e90"
!define ANISUB_HOMEPAGE_URL "https://github.com/JasonWu314159/AniSub"
!define ANISUB_DEFAULT_INSTDIR "$LOCALAPPDATA\Programs\AniSub"
!define ANISUB_ROAMING_DIR_NAME "AniSub"
!define ANISUB_LOCAL_DIR_NAME "AniSub"
!define ANISUB_LEGACY_SHORTCUT_NAME "AniSub 動畫瘋日文字幕.lnk"

!macro customHeader
  ; Minimum-privilege per-user installer: never require UAC elevation for normal installation.
  RequestExecutionLevel user
  ; Ensure default per-user folder under %LOCALAPPDATA%\Programs is "AniSub" instead of package name "anisub-windows".
  !define /redef APP_FILENAME "AniSub"
!macroend

!macro customInstallMode
  ; Force per-user installation (%LOCALAPPDATA%\Programs\AniSub) even when run by a Windows Administrator account.
  StrCpy $isForceCurrentInstall "1"
  StrCpy $isForceMachineInstall "0"
!macroend

!macro customInit
  ; Guarantee per-user default install path (%LOCALAPPDATA%\Programs\AniSub) when no existing install dir was found.
  ${If} "$INSTDIR" == ""
  ${OrIf} "$INSTDIR" == "$LOCALAPPDATA\Programs\anisub-windows"
    StrCpy $INSTDIR "${ANISUB_DEFAULT_INSTDIR}"
  ${EndIf}
!macroend

!macro customInstall
  ; Ensure Windows "Settings -> Apps -> Installed apps" always shows accurate Publisher & URL metadata.
  WriteRegStr HKCU "${UNINSTALL_REGISTRY_KEY}" "Publisher" "${ANISUB_PUBLISHER}"
  WriteRegStr HKCU "${UNINSTALL_REGISTRY_KEY}" "URLInfoAbout" "${ANISUB_HOMEPAGE_URL}"

  ; Clean up legacy shortcut name from pre-1.0 drafts so upgrades never leave duplicate shortcuts.
  Delete "$DESKTOP\${ANISUB_LEGACY_SHORTCUT_NAME}"
  Delete "$SMPROGRAMS\${ANISUB_LEGACY_SHORTCUT_NAME}"
!macroend

!macro customUnInstall
  ; IMPORTANT: electron-builder runs the previous uninstaller with --updated during in-place upgrades.
  ; Only clear auto-start entries and offer private data deletion on a genuine user uninstall!
  ${IfNot} ${isUpdated}
    DetailPrint "正在移除 ${ANISUB_APP_NAME} 開機自啟動與專屬登錄項目..."

    ; Remove all possible AniSub per-user Run / StartupApproved entries created by Electron login items.
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "${ANISUB_APP_NAME}"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "electron.app.${ANISUB_APP_NAME}"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "${ANISUB_APP_ID}"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run" "${ANISUB_APP_NAME}"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run" "electron.app.${ANISUB_APP_NAME}"
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run" "${ANISUB_APP_ID}"
    DeleteRegKey HKCU "Software\${ANISUB_APP_NAME}"

    ; Clean up any legacy shortcut name if present.
    Delete "$DESKTOP\${ANISUB_LEGACY_SHORTCUT_NAME}"
    Delete "$SMPROGRAMS\${ANISUB_LEGACY_SHORTCUT_NAME}"

    ; Determine whether to perform Full Clean (explicit /FULLCLEAN switch or interactive user confirmation).
    ; Default behavior is Normal Uninstall: preserve user settings, login session, and Whisper models.
    StrCpy $R8 "false"
    ${StdUtils.TestParameter} $R9 "FULLCLEAN"
    ${If} $R9 == "true"
      StrCpy $R8 "true"
    ${ElseIfNot} ${Silent}
      MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 \
        "是否執行「完整卸載」並一併移除 ${ANISUB_APP_NAME} 的專屬私有資料？$\r$\n$\r$\n將移除以下僅屬於 ${ANISUB_APP_NAME} 的目錄：$\r$\n• $APPDATA\${ANISUB_ROAMING_DIR_NAME}（設定檔、加密 API Key、內建瀏覽器快取與登入狀態）$\r$\n• $LOCALAPPDATA\${ANISUB_LOCAL_DIR_NAME}（本機 Whisper 執行檔與模型、更新暫存）$\r$\n$\r$\n選擇「否」將保留設定與資料（預設）。$\r$\n此操作不會刪除您自行匯出或建立的 .srt 等個人文件。" \
        IDYES anisub_confirm_fullclean IDNO anisub_skip_fullclean
      anisub_confirm_fullclean:
        StrCpy $R8 "true"
      anisub_skip_fullclean:
    ${EndIf}

    ${If} $R8 == "true"
      DetailPrint "正在清除已確認的 ${ANISUB_APP_NAME} 私有資料目錄..."
      ; Guard every recursive removal so empty base variables can NEVER trigger unbounded deletion.
      ${If} "$APPDATA" != ""
        ${If} ${FileExists} "$APPDATA\${ANISUB_ROAMING_DIR_NAME}\*.*"
          RMDir /r "$APPDATA\${ANISUB_ROAMING_DIR_NAME}"
        ${EndIf}
      ${EndIf}
      ${If} "$LOCALAPPDATA" != ""
        ${If} ${FileExists} "$LOCALAPPDATA\${ANISUB_LOCAL_DIR_NAME}\*.*"
          RMDir /r "$LOCALAPPDATA\${ANISUB_LOCAL_DIR_NAME}"
        ${EndIf}
      ${EndIf}
    ${EndIf}

    ; Never force a silent reboot. Clearly inform the user if Windows queued locked files for removal on restart.
    ${IfNot} ${Silent}
      IfRebootFlag 0 anisub_no_reboot_needed
        MessageBox MB_OK|MB_ICONINFORMATION \
          "${ANISUB_APP_NAME} 的部分檔案目前正被 Windows 鎖定，已排程於下次重新啟動電腦時完成最終清理。$\r$\n您可於方便時手動重新啟動 Windows，本程式不會強制重啟。"
      anisub_no_reboot_needed:
    ${EndIf}
  ${EndIf}
!macroend
