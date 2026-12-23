; Names and paths shared by the remapper and the installer.

global APP_NAME := "keyboard-like-mac"
global APP_TITLE := "Keyboard like Mac"
; ProgramW6432, not A_ProgramFiles: a 32-bit AutoHotkey would get
; "Program Files (x86)" there.
global APP_DIR := EnvGet("ProgramW6432") "\" APP_NAME
; The policy that turns Win+L off, see App.TakeOverLock.
global LOCK_POLICY_KEY := "HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\System"
global LOCK_POLICY := "DisableLockWorkstation"

; config.ini: the key test results and the options, written by the installer.
; state.ini: values to put back on uninstall, written by the remapper.
ConfigFile(dir) => dir "\config.ini"
StateFile(dir) => dir "\state.ini"

;
; ReadConfig - read config.ini
;
;   Returns: {mac (keyboard with Mac key order), keys, macKeys, keepAltGr,
;            keepRightCtrl, tapMs, fnKeys (Map "f6" -> "MS-s")}
;   Notes:   A missing file or value gives the defaults: the remapper still
;            works with a PC keyboard when config.ini is lost.
;
ReadConfig(file) {
    read := (section, defaults) => ReadKeys(file, section, defaults)
    fnKeys := Map()
    Loop 12
        if (chord := IniRead(file, "fnkeys", "f" A_Index, "")) != ""
            fnKeys["f" A_Index] := chord
    return {
        fnKeys: fnKeys,
        mac: IniRead(file, "layout", "type", "pc") = "mac",
        keys: read("keys", DefaultKeys()),
        macKeys: read("mackeys", DefaultMacKeys()),
        keepAltGr: IniRead(file, "layout", "keepAltGr", 0) = "1",
        keepRightCtrl: IniRead(file, "layout", "keepRightCtrl", 0) = "1",
        tapMs: Integer(IniRead(file, "layout", "tapMs", 200))
    }
}

;
; ReadKeys - read the key names of one section
;
;   Args:    defaults - Map(id -> key name); it also says which ids to read
;
ReadKeys(file, section, defaults) {
    keys := defaults.Clone()
    for id, fallback in defaults
        keys[id] := IniRead(file, section, id, fallback)
    return keys
}

;
; WriteConfig - write config.ini
;
;   Notes:   The PC and Mac keyboard results are kept next to each other, so
;            that switching the keyboard type does not lose the other one.
;            [fnkeys] is written anew: keys no longer kept must go.
;
WriteConfig(file, config) {
    for id, value in config.keys
        IniWrite(value, file, "keys", id)
    for id, value in config.macKeys
        IniWrite(value, file, "mackeys", id)
    IniWrite(config.mac ? "mac" : "pc", file, "layout", "type")
    IniWrite(config.keepAltGr ? 1 : 0, file, "layout", "keepAltGr")
    IniWrite(config.keepRightCtrl ? 1 : 0, file, "layout", "keepRightCtrl")
    IniWrite(config.tapMs, file, "layout", "tapMs")
    try IniDelete(file, "fnkeys")
    for id, chord in config.fnKeys
        IniWrite(chord, file, "fnkeys", id)
}

;
; SaveLockPolicy - remember the Win+L policy before it is changed
;
;   Notes:   Only the first time: after a crash the policy is still ours, and
;            saving it again would make "turned off" the value to restore.
;            "absent" means the value did not exist.
;
SaveLockPolicy(dir) {
    ini := StateFile(dir)
    if (IniRead(ini, "original", LOCK_POLICY, "") != "")
        return
    value := String(RegRead(LOCK_POLICY_KEY, LOCK_POLICY, "absent"))
    IniWrite(value, ini, "original", LOCK_POLICY)
    ; Read back: the policy must not be changed unless its value is safe.
    if (IniRead(ini, "original", LOCK_POLICY, "") != value)
        throw Error("Could not save " LOCK_POLICY " to " ini)
}

;
; TakeLockPolicy - save the Win+L policy, then turn Win+L off
;
;   Returns: true if Win+L is off now; false if the policy is left as it was
;            (saving it failed, or the registry refused the change).
;
TakeLockPolicy(dir) {
    try {
        SaveLockPolicy(dir)
        RegWrite(1, "REG_DWORD", LOCK_POLICY_KEY, LOCK_POLICY)
        return true
    }
    return false
}

;
; RestoreLockPolicy - put the saved Win+L policy back
;
;   Returns: true if the policy has its saved value now (or nothing was saved).
;
;   Notes:   The saved value is kept, not deleted: a later start takes the
;            policy over again and must not save its own value.
;
RestoreLockPolicy(dir) {
    saved := IniRead(StateFile(dir), "original", LOCK_POLICY, "")
    if (saved = "")
        return true
    try {
        if (saved = "absent")
            RegDelete(LOCK_POLICY_KEY, LOCK_POLICY)
        else
            RegWrite(Integer(saved), "REG_DWORD", LOCK_POLICY_KEY, LOCK_POLICY)
    }
    ; Read back: a write may fail without an error worth stopping for here,
    ; but the uninstaller must know.
    try
        return String(RegRead(LOCK_POLICY_KEY, LOCK_POLICY, "absent")) = saved
    return false
}

;
; UseAppIcon - the icon of the Linux version, for the tray and the windows
;
;   Notes:   icon.ico is made from linux/tools/icon.svg. The third argument
;            freezes it, so that pausing does not change it.
;
UseAppIcon() {
    if FileExist(A_ScriptDir "\icon.ico")
        TraySetIcon(A_ScriptDir "\icon.ico", , true)
}
