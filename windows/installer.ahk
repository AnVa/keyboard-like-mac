; The graphical installer. Its pages, texts and order follow the Linux one
; (linux/tools/installer-gui.py and key-test-gui.py):
;   welcome -> key test -> summary -> Fn keys -> review -> apply -> done, and
;   restore.
;
;   installer.ahk                  the installer (asks for administrator rights)
;   installer.ahk --uninstall      restore, as started from Windows' list of apps
;   installer.ahk --demo [PAGE [mac]]    look at the pages; changes nothing
;       PAGE: welcome intro keytest summary fnkeys review apply done restore

#Requires AutoHotkey v2.0
#SingleInstance Force
#Warn All, StdOut
#Include lib\common.ahk
#Include lib\keys.ahk
#Include lib\layout.ahk
#Include lib\keytest.ahk
#Include lib\setup.ahk

;
; Installer - the installer window, one static class
;
;   Notes:   All pages are built once, at the start, on one Gui; Show() makes
;            the controls of one page visible and hides the others. Controls
;            are placed by absolute coordinates in a fixed 820 x 640 window.
;            Key caps are pairs of Text controls (see Cap), as AutoHotkey has
;            no rounded or custom-drawn controls.
;
class Installer {
    static W := 820, H := 640

    ; The bottom row of a PC keyboard: id, side, name, Mac name, width.
    static PcKeyboard := [["ctrl", "left", "Ctrl", "Control", 76],
        ["win", "left", "Win", "Option", 76], ["alt", "left", "Alt", "Command", 90],
        ["", "", "Space", "Space", 130], ["ralt", "right", "Alt", "Command", 90],
        ["rctrl", "right", "Ctrl", "Option", 76]]

    ; The same for a keyboard with Mac key order.
    static MacKeyboard := [["fn", "", "fn", "fn", 60],
        ["ctrl", "left", "control", "Control", 76], ["opt", "left", "option", "Option", 76],
        ["cmd", "left", "command", "Command", 90], ["", "", "Space", "Space", 130],
        ["rcmd", "right", "command", "Command", 90], ["ropt", "right", "option", "Option", 76]]

    ; style -> [background, small text, name]
    static Styles := Map("key", ["E9E9EA", "8C8C91", "2E2E33"],
        "green", ["C6EBDA", "5E7A6D", "2E2E33"],
        "current", ["3584E4", "CFE0F7", "FFFFFF"],
        "held", ["CEDDF2", "5A6B85", "2E2E33"],
        "ghost", ["F1F1F2", "C4C4C8", "A8A8AC"],
        "ghostgreen", ["E4F4EC", "B9CFC4", "97ABA1"])

    ;
    ; Start - read the saved config, build the window and show the first page
    ;
    ;   Args:    args - the command line, see the top of this file
    ;   Notes:   Without administrator rights it starts itself again elevated and
    ;            exits (Elevate). In a demo, the pages are filled with made-up
    ;            key presses so that they can be looked at without a keyboard.
    ;
    static Start(args) {
        this.demo := args.Length >= 1 && args[1] = "--demo"
        uninstall := args.Length >= 1 && args[1] = "--uninstall"
        if (!this.demo && !A_IsAdmin)
            this.Elevate(uninstall ? " --uninstall" : "")
        this.config := ReadConfig(ConfigFile(APP_DIR))
        ; No choice saved yet: keep AltGr if a keyboard layout needs it.
        this.altgrFound := HasAltGr()
        if (IniRead(ConfigFile(APP_DIR), "layout", "keepAltGr", "") = "")
            this.config.keepAltGr := this.altgrFound
        this.test := KeyTest()
        this.fnTest := FnTest(this.config.fnKeys)
        this.hook := 0
        this.page := ""
        this.lastResult := ""
        this.pages := Map()
        this.primary := Map()
        this.mac := this.config.mac || (this.demo && args.Length >= 3 && args[3] = "mac")
        this.kind := ""                              ; of the controls being added
        this.only := Map("pc", [], "mac", [])       ; shown for one keyboard type
        this.testKeys := Map()
        this.tapLabel := Map()
        this.lower := Map()
        UseAppIcon()                                ; before the window is made
        this.Build()
        page := this.demo && args.Length >= 2 ? args[2] : "welcome"
        this.gui.Show("w" this.W " h" this.H)
        ; Demo only: fake presses to fill the page that was asked for.
        if (page = "keytest") {
            if this.mac {
                this.test := KeyTest(true, true)
                this.test.Skip()
            }
            this.test.Key("leftcontrol", true), this.test.Key("leftcontrol", false)
            this.lastResult := Chr(0x2713) " Windows sees it as leftcontrol"
        } else if (page = "summary") {
            for name in ["leftcontrol", "leftmeta", "leftalt", "rightalt", "rightcontrol"] {
                this.test.Key(name, true), this.test.Key(name, false)
                letter := this.test.Step.letter
                for key in [name, letter]
                    this.test.Key(key, true)
                for key in [letter, name]
                    this.test.Key(key, false)
            }
            this.test.Skip()
        } else if (page = "fnkeys") {
            this.fnTest.Skip()
            for names in [["f2"], ["f2"], ["leftmeta", "leftshift", "s"]] {
                for key in names
                    this.fnTest.Key(key, true)
                for key in names
                    this.fnTest.Key(key, false)
            }
        }
        if (page = "apply")
            this.Apply()
        else if (page = "restore")
            this.RunRestore()
        else
            this.Show(page)
        if uninstall {
            this.ConfirmRestore()
            if (this.page != "progress")        ; cancelled
                ExitApp()
        }
    }

    ;
    ; Elevate - run this script again with administrator rights, then exit
    ;
    ;   Notes:   *RunAs shows the UAC prompt. This copy exits either way: the
    ;            elevated one takes over, or there is nothing to do.
    ;
    static Elevate(arguments := "") {
        try
            Run('*RunAs "' A_AhkPath '" /restart "' A_ScriptFullPath '"' arguments)
        catch
            MsgBox("Administrator rights are needed to install the layout.",
                APP_TITLE, "Icon!")
        ExitApp()
    }

    ; --- controls ------------------------------------------------------------

    ;
    ; Build - make every page; they start hidden
    ;
    ;   Notes:   The keyboard hook of the key test is removed on exit (OnExit): a
    ;            hook left behind would swallow keys until the process ends.
    ;
    static Build() {
        this.gui := Gui("-MaximizeBox", "Mac keyboard")
        this.gui.OnEvent("Close", (*) => ExitApp())
        this.gui.BackColor := "FAFAFA"
        OnExit((*) => (this.StopTest(), 0))
        this.BuildWelcome()
        this.BuildIntro()
        this.BuildKeyTest()
        this.BuildSummary()
        this.BuildFnKeys()
        this.BuildReview()
        this.BuildProgress()
        this.BuildDone()
    }

    ;
    ; Add - add a control to a page
    ;
    ;   Args:    page - the page it belongs to; type, options, content - as for
    ;            Gui.Add; size, weight, color - its font
    ;   Returns: the control.
    ;   Notes:   While this.kind is "pc" or "mac", the control is shown only for
    ;            that keyboard type (see Show).
    ;
    static Add(page, type, options, content?, size := 11, weight := 400, color := "2E2E33") {
        this.gui.SetFont("s" size " w" weight " c" color, "Segoe UI")
        control := this.gui.Add(type, options, content?)
        if !this.pages.Has(page)
            this.pages[page] := []
        this.pages[page].Push(control)
        if (this.kind != "")
            this.only[this.kind].Push(control)
        return control
    }

    ;
    ; Title - the big bold line at the top of a page
    ;
    static Title(page, text, y := 22, size := 21) {
        return this.Add(page, "Text", "x24 y" y " w772", text, size, 700)
    }

    ;
    ; Button - a button in the bottom row
    ;
    ;   Args:    right - distance of its right edge from the window's right edge,
    ;            so buttons are laid out right to left; primary - focused when the
    ;            page is shown, so that Enter presses it
    ;
    static Button(page, right, text, action, primary := false, w := 130) {
        button := this.Add(page, "Button", "x" (this.W - right - w) " y588 w" w " h34", text)
        button.OnEvent("Click", (*) => action())
        if primary
            this.primary[page] := button     ; focused, so Enter presses it
        return button
    }

    ;
    ; Cap - a key cap: a small line above the name, on one background
    ;
    ;   Returns: {top, name}, the two Text controls.
    ;   Notes:   0x200 (SS_CENTERIMAGE) centres the small line vertically.
    ;
    static Cap(page, x, y, w, small, name, style := "key", size := 11) {
        colors := this.Styles[style]
        cap := {}
        cap.top := this.Add(page, "Text", "x" x " y" y " w" w " h22 Center 0x200 Background"
            colors[1], small, 9, 400, colors[2])
        cap.name := this.Add(page, "Text", "x" x " y" (y + 22) " w" w " h" (size * 2 + 10)
            " Center Background" colors[1], name, size, 700, colors[3])
        return cap
    }

    ;
    ; SetCap - change the texts and colours of a cap
    ;
    ;   Notes:   Redraw is needed: a Text control does not repaint its background
    ;            by itself when the colour changes.
    ;
    static SetCap(cap, small, name, style) {
        colors := this.Styles[style]
        for part in [[cap.top, small, colors[2]], [cap.name, name, colors[3]]] {
            part[1].Opt("Background" colors[1] " c" part[3])
            part[1].Text := part[2]
            part[1].Redraw()
        }
    }

    ; Layout: the bottom row of the chosen keyboard type.
    static Layout() => this.mac ? this.MacKeyboard : this.PcKeyboard

    ;
    ; LeftOfSpace - the keys of a row up to the space bar
    ;
    static LeftOfSpace(keyboard) {
        part := []
        for k in keyboard {
            part.Push(k)
            if (k[1] = "")
                return part
        }
        return part
    }

    ;
    ; Row - draw a keyboard row
    ;
    ;   Args:    x - left edge, "" to centre it; scale - key widths are multiplied
    ;   Returns: Map(id -> {cap, x, w}); the space bar has the id "".
    ;
    static Row(page, y, keyboard, x := "", scale := 1) {
        if (x = "") {
            x := this.W + 8
            for k in keyboard
                x -= Round(k[5] * scale) + 8
            x //= 2
        }
        keys := Map()
        for k in keyboard {
            w := Round(k[5] * scale)
            keys[k[1]] := {cap: this.Cap(page, x, y, w, k[2], k[3], k[1] = "" ? "ghost" : "key"),
                x: x, w: w}
            x += w + 8
        }
        return keys
    }

    ;
    ; Diagram - a keyboard row, an arrow under each key and the Mac key below
    ;
    ;   Returns: Map(id -> lower cap), so that FillDiagram can change them.
    ;   Notes:   Also adds the "tap: language" label under the first key.
    ;
    static Diagram(page, y, keyboard) {
        top := this.Row(page, y, keyboard)
        lower := Map()
        for k in keyboard {
            x := top[k[1]].x, w := top[k[1]].w
            this.Add(page, "Text", "x" x " y" (y + 64) " w" w " h22 Center", Chr(0x2193),
                13, 400, "8C8C91")
            lower[k[1]] := this.Cap(page, x, y + 92, w, "Mac", k[4],
                k[1] = "" ? "ghostgreen" : "green")
        }
        first := top[keyboard[1][1]]
        this.tapLabel[page this.kind] := this.Add(page, "Text", "x" (first.x - 4) " y" (y + 148)
            " w" (first.w + 8) " h34 Center", "tap:`nlanguage", 9, 400, "6E6E73")
        return lower
    }

    ; --- pages ---------------------------------------------------------------

    ;
    ; BuildWelcome - the first page: what the program does
    ;
    static BuildWelcome() {
        this.Title("welcome", "Make your keyboard work like a Mac")
        this.Add("welcome", "Text", "x24 y70 w772",
            "The keys next to the space bar get their Mac roles, and the usual Mac shortcuts"
            " start to work: Cmd+C, Cmd+Tab, Cmd+Space and more.")
        this.Diagram("welcome", 122, this.PcKeyboard)
        this.Add("welcome", "Text", "x24 y320 w772", "What happens next", 11, 700)
        this.Add("welcome", "Text", "x24 y342 w772",
            "1.  A one-minute test of your keys`n2.  Apply the Mac layout and start it at every logon")
        installed := IsInstalled()
        this.Add("welcome", "Text", "x24 y520 w772 h48",
            installed ? "Already installed. Restore defaults undoes everything."
                : "Administrator rights are asked once, in a Windows dialog. The current state"
                    " is saved first, so everything can be restored later.", 11, 400,
            installed ? "2E2E33" : "8C8C91")
        this.Button("welcome", 24, installed ? "Install again" : "Install",
            () => this.Show("intro"), true)
        this.Button("welcome", 166, "Cancel", () => ExitApp())
        if (installed || this.demo)
            this.Button("welcome", 308, "Restore defaults", () => this.ConfirmRestore(), false, 150)
    }

    ;
    ; BuildIntro - the keyboard type, before the key test
    ;
    static BuildIntro() {
        this.Title("intro", "Let's check your keyboard")
        this.Add("intro", "Text", "x24 y70 w772",
            "You will be asked to press a few keys one by one, so the installer knows exactly"
            " what your keyboard sends. It takes about a minute.")
        this.Add("intro", "Text", "x24 y134 w772", "Which keys are left of the space bar?", 11, 700)
        ; The two radio buttons are added one after the other: they are a group.
        pc := this.Add("intro", "Radio", "x24 y178 w150 h24 Group", "PC keyboard")
        mac := this.Add("intro", "Radio", "x24 y248 w150 h24", "Mac keyboard")
        this.macChoice := mac
        (this.mac ? mac : pc).Value := 1
        pc.OnEvent("Click", (*) => this.mac := false)
        mac.OnEvent("Click", (*) => this.mac := true)
        ; As on Linux, only the keys up to the space bar; the check box below is
        ; about the right ones.
        this.Row("intro", 164, this.LeftOfSpace(this.PcKeyboard), 190, 0.8)
        this.Row("intro", 234, this.LeftOfSpace(this.MacKeyboard), 190, 0.85)
        this.rightKeys := this.Add("intro", "CheckBox", "x24 y312 w772 Checked",
            "Also test the keys right of the space bar")
        this.Add("intro", "Text", "x24 y346 w772 h48",
            "The choice applies to every keyboard connected to this computer.", 11, 400, "8C8C91")
        this.Button("intro", 24, "Start", () => this.StartOver(), true)
        this.Button("intro", 166, "Cancel", () => ExitApp())
        if (IsInstalled() || this.demo)
            this.Button("intro", 308, "Use previous results", () => this.UsePrevious(), false, 170)
    }

    ;
    ; BuildKeyTest - the key test page
    ;
    ;   Notes:   Two sets of caps, PC and Mac (this.kind); Show hides the other
    ;            one. The big caps show what to press now.
    ;
    static BuildKeyTest() {
        this.counter := this.Add("keytest", "Text", "x24 y14 w772", " ", 11, 400, "8C8C91")
        this.pillSingle := this.Add("keytest", "Text", "x24 y40 w140 h26 Center 0x200",
            "1 " Chr(0xB7) " Press alone")
        this.pillCombo := this.Add("keytest", "Text", "x172 y40 w250 h26 Center 0x200",
            "2 " Chr(0xB7) " Hold + press another key")
        this.stepTitle := this.Title("keytest", " ", 72, 24)
        ; What to press, drawn as big keys, right above the keyboard row: one key
        ; alone, or "key + letter".
        this.bigAlone := this.Cap("keytest", 320, 138, 180, "", " ", "held", 24)
        this.bigHeld := this.Cap("keytest", 223, 138, 180, "", " ", "held", 24)
        this.plus := this.Add("keytest", "Text", "x412 y152 w50 h50 Center", "+",
            24, 700, "8C8C91")
        this.bigLetter := this.Cap("keytest", 462, 138, 134, "", " ", "key", 24)
        this.caption := this.Add("keytest", "Text", "x24 y252 w772 h26 Center", " ", 12)
        this.Add("keytest", "Text", "x24 y306 w772 Center", "Where it is on your keyboard:",
            11, 400, "8C8C91")
        for kind, keyboard in Map("pc", this.PcKeyboard, "mac", this.MacKeyboard) {
            this.kind := kind
            this.testKeys[kind] := this.Row("keytest", 334, keyboard)
            for id, key in this.testKeys[kind]
                key.status := this.Add("keytest", "Text", "x" key.x " y394 w" key.w
                    " h40 Center", " ", 9)
        }
        this.kind := ""
        this.status := this.Add("keytest", "Text", "x24 y462 w772 h24 Center", " ", 11, 700)
        this.hint := this.Add("keytest", "Text", "x24 y492 w772 h24 Center", " ", 11, 400, "8C8C91")
        this.Add("keytest", "Text", "x24 y530 w772 Center",
            "Nothing happens, or there is no such key? Click Skip.", 12)
        this.Button("keytest", 24, "Skip", () => this.SkipStep())
        this.Button("keytest", 166, "Cancel", () => ExitApp())
    }

    ;
    ; BuildSummary - the results of the key test
    ;
    static BuildSummary() {
        this.Title("summary", "Done!")
        this.explain := this.Add("summary", "Text", "x24 y70 w772 h48", " ")
        this.results := this.Add("summary", "ListView", "x24 y130 w772 h240 -Multi NoSortHdr",
            ["Key", "Windows sees", "Combination"])
        this.Button("summary", 24, "Continue", () => this.StartFnKeys(), true)
        this.Button("summary", 166, "Test again", () => this.Show("intro"))
    }

    ;
    ; BuildFnKeys - the Fn keys test page
    ;
    static BuildFnKeys() {
        this.fnCounter := this.Add("fnkeys", "Text", "x24 y14 w772", " ", 11, 400, "8C8C91")
        this.fnTitle := this.Title("fnkeys", " ", 44, 24)
        this.Add("fnkeys", "Text", "x24 y96 w772 h24",
            "Press each Fn key twice: the second press switches back what the first one changed.")
        this.Cap("fnkeys", 243, 128, 134, "", "Fn", "held", 24)
        this.Add("fnkeys", "Text", "x385 y142 w50 h50 Center", "+", 24, 700, "8C8C91")
        this.fnBig := this.Cap("fnkeys", 443, 128, 134, "", "F1", "held", 24)
        this.fnCaps := []
        Loop 12 {
            x := 30 + (A_Index - 1) * 64
            this.fnCaps.Push({cap: this.Cap("fnkeys", x, 246, 56, "Fn", "F" A_Index),
                status: this.Add("fnkeys", "Text", "x" x " y306 w56 h22 Center", " ", 9)})
        }
        this.fnStatus := this.Add("fnkeys", "Text", "x24 y334 w772 h20 Center", " ", 9, 400, "8C8C91")
        ; Labels with one background make the box.
        this.Add("fnkeys", "Text", "x24 y362 w772 h30 Center 0x200 BackgroundFFE9A8",
            "Skip these keys, they work as they are:", 11, 700, "5C3D00")
        columns := [["Screen brightness", "Screen off", "Keyboard light", "RGB lighting"],
            ["Volume and mute", "Play / pause / next", "Webcam on / off", "Sleep"],
            ["Airplane mode", "Wi-Fi / Bluetooth", "Performance / fan mode"]]
        for i, column in columns {
            text := ""
            for name in column
                text .= "            " Chr(0x2022) "  " name "`n"
            this.Add("fnkeys", "Text", "x" (24 + (i - 1) * 258) " y392 w" (i = 3 ? 256 : 258)
                " h82 BackgroundFFE9A8", text, 10, 400, "5C3D00")
        }
        this.Add("fnkeys", "Text", "x24 y474 w772 h28 Center 0x200 BackgroundFFE9A8",
            "Do press: screenshot, second screen, lock, microphone and any key you are not sure of.",
            10, 700, "5C3D00")
        this.fnHint := this.Add("fnkeys", "Text", "x24 y508 w772 h22 Center",
            "No reaction to this key combination? Then the system handles it itself and there"
            " is nothing to change: click Skip.", 11)
        ; A blue label: a native button cannot be colored.
        ; Shown in place of the hint above once a shortcut is caught.
        this.fnAgain := this.Add("fnkeys", "Text", "x24 y504 w772 h28 Center", " ", 13, 700,
            "1A6FD6")
        this.fnSkipOn := true
        this.fnUnlock := () => this.EnableFnSkip(true)
        skip := this.fnSkip := this.Add("fnkeys", "Text", "x290 y536 w240 h42 Center 0x200 Background3584E4",
            "Skip  " Chr(0x2192), 13, 700, "FFFFFF")
        for event in ["Click", "DoubleClick"]       ; quick clicks count too
            skip.OnEvent(event, (*) => this.SkipFnKey())
        this.Button("fnkeys", 24, "Skip all", () => this.Show("review"))
        this.Button("fnkeys", 166, "Cancel", () => ExitApp())
    }

    ;
    ; BuildReview - the layout to apply, with the Right Alt and Right Ctrl choices
    ;
    static BuildReview() {
        this.Title("review", "Your Mac layout")
        this.reviewText := this.Add("review", "Text", "x24 y70 w772 h24", " ")
        for kind, keyboard in Map("pc", this.PcKeyboard, "mac", this.MacKeyboard) {
            this.kind := kind
            this.lower[kind] := this.Diagram("review", 108, keyboard)
        }
        this.kind := ""
        this.altgr := this.Add("review", "CheckBox", "x24 y300 w772", " ")
        this.kind := "pc"
        this.rctrl := this.Add("review", "CheckBox", "x24 y332 w772", "Right Ctrl becomes Option")
        this.kind := ""
        this.fnNote := this.Add("review", "Text", "x24 y380 w772 h72", " ", 11, 400, "5E7A6D")
        this.altgr.Value := !this.config.keepAltGr
        this.rctrl.Value := !this.config.keepRightCtrl
        for box in [this.altgr, this.rctrl]
            box.OnEvent("Click", (*) => this.FillDiagram())
        this.Add("review", "Text", "x24 y510 w772 h60",
            "Apply copies the files to Program Files, starts the layout at every logon, turns"
            " off the Win+L lock and adds terminal copy / paste keys to VS Code.",
            11, 400, "8C8C91")
        this.Button("review", 24, "Apply", () => this.Apply(), true)
        this.Button("review", 166, "Test keys again", () => this.Show("intro"), false, 150)
        this.Button("review", 328, "Cancel", () => ExitApp())
    }

    ;
    ; BuildProgress - the page of "apply" and "restore"
    ;
    ;   Notes:   A list of up to four steps and a terminal-like log below it.
    ;
    static BuildProgress() {
        this.progressTitle := this.Title("progress", " ")
        this.intro := this.Add("progress", "Text", "x24 y70 w772 h24", " ")
        this.stepRows := []
        y := 102
        Loop 4 {
            icon := this.Add("progress", "Text", "x24 y" y " w20 h24 Center", " ", 11, 700)
            label := this.Add("progress", "Text", "x54 y" y " w742 h24", " ")
            this.stepRows.Push({icon: icon, label: label})
            y += 28
        }
        this.Add("progress", "Text", "x24 y220 w772", "Details (terminal output)")
        this.logBox := this.Add("progress", "Edit",
            "x24 y244 w772 h300 ReadOnly Multi -E0x200 Background1E1E1E", , 10, 400, "D0D0D0")
        this.logBox.SetFont(, "Consolas")
        this.progressStatus := this.Add("progress", "Text", "x24 y552 w772 h28", " ")
        this.closeButton := this.Button("progress", 24, "Close", () => ExitApp())
        this.retryButton := this.Button("progress", 166, "Try again", () => this.Apply())
    }

    ;
    ; BuildDone - the last page: shortcuts to try
    ;
    ;   Notes:   Twelve empty rows; FillDone writes them, because they depend on
    ;            the keyboard type.
    ;
    static BuildDone() {
        this.Title("done", "Your keyboard now works like a Mac")
        this.doneText := this.Add("done", "Text", "x24 y70 w772 h24", " ")
        this.doneRows := []
        y := 102
        Loop 12 {
            this.doneRows.Push([this.Add("done", "Text", "x24 y" y " w300 h24", " ", 11, 700),
                this.Add("done", "Text", "x340 y" y " w456 h24", " ")])
            y += 25
        }
        this.Add("done", "Text", "x24 y510 w772 h60",
            "If something goes wrong: press Backspace + Escape + Enter together to switch the"
            " remapping off at once. Restore defaults (here, or on the first page when you run"
            " the installer again) undoes everything.")
        this.Button("done", 24, "Finish", () => ExitApp(), true)
        this.Button("done", 166, "Restore defaults", () => this.ConfirmRestore(), false, 150)
    }

    ;
    ; FillDone - the shortcuts to try, named by the keys of this keyboard
    ;
    static FillDone() {
        mac := this.mac, fn := mac && this.Keys()["fn"] != ""
        this.doneText.Text := "Try a few shortcuts right away. " (mac
            ? "control, option and command work as on a Mac:"
            : "Cmd is your Alt key, Option is Win:")
        arrows := " " Chr(0x2190) " / " Chr(0x2192), dot := " " Chr(0xB7) " "
        rows := [[!mac ? "Ctrl (tap)" : fn ? "fn (tap)" : "Option + Shift",
                    "Switch input language"],
            ["Cmd + C / V / X / Z", "Copy / paste / cut / undo"],
            ["Control + C", "Terminal: stop the program (Cmd + C copies)"],
            ["Cmd + Tab", "Switch applications"],
            ["Cmd + Space", "Search (Start menu)"],
            ["Cmd + Q / H", "Close window / minimize"],
            ["Cmd +" arrows, "Start / end of line"],
            ["Option +" arrows, "Previous / next word"],
            ["Control +" arrows, "Previous / next desktop"],
            ["Cmd + Shift + 4" (mac ? "" : dot "Win + Alt + Shift + S"), "Screenshot"],
            ["Cmd + Ctrl + Q" (mac ? "" : dot "Win + Alt + L"), "Lock screen"],
            mac ? ["Option + Command (+ key)", "PC Win key: tap = Start, with R = Win + R"]
                : ["Win + Alt (+ key)", "PC Win key: tap = Start, Win + Alt + R = Win + R"]]
        for i, row in rows
            for j, control in this.doneRows[i]
                control.Text := row[j]
    }

    ;
    ; Show - show one page and hide all others
    ;
    ;   Notes:   Starts the keyboard hook on the two test pages and removes it
    ;            everywhere else, and fills pages that depend on earlier ones.
    ;
    static Show(page) {
        for name, controls in this.pages
            if (name != page)
                for control in controls
                    control.Visible := false
        for control in this.pages[page]
            control.Visible := true
        ; Controls made for the other keyboard type stay hidden.
        for control in this.only[this.mac ? "pc" : "mac"]
            control.Visible := false
        this.page := page
        if (page = "keytest") {
            this.StartTest()
            this.UpdateTest()
        } else if (page = "fnkeys") {
            this.StartTest()
            this.UpdateFnKeys()
        } else
            this.StopTest()
        if (page = "summary")
            this.FillResults()
        if (page = "review")
            this.FillDiagram()
        if (page = "done")
            this.FillDone()
        if this.primary.Has(page)
            this.primary[page].Focus()
    }

    ; --- key test ------------------------------------------------------------

    ;
    ; StartOver - start a new key test with the chosen keyboard type
    ;
    static StartOver() {
        this.test := KeyTest(this.rightKeys.Value, this.mac)
        this.lastResult := ""
        this.Show("keytest")
    }

    ;
    ; UsePrevious - skip the tests: the keys and keyboard type of the installed
    ;
    ;            layout
    ;   Notes:   An empty KeyTest makes Keys() fall back to the saved config.
    ;
    static UsePrevious() {
        this.test := KeyTest()
        this.fnTest := FnTest(this.config.fnKeys)
        this.mac := this.config.mac
        this.Show("review")
    }

    ;
    ; SkipStep - the Skip button of the key test
    ;
    static SkipStep() {
        phase := this.test.phase
        this.test.Skip()
        this.lastResult := (phase = "single")
            ? "No signal: this key is handled by the keyboard itself." : ""
        this.TestChanged()
    }

    ;
    ; StartTest - install the keyboard hook of the test pages
    ;
    ;   Notes:   While the window is active, keys go to the test and nowhere else.
    ;            This hook is newer than the remapper's one, so it is called first
    ;            and sees the physical keys before they are remapped. Not in a
    ;            demo: a demo must not take the keyboard.
    ;
    static StartTest() {
        if (this.hook || this.demo)
            return
        this.swallowed := Map()
        if !this.HasOwnProp("callback")
            this.callback := CallbackCreate(ObjBindMethod(this, "OnKey"), "F", 3)
        this.hook := InstallHook(13, this.callback)
    }

    ;
    ; StopTest - remove that hook
    ;
    static StopTest() {
        Unhook(this.hook)
        this.hook := 0
    }

    ;
    ; OnKey - the keyboard hook of the test pages
    ;
    ;   Returns: 1 to swallow the key, otherwise what the next hook returns.
    ;   Notes:   Swallows keys pressed while this window is active, and their
    ;            releases even if the focus moved in between; other keys pass.
    ;
    static OnKey(nCode, wParam, lParam) {
        Critical("On")
        if (nCode < 0)
            return NextHook(nCode, wParam, lParam)
        e := ReadKeyEvent(lParam)
        ; Scan codes over 0xFF are the fake events: AltGr's Left Ctrl (0x21D)
        ; and the Shift around navigation keys (0x22A, 0x236). They are no key
        ; press, so the test never sees them.
        if (e.injected || !e.sc || e.sc > 0xFF)
            return NextHook(nCode, wParam, lParam)
        name := KeyName(e.sc, e.ext, e.vk)
        if e.down {
            if !WinActive("ahk_id " this.gui.Hwnd)
                return NextHook(nCode, wParam, lParam)
            this.swallowed[name] := true
        } else if this.swallowed.Has(name)
            this.swallowed.Delete(name)
        else                            ; pressed before the test started
            return NextHook(nCode, wParam, lParam)
        this.Feed(name, e.down)
        return 1
    }

    ;
    ; Feed - pass a key event to the running test
    ;
    ;   Notes:   Runs inside the hook: the window is redrawn later, from a timer
    ;            (TestChanged, FnChanged), and only when the test moved on.
    ;
    static Feed(name, down) {
        if (this.page = "fnkeys") {
            index := this.fnTest.index, again := this.fnTest.again
            this.fnTest.Key(name, down)
            if (index != this.fnTest.index || again != this.fnTest.again)
                SetTimer(ObjBindMethod(this, "FnChanged"), -1)
            return
        }
        if (this.page != "keytest" || this.test.Done)
            return
        index := this.test.index, phase := this.test.phase
        id := this.test.Step.id
        this.test.Key(name, down)
        if (index = this.test.index && phase = this.test.phase) {
            if (this.test.message != "")
                SetTimer(ObjBindMethod(this, "TestChanged"), -1)
            return
        }
        check := Chr(0x2713) " "
        if (phase = "single")
            this.lastResult := check "Windows sees it as " this.test.keys[id]
        else
            this.lastResult := check "The combination works"
        SetTimer(ObjBindMethod(this, "TestChanged"), -1)    ; draw outside the hook
    }

    ;
    ; TestChanged - redraw the key test, or go on when it is finished
    ;
    static TestChanged() {
        if (this.page != "keytest")
            return
        if this.test.Done
            this.Show("summary")
        else
            this.UpdateTest()
    }

    ;
    ; UpdateTest - draw the current step of the key test
    ;
    static UpdateTest() {
        test := this.test
        if test.Done
            return
        step := test.Step
        combo := test.phase = "combo"
        short := step.name, side := step.side
        letter := StrUpper(step.letter)
        right := side = "right" ? "right " : ""
        testsRight := false
        for other in test.steps
            if (other.side = "right")
                testsRight := true

        this.counter.Text := "Key " test.index " of " test.steps.Length
        for pill in [[this.pillSingle, !combo], [this.pillCombo, combo]] {
            pill[1].Opt(pill[2] ? "Background3584E4 cFFFFFF"
                : combo ? "BackgroundC6EBDA c2E2E33" : "BackgroundE9E9EA c2E2E33")
            pill[1].Redraw()
        }
        this.stepTitle.Text := combo ? "Hold " right short ", then press " letter
            : "Press the " right short " key alone"

        for part in [this.bigAlone.top, this.bigAlone.name]
            part.Visible := !combo
        for part in [this.bigHeld.top, this.bigHeld.name, this.bigLetter.top,
                this.bigLetter.name, this.plus]
            part.Visible := combo
        if combo {
            this.SetCap(this.bigHeld, side, short, "held")
            this.SetCap(this.bigLetter, "", letter, "key")
        } else
            this.SetCap(this.bigAlone, side, short, "held")
        this.caption.Text := combo ? "1. Press and keep holding " right short "   2. Press " letter
                . "   3. Release both"
            :"Press and release it once, without any other key."

        for k in this.Layout() {
            id := k[1], key := this.testKeys[this.mac ? "mac" : "pc"][id]
            current := id = step.id
            this.SetCap(key.cap, k[2], k[3], id = "" ? "ghost" : current ? "current"
                : this.Tested(id) ? "green" : "key")
            status := ""
            if current
                status := combo ? "hold + " letter : "now"
            else if test.status.Has(id)
                status := !this.Tested(id) ? "no signal"
                    ; Short, as on Linux: a longer word wraps under a narrow key.
                    : InStr(test.status[id], " OK")
                        ? Chr(0x2713) " alone`n" Chr(0x2713) " + " this.Letter(id)
                    : Chr(0x2713) " alone`nskipped"
            key.status.Text := status
            if (k[2] = "right")     ; not drawn when they are not tested
                for part in [key.cap.top, key.cap.name, key.status]
                    part.Visible := testsRight
        }
        this.status.Text := test.message != "" ? test.message
            : this.lastResult != "" ? this.lastResult : "Waiting for the key" Chr(0x2026)
        this.hint.Text := combo
            ? "This checks that the key stays held while another key is pressed." : ""
        WinRedraw(this.gui)     ; hidden caps must not leave traces
    }

    ; Tested: whether the test found a key for this id.
    static Tested(id) => this.test.keys.Has(id) && this.test.keys[id] != ""

    ;
    ; Letter - the letter pressed with the key of this id in its combo step
    ;
    static Letter(id) {
        for step in this.test.steps
            if (step.id = id)
                return StrUpper(step.letter)
    }

    ;
    ; FillResults - fill the summary table from the key test
    ;
    static FillResults() {
        this.results.Delete()
        for step in this.test.steps {
            status := this.test.status.Has(step.id) ? this.test.status[step.id] : ""
            sees := this.Tested(step.id) ? this.test.keys[step.id] : "no signal"
            combo := !this.Tested(step.id) ? ""
                : InStr(status, " OK") ? Chr(0x2713) " + " StrUpper(step.letter) : "skipped"
            this.results.Add(, step.label, sees, combo)
        }
        this.results.ModifyCol(1, 200), this.results.ModifyCol(2, 260)
        this.results.ModifyCol(3, 280)
        this.explain.Text := this.Explanation()
    }

    ; --- Fn keys -------------------------------------------------------------

    ;
    ; StartFnKeys - start the Fn keys test, keeping the chords found before
    ;
    static StartFnKeys() {
        this.fnTest := FnTest(this.config.fnKeys)
        this.Show("fnkeys")
    }

    ;
    ; EnableFnSkip - grey out the Skip label, or make it blue again
    ;
    static EnableFnSkip(enabled) {
        this.fnSkip.Opt("Background" (enabled ? "3584E4" : "C9C9CE"))
        ; Not Enabled := false: Windows draws the text of a disabled label badly.
        this.fnSkipOn := enabled
        this.fnSkip.Redraw()
    }

    ;
    ; SkipFnKey - a click on Skip; ignored while it is greyed out
    ;
    static SkipFnKey() {
        if !this.fnSkipOn
            return
        this.fnTest.Skip()
        this.FnChanged()
    }

    ;
    ; FnChanged - redraw the Fn keys test, or go on when it is finished
    ;
    static FnChanged() {
        if (this.page != "fnkeys")
            return
        if this.fnTest.Done
            this.Show("review")
        else
            this.UpdateFnKeys()
    }

    ;
    ; UpdateFnKeys - draw the current key of the Fn keys test
    ;
    static UpdateFnKeys() {
        test := this.fnTest
        if test.Done
            return
        this.fnCounter.Text := "Fn key " test.index " of 12"
        this.fnTitle.Text := "Press Fn + F" test.index (test.again ? " again" : "")
        this.SetCap(this.fnBig, "", "F" test.index, "held")
        this.fnAgain.Text := Chr(0x2713) " Caught! Now press Fn + F" test.index " once more."
        this.fnAgain.Visible := test.again
        this.fnHint.Visible := !test.again
        ; Skip waits for the second press; it comes back by itself in case that
        ; press sends nothing.
        SetTimer(this.fnUnlock, test.again ? -10000 : 0)
        this.EnableFnSkip(!test.again)
        for i, key in this.fnCaps {
            id := "f" i
            status := test.status.Has(id) ? test.status[id] : ""
            this.SetCap(key.cap, "Fn", "F" i, i = test.index ? "current"
                : (status = "kept" || status = "works") ? "green" : "key")
            key.status.Text := status
        }
        last := "f" (test.again ? test.index : test.index - 1)
        this.fnStatus.Text := !test.status.Has(last) ? "Waiting for the key" Chr(0x2026)
            : test.status[last] = "kept" ? "Recorded: this key sends " ChordText(test.kept[last])
                . ", it will be left as it is"
            : test.status[last] = "works" ? Chr(0x2713) " This key needs no change"
            : "Skipped"
        WinRedraw(this.gui)
    }

    ; --- review --------------------------------------------------------------

    ;
    ; Explanation - the sentence above the summary table
    ;
    static Explanation() {
        if !this.mac
            return "Left Ctrl will work as Control when held and switch the input language when"
                . " tapped, Win becomes Option and Alt becomes Command."
        fn := this.Keys()["fn"] != "" ? "A tap of fn switches the input language"
            : "fn is handled by the keyboard itself and stays as it is (Option+Shift switches"
                . " the input language)"
        return "This keyboard keeps its Mac key order. " fn "; control, option and command work"
            . " as on a Mac."
    }

    ;
    ; Keys - the key names to install
    ;
    ;   Returns: the saved names, with the ones of this key test on top, if
    ;            that test was for the keyboard type chosen now.
    ;
    static Keys() {
        keys := (this.mac ? this.config.macKeys : this.config.keys).Clone()
        if (this.test.mac = this.mac)
            for id, name in this.test.keys
                keys[id] := name
        return keys
    }

    ;
    ; FillDiagram - draw the review page from the test and the check boxes
    ;
    static FillDiagram() {
        keys := this.Keys()
        kind := this.mac ? "mac" : "pc"
        this.reviewText.Text := !this.mac
            ? "Left Ctrl works as Control when held and switches the input language when tapped"
                . " (like the Globe key)."
            : keys["fn"] != "" ? "A tap of fn switches the input language, as on a Mac."
            : "Your keys are already in Mac order; they get their Mac shortcuts."
        this.altgr.Text := (this.mac ? "Right Option becomes Option" : "Right Alt becomes Command")
            . (this.altgrFound ? " (your layout types characters with AltGr: leave it off)"
                : " (turn off to keep AltGr for typing special characters)")
        for k in this.Layout() {
            id := k[1]
            if (id = "")
                continue
            small := "Mac", name := k[4], style := "green"
            if (keys[id] = "")
                small := "", name := id = "fn" ? "fn" : "none", style := "ghost"
            else if (id = (this.mac ? "ropt" : "ralt") && !this.altgr.Value)
                small := "stays", name := "AltGr", style := "key"
            else if (id = "rctrl" && !this.rctrl.Value)
                small := "stays", name := "Ctrl", style := "key"
            this.SetCap(this.lower[kind][id], small, name, style)
        }
        this.tapLabel["review" kind].Visible := !this.mac || keys["fn"] != ""
        kept := ""
        Loop 12
            if this.fnTest.kept.Has("f" A_Index)
                kept .= (kept = "" ? "" : ", ") "Fn+F" A_Index " ("
                    . ChordText(this.fnTest.kept["f" A_Index]) ")"
        this.fnNote.Text := kept = "" ? "" : "Left as they are: " kept "."
    }

    ; --- apply and restore ---------------------------------------------------

    ;
    ; Apply - collect the choices into config and install
    ;
    static Apply() {
        keys := this.Keys()
        if this.mac
            this.config.macKeys := keys
        else
            this.config.keys := keys
        this.config.mac := this.mac
        this.config.keepAltGr := !this.altgr.Value
        this.config.keepRightCtrl := !this.rctrl.Value
        this.config.fnKeys := this.fnTest.kept.Clone()
        this.RunSteps("Applying the layout",
            "Almost done: the keyboard layout is written and enabled.",
            ["Administrator rights", "Files and settings", "Start at logon", "Layout running"],
            () => Install(A_ScriptDir, this.config, ObjBindMethod(this, "Say"),
                ObjBindMethod(this, "StepDone")), false)
    }

    ;
    ; ConfirmRestore - ask, then restore
    ;
    static ConfirmRestore() {
        if (MsgBox("The Mac layout is removed and everything goes back to how it was before"
                " the installation.", "Restore the defaults?",
                "OKCancel Icon? Owner" this.gui.Hwnd) = "OK")
            this.RunRestore()
    }

    ;
    ; RunRestore - remove the layout and everything it added
    ;
    static RunRestore() {
        this.RunSteps("Restoring the defaults",
            "Everything goes back to how it was before the first installation.",
            ["Administrator rights", "Layout, logon task and files"],
            () => (Restore(ObjBindMethod(this, "Say")), this.StepDone(2)), true)
    }

    ;
    ; Say - add a line to the log
    ;
    ;   Notes:   EditPaste appends at the caret and scrolls, unlike setting Value.
    ;
    static Say(line) {
        EditPaste(line "`r`n", this.logBox)
    }

    ;
    ; StepDone - mark a step as done and the next one as running
    ;
    static StepDone(number) {
        this.done[number] := true
        this.SetStep(number, Chr(0x2713), "26A269")
        if (number < this.done.Length)
            this.SetStep(number + 1, Chr(0x25CF), "3584E4")
    }

    ;
    ; SetStep - the icon in front of a step
    ;
    static SetStep(number, icon, color) {
        control := this.stepRows[number].icon
        control.Opt("c" color)
        control.Text := icon
    }

    ;
    ; RunSteps - show the progress page and run action
    ;
    ;   Args:    labels - the steps; the first (administrator rights) is done
    ;            already; action - does the work and calls StepDone for the
    ;            others; restoring - true for restore, false for install
    ;   Notes:   An error is shown in the log and on the step that was running.
    ;
    static RunSteps(title, intro, labels, action, restoring) {
        this.Show("progress")
        this.progressTitle.Text := title
        this.intro.Text := intro
        this.logBox.Value := ""
        this.done := []
        for label in labels
            this.done.Push(false)
        for i, row in this.stepRows {
            used := i <= labels.Length
            row.label.Text := used ? labels[i] : ""
            this.SetStep(i, used ? Chr(0x25CB) : "", "8C8C91")
        }
        this.closeButton.Visible := false
        this.retryButton.Visible := false
        this.progressStatus.Text := (restoring ? "Restoring" : "Installing") Chr(0x2026)
        this.StepDone(1)
        try {
            if this.demo {
                this.Say("Demo: nothing is changed.")
                Loop labels.Length - 1
                    this.StepDone(A_Index + 1)
            } else
                action()
        } catch as err {
            for i, finished in this.done
                if !finished {
                    this.SetStep(i, Chr(0x2717), "C01C28")
                    break
                }
            this.Say("Error: " err.Message)
            this.progressStatus.Text := (restoring ? "Restoring" : "Applying the layout")
                . " failed. See the details above."
            this.closeButton.Visible := true
            this.retryButton.Visible := !restoring
            return
        }
        this.progressStatus.Text := restoring
            ? "Done: your keyboard works as it did before." : "Done."
        if restoring {
            this.closeButton.Visible := true
            this.closeButton.Focus()
        } else if !this.demo
            SetTimer(() => this.Show("done"), -900)
    }
}

Installer.Start(A_Args)
