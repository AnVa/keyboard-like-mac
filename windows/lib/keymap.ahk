; The window a left click on the tray icon opens: what each key is now.

;
; ShowKeyMap - the window with the bottom row and the main shortcuts
;
;   Args:    config - as ReadConfig returns it
;   Notes:   Built anew each time, from the config the remapper started with.
;            Text controls only, coloured with Background options; 0x200
;            (SS_CENTERIMAGE) centres the text vertically.
;
ShowKeyMap(config) {
    static window := ""
    if window
        window.Destroy()
    window := Gui("-MinimizeBox -MaximizeBox", "Keyboard like Mac: keys")
    window.OnEvent("Escape", (*) => window.Hide())
    window.BackColor := "FAFAFA"
    add(options, text, size := 11, weight := 400, color := "2E2E33") {
        window.SetFont("s" size " w" weight " c" color, "Segoe UI")
        window.Add("Text", options, text)
    }

    ; The bottom row: the key as printed on it, and what it is now.
    mac := config.mac
    rightAlt := config.keepAltGr ? "AltGr" : mac ? "Option" : "Command"
    row := mac
        ? [["fn", "fn"], ["control", "Control"], ["option", "Option"],
           ["command", "Command"], ["Space", "Space"], ["command", "Command"],
           ["option", rightAlt]]
        : [["Ctrl", "Control"], ["Win", "Option"], ["Alt", "Command"], ["Space", "Space"],
           ["Alt", rightAlt], ["Ctrl", config.keepRightCtrl ? "Ctrl" : "Option"]]
    width := Floor((620 - (row.Length - 1) * 6) / row.Length)
    for i, key in row {
        x := 20 + (i - 1) * (width + 6)
        add("x" x " y16 w" width " h30 Center 0x200 BackgroundE9E9EA", key[1], 11, 700)
        add("x" x " y48 w" width " h30 Center 0x200 BackgroundC6EBDA", key[2], 11, 700)
    }

    ; Shortcuts, named by the keys you press.
    cmd := mac ? "Command" : "Alt", opt := mac ? "Option" : "Win"
    control := mac ? "Control" : "Ctrl"
    arrows := " + " Chr(0x2190) " / " Chr(0x2192)
    rows := [
        [mac ? "fn (tap) / Option + Shift" : "Ctrl (tap)", "Switch input language"],
        [cmd " + C / V / X / Z", "Copy / paste / cut / undo"],
        [control " + C", "Terminal: stop the program"],
        [cmd " + Tab", "Switch applications"],
        [cmd " + Space", "Search (Start menu)"],
        [cmd " + Q / H", "Close window / minimize"],
        [cmd arrows, "Start / end of line"],
        [opt arrows, "Previous / next word"],
        [control arrows, "Previous / next desktop"],
        [cmd " + Shift + 3 / 4", "Screenshot: whole screen / area"],
        [cmd " + " control " + Q", "Lock screen"],
        [opt " + " cmd " (+ key)", "Windows key: alone = Start, with E = Explorer"]]
    for id, chord in config.fnKeys
        rows.Push(["Fn + " StrUpper(id), "As before: " ChordText(chord)])
    y := 96
    for line in rows {
        add("x20 y" y " w230 h24", line[1], 10, 700)
        add("x260 y" y " w380 h24", line[2], 10)
        y += 24
    }
    add("x20 y" (y + 10) " w620", "Backspace + Escape + Enter together switches the layout"
        " off at once.", 9, 400, "8C8C91")
    window.Show("w660 h" (y + 40))
}
