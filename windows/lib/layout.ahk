; The Mac layout as a state machine, without any system calls: key events go in,
; the events to send come out. It is the Windows counterpart of
; generate_config in linux/install.sh, and follows keyd's layer rules:
;  - a binding in a layer is sent without that layer's modifier, other held
;    modifiers are kept;
;  - a composite layer (two or three held together) wins over single layers;
;  - an unbound key is sent with the modifiers of all held layers.
;
; Keys are named as in keyd (leftcontrol, leftmeta, a, pageup, ...) and mean
; physical positions. An output is {k: name, d: 1 | 0} or {action: name};
; the key "mask" is an unused key that stops a released Alt or Win from
; opening a menu.

; How a key event flows through Layout:
;   Key() sorts the event: Shift (ShiftKey), a key with a role (ModifierKey)
;   or any other key (KeyDown / KeyUp). Held keys with a role are "layers".
;   For an ordinary key, Lookup() finds the binding of the held layers; the
;   chord is then sent with Sync() pressing and releasing virtual modifiers
;   so that exactly the chord's modifiers are down in the output.
;   "Physical" means what the keyboard does, "virtual" (virt) what Windows
;   is told; the two differ most of the time.
class Layout {
    ; Modifier that each layer adds to keys without a binding of their own.
    ; "switch" is Command after Cmd+Tab: it acts as Alt until released.
    ; "fn" is the Fn key of a keyboard with Mac key order; it adds no modifier.
    static LayerMods := Map("control", "C", "cmd", "C", "opt", "A", "switch", "A", "fn", "")

    static ModKeys := [["C", "leftcontrol"], ["A", "leftalt"], ["M", "leftmeta"]]

    ;
    ; Bindings - the Mac shortcuts, by layer
    ;
    ;   Returns: [{layers, shift, map}, ...]: map is key -> binding value; a binding
    ;            applies when all its layers are held, and with shift: true only
    ;            when Shift is held too.
    ;   Notes:   Binding values: "C-S-v" is a chord, several chords separated by a
    ;            space are a macro, "!name" is an action and "?name" depends on the
    ;            window (see KeyDown). The order matters: see Lookup.
    ;            Keep it in step with generate_config in linux/install.sh.
    ;
    static Bindings() {
        cmd := Map(
            "c", "?copy", "v", "?paste",
            "tab", "!switch", "grave", "!samewindow",
            "left", "home", "right", "end", "up", "C-home", "down", "C-end",
            "backspace", "?linestart", "delete", "S-end delete",
            "space", "leftmeta",           ; Start menu / search (Spotlight)
            "q", "A-f4", "h", "!minimize", "m", "!minimize")
        opt := Map(
            "left", "C-left", "right", "C-right",
            "backspace", "C-backspace", "delete", "C-delete")
        cmdShift := Map(
            "3", "M-print",                ; whole screen, saved to Pictures
            "4", "M-S-s", "5", "M-S-s",    ; Snipping Tool
            "c", "C-S-c", "v", "C-S-v")
        cmdOpt := Map(
            "left", "C-pageup", "right", "C-pagedown",
            "esc", "C-S-esc",              ; Task Manager (Force Quit)
            "i", "C-S-i",
            "l", "!lock")                  ; an injected Win+L does not lock
        ; Win+Alt+key = the PC's Win+key.
        for key in StrSplit("abcdefghjkmnopqrstuvwxyz0123456789")
            cmdOpt[key] := "M-" key
        return [
            ; Composite layers first, the ones with more keys before the others.
            {layers: ["cmd", "opt"], shift: true, map: Map("s", "M-S-s")},
            {layers: ["control", "cmd"], shift: false, map: Map("q", "!lock", "f", "f11")},
            {layers: ["cmd", "opt"], shift: false, map: cmdOpt},
            {layers: ["cmd"], shift: true, map: cmdShift},
            {layers: ["cmd"], shift: false, map: cmd},
            {layers: ["opt"], shift: false, map: opt},
            ; Fn+Ctrl+arrows tile windows (Win+arrows), Fn alone navigates.
            {layers: ["control", "fn"], shift: false, map: Map(
                "left", "M-left", "right", "M-right", "up", "M-up", "down", "M-down")},
            {layers: ["fn"], shift: false, map: Map("left", "home", "right", "end",
                "up", "pageup", "down", "pagedown", "backspace", "delete")},
            ; Control+arrows: virtual desktops and Task View (Spaces, Mission
            ; Control). Everything else is plain Ctrl+key.
            {layers: ["control"], shift: false, map: Map(
                "left", "C-M-left", "right", "C-M-right", "up", "M-tab")}
        ]
    }

    ; roles: Map(physical key -> "control" | "cmd" | "opt" | "fn")
    ; context: object with Terminal() and IsFileList()
    ; tapMs: a modifier released sooner than this after its press is a tap
    ; tapLayer: the key whose tap switches the input language, Control on a PC
    ; keyboard and Fn on one with Mac key order.
    ; keep: Map of chords ("MS-s") that extra keys of the keyboard send; they
    ; reach Windows as they are (see the Fn keys step of the installer).
    __New(roles, context, tapMs := 200, tapLayer := "control", keep := Map()) {
        this.keep := keep
        this.tapLayer := tapLayer
        this.roles := roles
        this.context := context
        this.tapMs := tapMs
        this.bindings := Layout.Bindings()
        this.Clear()
    }

    ;
    ; Clear - forget all state, as if no key were down
    ;
    Clear() {
        this.held := []             ; modifier keys down: {key, layer}, oldest first
        this.shifts := Map()        ; physical Shift keys down
        this.virt := Map()          ; modifiers that are down in the output
        this.used := Map()          ; Alt / Win of those, pressed with another key
        this.keys := Map()          ; other keys down: name -> what was sent
        this.order := []            ; the same keys, oldest first
        this.tap := ""              ; a pending tap: {key, kind, time}
        this.sticky := []           ; modifiers of a kept chord, still down
        this.out := []
    }

    ;
    ; Key - one physical key event
    ;
    ;   Args:    name - the key, as KeyName gives it; down - pressed or released;
    ;            time - the event time in ms
    ;   Returns: the events to send, see the top of this file.
    ;
    Key(name, down, time) {
        this.out := []
        ; An extra key may send Win down and never Win up (ASUS Fn+F9 sends
        ; Win+P like that): the next ordinary key must not get that Win.
        if (down && this.sticky.Length && name != "leftshift" && name != "rightshift"
                && !this.keys.Has(name) && !this.keep.Has(this.Mods() "-" name))
            this.Forget()
        if (name = "leftshift" || name = "rightshift")
            this.ShiftKey(name, down)
        else if (this.roles.Has(name))
            this.ModifierKey(name, down, time)
        else if (down)
            this.KeyDown(name)
        else
            this.KeyUp(name)
        return this.out
    }

    ;
    ; Mouse - a mouse button or the wheel was used
    ;
    ;   Notes:   The modifier is being used, not tapped: Ctrl+click must not
    ;            switch the input language.
    ;
    Mouse() {
        this.tap := ""
    }

    ;
    ; Reset - release everything, e.g. when the screen is locked
    ;
    ;   Returns: the release events for what is down in the output.
    ;
    Reset() {
        this.out := []
        for name, entry in this.keys
            if (entry.send != "")
                this.Emit(entry.send, 0)
        this.Sync("")
        for name in this.shifts
            if this.virt.Has(name)
                this.Emit(name, 0)
        out := this.out
        this.Clear()
        return out
    }

    ; --- internals -----------------------------------------------------------

    ;
    ; Emit - add one key event to the output
    ;
    ;   Notes:   Also tracks whether Alt or Win was "used": pressed together with
    ;            another key. Releasing an unused Alt or Win opens a menu (the
    ;            Start menu, a menu bar), so Sync sends the mask key first.
    ;
    Emit(key, down) {
        if down {
            if (key = "leftalt" || key = "leftmeta") {
                if this.used.Has(key)
                    this.used.Delete(key)
            } else if (key != "mask" && ModLetters([key]) = "") {
                for modifier in ["leftalt", "leftmeta"]
                    if this.virt.Has(modifier)
                        this.used[modifier] := true
            }
        }
        this.out.Push({k: key, d: down ? 1 : 0})
    }

    ;
    ; ShiftKey - Shift is passed on as it is
    ;
    ;   Notes:   It never gets a role; it is remembered so that bindings with
    ;            shift: true and the chords can see it.
    ;
    ShiftKey(name, down) {
        if down {
            this.tap := this.shifts.Has(name) ? this.tap : ""
            this.shifts[name] := true
            this.virt[name] := true
            this.Emit(name, 1)
        } else {
            if this.shifts.Has(name)
                this.shifts.Delete(name)
            ; Also passed on when Shift was pressed before the script started.
            if this.virt.Has(name)
                this.virt.Delete(name)
            this.Emit(name, 0)
        }
    }

    ;
    ; HeldIndex - position of a held modifier key in held, 0 if it is not held
    ;
    HeldIndex(name) {
        for i, h in this.held
            if (h.key = name)
                return i
        return 0
    }

    ;
    ; HasLayer - whether any held key has this role
    ;
    HasLayer(layer) {
        for h in this.held
            if (h.layer = layer)
                return true
        return false
    }

    ;
    ; BaseMods - the modifiers of the held layers, and Shift
    ;
    ;   Args:    skip - ",layer,layer," layers to leave out (those a binding uses);
    ;            shift - add S when a Shift is down
    ;   Returns: modifier letters, such as "CS".
    ;
    BaseMods(skip := "", shift := true) {
        mods := ""
        for h in this.held {
            if (skip != "" && InStr(skip, "," h.layer ","))
                continue
            modifier := Layout.LayerMods[h.layer]
            if (modifier != "" && !InStr(mods, modifier))
                mods .= modifier
        }
        if (shift && this.shifts.Count)
            mods .= "S"
        return mods
    }

    ;
    ; Sync - press and release virtual modifiers until exactly `want` is down
    ;
    ;   Args:    want - modifier letters (C, A, M, S); mask - allow the mask key
    ;   Notes:   Releases come first, then presses, so that no unwanted chord
    ;            appears in between (Ctrl+Alt is AltGr on many layouts). Shift
    ;            follows the physical Shift keys when they are down, so that a
    ;            held Shift keeps its side.
    ;
    Sync(want, mask := true) {
        masked := false
        for pair in Layout.ModKeys {
            modifier := pair[1], key := pair[2]
            if (this.virt.Has(key) && !InStr(want, modifier)) {
                ; Only a lone Alt or Win opens a menu. The mask is a key press
                ; too, and closes overlays such as NVIDIA's (Alt+Z).
                if (mask && !masked && !this.used.Has(key)
                        && (modifier = "A" || modifier = "M")) {
                    this.Emit("mask", 1), this.Emit("mask", 0)
                    masked := true
                }
                this.Emit(key, 0)
                this.virt.Delete(key)
            }
        }
        if !InStr(want, "S") {
            for key in ["leftshift", "rightshift"]
                if this.virt.Has(key) {
                    this.Emit(key, 0)
                    this.virt.Delete(key)
                }
        }
        for pair in Layout.ModKeys {
            modifier := pair[1], key := pair[2]
            if (InStr(want, modifier) && !this.virt.Has(key)) {
                this.Emit(key, 1)
                this.virt[key] := true
            }
        }
        if InStr(want, "S") {
            if this.shifts.Count {
                for key in this.shifts
                    if !this.virt.Has(key) {
                        this.Emit(key, 1)
                        this.virt[key] := true
                    }
            } else if !this.virt.Has("leftshift") {
                this.Emit("leftshift", 1)
                this.virt["leftshift"] := true
            }
        }
    }

    ;
    ; Wanted - the modifiers that should be down now
    ;
    ;   Returns: those of the last remapped key that is still down, otherwise
    ;            those of the held layers.
    ;   Notes:   Two keys can be held with different chords (Cmd+Left and a plain
    ;            letter): the newest decides.
    ;
    Wanted() {
        i := this.order.Length
        while (i > 0) {
            entry := this.keys[this.order[i]]
            if entry.HasOwnProp("mods")
                return entry.mods
            i--
        }
        return this.BaseMods()
    }

    ;
    ; DropOverrides - forget the chords of keys that are down
    ;
    ;   Notes:   A change of the held modifiers takes effect also for keys that
    ;            are down (their auto-repeat then follows the new modifiers).
    ;
    DropOverrides() {
        for name, entry in this.keys
            if entry.HasOwnProp("mods")
                entry.DeleteProp("mods")
    }

    ;
    ; ModifierKey - a key with a role pressed or released
    ;
    ;   Notes:   A press adds a layer and may start a tap: the tap layer alone
    ;            (Ctrl tap = next input language), or Option and Command pressed
    ;            one after the other (= the PC's Win key). A release ends the
    ;            layer and fires the tap if no other key came in between and it
    ;            was quick enough (tapMs).
    ;
    ModifierKey(name, down, time) {
        index := this.HeldIndex(name)
        if down {
            if index                        ; auto-repeat
                return
            layer := this.roles[name]
            alone := !this.order.Length && !this.held.Length
            this.tap := ""
            if (layer = this.tapLayer && !this.order.Length
                    && !this.HasLayer("cmd") && !this.HasLayer("opt"))
                this.tap := {key: name, kind: "switch", time: time}
            else if (!this.order.Length && this.held.Length = 1
                    && this.PairTap(this.held[1].key, name))
                this.tap := {key: name, kind: "win", time: time}
            this.held.Push({key: name, layer: layer})
            this.DropOverrides()
            this.Sync(this.BaseMods())
            return
        }
        if !index {                         ; pressed before the script started
            this.Emit(name, 0)
            return
        }
        layer := this.held[index].layer
        this.sticky := []
        this.held.RemoveAt(index)
        this.DropOverrides()
        tap := this.tap
        if (tap != "" && tap.key = name)
            this.tap := ""
        fire := tap != "" && tap.key = name && time - tap.time < this.tapMs
        if (fire && tap.kind = "win") {
            ; Option+Command tapped together: a tap of the PC's Win key.
            this.Sync("")
            this.Emit("leftmeta", 1), this.Emit("leftmeta", 0)
        }
        ; Releasing Alt after Cmd+Tab picks the window: no mask then.
        this.Sync(this.BaseMods(), layer != "switch")
        if (fire && tap.kind = "switch") {
            ; Ctrl tapped alone: next input language (Win+Space).
            this.Emit("leftmeta", 1), this.Emit("space", 1)
            this.Emit("space", 0), this.Emit("leftmeta", 0)
        }
    }

    ;
    ; PairTap - whether two keys are left Option and left Command
    ;
    ;   Notes:   Pressed one after the other and tapped together they send a tap
    ;            of the PC's Win key (the Start menu).
    ;
    PairTap(first, second) {
        a := this.roles[first], b := this.roles[second]
        if !((a = "cmd" && b = "opt") || (a = "opt" && b = "cmd"))
            return false
        return !InStr(first, "right") && !InStr(second, "right")
    }

    ;
    ; Lookup - the binding of a key for the layers held now
    ;
    ;   Returns: {value, skip, shift}, or "" when no binding applies; skip lists
    ;            the layers the binding consumes, as BaseMods takes them.
    ;   Notes:   A composite binding (several layers, or one with Shift) wins as
    ;            soon as it matches: Bindings lists them first. Between single
    ;            layers the most recently pressed one wins.
    ;
    Lookup(name) {
        single := ""
        singleAt := 0
        for b in this.bindings {
            if (!b.map.Has(name) || (b.shift && !this.shifts.Count))
                continue
            at := 0
            for layer in b.layers {
                found := 0
                for i, h in this.held
                    if (h.layer = layer)
                        found := i
                if !found {
                    at := 0
                    break
                }
                at := Max(at, found)
            }
            if !at
                continue
            skip := ","
            for layer in b.layers
                skip .= layer ","
            hit := {value: b.map[name], skip: skip, shift: b.shift}
            if (b.layers.Length > 1 || b.shift)
                return hit
            ; Between single layers the most recently pressed one wins.
            if (at > singleAt)
                single := hit, singleAt := at
        }
        return single
    }

    ;
    ; Chord - split a binding chord into its key and modifiers
    ;
    ;   Args:    text - "C-S-v"; kept - modifiers of held layers that stay down
    ;   Returns: {key: "v", mods: "CS" plus kept}
    ;
    Chord(text, kept) {
        parts := StrSplit(text, "-")
        key := parts.Pop()
        mods := kept
        for p in parts
            if !InStr(mods, p)
                mods .= p
        return {key: key, mods: mods}
    }

    ;
    ; KeyDown - an ordinary key pressed
    ;
    ;   Notes:   Unbound keys get the modifiers of all held layers. A bound key
    ;            sends its chord, macro or action. Auto-repeat sends the same
    ;            thing again, not a new lookup: the layers may have changed.
    ;            Cmd+Tab turns Command into the "switch" layer (Alt), so that the
    ;            window switcher stays open until Command is released.
    ;
    KeyDown(name) {
        if this.keys.Has(name) {            ; auto-repeat
            entry := this.keys[name]
            if (entry.send != "") {
                this.Sync(entry.HasOwnProp("chord") ? entry.chord : this.Wanted())
                this.Emit(entry.send, 1)
            } else if entry.HasOwnProp("macro")
                this.RunMacro(entry.macro, entry.kept)
            return
        }
        this.tap := ""
        if (this.keep.Count && this.KeepChord(name))
            return
        hit := this.Lookup(name)
        if (hit = "") {
            this.Sync(this.BaseMods())
            this.Remember(name, {send: name})
            this.Emit(name, 1)
            return
        }
        value := hit.value
        if (value = "?copy" || value = "?paste") {
            copy := value = "?copy"
            kind := this.context.Terminal()
            value := kind = "insert" ? (copy ? "C-insert" : "S-insert")
                : kind = "shift" ? (copy ? "C-S-c" : "C-S-v")
                : (copy ? "C-c" : "C-v")
        } else if (value = "?linestart")
            value := this.context.IsFileList() ? "delete" : "S-home backspace"
        kept := this.BaseMods(hit.skip, !hit.shift)

        if (value = "!switch") {
            for h in this.held
                if (h.layer = "cmd")
                    h.layer := "switch"
            this.DropOverrides()
            this.Sync(this.BaseMods())
            this.Remember(name, {send: name})
            this.Emit(name, 1)
        } else if (SubStr(value, 1, 1) = "!") {
            this.Remember(name, {send: ""})
            this.out.Push({action: SubStr(value, 2)
                (value = "!samewindow" && this.shifts.Count ? "-back" : "")})
        } else if (value = "leftmeta" || InStr(value, " ")) {
            this.Remember(name, {send: "", macro: value, kept: kept})
            this.RunMacro(value, kept)
        } else {
            chord := this.Chord(value, kept)
            this.Sync(chord.mods)
            this.Remember(name, {send: chord.key, mods: chord.mods})
            this.Emit(chord.key, 1)
        }
    }

    ;
    ; KeepChord - pass on a chord that an extra key sends
    ;
    ;   Returns: true when the key completed such a chord and was handled.
    ;   Notes:   Sent with the modifiers that are physically down, not with their
    ;            Mac roles. Win+L is special: an injected Win+L does not lock, so
    ;            it becomes the lock action.
    ;
    KeepChord(name) {
        mods := this.Mods()
        if !this.keep.Has(mods "-" name)
            return false
        if (mods = "M" && name = "l") {     ; an injected Win+L does not lock
            this.Remember(name, {send: ""})
            this.out.Push({action: "lock"})
        } else {
            ; Not undone when the key is released: only when the modifiers are.
            this.Sync(mods)
            this.Remember(name, {send: name, chord: mods})
            this.Emit(name, 1)
            this.sticky := []
            for h in this.held
                this.sticky.Push(h.key)
        }
        return true
    }

    ;
    ; Mods - the modifiers that are physically down, without their Mac roles
    ;
    ;   Returns: modifier letters, such as "MS".
    ;
    Mods() {
        down := []
        for h in this.held
            down.Push(h.key)
        for key in this.shifts
            down.Push(key)
        for key in this.order
            down.Push(key)
        return ModLetters(down)
    }

    ;
    ; Forget - drop the modifiers of a kept chord that were never released
    ;
    ;   Notes:   See Key: an extra key may send Win down and never Win up.
    ;
    Forget() {
        for name in this.sticky
            if (i := this.HeldIndex(name))
                this.held.RemoveAt(i)
        this.sticky := []
        this.DropOverrides()
        this.Sync(this.BaseMods())
    }

    ;
    ; RunMacro - send several chords one after another
    ;
    ;   Args:    value - chords separated by spaces ("S-end delete")
    ;
    RunMacro(value, kept) {
        for step in StrSplit(value, " ") {
            chord := this.Chord(step, kept)
            this.Sync(chord.mods)
            this.Emit(chord.key, 1), this.Emit(chord.key, 0)
        }
        this.Sync(this.Wanted())
    }

    ;
    ; Remember - note a key that is down and what was sent for it
    ;
    ;   Args:    entry - {send: key sent ("" if none), mods?, macro?, chord?}
    ;
    Remember(name, entry) {
        this.keys[name] := entry
        this.order.Push(name)
    }

    ;
    ; KeyUp - an ordinary key released
    ;
    ;   Notes:   Releases what its press sent; the modifiers go back to what the
    ;            remaining keys want.
    ;
    KeyUp(name) {
        if !this.keys.Has(name) {           ; pressed before the script started
            this.Emit(name, 0)
            return
        }
        entry := this.keys.Delete(name)
        for i, key in this.order
            if (key = name) {
                this.order.RemoveAt(i)
                break
            }
        if (entry.send != "")
            this.Emit(entry.send, 0)
        if entry.HasOwnProp("mods")
            this.Sync(this.Wanted())
    }
}

;
; ModLetters - the modifiers among the key names
;
;   Returns: letters, always in the order C, A, M, S (the order of chords in
;            config.ini).
;
ModLetters(names) {
    static letters := Map("leftcontrol", "C", "rightcontrol", "C", "leftalt", "A",
        "rightalt", "A", "leftmeta", "M", "rightmeta", "M", "leftshift", "S",
        "rightshift", "S")
    found := ""
    for name in names
        if letters.Has(name)
            found .= letters[name]
    mods := ""
    for letter in ["C", "A", "M", "S"]
        if InStr(found, letter, true)
            mods .= letter
    return mods
}

;
; ChordText - a chord for people: "MS-s" -> "Win+Shift+S"
;
ChordText(chord) {
    parts := StrSplit(chord, "-", , 2)
    text := ""
    for pair in [["C", "Ctrl+"], ["A", "Alt+"], ["M", "Win+"], ["S", "Shift+"]]
        if InStr(parts[1], pair[1], true)
            text .= pair[2]
    return text StrUpper(parts[2])
}

;
; LayoutRoles - the role of each physical key
;
;   Args:    keys - Map with ctrl, win, alt, ralt, rctrl (PC) or fn, ctrl,
;            opt, cmd, rcmd, ropt (Mac key order) -> key name ("" = leave
;            alone), as measured by the key test; keepAltGr, keepRightCtrl -
;            leave those keys alone; mac - the keyboard has Mac key order
;   Returns: Map(key name -> role), as Layout takes it.
;
LayoutRoles(keys, keepAltGr := false, keepRightCtrl := false, mac := false) {
    roles := Map()
    pairs := mac
        ? [["fn", "fn"], ["ctrl", "control"], ["opt", "opt"], ["cmd", "cmd"],
           ["rcmd", "cmd"], ["ropt", "opt"]]
        : [["ctrl", "control"], ["win", "opt"], ["alt", "cmd"], ["ralt", "cmd"],
           ["rctrl", "opt"]]
    for pair in pairs {
        id := pair[1]
        ; AltGr is the right Alt of a PC keyboard, the right Option of a Mac one.
        if ((id = (mac ? "ropt" : "ralt") && keepAltGr)
                || (!mac && id = "rctrl" && keepRightCtrl))
            continue
        if (keys.Has(id) && keys[id] != "")
            roles[keys[id]] := pair[2]
    }
    return roles
}

;
; DefaultKeys - what Windows gets from the modifier keys of a PC keyboard
;
;   Notes:   Used when the key test was skipped.
;
DefaultKeys() {
    return Map("ctrl", "leftcontrol", "win", "leftmeta", "alt", "leftalt",
               "ralt", "rightalt", "rctrl", "rightcontrol")
}

;
; DefaultMacKeys - what Windows gets from a keyboard with Mac key order
;
;   Notes:   Fn usually sends nothing Windows can see.
;
DefaultMacKeys() {
    return Map("fn", "", "ctrl", "leftcontrol", "opt", "leftalt", "cmd", "leftmeta",
               "rcmd", "rightmeta", "ropt", "rightalt")
}
