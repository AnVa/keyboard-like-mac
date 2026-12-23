; The guided key test without its window: physical key events go in, the
; current step and the measured key names come out. Each key is pressed alone
; (which code does it send?), then with a letter (does it stay held?).

; The window (installer.ahk) feeds it the events of its own keyboard hook,
; which swallows them, so that a test press does not reach any program.
class KeyTest {
    static Steps := [
        {id: "ctrl", side: "left", name: "Ctrl", label: "left Ctrl", letter: "c"},
        {id: "win", side: "left", name: "Win", label: "left Win", letter: "c"},
        {id: "alt", side: "left", name: "Alt", label: "left Alt", letter: "c"},
        {id: "ralt", side: "right", name: "Alt", label: "right Alt", letter: "m"},
        {id: "rctrl", side: "right", name: "Ctrl", label: "right Ctrl", letter: "m"}
    ]

    ; A keyboard with Mac key order.
    static MacSteps := [
        {id: "fn", side: "left", name: "fn", label: "fn", letter: "c"},
        {id: "ctrl", side: "left", name: "control", label: "control", letter: "c"},
        {id: "opt", side: "left", name: "option", label: "option", letter: "c"},
        {id: "cmd", side: "left", name: "command", label: "command", letter: "c"},
        {id: "rcmd", side: "right", name: "command", label: "right command", letter: "m"},
        {id: "ropt", side: "right", name: "option", label: "right option", letter: "m"}
    ]

    ;
    ; KeyTest - a new test
    ;
    ;   Args:    right - also test the keys right of the space bar; mac - the
    ;            keyboard has Mac key order
    ;
    __New(right := true, mac := false) {
        this.mac := mac
        this.steps := []
        for step in (mac ? KeyTest.MacSteps : KeyTest.Steps)
            if (right || step.side != "right")
                this.steps.Push(step)
        this.index := 1
        this.phase := "single"          ; single | combo
        this.keys := Map()              ; id -> key name, "" = no signal
        this.status := Map()            ; id -> text for the window
        this.message := ""
        this.down := Map()
        this.sequence := []
        this.confirmed := false
    }

    ; Done: all steps finished. Step: the current one.
    Done => this.index > this.steps.Length
    Step => this.steps[this.index]

    ;
    ; Prompt - what to press now, for the window
    ;
    Prompt() {
        if this.Done
            return "The key test is finished."
        s := this.Step
        if (this.phase = "single")
            return "Press the " s.label " key."
        return "Hold " s.label " and press " StrUpper(s.letter) "."
    }

    ;
    ; Key - one physical key event
    ;
    ;   Notes:   A step is decided when all keys are released again (Released):
    ;            some keys send several codes, and the first one down counts.
    ;
    Key(name, down) {
        if this.Done
            return
        if down {
            if this.down.Has(name)
                return                  ; auto-repeat
            this.down[name] := true
            this.sequence.Push(name)
            if (this.phase = "combo" && name = this.Step.letter
                    && this.down.Has(this.keys[this.Step.id]))
                this.confirmed := true
            return
        }
        if !this.down.Has(name)
            return
        this.down.Delete(name)
        if !this.down.Count
            this.Released()
    }

    ;
    ; Released - all keys are up: judge what was pressed
    ;
    ;   Notes:   Single phase: the first key down is the key of this step, unless
    ;            an earlier step found it already. Combo phase: the step passes
    ;            if the letter came while that key was still down.
    ;
    Released() {
        sequence := this.sequence
        this.sequence := []
        s := this.Step
        this.message := ""
        if (this.phase = "single") {
            name := sequence[1]
            for id, other in this.keys
                if (other = name) {
                    this.message := "That is the same key as before. Press " s.label "."
                    return
                }
            this.keys[s.id] := name
            this.status[s.id] := name
            this.phase := "combo"
        } else if this.confirmed {
            this.status[s.id] := this.keys[s.id] " OK"
            this.Advance()
        } else
            this.message := "The combination was not seen, try again or click Skip."
    }

    ;
    ; Skip - the user clicked Skip
    ;
    ;   Notes:   Skipped in the single phase, the key sends nothing ("no signal"),
    ;            and the layout leaves it alone. Skipped in the combo phase, the
    ;            key found in the single phase is kept.
    ;
    Skip() {
        if this.Done
            return
        s := this.Step
        this.message := ""
        this.down := Map(), this.sequence := []
        if (this.phase = "single") {
            this.keys[s.id] := ""
            this.status[s.id] := "no signal"
        }
        this.Advance()
    }

    ;
    ; Advance - go to the next step
    ;
    Advance() {
        this.index++
        this.phase := "single"
        this.confirmed := false
    }
}

; The extra functions of F1..F12, pressed with Fn. Windows never sees Fn, only
; what the keyboard sends instead. Only a shortcut with Ctrl, Alt or Win is
; changed by the layout, so only those are remembered. Each key is pressed
; twice: the second press switches back what the first one changed (touchpad,
; sound) and records nothing.
class FnTest {
    ;
    ; FnTest - a new test
    ;
    ;   Args:    kept - the chords remembered before, Map("f6" -> "MS-s")
    ;
    __New(kept := Map()) {
        this.kept := kept.Clone()
        this.index := 1
        this.again := false             ; waiting for the second press
        this.status := Map()            ; "f1" -> "kept" | "works" | "none"
        this.down := Map()
        this.sequence := []
    }

    ; Done: F1..F12 finished. Id: the current key, "f1".."f12".
    Done => this.index > 12
    Id => "f" this.index

    ;
    ; Key - one physical key event
    ;
    ;   Notes:   What a key sends is collected in sequence until a key that is
    ;            not a modifier is released; its modifiers then make the chord.
    ;
    Key(name, down) {
        if this.Done
            return
        if down {
            if !this.down.Has(name) {
                this.down[name] := true
                this.sequence.Push(name)
            }
            return
        }
        if !this.down.Has(name)
            return
        this.down.Delete(name)
        ; The key that is not a modifier completes the shortcut when it is
        ; released: some keys never send the release of Win.
        if (ModLetters([name]) != "") {
            if !this.down.Count
                this.sequence := []     ; a modifier alone says nothing
            return
        }
        mods := ModLetters(this.sequence)
        this.sequence := []
        for held in this.down           ; still down for the next key
            this.sequence.Push(held)
        if this.again {
            this.Advance()
            return
        }
        if this.kept.Has(this.Id)
            this.kept.Delete(this.Id)
        if RegExMatch(mods, "[CAM]") {
            this.kept[this.Id] := mods "-" name
            this.status[this.Id] := "kept"
        } else
            this.status[this.Id] := "works"
        this.again := true
    }

    ;
    ; Skip - the user clicked Skip, or the key does nothing
    ;
    Skip() {
        if this.Done
            return
        this.down := Map(), this.sequence := []
        if !this.again {                ; else the first press stays recorded
            if this.kept.Has(this.Id)
                this.kept.Delete(this.Id)
            this.status[this.Id] := "none"
        }
        this.Advance()
    }

    ;
    ; Advance - go to the next key
    ;
    Advance() {
        this.again := false
        this.index++
    }
}