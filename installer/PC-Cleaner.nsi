Unicode true
RequestExecutionLevel user
SetCompressor /SOLID lzma
AllowSkipFiles off
ShowInstDetails nevershow
ShowUninstDetails nevershow

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "WinVer.nsh"
!include "${FILE_LIST}"

!ifdef TEST_ID
    !define PRODUCT "PC Cleaner QA ${TEST_ID}"
    !define APP_ID "PC_Cleaner_Universal_QA_${TEST_ID}"
!else
    !define PRODUCT "PC Cleaner"
    !define APP_ID "PC_Cleaner_Universal"
!endif
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP_ID}"
!define MARKER ".pc-cleaner-install"

Name "${PRODUCT} ${VERSION}"
OutFile "${SETUP_FILE}"
InstallDir "$LOCALAPPDATA\Programs\${PRODUCT}"
InstallDirRegKey HKCU "${UNINSTALL_KEY}" "InstallLocation"
BrandingText "${PRODUCT} ${VERSION}"
Icon "${PAYLOAD}\PcCleaner.ico"
UninstallIcon "${PAYLOAD}\PcCleaner.ico"
VIProductVersion "${VI_VERSION}"
VIAddVersionKey /LANG=1049 "ProductName" "${PRODUCT}"
VIAddVersionKey /LANG=1049 "ProductVersion" "${VERSION}"
VIAddVersionKey /LANG=1049 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=1049 "FileDescription" "Установщик PC Cleaner"
VIAddVersionKey /LANG=1049 "CompanyName" "PC Cleaner"
VIAddVersionKey /LANG=1049 "LegalCopyright" "PC Cleaner"

!define MUI_ABORTWARNING
!define MUI_WELCOMEPAGE_TITLE "Установка ${PRODUCT} ${VERSION}"
!define MUI_WELCOMEPAGE_TEXT "PC Cleaner помогает найти лишние файлы, проверить копию и освободить место на диске.$\r$\n$\r$\nПрограмма установится для текущего пользователя. Ярлыки появятся на рабочем столе и в меню «Пуск»."
!define MUI_FINISHPAGE_RUN "$INSTDIR\app\PcCleaner.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Открыть PC Cleaner"
!define MUI_FINISHPAGE_RUN_NOTCHECKED
!define MUI_UNCONFIRMPAGE_TEXT_TOP "Будут удалены файлы программы и её ярлыки. Данные карантина и настройки сохранятся."

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"

Var Stage
Var Registered
Var PreviousMoved
Var NewPlaced
Var Problem

!macro VerifyFolders PREFIX
Function ${PREFIX}CheckFolders
    StrCpy $0 "$INSTDIR"
    System::Call 'kernel32::GetFullPathNameW(w r0, i ${NSIS_MAX_STRLEN}, w .r0, p 0) i.r1'
    ${If} $1 <= 3
    ${OrIf} $1 >= ${NSIS_MAX_STRLEN}
        StrCpy $0 "Выбери отдельную папку для PC Cleaner."
        Return
    ${EndIf}
    StrCpy $1 "$0" 2 1
    ${If} $1 != ":\"
        StrCpy $0 "Для установки нужна папка на локальном диске."
        Return
    ${EndIf}
    StrCpy $1 "$0" 1 -1
    ${IfThen} $1 == "\" ${|} StrCpy $0 "$0" -1 ${|}
    StrCpy $INSTDIR "$0"
    StrCpy $0 "$INSTDIR\app"
    ${Do}
        System::Call 'kernel32::GetFileAttributesW(w r0) i.r1'
        ${If} $1 != -1
            IntOp $2 $1 & 0x410
            ${If} $2 != 16
                StrCpy $0 "В пути установки есть ссылка или файл вместо папки. Выбери обычную папку."
                Return
            ${EndIf}
        ${EndIf}
        ${GetParent} "$0" $1
        ${If} $1 == ""
        ${OrIf} $1 == "$0"
            ${ExitDo}
        ${EndIf}
        StrCpy $0 "$1"
    ${Loop}
    StrCpy $0 ""
FunctionEnd
!macroend
!insertmacro VerifyFolders ""
!insertmacro VerifyFolders "un."

!macro EndWithError MSG
    MessageBox MB_OK|MB_ICONSTOP "${MSG}" /SD IDOK
    SetErrorLevel 1
    Quit
!macroend

Function .onInit
    SetShellVarContext current
    ${IfNot} ${AtLeastWin10}
        !insertmacro EndWithError "Для PC Cleaner нужна Windows 10 или Windows 11."
    ${EndIf}
FunctionEnd

Section "PC Cleaner"
    Call CheckFolders
    ${If} $0 != ""
        !insertmacro EndWithError "$0"
    ${EndIf}
    ReadRegStr $Registered HKCU "${UNINSTALL_KEY}" "InstallLocation"
    ${If} $Registered != ""
    ${AndIf} $Registered != "$INSTDIR"
        !insertmacro EndWithError "PC Cleaner уже установлен в $Registered. Для обновления выбери эту папку."
    ${EndIf}
    ${If} $Registered == ""
        ${If} ${FileExists} "$DESKTOP\${PRODUCT}.lnk"
        ${OrIf} ${FileExists} "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk"
        ${OrIf} ${FileExists} "$SMPROGRAMS\${PRODUCT}\Удалить ${PRODUCT}.lnk"
            !insertmacro EndWithError "Ярлык с именем ${PRODUCT} уже существует. Переименуй его и повтори установку."
        ${EndIf}
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\app"
        StrCpy $1 ""
        FileOpen $0 "$INSTDIR\app\${MARKER}" r
        ${IfThen} $0 != "" ${|} FileRead $0 $1 ${|}
        ${IfThen} $0 != "" ${|} FileClose $0 ${|}
        ${If} $1 != "${APP_ID}"
            !insertmacro EndWithError "Выбранная папка уже содержит файлы программы. Выбери отдельную папку для установки."
        ${EndIf}
    ${EndIf}
    FindWindow $0 "" "PC Cleaner Universal"
    ${If} $0 != 0
        !insertmacro EndWithError "Закрой все окна PC Cleaner и снова запусти установку."
    ${EndIf}

    StrCpy $Problem "Не удалось создать папку установки. Проверь доступ и свободное место."
    ClearErrors
    CreateDirectory "$INSTDIR"
    IfErrors Failed
    GetTempFileName $Stage "$INSTDIR"
    IfErrors Failed
    Delete "$Stage"
    CreateDirectory "$Stage\new"
    IfErrors Failed
    SetOutPath "$Stage\new"
    !insertmacro PcCleanerFiles
    IfErrors Failed
    ClearErrors
    WriteUninstaller "$Stage\new\Uninstall.exe"
    IfErrors Failed
    FileOpen $0 "$Stage\new\${MARKER}" w
    IfErrors Failed
    FileWrite $0 "${APP_ID}"
    FileClose $0
    IfErrors Failed

    StrCpy $Problem "Не удалось обновить файлы PC Cleaner. Закрой программу и повтори установку."
    SetOutPath "$INSTDIR"
    ${If} ${FileExists} "$INSTDIR\app"
        ClearErrors
        Rename "$INSTDIR\app" "$Stage\old"
        IfErrors Failed
        StrCpy $PreviousMoved 1
    ${EndIf}
    ClearErrors
    Rename "$Stage\new" "$INSTDIR\app"
    IfErrors Failed
    StrCpy $NewPlaced 1

    StrCpy $Problem "Не удалось зарегистрировать PC Cleaner в Windows или создать ярлыки."
    ClearErrors
    SetOutPath "$INSTDIR\app"
    CreateDirectory "$SMPROGRAMS\${PRODUCT}"
    CreateShortCut "$DESKTOP\${PRODUCT}.lnk" "$INSTDIR\app\PcCleaner.exe" "" "$INSTDIR\app\PcCleaner.ico"
    CreateShortCut "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk" "$INSTDIR\app\PcCleaner.exe" "" "$INSTDIR\app\PcCleaner.ico"
    CreateShortCut "$SMPROGRAMS\${PRODUCT}\Удалить ${PRODUCT}.lnk" "$INSTDIR\app\Uninstall.exe"
    IfErrors Failed
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${PRODUCT}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "PC Cleaner"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\app\PcCleaner.exe"
    WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\app\Uninstall.exe"'
    WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\app\Uninstall.exe" /S'
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "EstimatedSize" ${ESTIMATED_KB}
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
    IfErrors Failed

    ${If} $PreviousMoved == 1
        !insertmacro PcCleanerDelete "$Stage\old"
        Delete "$Stage\old\Uninstall.exe"
        Delete "$Stage\old\${MARKER}"
        RMDir "$Stage\old"
        ${If} ${FileExists} "$Stage\old"
            ${GetFileName} "$Stage" $0
            Rename "$Stage\old" "$INSTDIR\Сохранённые файлы $0"
        ${EndIf}
    ${EndIf}
    RMDir "$Stage"
    Goto Installed

Failed:
    SetOutPath "$INSTDIR"
    ${If} $NewPlaced == 1
        Rename "$INSTDIR\app" "$Stage\new"
        ${If} $PreviousMoved != 1
            DeleteRegKey HKCU "${UNINSTALL_KEY}"
            Delete "$DESKTOP\${PRODUCT}.lnk"
            Delete "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk"
            Delete "$SMPROGRAMS\${PRODUCT}\Удалить ${PRODUCT}.lnk"
            RMDir "$SMPROGRAMS\${PRODUCT}"
        ${EndIf}
    ${EndIf}
    ${If} $PreviousMoved == 1
        Rename "$Stage\old" "$INSTDIR\app"
    ${EndIf}
    ${If} $Stage != ""
        !insertmacro PcCleanerDelete "$Stage\new"
        Delete "$Stage\new\Uninstall.exe"
        Delete "$Stage\new\${MARKER}"
        RMDir "$Stage\new"
        RMDir "$Stage"
    ${EndIf}
    !insertmacro EndWithError "$Problem"

Installed:
SectionEnd

Section "Uninstall"
    SetShellVarContext current
    ${GetParent} "$INSTDIR" $INSTDIR
    Call un.CheckFolders
    ${If} $0 != ""
        !insertmacro EndWithError "$0"
    ${EndIf}
    ReadRegStr $0 HKCU "${UNINSTALL_KEY}" "InstallLocation"
    ${If} $0 != "$INSTDIR"
        !insertmacro EndWithError "Папка установленной версии PC Cleaner не найдена."
    ${EndIf}
    StrCpy $1 ""
    FileOpen $0 "$INSTDIR\app\${MARKER}" r
    ${IfThen} $0 != "" ${|} FileRead $0 $1 ${|}
    ${IfThen} $0 != "" ${|} FileClose $0 ${|}
    ${If} $1 != "${APP_ID}"
        !insertmacro EndWithError "Не удалось подтвердить папку установленного приложения."
    ${EndIf}
    FindWindow $0 "" "PC Cleaner Universal"
    ${If} $0 != 0
        !insertmacro EndWithError "Закрой все окна PC Cleaner и снова запусти удаление."
    ${EndIf}
    !insertmacro PcCleanerDelete "$INSTDIR\app"
    !insertmacro PcCleanerCheck "$INSTDIR\app" Locked
    Delete "$DESKTOP\${PRODUCT}.lnk"
    Delete "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk"
    Delete "$SMPROGRAMS\${PRODUCT}\Удалить ${PRODUCT}.lnk"
    RMDir "$SMPROGRAMS\${PRODUCT}"
    DeleteRegKey HKCU "${UNINSTALL_KEY}"
    Delete "$INSTDIR\app\${MARKER}"
    Delete "$INSTDIR\app\Uninstall.exe"
    RMDir "$INSTDIR\app"
    RMDir "$INSTDIR"
    Goto Removed

Locked:
    !insertmacro EndWithError "Часть файлов программы занята. Закрой PC Cleaner и повтори удаление."

Removed:
SectionEnd
