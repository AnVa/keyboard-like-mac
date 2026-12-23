; Key names (as in keyd) <-> Windows scan codes, and the low-level input calls.

; Marks the events this project sends, so its own hooks let them through.
global OWN_MARK := 0x4B4C4D31
; Marks synthetic test events (keyboard-like-mac.ahk --dry-run).
global TEST_MARK := 0x4B4C4D54

;
; ScanTable - scan code -> key name, for the keys this project knows
;
;   Returns: Map("1E" -> "a", "e48" -> "up", ...); "e" marks an extended key
;            (the E0 prefix: right-hand modifiers, arrows, the navigation block).
;   Notes:   Names are physical positions, except letters: see KeyName. Built
;            once and kept in a static.
;
ScanTable() {
    static table := ""
    if (table != "")
        return table
    table := Map()
    ; Scan codes of a keyboard row are consecutive.
    Row(first, names) {
        for i, name in StrSplit(names, " ")
            table[Format("{:02X}", first + i - 1)] := name
    }
    Row(0x01, "esc 1 2 3 4 5 6 7 8 9 0 minus equal backspace tab")
    Row(0x10, "q w e r t y u i o p leftbrace rightbrace enter leftcontrol")
    Row(0x1E, "a s d f g h j k l semicolon apostrophe grave leftshift backslash")
    Row(0x2C, "z x c v b n m comma dot slash rightshift kpasterisk leftalt space capslock")
    Row(0x3B, "f1 f2 f3 f4 f5 f6 f7 f8 f9 f10")
    Row(0x57, "f11 f12")
    for code, name in Map("e1D", "rightcontrol", "e38", "rightalt", "e37", "print",
            "e47", "home", "e48", "up", "e49", "pageup", "e4B", "left", "e4D", "right",
            "e4F", "end", "e50", "down", "e51", "pagedown", "e52", "insert",
            "e53", "delete", "e5B", "leftmeta", "e5C", "rightmeta", "e5D", "compose")
        table[code] := name
    return table
}

;
; KeyName - the name of a key event
;
;   Args:    sc, extended - the scan code; vk - the virtual key the active
;            layout gives it (0: not known, as for keys never pressed)
;   Returns: a name from ScanTable, a letter, or "sc:XX" for unknown keys.
;   Notes:   A letter is named by what the key types (vk) in the active layout,
;            so that Cmd+Q is on the key that types Q on AZERTY or Dvorak too.
;            Layouts such as Russian report the Latin letters of QWERTY. A key
;            at a QWERTY letter position that types something else (the M
;            position of AZERTY types a comma) gets its scan code as its name.
;
KeyName(sc, extended, vk := 0) {
    if (sc = 0x36)                  ; Right Shift is reported as extended
        extended := false
    code := (extended ? "e" : "") Format("{:02X}", sc)
    table := ScanTable()
    if (!extended && vk >= 0x41 && vk <= 0x5A)
        return StrLower(Chr(vk))
    if !table.Has(code)
        return "sc:" code
    return vk && table[code] ~= "^[a-z]$" ? "sc:" code : table[code]
}

;
; HasAltGr - whether an installed layout types characters with AltGr
;
;   Notes:   AltGr is Ctrl+Alt to Windows: @ on German, the euro sign, Polish
;            letters. The installer then leaves Right Alt alone by default.
;
HasAltGr() {
    count := DllCall("GetKeyboardLayoutList", "int", 0, "ptr", 0)
    list := Buffer(count * A_PtrSize, 0)
    DllCall("GetKeyboardLayoutList", "int", count, "ptr", list)
    loop count
        if LayoutHasAltGr(NumGet(list, (A_Index - 1) * A_PtrSize, "ptr"))
            return true
    return false
}

;
; LayoutHasAltGr - whether one layout types any of these characters with AltGr
;
;   Args:    hkl - a keyboard layout handle
;   Notes:   VkKeyScanEx gives the shift state in the high byte: 2 is Ctrl and
;            4 is Alt, so 6 is AltGr. -1 means the layout cannot type it.
;
LayoutHasAltGr(hkl) {
    for char in StrSplit("@#€{}[]\|~^``$<>&ąęłśżćńáéíóúäöüßõµ§°²") {
        key := DllCall("VkKeyScanExW", "ushort", Ord(char), "ptr", hkl, "short")
        if (key != -1 && ((key >> 8) & 6) = 6)
            return true
    }
    return false
}

;
; KeyCode - {vk, sc, ext} for a key name
;
;   Notes:   Used for keys that have not been pressed, so their codes were not
;            seen. vk 0 lets SendKeys find it. "mask" is vk 0xE8, which no key
;            and no program uses.
;
KeyCode(name) {
    static codes := ""
    if (codes = "") {
        codes := Map()
        for code, n in ScanTable() {
            ext := SubStr(code, 1, 1) = "e"
            sc := Integer("0x" (ext ? SubStr(code, 2) : code))
            codes[n] := {vk: 0, sc: sc, ext: ext}
        }
        codes["mask"] := {vk: 0xE8, sc: 0, ext: false}
    }
    if codes.Has(name)
        return codes[name]
    if (SubStr(name, 1, 3) = "sc:") {
        code := SubStr(name, 4)
        ext := SubStr(code, 1, 1) = "e"
        return {vk: 0, sc: Integer("0x" (ext ? SubStr(code, 2) : code)), ext: ext}
    }
    throw Error("Unknown key: " name)
}

;
; SendKeys - send key events in one SendInput call
;
;   Args:    events - [{k, d}, ...]; raw - codes of keys as they were
;            physically received, so that they are sent back unchanged;
;            mark - dwExtraInfo, OWN_MARK unless given
;   Notes:   One call: SendInput then puts the events in the input stream
;            together, and no physical event can come in between. The INPUT
;            structure is built by hand: 28 bytes on 32-bit, 40 on 64-bit.
;            The union starts after the type field (padded to a pointer), and
;            dwExtraInfo is the last field of KEYBDINPUT in it.
;
SendKeys(events, raw := "", mark := 0) {
    static size := A_PtrSize = 8 ? 40 : 28
    if !events.Length
        return
    buf := Buffer(size * events.Length, 0)
    offset := 0
    for e in events {
        code := (raw != "" && raw.Has(e.k)) ? raw[e.k] : KeyCode(e.k)
        vk := code.vk
        if (!vk && e.k ~= "^[a-z]$")    ; a letter, wherever the layout has it
            vk := Ord(StrUpper(e.k))
        if !vk                      ; let Windows find the key by its position
            vk := DllCall("MapVirtualKeyW", "uint", (code.ext ? 0xE000 : 0) | code.sc,
                "uint", 3, "uint")
        flags := (code.ext ? 1 : 0) | (e.d ? 0 : 2)
        base := offset + A_PtrSize          ; start of the KEYBDINPUT union
        NumPut("uint", 1, buf, offset)      ; INPUT_KEYBOARD
        NumPut("ushort", vk, "ushort", code.sc, "uint", flags, buf, base)
        NumPut("uptr", mark ? mark : OWN_MARK, buf, base + (A_PtrSize = 8 ? 16 : 12))
        offset += size
    }
    DllCall("SendInput", "uint", events.Length, "ptr", buf, "int", size)
}

;
; ReadKeyEvent - read a KBDLLHOOKSTRUCT
;
;   Returns: {vk, sc, ext, injected, down, time, mark}
;   Notes:   Flags: 0x01 extended, 0x10 injected, 0x80 released.
;
ReadKeyEvent(lParam) {
    flags := NumGet(lParam, 8, "uint")
    return {
        vk: NumGet(lParam, 0, "uint"),
        sc: NumGet(lParam, 4, "uint"),
        ext: (flags & 0x01) != 0,
        injected: (flags & 0x10) != 0,
        down: (flags & 0x80) = 0,
        time: NumGet(lParam, 12, "uint"),
        mark: NumGet(lParam, 16, "uptr")
    }
}

;
; InstallHook - install a low-level hook for the whole session
;
;   Args:    type - 13 keyboard, 14 mouse; callback(nCode, wParam, lParam)
;   Returns: a handle for Unhook, 0 on failure.
;
InstallHook(type, callback) {
    return DllCall("SetWindowsHookExW", "int", type, "ptr", callback,
        "ptr", DllCall("GetModuleHandleW", "ptr", 0, "ptr"), "uint", 0, "ptr")
}

;
; Unhook - remove a hook; 0 is ignored
;
Unhook(hook) {
    if hook
        DllCall("UnhookWindowsHookEx", "ptr", hook)
}

;
; NextHook - pass the event on to the next hook, unchanged
;
NextHook(nCode, wParam, lParam) {
    return DllCall("CallNextHookEx", "ptr", 0, "int", nCode, "uptr", wParam,
        "ptr", lParam, "ptr")
}
