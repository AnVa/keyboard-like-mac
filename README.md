![Keyboard like Mac: your Mac muscle memory on a PC keyboard, on Linux and Windows](docs/social-preview.png)

# keyboard-like-mac

Makes a PC keyboard work like a Mac keyboard, on Linux and Windows.

I spend my working days on a MacBook, and my fingers know only one keyboard:
Cmd+C, Cmd+Tab, Option+arrows. A PC keyboard expects you to do most of the work
with your little finger, on `Ctrl`. A Mac keyboard puts it under your thumb, on
`Command`. My laptop at home runs Fedora, and every evening my hands kept
reaching for keys that were somewhere else. So I built this. If your hands are
as used to a Mac as mine, I hope it helps you too.

[Shortcuts](#shortcuts) · **[Install on Linux](#linux)** · **[Install on Windows](#windows)** · [Problems](#if-something-goes-wrong)

| You press your keys | You try the `Fn` keys | You check the result |
|---|---|---|
| ![The key test](linux/docs/screenshots/3-key-test.png) | ![The Fn keys step](linux/docs/screenshots/4-fn-keys.png) | ![Review of the layout](linux/docs/screenshots/5-review.png) |

A window takes you through the setup, and **Restore defaults** in it puts
everything back. The pictures are from Linux; the Windows installer has the same
steps.

## What you get

The keys keep their places and take the Mac roles:

```
PC:   [Ctrl]    [Win]    [Alt]     [  Space  ]  [Alt]     [Ctrl]
Mac:  [Control] [Option] [Command] [  Space  ]  [Command] [Option]
```

So `Command` is the key right next to the space bar, where your thumb expects
it. A short tap on the left `Ctrl` switches the input language, like the Globe
key on a Mac. The `Fn` key stays as it is.

## Shortcuts

`Command` works as `Ctrl`, so copy, paste, undo, save, new tab and so on are
where you expect them.

| Shortcut | What it does |
|----------|--------------|
| `Cmd+C` / `V` | Copy / paste, in the terminal too |
| `Cmd+Tab` | Switch apps |
| ``Cmd+` `` | Switch windows of one app |
| `Cmd+Space` | Search |
| `Cmd+Q` | Close the window |
| `Cmd+H` or `Cmd+M` | Minimize |
| `Cmd+Left` / `Right` | Start / end of the line |
| `Cmd+Up` / `Down` | Start / end of the document |
| `Cmd+Backspace` | Delete to the start of the line |
| `Cmd+Option+Left` / `Right` | Previous / next tab |
| `Cmd+Option+Esc` | Close a window that hangs |
| `Cmd+Shift+3` | Screenshot of the whole screen |
| `Cmd+Shift+4` or `5` | Screenshot tool |
| `Cmd+Ctrl+Q` | Lock the screen |
| `Cmd+Ctrl+F` | Full screen |
| `Control+Left` / `Right` | Previous / next desktop |
| `Control+Up` | All windows |
| `Option+Left` / `Right` | Previous / next word |
| `Option+Backspace` | Delete a word |

**Terminal.** `Cmd+C` copies and `Control+C` stops the program, as on a Mac.
This works in GNOME's terminals and in the VS Code, VSCodium and Cursor
terminals. In other terminals, set copy to `Ctrl+Insert` and paste to
`Shift+Insert`.

### Where is the Windows key?

On its own, the `Win` key is now `Option` (`Alt`). Hold it together with `Alt`
to get the Windows (Super) key back:

- `Win+Alt+L` is `Super+L`, and so on for any letter or number (except
  `Win+Alt+I`, which opens developer tools);
- a tap on `Win+Alt` opens the overview;
- `Win+Alt+Shift+S` takes a screenshot of an area.

### On Windows

The shortcuts are the same, with these differences:

- `Cmd+Space` opens the Start menu, and so does a tap on `Win+Alt`.
- `Cmd+Option+Esc` opens Task Manager.
- `Cmd+Option+I` (and `Win+Alt+I`) opens developer tools.
- `Cmd+Backspace` in Explorer moves the file to the Recycle Bin.
- `Win+Alt+E` is `Win+E`, and so on.

## AZERTY, Dvorak and AltGr

`Cmd` shortcuts are on the key that types the letter: `Cmd+Q` is on your `Q`,
also with German, Spanish, French AZERTY or BÉPO, Dvorak and other layouts.

- **Windows** follows the layout you are typing in.
- **Linux** takes it from your first Latin input source when you install. Run the
  installer again if you change it, or set it with `--xkb-layout`. With two Latin
  layouts that place letters differently, shortcuts follow the first one.

If one of your layouts types characters with `AltGr` (German, Spanish, Polish
and many others), right `Alt` stays `AltGr`. You can change that in the
installer.

## Your own shortcuts

Shortcuts you set up before keep working on the same physical keys. The one
exception: if a Mac shortcut needs those keys, the Mac one wins, and the
installer tells you which of yours to move.

To change a shortcut later on Linux, open
**Settings → Keyboard → View and Customize Shortcuts**, pick an action and press
the new keys. GNOME may name them differently from what you pressed: it shows
`Command` as `Ctrl`, `Option` as `Alt` and `Win+Alt` as `Super`.

## The Fn keys step

Some laptops have a key such as `Fn+F6` that sends a Windows shortcut, for
example `Win+Shift+S` for a screenshot. The new layout would change it. Press
such keys when the installer asks for them, and they stay as they are.

Press each one twice: the second press switches back whatever the first one did.
Brightness, volume, keyboard light and the like work anyway, so skip them.

## Apple and other Mac keyboards

An Apple keyboard already has the right order, so it keeps it, and a tap on `fn`
switches the language. You can use it next to a PC keyboard. I don't own one, so
this is tested only in software. Please tell me how it goes.

Other keyboards with a Mac mode (Keychron, Logitech and so on) are easiest to
use in their Windows mode. If you would rather keep Mac mode, choose *Mac
keyboard* in the key test.

On Windows, choose **Mac keyboard** on the first page of the key test. The choice
applies to every keyboard on the computer. Windows usually can't see the `fn` key
of such a keyboard, so switch the language with `Option+Shift`.

## Going back

Run the installer again and click **Restore defaults**. Your computer returns to
the way it was before the first install. On Linux that state is saved in
`~/.local/state/keyboard-like-mac/backup.txt`, so deleting the downloaded folder
does not lose it.

- **Linux:** in the terminal it is `./install.sh --restore`. Shortcuts you added
  *after* installing are removed too.
- **Windows:** uninstall it like any other program, in *Settings → Apps →
  Installed apps → Keyboard like Mac*. This restores everything, the same as
  **Restore defaults**. You can also open **Keyboard like Mac** from the Start
  menu. A right click on its icon next to the clock opens it too, or pauses the
  layout.

## Install

### Linux

GNOME on Fedora or Ubuntu, x86_64 and ARM. Tried on Fedora and on Ubuntu (ARM).

```sh
git clone https://github.com/AnVa/keyboard-like-mac.git
cd keyboard-like-mac/linux
./install.sh
```

If `git` is missing (a fresh Ubuntu), install it first: `sudo apt install git`.

A window opens and takes you through it. Run it as your normal user: it asks for
your password once, in the usual system dialog. No desktop, or you prefer the
terminal? Use `./install.sh --cli`.

NVIDIA Jetson kernels come without `uinput`, which keyd needs. The installer then
builds that module from the kernel's source (checked against known checksums),
and DKMS builds it again after a kernel update.

#### Why it asks for a password

Remapping keys happens below the desktop, so a few steps need administrator
rights: installing keyd, writing its settings to `/etc/keyd/`, and reading the
keyboard during the test. Everything else, including your GNOME settings, is
done as your own user.

#### Options

`./install.sh --help` lists them all. The most useful:

```sh
./install.sh --key-test         # only test the keys
./install.sh --keep-altgr       # leave right Alt as AltGr
./install.sh --no-keep-altgr    # make right Alt Command
./install.sh --xkb-layout de    # the layout Cmd shortcuts follow, e.g. fr+bepo
./install.sh --keep-right-ctrl  # leave right Ctrl as it is
./install.sh --skip-gnome       # don't touch GNOME settings
./install.sh --print-config     # show the keyd settings, change nothing
./install.sh --purge            # remove the layout, and keyd if the installer added it
TAP_TIMEOUT_MS=300 ./install.sh --cli  # allow a slower language tap
```

### Windows

Windows 10 or 11, 64-bit, on an account with administrator rights. Paste this
into PowerShell. It downloads what it needs:

```powershell
irm https://raw.githubusercontent.com/AnVa/keyboard-like-mac/main/windows/install.ps1 | iex
```

Or clone the repository and install from the folder
([Git](https://git-scm.com/download/win) is needed):

```powershell
git clone https://github.com/AnVa/keyboard-like-mac.git
cd keyboard-like-mac
powershell -ExecutionPolicy Bypass -File .\windows\install.ps1
```

This way the installer uses the files in the folder, so you can read them first;
only AutoHotkey is downloaded, if it is missing. To update, run `git pull` and
the last command again.

Either way, the installer opens and asks for administrator rights once. Have a
mouse or touchpad at hand: during the tests the keyboard only answers the test.

The layout then starts by itself when you log in. To remove it, uninstall
**Keyboard like Mac** in Windows settings, like any other program. Click its icon
next to the clock to see what each key does now.

The layout doesn't record what you type and sends nothing over the network. It is
written in [AutoHotkey v2](https://www.autohotkey.com/), is newer than the Linux
version and has been tried on one PC laptop, so reports are very welcome.

## If something goes wrong

**The keyboard does something crazy:** press `Backspace + Escape + Enter`
together. This switches the remapping off until you reboot (Linux) or log in
again (Windows).

### On Linux

- **Nothing changed.** Check that keyd runs: `systemctl status keyd`.
- **Keys are swapped twice.** An old swap option is still on, often set in GNOME
  Tweaks. Turn it off, or run the installer again.
- **The `Ctrl` tap doesn't switch the language.** Add a second language in
  *Settings → Keyboard → Input Sources*, and tap quickly.
- **I can't type special characters with AltGr.** Turn off *Right Alt becomes
  Command* in the installer (`--keep-altgr`).
- **A `Cmd` shortcut is on the wrong key.** Run the installer again with
  `--xkb-layout` and your layout, for example `fr` or `us+dvorak`.
- **The installer window doesn't open.** Use `./install.sh --cli`.
- **apt says it can't get a lock.** Ubuntu is installing updates. Wait a few
  minutes and try again.
- **Fedora Silverblue or Kinoite.** Run `rpm-ostree install gcc make git`,
  reboot, and run the installer again.
- **An app behaves differently than on a Mac.** `Command` is `Ctrl` here, so the
  app's own `Ctrl` shortcuts apply.

### On Windows

- `Ctrl+Alt+Del` can't be remapped.
- While the layout runs, *Lock* in the Start menu and on the `Ctrl+Alt+Del`
  screen is switched off (it is the price of using `Option+L`). Lock with
  `Win+Alt+L` or `Cmd+Ctrl+Q`. *Pause* in the icon's menu gives `Win+L` back.
- The sign-in screen, the lock screen and administrator prompts use your normal
  keyboard.
- Pause the layout for games and remote desktops if keys act strangely.
- Antivirus and game anti-cheat programs may object: this is a script that runs
  as administrator and reads the keyboard. Exit it before playing a game with
  anti-cheat.

Still stuck? [Open an issue](https://github.com/AnVa/keyboard-like-mac/issues).
Say which system and keyboard you have, what you pressed and what happened, and
on Linux attach `linux/local/keycodes.txt` if you ran the key test.

## For developers

Tests need no keyboard and no administrator rights:

```sh
linux/tests/run.sh
```

```powershell
windows\tests\run.ps1
```

## Built with

This project stands on the work of others. Thank you!

| Project | What it does here |
|---|---|
| [keyd](https://github.com/rvaiya/keyd) | remaps the keys on Linux |
| [AutoHotkey](https://github.com/AutoHotkey/AutoHotkey) | runs the layout and the installer on Windows |
| [GTK](https://github.com/GNOME/gtk) and [PyGObject](https://github.com/GNOME/pygobject) | the installer window on Linux |
| [libxkbcommon](https://github.com/xkbcommon/libxkbcommon) | tells which key types which letter, for AZERTY, Dvorak and others |
| [Linux](https://github.com/gregkh/linux) and [DKMS](https://github.com/dkms-project/dkms) | the `uinput` module, where the kernel has none (NVIDIA Jetson) |

## Author

[Andrei Valuyev](https://github.com/AnVa)

## License

[GNU GPL v3](LICENSE). This project is not affiliated with Apple.
