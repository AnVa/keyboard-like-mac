# Contributing

Thanks for your interest! Reports, ideas and code are all welcome. If you know
a simpler way to do something here, please suggest it, even if it means
replacing what is there.

## Tell me how it works for you

This is the most useful help right now, also when everything is fine. I can't
try these myself:

- Apple keyboards, and other keyboards in Mac mode;
- real German, Spanish, French and other non-US keyboards;
- different Windows computers;
- other Linux distributions and desktops.

[Open an issue](https://github.com/AnVa/keyboard-like-mac/issues) and say which
system and keyboard you have, what you pressed, what happened and what you
expected. On Linux, attach `linux/local/keycodes.txt` if you ran the key test.

## Change the code

For something small, just open a pull request. For something bigger, open an
issue first, so we can agree on the idea before you spend time on it.

| Folder | What is in it |
|---|---|
| `linux/install.sh` | the installer; it also writes the settings for [keyd](https://github.com/rvaiya/keyd), which does the remapping |
| `linux/tools/` | the installer window and the key test (Python, GTK 4) |
| `windows/lib/layout.ahk` | the layout on Windows, without any calls to Windows |
| `windows/keyboard-like-mac.ahk` | connects the layout to the keyboard |
| `windows/installer.ahk` | the installer window |

How the parts work together is in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

You can look at most things without changing your computer:

```sh
linux/install.sh --print-config                  # the keyd settings it would write
python3 linux/tools/installer-gui.py --demo      # the installer window, nothing is installed
```

On Windows, `windows\installer.ahk --demo` does the same for its installer.

## Tests

They need no administrator rights and don't touch your keyboard:

```sh
linux/tests/run.sh
```

```powershell
windows\tests\run.ps1
```

The Linux tests download and build keyd in a temporary folder, so they need
`git`, `make` and a C compiler. The Windows tests need
[AutoHotkey v2](https://www.autohotkey.com/). GitHub runs both for every pull
request, so it is fine if you can only run one of them.

A test of a shortcut is a small text file in `linux/tests/` or `windows/tests/`:
the keys you press, an empty line, and what programs should receive. This one
checks that `Cmd+C` copies:

```
leftalt down
c down
c up
leftalt up

leftcontrol down
insert down
insert up
leftcontrol up
```

If you add or change a shortcut, please add a test for it.

## Good to know

- The aim is to feel like a Mac without breaking programs people use. If a Mac
  shortcut gets in the way of a common program, it is better left out.
- Everything the installer changes must come back with **Restore defaults**.
- Code, comments and texts are in English.
- The project is under the [GNU GPL v3](LICENSE), and so are contributions.
