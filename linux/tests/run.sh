#!/usr/bin/env bash
#
# Offline tests: no root, no keyboard, nothing is installed.
#
# 1. Builds keyd and its test-io harness in a temporary directory.
# 2. Generates the keyd configs with install.sh --print-config.
# 3. Validates them with "keyd check".
# 4. Replays the key sequences in tests/<mode>/*.t (pc, apple, migrate)
#    through the keyd engine and compares the emitted keys with the expected output.
#
# Test file format (keyd's own): input events, an empty line, expected output.
#
# Usage: tests/run.sh            (set KEYD_SRC=/path/to/keyd to reuse a checkout)

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"

#
# pinned - read a constant from install.sh
#
#   Args:    $1  name of a readonly constant set to a plain string
#   Output:  its value.
#   Notes:   install.sh is the only place with the keyd version, commit and
#            URL: it must work as a single file, so they cannot be in a file
#            of their own. The tests stop if a constant is not found.
#
pinned() {
    local value
    value="$(sed -n "s/^readonly $1=\"\([^\"\$]*\)\".*/\1/p" "$root/install.sh")"
    [[ -n $value ]] || { echo "$1 not found in install.sh" >&2; exit 1; }
    echo "$value"
}

keyd_repo="$(pinned KEYD_REPO)"
keyd_pinned_version="$(pinned KEYD_PINNED_VERSION)"
keyd_pinned_commit="$(pinned KEYD_PINNED_COMMIT)"
keyd_version="${KEYD_VERSION:-$keyd_pinned_version}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

src="${KEYD_SRC:-}"
if [[ -z $src ]]; then
    src="$work/keyd"
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$keyd_version" \
        "$keyd_repo" "$src"
    # Test the very commit install.sh builds, also if the tag was moved.
    if [[ $keyd_version == "$keyd_pinned_version" \
          && $(git -C "$src" rev-parse HEAD) != "$keyd_pinned_commit" ]]; then
        echo "keyd $keyd_version is not the expected commit $keyd_pinned_commit" >&2
        exit 1
    fi
fi

make -C "$src" >/dev/null
# test-io is keyd's own test harness: it loads a config, feeds it the input
# events of a .t file and compares what keyd would send. Its build is noisy
# and may report errors for parts we do not need: the binary decides.
make -C "$src" test-io >/dev/null 2>&1 || true
[[ -x $src/bin/test-io ]] || { echo "failed to build keyd test-io" >&2; exit 1; }

#
# part - write the N-th file of --print-config output to OUT
#
#   Args:    $1 - the output of install.sh --print-config, where every
#            planned file follows a "### <path>" line; $2 - N, from 1;
#            $3 - OUT
#
part() {
    awk -v n="$2" '/^### / { i++; next } i == n' "$1" >"$3"
}

# A missing keycodes file means standard key codes (ignores a local keycodes.txt).
# An empty hid_apple parameter directory means "no key swaps in the kernel".
nokc=(--keycodes "$work/none.txt")
nob=(--backup-file "$work/no-backup.txt")   # ignore a local backup.txt
mkdir -p "$work/hid_apple"
export HID_APPLE_PARAMS="$work/hid_apple"
export XKB_SOURCES="[('xkb', 'us')]"   # not the input sources of this machine
#
# plan - run install.sh --print-config with ARGS
#
#   Args:    $1 - NAME: $work/NAME.txt gets the whole output, NAME.conf its
#            first file (the PC keyboard config); the rest - ARGS
#   Notes:   An XKB_SOURCES=... in front of a call applies to that call only.
#
plan() {   # plan NAME ARGS...: print the configs; NAME.conf = the main one
    local name="$1"; shift
    bash "$root/install.sh" --print-config "${nob[@]}" "$@" >"$work/$name.txt"
    part "$work/$name.txt" 1 "$work/$name.conf"
}
plan pc "${nokc[@]}"
plan altgr "${nokc[@]}" --keep-altgr --keep-right-ctrl
plan noapple "${nokc[@]}" --no-apple

# Apple keyboards: a third file with Mac key order.
part "$work/pc.txt" 2 "$work/apple.conf"
if grep -q '^### .*keyboard-like-mac-apple.conf$' "$work/pc.txt" \
    && grep -qx 'k:05ac' "$work/apple.conf" && grep -qx 'k:004c' "$work/apple.conf" \
    && grep -q '^fn = overload(macfn, M-space)$' "$work/apple.conf" \
    && ! grep -q 'macfn' "$work/pc.conf" \
    && grep -q '^leftmeta = layer(cmd)$' "$work/apple.conf" \
    && [[ $(grep -c '^### ' "$work/noapple.txt") -eq 1 ]]; then
    echo "ok   Apple keyboards get their own config (and --no-apple drops it)"
else
    echo "FAIL Apple keyboard config"; cat "$work/pc.txt"; failed_kc=1
fi

# Cmd shortcuts follow the letters of the layout; AltGr is kept when needed.
XKB_SOURCES="[('xkb', 'ru'), ('xkb', 'fr')]" plan azerty "${nokc[@]}"
XKB_SOURCES="[('xkb', 'us+dvorak')]" plan dvorak "${nokc[@]}"
XKB_SOURCES="[('xkb', 'us+colemak')]" plan colemak "${nokc[@]}"
XKB_SOURCES="[('xkb', 'de')]" plan german "${nokc[@]}" --no-keep-altgr
XKB_SOURCES="[('xkb', 'pl')]" plan polish "${nokc[@]}"
XKB_SOURCES="[('xkb', 'fr+bepo')]" plan bepo "${nokc[@]}"
XKB_SOURCES="[('xkb', 'us+workman')]" plan workman "${nokc[@]}"
# German, Spanish and French: y / z are swapped on German only, and your own
# shortcuts on punctuation stay on the key that types it (French: minus is on 6).
# A backup.txt as install.sh writes it: tab-separated, $'...' for the tabs.
printf '%s\n' "created=test" "applied=test" \
    $'gnome\torg.gnome.desktop.input-sources\txkb-options\t[\'ctrl:swap_lalt_lctl\']' \
    $'binding\tcustom0\t<Alt>z' \
    $'binding\tcustom1\t<Alt>minus' \
    $'binding\tcustom2\t<Alt>apostrophe' >"$work/backup-intl.txt"
for layout in de es fr; do
    XKB_SOURCES="[('xkb', '$layout')]" bash "$root/install.sh" --print-config "${nokc[@]}" \
        --backup-file "$work/backup-intl.txt" >"$work/intl-$layout.txt" 2>/dev/null
    part "$work/intl-$layout.txt" 1 "$work/intl-$layout.conf"
done
if grep -q '^y = A-y$' "$work/intl-de.conf" && grep -q '^slash = A-slash$' "$work/intl-de.conf" \
    && ! grep -q '^apostrophe = ' "$work/intl-de.conf" \
    && grep -q '^z = A-z$' "$work/intl-es.conf" && grep -q '^slash = A-slash$' "$work/intl-es.conf" \
    && grep -q '^minus = A-minus$' "$work/intl-es.conf" \
    && grep -q '^6 = A-6$' "$work/intl-fr.conf" \
    && grep -q '^rightalt = layer(cmd)$' "$work/pc.conf" \
    && ! grep -q '^rightalt' "$work/intl-de.conf" && ! grep -q '^rightalt' "$work/intl-es.conf"; then
    echo "ok   German, Spanish and French layouts"
else
    echo "FAIL German, Spanish or French layout"; cat "$work"/intl-*.conf; failed_kc=1
fi

if grep -q '^a = A-f4$' "$work/azerty.conf" && ! grep -q '^q = A-f4$' "$work/azerty.conf" \
    && grep -q '^x = A-f4$' "$work/dvorak.conf" \
    && grep -q '^i = C-insert$' "$work/dvorak.conf" \
    && grep -q '^dot = S-insert$' "$work/dvorak.conf" \
    && grep -q '^q = A-f4$' "$work/colemak.conf" \
    && grep -q '^u = M-u$' "$work/colemak.conf" \
    && grep -q '^m = A-f4$' "$work/bepo.conf" \
    && grep -q '^w = M-w$' "$work/workman.conf" \
    && grep -q '^rightalt = layer(cmd)$' "$work/german.conf" \
    && ! grep -q '^rightalt' "$work/polish.conf" \
    && grep -q '^rightalt = layer(cmd)$' "$work/pc.conf"; then
    echo "ok   letters of AZERTY, Dvorak, BEPO and others; AltGr detection"
else
    echo "FAIL letters or AltGr detection"; cat "$work/dvorak.conf"; failed_kc=1
fi

# hid_apple swap_opt_cmd=1 swaps Option and Command in the kernel.
mkdir -p "$work/hid_apple_swap"
echo 1 >"$work/hid_apple_swap/swap_opt_cmd"
HID_APPLE_PARAMS="$work/hid_apple_swap" bash "$root/install.sh" --print-config "${nokc[@]}" "${nob[@]}" \
    --mac-keyboard 3434:0121 >"$work/swap.txt"
part "$work/swap.txt" 2 "$work/apple-swap.conf"
if grep -q '^leftalt = layer(cmd)$' "$work/apple-swap.conf" \
    && grep -q '^leftmeta = layer(opt)$' "$work/apple-swap.conf" \
    && grep -qx 'k:3434:0121' "$work/apple-swap.conf"; then
    echo "ok   hid_apple swap_opt_cmd and --mac-keyboard"
else
    echo "FAIL hid_apple swap_opt_cmd"; cat "$work/apple-swap.conf"; failed_kc=1
fi

# Key test of a non-Apple keyboard in Mac mode, next to a PC test.
printf '%s\n' "ctrl=leftcontrol" "win=leftmeta" "alt=leftalt" "mac_device=3434:0121" \
    "mac_fn=" "mac_ctrl=leftcontrol" "mac_opt=leftalt" "mac_cmd=leftmeta" "mac_rcmd=rightmeta" \
    "mac_ropt=rightalt" >"$work/kc-mac.txt"
plan macplan --keycodes "$work/kc-mac.txt"
part "$work/macplan.txt" 3 "$work/mac-keyboard.conf"
if grep -q '^### .*keyboard-like-mac-mac-keyboard.conf$' "$work/macplan.txt" \
    && grep -qx 'k:3434:0121' "$work/mac-keyboard.conf" \
    && grep -q '^leftmeta = layer(cmd)$' "$work/mac-keyboard.conf" \
    && grep -q '^leftalt = layer(cmd)$' "$work/macplan.conf"; then
    echo "ok   key test of a keyboard in Mac mode: its own config, PC layout kept"
else
    echo "FAIL keyboard in Mac mode"; cat "$work/macplan.txt"; failed_kc=1
fi

# The same keyboard when Linux sees its fn: tap switches the input source.
sed 's/^mac_fn=$/mac_fn=fn/' "$work/kc-mac.txt" >"$work/kc-macfn.txt"
plan macfnplan --keycodes "$work/kc-macfn.txt"
part "$work/macfnplan.txt" 3 "$work/mac-fn.conf"
if grep -q '^fn = overload(macfn, M-space)$' "$work/mac-fn.conf" \
    && grep -qx '\[macfn\]' "$work/mac-fn.conf" \
    && ! grep -q 'macfn' "$work/mac-keyboard.conf"; then
    echo "ok   keyboard in Mac mode with a visible fn"
else
    echo "FAIL keyboard in Mac mode with a visible fn"; cat "$work/macfnplan.txt"; failed_kc=1
fi

# A key test on an Apple keyboard corrects the Apple config (here control and
# command send each other's code); no separate config, the PC layout stays.
printf '%s\n' "mac_device=05ac:0267" "mac_fn=" "mac_ctrl=leftmeta" "mac_opt=leftalt" \
    "mac_cmd=leftcontrol" >"$work/kc-applem.txt"
plan applemplan --keycodes "$work/kc-applem.txt"
part "$work/applemplan.txt" 2 "$work/apple-measured.conf"
if grep -q '^leftmeta = layer(control)$' "$work/apple-measured.conf" \
    && grep -q '^leftcontrol = layer(cmd)$' "$work/apple-measured.conf" \
    && grep -q '^fn = overload(macfn, M-space)$' "$work/apple-measured.conf" \
    && [[ $(grep -c '^### ' "$work/applemplan.txt") -eq 2 ]] \
    && grep -q '^leftalt = layer(cmd)$' "$work/applemplan.conf"; then
    echo "ok   key test of an Apple keyboard corrects the Apple config"
else
    echo "FAIL Apple keyboard key test"; cat "$work/applemplan.txt"; failed_kc=1
fi

# Shortcuts sent by Fn keys reach the system; keyd must know every key name.
printf '%s\n' "fnkey_f6=MS-s" "fnkey_f9=M-p" "fnkey_f2=CA-dot" "fnkey_f3=M-sysrq" \
    "fnkey_f4=M-slash" "fnkey_f5=M-leftbrace" "fnkey_f7=A-tab" >"$work/kc-fn.txt"
plan fnchords --keycodes "$work/kc-fn.txt"
printf '%s\n' 'leftmeta down' 'leftshift down' 's down' 's up' 'leftshift up' 'leftmeta up' \
    >"$work/fn.in"
# grep -A2 after a section header: the binding must be in that section.
if grep -q '^s = print$' <<<"$(grep -A2 -x '\[opt+shift\]' "$work/fnchords.conf")" \
    && grep -q '^p = M-p$' "$work/fnchords.conf" \
    && ! grep -q '^tab = A-tab$' "$work/fnchords.conf"; then
    echo "ok   shortcuts sent by Fn keys are left as they are"
else
    echo "FAIL Fn key shortcuts"; cat "$work/fnchords.conf"; failed_kc=1
fi

# The Fn keys page logic.
if python3 -I "$here/fnkeys.py" "$root/tools/key-test.py" "$work/kc-logic.txt"; then
    echo "ok   Fn keys test logic"
else
    echo "FAIL Fn keys test logic"; failed_kc=1
fi

# Your own shortcuts keep their physical keys. Before: XKB swap
# ctrl:swap_lalt_lctl (physical Ctrl sent Alt, physical Alt sent Ctrl) and
# ctrl:nocaps (kept). Physical Ctrl+F6 was Alt+F6 -> keyd sends Alt+F6 again;
# Ctrl+F6 was physical Alt, which still sends Ctrl: nothing to do; Super+D was
# physical Win (now Option) -> Super+D again; Ctrl+Alt+T was Alt+Ctrl ->
# composite layer; Super+Left collides with Option+Left (word jump): reported.
printf '%s\n' "created=test" "applied=test" \
    $'gnome\torg.gnome.desktop.input-sources\txkb-options\t[\'ctrl:swap_lalt_lctl\', \'ctrl:nocaps\']' \
    $'binding\torg.gnome.shell.keybindings screenshot\t<Alt>F6' \
    $'binding\torg.gnome.shell.keybindings show-screenshot-ui\t<Control>F6' \
    $'binding\torg.gnome.shell.keybindings screenshot-window\t<Shift><Control>F6' \
    $'binding\torg.gnome.desktop.wm.keybindings show-desktop\t<Super>d' \
    $'binding\tcustom0\t<Control><Alt>t' \
    $'binding\tcustom1\t<Super>Left' \
    $'binding\tcustom2\t<Shift><Super>e' >"$work/backup-swap.txt"
bash "$root/install.sh" --print-config "${nokc[@]}" --backup-file "$work/backup-swap.txt" \
    >"$work/migrate.txt"
part "$work/migrate.txt" 1 "$work/migrate.conf"
if grep -q '^f6 = A-f6$' "$work/migrate.conf" && [[ $(grep -c '^f6 = ' "$work/migrate.conf") -eq 1 ]] \
    && grep -q '^d = M-d$' "$work/migrate.conf" \
    && grep -q '^t = C-A-t$' <<<"$(grep -A2 -x '\[control+cmd\]' "$work/migrate.conf")" \
    && grep -q '^e = M-S-e$' <<<"$(grep -A2 -x '\[opt+shift\]' "$work/migrate.conf")" \
    && ! grep -q '^left = M-left$' "$work/migrate.conf"; then
    echo "ok   your shortcuts keep their physical keys"
else
    echo "FAIL shortcut migration"; cat "$work/migrate.conf"; failed_kc=1
fi

# XKB "Swap Ctrl and Caps Lock" moves into keyd; other XKB options are kept.
printf '%s\n' "created=test" \
    $'gnome\torg.gnome.desktop.input-sources\txkb-options\t[\'ctrl:swapcaps\']' >"$work/backup-caps.txt"
bash "$root/install.sh" --print-config "${nokc[@]}" --backup-file "$work/backup-caps.txt" \
    >"$work/caps.txt"
part "$work/caps.txt" 1 "$work/caps.conf"
# XKB_CONFLICT_RE is read out of install.sh, so the real pattern is tested.
if grep -q '^capslock = layer(control)$' "$work/caps.conf" \
    && [[ ctrl:swapcaps =~ $(sed -n "s/^readonly XKB_CONFLICT_RE='\(.*\)'$/\1/p" "$root/install.sh") ]] \
    && ! [[ ctrl:nocaps =~ $(sed -n "s/^readonly XKB_CONFLICT_RE='\(.*\)'$/\1/p" "$root/install.sh") ]]; then
    echo "ok   Caps Lock swap moves into keyd, ctrl:nocaps stays"
else
    echo "FAIL Caps Lock swap"; failed_kc=1
fi

# A key test done on an Apple keyboard is ignored.
printf '%s\n' "ctrl=leftmeta" "win=leftalt" "alt=leftcontrol" "pc_device=05ac:0267" >"$work/kc-apple.txt"
plan kc-apple --keycodes "$work/kc-apple.txt"
if grep -q '^leftcontrol = overload(control, M-space)$' "$work/kc-apple.conf"; then
    echo "ok   key test results from an Apple keyboard are ignored"
else
    echo "FAIL key test results from an Apple keyboard"; cat "$work/kc-apple.conf"; failed_kc=1
fi

# Key test results: no right Ctrl on this keyboard.
printf '%s\n' "# test" "ctrl=capslock" "win=leftmeta" "alt=leftalt" \
    "ralt=rightalt" "rctrl=" >"$work/kc.txt"
plan keycodes --keycodes "$work/kc.txt"
if grep -q '^capslock = overload(control, M-space)$' "$work/keycodes.conf" \
    && ! grep -q '^rightcontrol' "$work/keycodes.conf"; then
    echo "ok   keycodes.txt is applied"
else
    echo "FAIL keycodes.txt is applied"; cat "$work/keycodes.conf"; failed_kc=1
fi

# VS Code terminal shortcuts: added once inside the array, removed cleanly.
vs="$work/home/.config/Code/User"
mkdir -p "$vs"
printf '%s\n' '// my [keys]' '/* [ */' '[' '    { "key": "f1", "command": "x" }' ']' >"$vs/keybindings.json"
cp "$vs/keybindings.json" "$work/keybindings.orig"
# vscode STEP: run one VS Code step of install.sh on the fake home above.
vscode() { HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" bash "$root/install.sh" "$1" >/dev/null; }
vscode --vscode-step
vscode --vscode-step
# Run twice, the block is there once. It is inside the array, right after
# its "[" on line 3: the "[" in the comments above must not count. Removing
# it gives back the file byte for byte; an empty array and a missing file
# get the block too.
if [[ $(grep -c 'ctrl+insert' "$vs/keybindings.json") -eq 1 ]] \
    && [[ $(sed -n '4p' "$vs/keybindings.json") == *"keyboard-like-mac: begin"* ]] \
    && vscode --vscode-remove && cmp -s "$vs/keybindings.json" "$work/keybindings.orig" \
    && echo '[]' >"$vs/keybindings.json" && vscode --vscode-step \
    && [[ $(head -n 1 "$vs/keybindings.json") == "[" && $(tail -n 1 "$vs/keybindings.json") == "]" ]] \
    && rm "$vs/keybindings.json" && vscode --vscode-step \
    && grep -q 'shift+insert' "$vs/keybindings.json"; then
    echo "ok   VS Code terminal shortcuts are added and removed"
else
    echo "FAIL VS Code terminal shortcuts"; cat "$vs/keybindings.json"; failed_kc=1
fi

# failed_kc was set by any failed check above; keyd check and the replays
# below add theirs.
failed="${failed_kc:-0}"
for conf in pc altgr azerty dvorak colemak polish bepo workman intl-de intl-es intl-fr keycodes apple apple-swap mac-keyboard mac-fn apple-measured fnchords migrate caps; do
    if "$src/bin/keyd" check "$work/$conf.conf" >/dev/null 2>&1; then
        echo "ok   keyd check $conf.conf"
    else
        "$src/bin/keyd" check "$work/$conf.conf" || true
        failed=1
    fi
done

for mode in pc apple migrate azerty dvorak bepo; do
    for t in "$here/$mode"/*.t; do
        # tests/<mode>/*.t replays through $work/<mode>.conf.
        if (cd "$src" && ./bin/test-io "$work/$mode.conf" "$t") >"$work/out" 2>&1; then
            echo "ok   $mode/$(basename "$t")"
        else
            echo "FAIL $mode/$(basename "$t")"
            cat "$work/out"
            { echo "FAIL $mode/$(basename "$t")"; sed "s/\x1b\[[0-9;]*m//g" "$work/out"; } >>"$work/failures"
            failed=1
        fi
    done
done

# The output above is long: show what failed once more, at the end.
[[ ! -s $work/failures ]] || cat "$work/failures"
if [[ $failed -eq 0 ]]; then
    echo "All tests passed."
else
    echo "SOME TESTS FAILED (see the FAIL lines above)."
fi
exit "$failed"
