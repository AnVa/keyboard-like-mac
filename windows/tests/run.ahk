; Replay key sequences through the layout, without touching the keyboard.
;   AutoHotkey64.exe /ErrorStdOut tests\run.ahk [RESULT_FILE]
; A .t file: input events, an empty line, the exact expected output. Lines of
; the input may be "30ms" (a pause), "mouse" (a click) and, at the top,
; "window terminal", "window terminal-shift" or "window files". Lines starting
; with # are comments.

#Requires AutoHotkey v2.0
#SingleInstance Off
#Warn All, StdOut
#Include ..\lib\keys.ahk
#Include ..\lib\layout.ahk
#Include ..\lib\common.ahk
#Include ..\lib\keytest.ahk
#Include ..\lib\setup.ahk

; Stands in for WindowContext: a .t file says which window is active.
class FakeContext {
    window := ""
    Terminal() => this.window = "terminal" ? "insert"
        : this.window = "terminal-shift" ? "shift" : ""
    IsFileList() => this.window = "files"
}

;
; Replay - run one .t file through a fresh Layout
;
;   Returns: {ok, actual, expected, stuck}; stuck lists modifiers still
;            down in the output at the end.
;   Notes:   The folder of the file picks the keyboard: pc\, mac\ or keep\.
;            Each event gets a time, 1000 ms at the start; "30ms" moves it
;            on, which decides whether a release counts as a tap.
;
Replay(path) {
    input := [], expected := "", second := false
    for line in StrSplit(StrReplace(FileRead(path, "UTF-8"), "`r"), "`n") {
        line := Trim(line)
        if (SubStr(line, 1, 1) = "#")
            continue
        if (line = "") {
            if input.Length
                second := true
        } else if second
            expected .= line "`n"
        else
            input.Push(line)
    }
    ; tests\keep\ replays with "keep right Alt / right Ctrl" turned on.
    keep := InStr(path, "\keep\")
    ; tests\mac\ replays on a keyboard with Mac key order whose Fn is seen.
    mac := InStr(path, "\mac\") > 0
    keys := mac ? DefaultMacKeys() : DefaultKeys()
    if mac
        ; A made-up code: the tests need an Fn key that Windows sees.
        keys["fn"] := "sc:e63"
    context := FakeContext()
    keyLayout := Layout(LayoutRoles(keys, keep, keep, mac), context, 200,
        mac ? "fn" : "control")
    time := 1000, actual := ""
    for line in input {
        if RegExMatch(line, "^(\d+)ms$", &m) {
            time += m[1]
            continue
        }
        if RegExMatch(line, "^window ([\w-]+)$", &m) {
            context.window := m[1]
            continue
        }
        if (line = "mouse") {
            keyLayout.Mouse()
            continue
        }
        parts := StrSplit(line, " ")
        KeyCode(parts[1])                   ; fails on a misspelled key name
        out := parts[1] = "reset" ? [] : keyLayout.Key(parts[1], parts[2] = "down", time)
        for o in out
            actual .= (o.HasOwnProp("k") ? o.k (o.d ? " down" : " up") : "action:" o.action) "`n"
    }
    ; Nothing may stay pressed after all keys are released.
    stuck := ""
    for key in keyLayout.virt
        stuck .= key " "
    return {ok: actual == expected && stuck = "", actual: actual, expected: expected,
        stuck: stuck}
}

; Every .t file under this folder, then the checks below.
failed := 0, total := 0, report := ""
Loop Files A_ScriptDir "\*.t", "R" {
    total++
    try result := Replay(A_LoopFileFullPath)
    catch as err
        result := {ok: false, actual: err.Message "`n", expected: "", stuck: ""}
    if !result.ok {
        failed++
        report .= "FAIL " A_LoopFileName "`n--- expected`n" result.expected
            . "--- actual`n" result.actual
            . (result.stuck != "" ? "stuck: " result.stuck "`n" : "")
    }
}
;
; Check - count one check; a failure is reported by name
;
Check(name, ok) {
    global total, failed, report
    total++
    if !ok {
        failed++
        report .= "FAIL " name "`n"
    }
}

;
; Press - press keys in order, then release them in the same order
;
;   Notes:   For KeyTest and FnTest, which only look at names and down.
;
Press(test, names*) {
    for name in names
        test.Key(name, true)
    for name in names
        test.Key(name, false)
}

; The key test.
t := KeyTest()
Press(t, "leftmeta")
Press(t, "leftmeta", "c")
Check("key test records a swapped key", t.keys["ctrl"] = "leftmeta" && t.Step.id = "win")
Press(t, "leftmeta")
Check("key test rejects one key for two roles", t.phase = "single" && t.message != "")
Press(t, "leftcontrol")
Press(t, "c")
Check("key test wants the combination held", t.phase = "combo")
t.Skip()
Check("skipping a combination keeps the key", t.keys["win"] = "leftcontrol")
t.Skip(), t.Skip(), t.Skip()
Check("skipping a key records no signal", t.keys["alt"] = "" && t.Done)
Check("a key without signal gets no role", LayoutRoles(Map("ctrl", "leftcontrol", "alt", "")).Count = 1)

t := KeyTest(false)
Press(t, "leftcontrol"), t.Skip(), t.Skip(), t.Skip()
Check("key test without the right keys", t.Done)

t := KeyTest(true, true)
t.Skip()
Press(t, "leftcontrol"), Press(t, "leftcontrol", "c")
Press(t, "leftalt"), Press(t, "leftalt", "c")
Press(t, "leftmeta"), Press(t, "leftmeta", "c")
t.Skip(), t.Skip()
Check("Mac key test", t.Done && t.keys["fn"] = "" && t.keys["cmd"] = "leftmeta")
Check("Mac roles", LayoutRoles(DefaultMacKeys(), false, false, true)["leftmeta"] = "cmd")
Check("Mac keep AltGr", !LayoutRoles(DefaultMacKeys(), true, false, true).Has("rightalt"))

; Letters are named by what the layout types: vk, not position.
Check("QWERTY letter", KeyName(0x10, false, 0x51) = "q")
Check("AZERTY letters", KeyName(0x10, false, 0x41) = "a" && KeyName(0x1E, false, 0x51) = "q"
    && KeyName(0x27, false, 0x4D) = "m" && KeyName(0x32, false, 0xBC) = "sc:32")
Check("Dvorak letters", KeyName(0x2D, false, 0x51) = "q" && KeyName(0x10, false, 0xDE) = "sc:10")
Check("Other keys keep their position", KeyName(0x02, false, 0x31) = "1"
    && KeyName(0x1D, true, 0xA3) = "rightcontrol" && KeyName(0x10, false, 0) = "q")

; The Fn keys: a shortcut is remembered and then reaches Windows unchanged.
f := FnTest()
f.Skip()
Press(f, "f2")
Check("Fn test waits for the second press", f.again && f.index = 2)
Press(f, "f2")
Press(f, "leftmeta", "leftshift", "s")
f.Skip()
Check("Fn test keeps only shortcuts", f.status["f2"] = "works" && f.kept.Count = 1
    && f.kept["f3"] = "MS-s" && f.index = 4)
Check("chord text", ChordText("MS-s") = "Win+Shift+S")
Loop 9
    f.Skip()
Check("Fn test ends after F12", f.Done)

;
; SendTo - feed [name, down] events to a layout
;
;   Returns: the output as one line: "leftmeta+ s+ !lock" (+ down, - up,
;            ! an action).
;   Notes:   layout_: a parameter called layout would hide the class Layout
;            here, as AutoHotkey names are case-insensitive.
;
SendTo(layout_, events*) {
    text := ""
    for event in events
        for o in layout_.Key(event[1], event[2], 1000)
            text .= (o.HasOwnProp("k") ? o.k (o.d ? "+" : "-") : "!" o.action) " "
    return Trim(text)
}
fnLayout := Layout(LayoutRoles(DefaultKeys()), FakeContext(), 200, "control",
    Map("MS-s", true, "M-l", true))
sent := SendTo(fnLayout, ["leftmeta", 1], ["leftshift", 1], ["s", 1])
Check("kept shortcut is sent with Win", InStr(sent, "leftalt- leftmeta+ s+"))
SendTo(fnLayout, ["s", 0], ["leftshift", 0], ["leftmeta", 0])
Check("kept shortcut leaves nothing held", !fnLayout.virt.Count)
sent := SendTo(fnLayout, ["leftmeta", 1], ["l", 1], ["l", 0], ["leftmeta", 0])
Check("kept Win+L locks", InStr(sent, "!lock") && !fnLayout.virt.Count)
sent := SendTo(fnLayout, ["leftmeta", 1], ["s", 1], ["s", 0], ["leftmeta", 0])
Check("other chords keep the Mac role", !InStr(sent, "leftmeta+"))

; ASUS Fn+F9: Win down and P, but no Win up; the second press sends only P.
f := FnTest()
f.Key("leftmeta", true), Press(f, "p")
Check("a shortcut without the Win release is recorded", f.kept["f1"] = "M-p" && f.again)
Press(f, "p")
Check("the second press records nothing", f.index = 2 && f.kept.Count = 1)
Press(f, "leftshift", "s")
Check("the Win still down counts for the next key", f.kept["f2"] = "MS-s")
asus := Layout(LayoutRoles(DefaultKeys()), FakeContext(), 200, "control", Map("M-p", true))
SendTo(asus, ["leftmeta", 1], ["p", 1], ["p", 0])
sent := SendTo(asus, ["p", 1], ["p", 0])
Check("pressing it again is still Win+P", sent = "p+ p-" && asus.virt.Has("leftmeta"))
sent := SendTo(asus, ["a", 1], ["a", 0])
Check("the next ordinary key loses the stuck Win",
    InStr(sent, "leftmeta- a+") && !InStr(sent, "leftalt+") && !asus.virt.Count)

; VS Code keybindings: added once, removed without a trace.
for original in ['[]', '// my keys`r`n[`r`n    { "key": "f1" }`r`n]`r`n', '/* [ */`n[`n]`n'] {
    added := AddVSCodeBlock(original)
    Check("VS Code block added: " A_Index, InStr(added, "ctrl+insert") && AddVSCodeBlock(added) == added)
    Check("VS Code block removed: " A_Index, RemoveVSCodeBlock(added) == original)
}
added := AddVSCodeBlock("")
Check("VS Code block in a new file", SubStr(added, 1, 1) = "[" && InStr(added, "shift+insert"))

; The Win+L policy: saved once, restored, never lost. On a scratch registry key
; and in a temporary folder; the real policy is never touched.
LOCK_POLICY_KEY := "HKCU\Software\keyboard-like-mac-test"
lockDir := A_Temp "\keyboard-like-mac-test-" A_TickCount
DirCreate(lockDir)

; SetPolicy - set the scratch value, "absent" deletes it
SetPolicy(value) {
    if (value = "absent") {
        try RegDelete(LOCK_POLICY_KEY, LOCK_POLICY)
    } else
        RegWrite(value, "REG_DWORD", LOCK_POLICY_KEY, LOCK_POLICY)
}

; Policy - the scratch value, "absent" when there is none
Policy() => String(RegRead(LOCK_POLICY_KEY, LOCK_POLICY, "absent"))

for original in ["absent", "0", "1"] {
    try FileDelete(StateFile(lockDir))
    SetPolicy(original)
    taken := TakeLockPolicy(lockDir)                ; start
    Check("lock policy taken (" original ")", taken && Policy() = "1")
    TakeLockPolicy(lockDir)                         ; a second start
    restored := RestoreLockPolicy(lockDir)          ; exit
    Check("lock policy restored (" original ")", restored && Policy() = original)
    TakeLockPolicy(lockDir), RestoreLockPolicy(lockDir)     ; pause, resume
    TakeLockPolicy(lockDir)                         ; then a crash: no restore
    TakeLockPolicy(lockDir)                         ; the next start
    Check("lock policy after a crash (" original ")",
        IniRead(StateFile(lockDir), "original", LOCK_POLICY) = original
        && RestoreLockPolicy(lockDir) && Policy() = original)
}

; Saving fails (no such folder): the policy stays as it was.
SetPolicy("0")
Check("lock policy not taken when it cannot be saved",
    !TakeLockPolicy(lockDir "\missing") && Policy() = "0")
Check("nothing to restore is fine", RestoreLockPolicy(lockDir "\missing"))

; Restoring fails: RestoreLockPolicy says so, and keeps the saved value.
IniWrite("1", StateFile(lockDir), "original", LOCK_POLICY)
SetPolicy("0")
realKey := LOCK_POLICY_KEY
LOCK_POLICY_KEY := "HKNOWHERE\Software\keyboard-like-mac-test"
failedRestore := !RestoreLockPolicy(lockDir)
LOCK_POLICY_KEY := realKey
Check("a failed restore is reported", failedRestore
    && IniRead(StateFile(lockDir), "original", LOCK_POLICY) = "1")

try RegDeleteKey(LOCK_POLICY_KEY)
try DirDelete(lockDir, true)

; The exit code is what CI looks at; no tests at all is a failure too.
report .= total - failed "/" total " passed`n"
if A_Args.Length
    FileAppend(report, A_Args[1], "UTF-8-RAW")
ExitApp(failed || !total ? 1 : 0)
