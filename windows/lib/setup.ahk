; Install, and put everything back. Both need administrator rights.
;
; Everything goes to %ProgramFiles%\keyboard-like-mac: the scripts run elevated
; at logon, so they must be in a folder that only administrators can change.

global VSCODE_BEGIN := "// >>> keyboard-like-mac: terminal copy / paste >>>"
global VSCODE_END := "// <<< keyboard-like-mac <<<"

; The entry in Settings > Apps > Installed apps.
global UNINSTALL_KEY := "HKLM\Software\Microsoft\Windows\CurrentVersion\Uninstall\keyboard-like-mac"

; IsInstalled - whether the remapper is in Program Files.
; ShortcutFile - the Start menu shortcut to the installer, for all users.
IsInstalled() => FileExist(APP_DIR "\keyboard-like-mac.ahk") != ""

ShortcutFile() => A_ProgramsCommon "\" APP_TITLE ".lnk"

;
; RunningRemappers - the main windows of running remapper scripts
;
;   Returns: their window handles.
;   Notes:   The window title of a running AutoHotkey script starts with its
;            path. Its main window is hidden, hence DetectHiddenWindows.
;
RunningRemappers() {
    previous := DetectHiddenWindows(true)
    found := []
    for hwnd in WinGetList("ahk_class AutoHotkey")
        if InStr(WinGetTitle(hwnd), "\keyboard-like-mac.ahk")
            found.Push(hwnd)
    DetectHiddenWindows(previous)
    return found
}

;
; StopRemapper - close every running remapper
;
;   Notes:   WinClose lets it run its OnExit (release keys, restore the lock
;            policy); it is killed only if it does not close in 5 s.
;
StopRemapper() {
    previous := DetectHiddenWindows(true)
    for hwnd in RunningRemappers() {
        WinClose(hwnd)                      ; lets it release keys and clean up
        if !WinWaitClose(hwnd, , 5)
            ProcessClose(WinGetPID(hwnd))
    }
    DetectHiddenWindows(previous)
}

;
; AddUninstallEntry - the entry in Settings > Apps > Installed apps
;
;   Notes:   "Uninstall" there runs the same restore as the installer's button
;            (installer.ahk --uninstall).
;
AddUninstallEntry() {
    for name, value in Map("DisplayName", APP_TITLE, "Publisher", "AnVa",
            "DisplayIcon", APP_DIR "\icon.ico", "InstallLocation", APP_DIR,
            "UninstallString", '"' APP_DIR '\AutoHotkey64.exe" "' APP_DIR
                '\installer.ahk" --uninstall')
        RegWrite(value, "REG_SZ", UNINSTALL_KEY, name)
    for name in ["NoModify", "NoRepair"]
        RegWrite(1, "REG_DWORD", UNINSTALL_KEY, name)
}

;
; CopyFiles - copy AutoHotkey and the scripts to APP_DIR
;
;   Args:    source - the folder the installer runs from
;   Notes:   Nothing is copied when the installer already runs from APP_DIR
;            (Settings / restore in the tray menu), except AutoHotkey itself
;            when another copy runs it.
;
CopyFiles(source) {
    DirCreate(APP_DIR "\lib")
    exe := APP_DIR "\AutoHotkey64.exe"
    if (A_AhkPath != exe)
        FileCopy(A_AhkPath, exe, true)
    if (source != APP_DIR) {
        for name in ["keyboard-like-mac.ahk", "installer.ahk", "icon.ico"]
            FileCopy(source "\" name, APP_DIR "\" name, true)
        FileCopy(source "\lib\*.ahk", APP_DIR "\lib\", true)
    }
}

;
; TaskFolder - the root folder of the Task Scheduler, through its COM API
;
;   Returns: {service, folder}
;
TaskFolder() {
    service := ComObject("Schedule.Service")
    service.Connect()
    return {service: service, folder: service.GetFolder("\")}
}

;
; RegisterTask - the logon task that starts the remapper
;
;   Args:    flags - 6 = create or update, 1 = only validate
;   Returns: the registered task.
;   Notes:   It starts at logon with the highest privileges, so that the keys
;            are also remapped in windows of programs run as administrator: a
;            hook of a normal process cannot see them. Battery and time limits
;            are turned off, they would stop it on a laptop. The last argument
;            of RegisterTaskDefinition is the logon type, 3 = interactive.
;
RegisterTask(flags := 6) {
    scheduler := TaskFolder()
    user := EnvGet("USERDOMAIN") "\" A_UserName
    task := scheduler.service.NewTask(0)
    task.RegistrationInfo.Description := "Mac keyboard layout (keyboard-like-mac)"
    task.Principal.UserId := user
    task.Principal.LogonType := 3               ; interactive token
    task.Principal.RunLevel := 1                ; highest
    settings := task.Settings
    settings.DisallowStartIfOnBatteries := false
    settings.StopIfGoingOnBatteries := false
    settings.ExecutionTimeLimit := "PT0S"       ; no limit
    settings.Priority := 4                      ; normal (the default is lower)
    settings.RestartCount := 3
    settings.RestartInterval := "PT1M"
    trigger := task.Triggers.Create(9)          ; at logon
    trigger.UserId := user
    action := task.Actions.Create(0)
    action.Path := APP_DIR "\AutoHotkey64.exe"
    action.Arguments := '"' APP_DIR '\keyboard-like-mac.ahk"'
    action.WorkingDirectory := APP_DIR
    return scheduler.folder.RegisterTaskDefinition(APP_NAME, task, flags, , , 3)
}

;
; DeleteTask - remove the logon task; missing is fine
;
DeleteTask() {
    try TaskFolder().folder.DeleteTask(APP_NAME, 0)
}

; --- VS Code -----------------------------------------------------------------
; The terminal inside VS Code gets the same copy / paste keys as other
; terminals, between marker comments.

;
; VSCodeKeybindingFiles - keybindings.json of VS Code and its forks
;
;   Returns: the files of every installed product and profile, also ones
;            that do not exist yet.
;
VSCodeKeybindingFiles() {
    files := []
    for product in ["Code", "Code - Insiders", "VSCodium", "Cursor"] {
        dir := A_AppData "\" product "\User"
        if !DirExist(dir)
            continue
        files.Push(dir "\keybindings.json")
        Loop Files dir "\profiles\*", "D"
            if FileExist(A_LoopFileFullPath "\keybindings.json")
                files.Push(A_LoopFileFullPath "\keybindings.json")
    }
    return files
}

;
; AddVSCodeBlock - add the terminal copy / paste bindings to keybindings.json
;
;   Args:    text - the file contents ("" for a new file)
;   Returns: the new contents; unchanged when the block is already there.
;   Notes:   The block goes first in the array: later entries win in VS Code,
;            so your own bindings for these keys still take priority. The file
;            is JSON with comments, so it is not parsed: the block is inserted
;            as text after the "[" that opens the array. The file's own line
;            ends are kept.
;
AddVSCodeBlock(text) {
    if InStr(text, VSCODE_BEGIN)
        return text
    eol := InStr(text, "`r`n") || text = "" ? "`r`n" : "`n"
    block := "    " VSCODE_BEGIN eol
        . '    { "key": "ctrl+insert",  "command": "workbench.action.terminal.copySelection", "when": "terminalFocus" },' eol
        . '    { "key": "shift+insert", "command": "workbench.action.terminal.paste",         "when": "terminalFocus" },' eol
        . "    " VSCODE_END
    ; Find the "[" that opens the array, outside comments.
    i := 1
    while (i <= StrLen(text)) {
        two := SubStr(text, i, 2)
        if (two = "//") {
            i := InStr(text, "`n", , i)
            if !i
                break
        } else if (two = "/*") {
            i := InStr(text, "*/", , i + 2)
            if !i
                break
            i++
        } else if (SubStr(text, i, 1) = "[") {
            return SubStr(text, 1, i) eol block SubStr(text, i + 1)
        }
        i++
    }
    return (text = "" ? "" : RTrim(text, "`r`n") eol) "[" eol block eol "]" eol
}

;
; RemoveVSCodeBlock - remove that block, with the line end before it
;
RemoveVSCodeBlock(text) {
    return RegExReplace(text, "s)\R[ \t]*\Q" VSCODE_BEGIN "\E.*?\Q" VSCODE_END "\E")
}

;
; EditFile - change a text file through a function
;
;   Args:    transform - takes the old contents, returns the new ones
;   Returns: true if the file changed.
;   Notes:   Written without a BOM, as VS Code writes it.
;
EditFile(path, transform) {
    old := FileExist(path) ? FileRead(path, "UTF-8") : ""
    new := transform(old)
    if (new == old)
        return false
    handle := FileOpen(path, "w", "UTF-8-RAW")
    handle.Write(new)
    handle.Close()
    return true
}

; --- install / restore -------------------------------------------------------
; say: function that shows one line of progress; done: marks step 2, 3 or 4.

;
; Install - install or update, and start the remapper
;
;   Args:    source - the folder with the scripts; config - as ReadConfig
;            returns it
;   Notes:   Safe to run again over an installed copy: each step replaces what
;            is there. Throws when a step fails; the installer shows that.
;
Install(source, config, say, done) {
    say("Stopping a running copy...")
    StopRemapper()
    say("Copying files to " APP_DIR)
    CopyFiles(source)
    WriteConfig(ConfigFile(APP_DIR), config)
    SaveLockPolicy(APP_DIR)
    for path in VSCodeKeybindingFiles()
        if EditFile(path, AddVSCodeBlock)
            say("VS Code terminal: Cmd+C / Cmd+V added to " path)
    done(2)
    say("Adding the task that starts the layout at logon...")
    task := RegisterTask()
    FileCreateShortcut(APP_DIR "\AutoHotkey64.exe", ShortcutFile(), APP_DIR,
        '"' APP_DIR '\installer.ahk"', "Settings and restore",
        APP_DIR "\icon.ico")
    AddUninstallEntry()
    done(3)
    say("Starting...")
    task.Run("")
    deadline := A_TickCount + 10000
    while !RunningRemappers().Length {
        if (A_TickCount > deadline)
            throw Error("The layout did not start. Sign out and in again, or see"
                " Task Scheduler > " APP_NAME ".")
        Sleep(200)
    }
    done(4)
    say("The layout is active.")
}

;
; Restore - stop the remapper and remove everything Install added
;
;   Notes:   The order matters: the remapper is stopped first, so that it
;            gives the lock policy back before the policy is restored here.
;
Restore(say) {
    say("Stopping the layout...")
    StopRemapper()
    ; state.ini holds the original value: nothing may be removed until it is
    ; back, or Win+L would stay off for good.
    if !RestoreLockPolicy(APP_DIR)
        throw Error("Could not turn Win+L back on (" LOCK_POLICY_KEY "\" LOCK_POLICY
            "). Nothing was removed; run Restore defaults again.")
    say("Removing the logon task...")
    DeleteTask()
    for path in VSCodeKeybindingFiles()
        if EditFile(path, RemoveVSCodeBlock)
            say("VS Code: removed the terminal shortcuts from " path)
    if FileExist(ShortcutFile())
        FileDelete(ShortcutFile())
    try RegDeleteKey(UNINSTALL_KEY)
    say("Removing " APP_DIR)
    if (A_ScriptDir = APP_DIR) {
        ; This program runs from that folder: delete it after it has closed.
        OnExit((*) => (Run(A_ComSpec ' /c ping -n 3 127.0.0.1 >nul & rmdir /s /q "'
            APP_DIR '"', A_WinDir, "Hide"), 0))
    } else if DirExist(APP_DIR)
        DirDelete(APP_DIR, true)
    say("Done. The keyboard is as before.")
}
