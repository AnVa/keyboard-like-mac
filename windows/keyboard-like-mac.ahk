; keyboard-like-mac: a PC keyboard behaves like a Mac keyboard.
; The layout is in lib\layout.ahk; this file connects it to Windows.
;
;   keyboard-like-mac.ahk [--config FILE] [--dry-run LOGFILE]
;
; --dry-run handles only synthetic test events and writes what it would send
; to LOGFILE; the real keyboard is not touched.
;
; Emergency exit: press Backspace + Escape + Enter together.

#Requires AutoHotkey v2.0
#SingleInstance Force
#Warn All, StdOut
#Include lib\common.ahk
#Include lib\keys.ahk
#Include lib\layout.ahk
#Include lib\keymap.ahk

; Stay running after the auto-execute section: the hooks do the work.
; No line and key history: they would keep what was typed in memory.
Persistent
ListLines(false)
KeyHistory(0)

;
; WindowContext - what kind of window has the focus
;
;   Notes:   Layout asks it when a binding depends on the window ("?copy",
;            "?paste", "?linestart"). The test runner (tests\run.ahk) passes a
;            fake with the same two methods instead.
;
class WindowContext {
    ;
    ; Terminal - what kind of terminal the active window is
    ;
    ;   Returns: "" for other windows; "insert" for terminals that copy and
    ;            paste with Ctrl+Insert / Shift+Insert; "shift" for those that
    ;            only take Ctrl+Shift+C / Ctrl+Shift+V. In a terminal Ctrl+C
    ;            interrupts the running program, so Cmd+C must not send it.
    ;   Notes:   VS Code and its forks are "insert" because of their built-in
    ;            terminal; their editor takes Ctrl+Insert / Shift+Insert too.
    ;            The answer is kept for the active window: this runs inside the
    ;            keyboard hook, which must be quick. The try: the active window
    ;            may close while we look at it.
    ;
    Terminal() {
        static exes := Map(), lastWindow := 0, lastKind := ""
        if !exes.Count {
            for exe in ["WindowsTerminal.exe", "conhost.exe", "OpenConsole.exe",
                    "cmd.exe", "powershell.exe", "pwsh.exe", "mintty.exe",
                    "wezterm-gui.exe", "ConEmu.exe", "ConEmu64.exe", "putty.exe",
                    "kitty.exe", "kitty_portable.exe",
                    "Code.exe", "Code - Insiders.exe", "VSCodium.exe", "Cursor.exe"]
                exes[StrLower(exe)] := "insert"
            for exe in ["alacritty.exe", "Tabby.exe", "Hyper.exe"]
                exes[StrLower(exe)] := "shift"
        }
        try {
            window := WinExist("A")
            if (window = lastWindow)
                return lastKind
            kind := ""
            winClass := WinGetClass(window)
            if (winClass = "ConsoleWindowClass" || winClass = "CASCADIA_HOSTING_WINDOW_CLASS")
                kind := "insert"
            else
                kind := exes.Get(StrLower(WinGetProcessName(window)), "")
            lastWindow := window, lastKind := kind
            return kind
        }
        return ""
    }

    ;
    ; IsFileList - whether Explorer or the desktop has the focus
    ;
    ;   Returns: true unless a text field there has the focus.
    ;   Notes:   Cmd+Backspace then deletes the selected file instead of deleting
    ;            to the start of the line.
    ;            Text fields: renaming a file is an "Edit" control; the search
    ;            box and the address bar of the Windows 11 Explorer are
    ;            "InputSiteWindowClass". The file list itself is "DirectUIHWND"
    ;            in Explorer and "SysListView32" on the desktop.
    ;
    IsFileList() {
        try {
            winClass := WinGetClass("A")
            if !(winClass = "CabinetWClass" || winClass = "Progman" || winClass = "WorkerW")
                return false
            focus := ControlGetFocus("A")
            if !focus
                return true
            focusClass := WinGetClass(focus)
            return !(InStr(focusClass, "Edit") || focusClass = "InputSiteWindowClass")
        }
        return false
    }
}

;
; App - the running program: hooks, tray icon and the lock policy
;
;   Notes:   All state is static: there is only one App. The hook callbacks
;            (OnKey, OnMouse) run on the script's only thread, so they must be
;            quick and must never throw: an exception in a low-level hook would
;            leave the keyboard dead until Windows drops the hook.
;
class App {
    ;
    ; Start - read the config, build the layout and install the hooks
    ;
    ;   Args:    args - the command line: [--config FILE] [--dry-run LOGFILE]
    ;   Notes:   The lock policy and the session watch are left out of a dry run,
    ;            which must not change anything on the machine.
    ;
    static Start(args) {
        this.dryLog := ""
        iniFile := ConfigFile(A_ScriptDir)
        i := 1
        while (i <= args.Length) {
            if (args[i] = "--config")
                iniFile := args[++i]
            else if (args[i] = "--dry-run")
                this.dryLog := args[++i]
            i++
        }
        config := ReadConfig(iniFile)
        this.config := config
        roles := LayoutRoles(config.mac ? config.macKeys : config.keys,
            config.keepAltGr, config.keepRightCtrl, config.mac)
        ; Chords of extra keys (found by the Fn keys step) pass through unchanged.
        keep := Map()
        for id, chord in config.fnKeys
            keep[chord] := true
        this.layout := Layout(roles, WindowContext(), config.tapMs,
            config.mac ? "fn" : "control", keep)
        ; The fake Left Ctrl that AltGr layouts send with Right Alt.
        this.dropFakeCtrl := roles.Has("rightalt")
        this.raw := Map()
        this.down := Map()
        this.names := Map()         ; names of the pressed keys, by position
        this.lockChord := false     ; Win+L was pressed, see ReleaseWin
        this.paused := false
        this.failed := false        ; an error happened: let every key through
        this.mouseHook := 0
        this.hookTick := A_TickCount    ; when the keyboard hook last ran
        this.checkingHook := false      ; see OnRawInput

        ProcessSetPriority("High")
        this.keyCallback := CallbackCreate(ObjBindMethod(this, "OnKey"), "F", 3)
        this.mouseCallback := CallbackCreate(ObjBindMethod(this, "OnMouse"), "F", 3)
        this.keyHook := InstallHook(13, this.keyCallback)       ; WH_KEYBOARD_LL
        if !this.keyHook {
            MsgBox("Could not install the keyboard hook.", APP_TITLE, "Iconx")
            ExitApp(1)
        }
        OnExit((*) => this.Stop())
        if (this.dryLog = "") {
            this.TakeOverLock()
            this.WatchSession()
            this.WatchHook()
        }
        this.Tray()
    }

    ;
    ; OnKey - the low-level keyboard hook (WH_KEYBOARD_LL)
    ;
    ;   Args:    the hook arguments; lParam points to a KBDLLHOOKSTRUCT
    ;   Returns: 1 to swallow the event, otherwise what the next hook returns.
    ;   Notes:   Called for every key event of every program, before Windows acts
    ;            on it. Critical keeps timers from interrupting it half-way.
    ;            Never keep the keyboard hostage to a bug: after an error the key
    ;            goes through unchanged, and so does every key after it, until
    ;            Fail (from a timer, outside the hook) has released the keys and
    ;            told the user.
    ;
    static OnKey(nCode, wParam, lParam) {
        Critical("On")
        this.hookTick := A_TickCount
        if (nCode < 0 || this.failed)
            return NextHook(nCode, wParam, lParam)
        try
            return this.HandleKey(nCode, wParam, lParam)
        catch as err {
            this.failed := true
            SetTimer(() => this.Fail(err), -1)
            return NextHook(nCode, wParam, lParam)
        }
    }

    ;
    ; HandleKey - the work of OnKey, for one key event
    ;
    ;   Notes:   Events we sent ourselves (OWN_MARK) and those other programs
    ;            injected are let through untouched; a dry run only takes the
    ;            synthetic events of the tests (TEST_MARK).
    ;
    static HandleKey(nCode, wParam, lParam) {
        e := ReadKeyEvent(lParam)
        ; Our own and injected events must not be remapped again.
        if (this.dryLog != "") {
            if (e.mark != TEST_MARK)
                return NextHook(nCode, wParam, lParam)
        } else if (e.injected || e.mark = OWN_MARK)
            return NextHook(nCode, wParam, lParam)
        ; Fake events: AltGr's Left Ctrl and the Shift around navigation keys. Windows
        ; marks both by adding 0x200 to the scan code. The fake Left Ctrl (0x21D) is
        ; dropped only when Right Alt has a role of its own here (dropFakeCtrl).
        if (e.sc = 0x21D)
            return this.dropFakeCtrl && !this.paused ? 1 : NextHook(nCode, wParam, lParam)
        if (this.paused || !e.sc || e.sc > 0xFF)
            return NextHook(nCode, wParam, lParam)

        ; A release keeps the name of its press, also if the input language
        ; changed in between.
        position := e.sc (e.ext ? "e" : "")
        if (!e.down && this.names.Has(position))
            name := this.names.Delete(position)
        else
            name := KeyName(e.sc, e.ext, e.vk)
        if e.down
            this.names[position] := name
        this.raw[name] := {vk: e.vk, sc: e.sc, ext: e.ext}
        if e.down
            this.down[name] := true
        else if this.down.Has(name)
            this.down.Delete(name)
        ; Emergency exit. ExitApp runs from a timer: the hook must return first.
        if (this.down.Has("backspace") && this.down.Has("esc") && this.down.Has("enter")) {
            SetTimer(() => ExitApp(), -1)
            return NextHook(nCode, wParam, lParam)
        }

        out := this.layout.Key(name, e.down, e.time)
        this.WatchMouse(this.layout.tap != "")
        ; Windows may still think Win is down after Win+L, although the hook
        ; kept the key from it: say it is up once the real key is released.
        ; Only then: an extra Win release closes overlays (NVIDIA Alt+Z).
        if (e.down && name = "l" && (this.down.Has("leftmeta") || this.down.Has("rightmeta")))
            this.lockChord := true
        if (!e.down && (name = "leftmeta" || name = "rightmeta") && this.lockChord) {
            this.lockChord := false
            if (this.layout.roles.Has(name) && this.dryLog = "")
                SetTimer(ObjBindMethod(this, "ReleaseWin"), -30)
        }

        ; Unchanged: let the real event through.
        if (out.Length = 1 && out[1].HasOwnProp("k") && out[1].k = name
                && out[1].d = e.down && this.dryLog = "")
            return NextHook(nCode, wParam, lParam)
        this.Perform(out)
        return 1
    }

    ;
    ; Perform - carry out what the layout returned
    ;
    ;   Args:    out - [{k, d}, ...] key events and {action} entries, in order
    ;   Notes:   Key events go out in one SendInput call, so that no physical
    ;            event can come in between. Actions (minimize, lock, ...) run
    ;            from a timer, outside the hook. In a dry run everything is only
    ;            written to the log.
    ;
    static Perform(out) {
        keys := []
        for o in out {
            if o.HasOwnProp("k")
                keys.Push(o)
            if (this.dryLog != "")
                FileAppend((o.HasOwnProp("k") ? o.k (o.d ? " down" : " up")
                    : "action:" o.action) "`n", this.dryLog, "UTF-8-RAW")
            else if o.HasOwnProp("action")
                SetTimer(ObjBindMethod(this, "Action", o.action), -1)
        }
        if (this.dryLog = "")
            SendKeys(keys, this.raw)
    }

    ;
    ; ReleaseWin - tell Windows that Win is up after Win+L
    ;
    ;   Notes:   The hook kept Win+L from Windows, but Windows may still count the
    ;            Win key as down and add it to the next key. No mask key is sent:
    ;            the Win that got stuck was used with L, so no Start menu opens,
    ;            and the mask would close an overlay that was just opened with Win.
    ;
    static ReleaseWin() {
        Critical("On")
        if !this.layout.virt.Has("leftmeta")
            SendKeys([{k: "leftmeta", d: 0}])
    }

    ;
    ; Action - run an action of the layout ({action: name})
    ;
    ;   Args:    name - minimize, lock, samewindow or samewindow-back
    ;   Notes:   The try: the active window may be gone or refuse the request
    ;            (an elevated window when we are not elevated).
    ;
    static Action(name) {
        try {
            switch name {
                case "minimize": WinMinimize("A")
                case "lock": this.Lock()
                case "samewindow": this.NextWindow(false)
                case "samewindow-back": this.NextWindow(true)
            }
        }
    }

    ;
    ; NextWindow - Cmd+` : the next window of the same application
    ;
    ;   Args:    back - true for Cmd+Shift+` (the previous window)
    ;   Notes:   Only visible windows with a title count (WS_VISIBLE = 0x10000000).
    ;            WinGetList returns them from the top of the z-order: going
    ;            forward activates the bottom one, going back sends the active
    ;            one to the bottom.
    ;
    static NextWindow(back) {
        active := WinExist("A")
        if !active
            return
        windows := []
        for hwnd in WinGetList("ahk_pid " WinGetPID(active))
            if (WinGetTitle(hwnd) != "" && (WinGetStyle(hwnd) & 0x10000000))
                windows.Push(hwnd)
        if (windows.Length < 2)
            return
        if back {
            WinMoveBottom(windows[1])
            WinActivate(windows[2])
        } else
            WinActivate(windows[windows.Length])
    }

    ;
    ; TakeOverLock - turn off Win+L, so that Option+L can be Alt+L
    ;
    ;   Sets:    ownsLock - true if the policy could be written
    ;   Notes:   Windows handles Win+L before any hook sees it; only the policy
    ;            DisableLockWorkstation stops it. SaveLockPolicy keeps the value
    ;            the user had, once, so that a crash cannot lose it; it is put
    ;            back by RestoreLockPolicy (pause, exit, uninstall).
    ;
    static TakeOverLock() {
        this.ownsLock := TakeLockPolicy(A_ScriptDir)
    }

    ;
    ; Lock - lock the computer (Cmd+Ctrl+Q, Cmd+Option+L)
    ;
    ;   Notes:   LockWorkStation is refused while the policy is set, so it is
    ;            cleared for a moment and set again 1.5 s later, unless the user
    ;            paused the program in the meantime. Everything is released
    ;            first: the keys up on the lock screen are never seen here.
    ;
    static Lock() {
        this.Perform(this.layout.Reset())
        this.down := Map()
        if this.ownsLock
            try RegWrite(0, "REG_DWORD", LOCK_POLICY_KEY, LOCK_POLICY)
        DllCall("LockWorkStation")
        if this.ownsLock
            SetTimer(() => this.paused || this.TakeOverLock(), -1500)
    }

    ;
    ; WatchSession - recover when the lock screen or a UAC prompt took the keys
    ;
    ;   Notes:   Keys released on the lock screen or a UAC prompt are never seen
    ;            here. Two signals: session changes (lock, unlock) and switches
    ;            of the input desktop (EVENT_SYSTEM_DESKTOPSWITCH = 0x20, the UAC
    ;            prompt runs on the secure desktop).
    ;
    static WatchSession() {
        DllCall("Wtsapi32\WTSRegisterSessionNotification", "ptr", A_ScriptHwnd, "uint", 0)
        OnMessage(0x02B1, (*) => this.Recover())            ; WM_WTSSESSION_CHANGE
        this.desktopCallback := CallbackCreate((*) => SetTimer(() => this.Recover(), -1), "F", 7)
        DllCall("SetWinEventHook", "uint", 0x20, "uint", 0x20, "ptr", 0,   ; desktop switch
            "ptr", this.desktopCallback, "uint", 0, "uint", 0, "uint", 0, "ptr")
    }

    ;
    ; Recover - forget all keys and release every modifier
    ;
    ;   Notes:   Called after a session change or desktop switch.
    ;
    static Recover() {
        Critical("On")
        this.Perform(this.layout.Reset())
        this.down := Map()
        ; A release sent while another desktop was active is lost. The right-hand
        ; keys and Shift too: a kept AltGr or right Ctrl, and Shift, are passed
        ; on unchanged, so Windows may still count them as down.
        releases := [{k: "mask", d: 1}, {k: "mask", d: 0}]
        for key in ["leftcontrol", "leftalt", "leftmeta", "leftshift",
                "rightcontrol", "rightalt", "rightmeta", "rightshift"]
            releases.Push({k: key, d: 0})
        SendKeys(releases)
    }

    ;
    ; WatchHook - notice when Windows removed the keyboard hook, and after sleep
    ;
    ;   Notes:   Windows removes a low-level hook without telling, if it was too
    ;            slow too often (LowLevelHooksTimeout). The tray icon would stay
    ;            and the layout would be dead. Raw keyboard input (WM_INPUT) still
    ;            arrives then: see OnRawInput. Raw input is only listened to; it
    ;            is not changed, and sends nothing.
    ;            Waking from sleep, keys held before may count as down: resume
    ;            recovers as after the lock screen. Only PBT_APMRESUMESUSPEND,
    ;            which comes when a person woke the computer: sending keys on an
    ;            automatic wake would keep it from going back to sleep.
    ;
    static WatchHook() {
        device := Buffer(8 + A_PtrSize, 0)          ; RAWINPUTDEVICE
        NumPut("ushort", 1, "ushort", 6,            ; generic desktop, keyboard
            "uint", 0x100, "ptr", A_ScriptHwnd, device)   ; RIDEV_INPUTSINK
        if DllCall("RegisterRawInputDevices", "ptr", device, "uint", 1, "uint", device.Size)
            OnMessage(0x00FF, ObjBindMethod(this, "OnRawInput"))     ; WM_INPUT
        OnMessage(0x0218, ObjBindMethod(this, "OnPower"))           ; WM_POWERBROADCAST
    }

    ;
    ; OnRawInput - a key event reached Windows: did our hook see it?
    ;
    ;   Notes:   The hook runs for every key event, ours included, and sets
    ;            hookTick. Which of the two comes first is not certain, so a key
    ;            after a quiet second is checked a moment later: if the hook has
    ;            still not run, Windows removed it, and it is installed again.
    ;            Returns nothing, so the message gets its default handling.
    ;
    static OnRawInput(wParam, lParam, *) {
        if (this.checkingHook || A_TickCount - this.hookTick < 1000)
            return
        this.checkingHook := true
        before := this.hookTick
        SetTimer(() => (this.checkingHook := false,
            this.hookTick = before && this.ReinstallHook()), -300)
    }

    ;
    ; OnPower - after waking from sleep, install the hook again and recover
    ;
    static OnPower(wParam, lParam, *) {
        if (wParam = 7)                                     ; PBT_APMRESUMESUSPEND
            SetTimer(() => this.ReinstallHook(), -1)
    }

    ;
    ; ReinstallHook - install the keyboard hook anew and forget all keys
    ;
    ;   Notes:   Removing a hook Windows removed already is harmless. Keys that
    ;            were pressed while there was no hook are released by Recover;
    ;            the release of one still held later passes through unchanged.
    ;
    static ReinstallHook() {
        Critical("On")
        Unhook(this.keyHook)
        this.keyHook := InstallHook(13, this.keyCallback)   ; WH_KEYBOARD_LL
        this.hookTick := A_TickCount
        this.names := Map()
        this.Recover()
    }

    ;
    ; WatchMouse - turn the mouse hook on or off
    ;
    ;   Args:    on - true while a tap is pending (layout.tap)
    ;   Notes:   The mouse hook is only needed while a tap is possible: a click or
    ;            the wheel then means the modifier is held, not tapped (Ctrl+click
    ;            must not switch the input language). A hook costs every mouse
    ;            event, so it is removed as soon as it is not needed.
    ;
    static WatchMouse(on) {
        if (on && !this.mouseHook)
            this.mouseHook := InstallHook(14, this.mouseCallback)    ; WH_MOUSE_LL
        else if (!on && this.mouseHook) {
            Unhook(this.mouseHook)
            this.mouseHook := 0
        }
    }

    ;
    ; OnMouse - the low-level mouse hook (WH_MOUSE_LL): cancels a pending tap
    ;
    ;   Notes:   Moving the mouse does not count, only buttons and the wheel.
    ;
    static OnMouse(nCode, wParam, lParam) {
        try {
            if (nCode >= 0 && wParam != 0x200)              ; not WM_MOUSEMOVE
                this.layout.Mouse()
        }
        return NextHook(nCode, wParam, lParam)
    }

    ;
    ; Tray - the tray icon and its menu
    ;
    ;   Notes:   The menu offers the installer only when it was installed next to
    ;            this script (it is not in a dry run from the repository).
    ;
    static Tray() {
        A_IconTip := APP_TITLE
        UseAppIcon()
        tray := A_TrayMenu
        tray.Delete()
        tray.Add("Pause", (name, *) => this.TogglePause(name))
        if FileExist(A_ScriptDir "\installer.ahk")
            tray.Add("Settings / restore...", (*) => Run('"' A_AhkPath '" "'
                A_ScriptDir '\installer.ahk"'))
        tray.Add("Exit", (*) => ExitApp())
        ; A left click shows the keys; the right one opens the menu.
        OnMessage(0x404, ObjBindMethod(this, "TrayClick"))      ; AHK_NOTIFYICON

        ; At logon the script can start before the taskbar is ready, and the
        ; icon is lost. Let the "taskbar created" message reach this elevated
        ; process, and add the icon again a little later.
        created := DllCall("RegisterWindowMessage", "str", "TaskbarCreated", "uint")
        DllCall("ChangeWindowMessageFilterEx", "ptr", A_ScriptHwnd, "uint", created,
            "uint", 1, "ptr", 0)
        ; Two separate functions, so that the two timers do not replace each other.
        SetTimer(() => this.ShowIcon(), -10000)
        SetTimer(() => this.ShowIcon(), -60000)
    }

    ;
    ; TrayClick - show the key map on a left click of the tray icon
    ;
    ;   Returns: 0 to stop the default handling; nothing (the menu) otherwise.
    ;
    static TrayClick(wParam, lParam, *) {
        if (lParam = 0x202) {                               ; WM_LBUTTONUP
            SetTimer(() => ShowKeyMap(this.config), -1)
            return 0
        }
    }

    ;
    ; ShowIcon - add the tray icon again
    ;
    ;   Notes:   Hiding and showing it makes AutoHotkey add it to the taskbar anew.
    ;
    static ShowIcon() {
        A_IconHidden := true
        A_IconHidden := false
    }

    ;
    ; TogglePause - pause or resume the remapping (tray menu)
    ;
    ;   Args:    name - the menu item, to check or uncheck it
    ;   Notes:   Paused, every key goes through unchanged and Win+L locks again;
    ;            the hook stays installed so that resuming is instant.
    ;
    static TogglePause(name) {
        Critical("On")
        this.paused := !this.paused
        if this.paused {
            this.Perform(this.layout.Reset())
            this.down := Map()
            A_TrayMenu.Check(name)
            ; Paused, Win+L must lock the computer again.
            if (this.dryLog = "" && this.ownsLock)
                RestoreLockPolicy(A_ScriptDir)
        } else {
            A_TrayMenu.Uncheck(name)
            if (this.dryLog = "")
                this.TakeOverLock()
        }
    }

    ;
    ; Fail - stop after an error in the layout
    ;
    ;   Notes:   Keys are released first, so that no modifier stays down.
    ;
    static Fail(err) {
        static shown := false
        if shown
            return
        shown := true
        try this.Perform(this.layout.Reset())
        MsgBox("keyboard-like-mac stopped because of an error:`n`n" err.Message
            "`n" err.File ":" err.Line, APP_TITLE, "Iconx")
        ExitApp(1)
    }

    ;
    ; Stop - clean up on exit (OnExit)
    ;
    ;   Notes:   Removes the hooks, releases the keys and gives the lock policy
    ;            back. Not reached when the process is killed: the next start
    ;            or the uninstaller restores the policy then.
    ;
    static Stop() {
        Unhook(this.keyHook)
        this.WatchMouse(false)
        if (this.dryLog = "") {
            this.Perform(this.layout.Reset())
            if this.ownsLock
                RestoreLockPolicy(A_ScriptDir)
        }
    }
}

App.Start(A_Args)
