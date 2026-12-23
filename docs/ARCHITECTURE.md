# How it works

A short map of the code for anyone who wants to change it. It describes how
things are now, not how they have to stay: better ideas are welcome, see
[CONTRIBUTING.md](../CONTRIBUTING.md).

## The idea

Swapping Ctrl and Alt is not enough. On a Mac, Command, Option and Control do
different jobs, so each of them is a **layer**: while it is held, the other
keys mean something else.

- A key with a binding in the layer sends that binding: `Cmd+Q` sends `Alt+F4`.
- Any other key is sent with the modifier of the layer: `Cmd+S` sends `Ctrl+S`.
- Two layers held together can have bindings of their own: `Cmd+Option+Left`
  is the previous tab.

Both versions follow these rules, but they share no code:

| | Linux | Windows |
|---|---|---|
| Remapping | [keyd](https://github.com/rvaiya/keyd), a system service | our own script, AutoHotkey v2 |
| The shortcuts | `generate_layout` in `linux/install.sh` | `Layout.Bindings` in `windows/lib/layout.ahk` |
| Knows the active window | no | yes |
| Installer window | Python, GTK 4 | AutoHotkey |

## Linux

```
keyboard -> kernel -> keyd -> virtual keyboard (uinput) -> desktop and programs
                       ^
                       /etc/keyd/keyboard-like-mac*.conf, written by install.sh
```

Nothing of this project runs while you type. It installs keyd, writes its
settings and adjusts GNOME; keyd does the rest. That is why it works on Wayland,
X11 and the text console alike.

### install.sh

One bash script. It has to work on its own, without the rest of the repository
(then there is no window and no key test), so it is not split into files. The
steps:

1. **keyd** (`ensure_keyd`): builds a pinned version from source if it is missing,
   and the `uinput` kernel module where the kernel has none (NVIDIA Jetson).
2. **Keys** (`resolve_keys`): what the modifier keys of this keyboard send, from
   the key test.
3. **Settings** (`install_keyd_config`): writes the keyd configs, checks them with
   `keyd check` and starts keyd.
4. **GNOME** (`configure_gnome`): window switching, input source, screenshots,
   copy and paste in the terminal.

`do_install` runs them in this order and saves the previous state first.

There are up to three configs, because the modifiers sit in different places:
for PC keyboards, for Apple keyboards, and for a keyboard that was tested in Mac
mode (`config_plan`).

### Letters and layouts

keyd knows the place of a key, not the letter on it. The layout is written for a
US keyboard; then `relabel_keys` moves each shortcut to the key that types the
letter in the user's layout. libxkbcommon tells where that is, so there are no
tables for AZERTY, Dvorak and the others.

### The window and root

```
install.sh -> installer-gui.py (the user)
                 |  JSON lines, started once through pkexec
                 v
              root-helper.py (root) -> install.sh --root-step components | config | restore
```

The window has no special rights. `root-helper.py` accepts only a few steps and
options, and reads the keyboard during the key test, with keyd paused. The
GNOME settings belong to the user, so the window changes them itself, with
`install.sh --gnome-step`. The installation logic is in `install.sh` only: the
window and `install.sh --cli` run the same code.

### Files it keeps

| File | What is in it |
|---|---|
| `linux/local/keycodes.txt` | results of the key test |
| `~/.local/state/keyboard-like-mac/backup.txt` | the state before the first installation, for Restore defaults |

## Windows

```
keyboard -> hook (App.OnKey) -> Layout.Key -> SendInput -> programs
```

- **`keyboard-like-mac.ahk`** installs a low-level keyboard hook (`WH_KEYBOARD_LL`)
  and sees every key before other programs do. It sends the result with
  `SendInput` and marks its own events, so that it does not handle them again.
- **`lib/layout.ahk`** decides what a key means. It is a state machine without any
  calls to Windows: key events go in, the events to send come out. That is what
  makes it testable without a keyboard.
- **`WindowContext`** tells the layout whether a terminal or Explorer is active.
  `Cmd+C` is `Ctrl+C` in most programs, but in a terminal it is `Ctrl+Insert` or
  `Ctrl+Shift+C`, whichever that terminal knows.
- **`installer.ahk`** is the window; `lib/setup.ahk` does the installing and the
  restoring.

The files go to Program Files, and a scheduled task starts the script at logon
with administrator rights: without them it could not see the keys in windows of
programs that run as administrator.

Windows handles `Win+L` before any hook does. So while the layout is active, the
policy `DisableLockWorkstation` turns it off, and `App.Lock` lifts the policy for
a moment to lock the computer. Pausing, exiting and uninstalling put the old
value back.

A hook must never block the keyboard. If the layout fails, the key goes through
unchanged and the program stops with a message.

## Emergency exit

`Backspace+Escape+Enter` stops the remapping. On Linux this is a feature of keyd,
on Windows it is in `App.OnKey`.

## Tests

The tests replay key presses from small text files and compare the output:
on Linux through the real keyd engine with the settings `install.sh` generates,
on Windows through `Layout` with a stand-in for the active window. How to run
and write them is in [CONTRIBUTING.md](../CONTRIBUTING.md#tests).

Installing and restoring on a real system are not covered; try those by hand.

## Adding a shortcut

1. Linux: add it to its layer in `generate_layout`.
2. Windows: add it to `Layout.Bindings`.
3. Add a test on both sides.
4. Update the table in the [README](../README.md#shortcuts).

It is fine to do only one system and say so in the pull request.
