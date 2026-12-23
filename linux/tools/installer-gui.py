#!/usr/bin/env python3
"""Graphical installer for keyboard-like-mac (GTK 4).

Started by ./install.sh in a desktop session. It walks through:

  welcome -> components (apt / dnf, keyd) -> key test -> review -> apply -> done

All privileged work runs in one helper (tools/root-helper.py) started through
pkexec, so the password is asked once. The helper runs the steps of
install.sh (--root-step ...), whose output is shown in a terminal-like log.
GNOME shortcuts are changed as the desktop user (install.sh --gnome-step).

Usage: python3 tools/installer-gui.py [--keycodes FILE] [--keep-altgr]
                                      [--keep-right-ctrl] [--skip-gnome] [--no-apple]
       --demo [--screenshots DIR]   (development: no root, nothing installed)
"""

import argparse
import importlib.util
import os
import subprocess
import sys

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gio, GLib, Gtk  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
INSTALL_SH = os.path.join(ROOT, "install.sh")
ROOT_HELPER = os.path.join(HERE, "root-helper.py")
DEFAULT_BACKUP = os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
    "keyboard-like-mac", "backup.txt")
# Our keyd config: if it exists, the layout is applied.
KEYD_CONFIG = "/etc/keyd/keyboard-like-mac.conf"
# Config of an install made under the old project name (linux-keyboard-like-mac).
OLD_KEYD_CONFIG = "/etc/keyd/linux-keyboard-like-mac.conf"

# The key test page and its helpers come from key-test-gui.py (loaded by path:
# the dash in its name rules out a plain import); kt is key-test.py.
_spec = importlib.util.spec_from_file_location("key_test_gui", os.path.join(HERE, "key-test-gui.py"))
ktg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ktg)
kt = ktg.kt

APP_ID = "io.github.anva.KeyboardLikeMac.Installer"
DEFAULT_WIDTH, DEFAULT_HEIGHT = ktg.DEFAULT_WIDTH, ktg.DEFAULT_HEIGHT
MIN_WIDTH, MIN_HEIGHT = ktg.MIN_WIDTH, ktg.MIN_HEIGHT

CSS = b"""
.terminal {
    font-family: monospace;
    font-size: 10pt;
    background: #1e1e1e;
    color: #d0d0d0;
    padding: 8px;
}
.terminal text { background: #1e1e1e; color: #d0d0d0; }
.terminal-frame { border-radius: 8px; }
.step-row { padding: 2px 0; }
.step-ok { color: #26a269; font-weight: bold; }
.step-fail { color: #c01c28; font-weight: bold; }
.error-text { color: #c01c28; }
.arrow { font-size: 14pt; opacity: 0.6; }
.role { font-size: 9pt; opacity: 0.8; }
"""


# ---------------------------------------------------------------------------
# System information
# ---------------------------------------------------------------------------

def os_release():
    """/etc/os-release as a dict (ID, ID_LIKE, PRETTY_NAME, ...)."""
    info = {}
    try:
        with open("/etc/os-release") as f:
            for line in f:
                key, _, value = line.strip().partition("=")
                info[key] = value.strip('"')
    except OSError:
        pass
    return info


def package_manager(info):
    """"dnf", "apt", "rpm-ostree" or None (install by hand).

    The spaces around the ids make " fedora " match whole words only.
    rpm-ostree first: Fedora Silverblue also says ID=fedora.
    """
    ids = f" {info.get('ID', '')} {info.get('ID_LIKE', '')} "
    if os.path.exists("/run/ostree-booted"):
        return "rpm-ostree"
    if any(f" {d} " in ids for d in ("fedora", "rhel", "centos")):
        return "dnf"
    if any(f" {d} " in ids for d in ("ubuntu", "debian")):
        return "apt"
    return None


def backup_values(path):
    """key=value lines of backup.txt (empty dict if there is none)."""
    values = {}
    try:
        with open(path) as f:
            for line in f:
                key, sep, value = line.rstrip("\n").partition("=")
                if sep and key.isidentifier():
                    values[key] = value
    except OSError:
        pass
    return values


# ---------------------------------------------------------------------------
# Privileged helper (pkexec) and its fake twin for --demo
# ---------------------------------------------------------------------------

class RootHelper:
    """One pkexec'd tools/root-helper.py for the whole session."""

    def __init__(self):
        self.helper = ktg.PkexecProcess(self.on_message, self.on_exit, self.on_error_line)
        self.on_ready = None
        self.on_failure = None
        self.on_log = None
        self.on_step_done = None
        self.key_panel = None

    def start(self, on_ready, on_failure):
        """Start the helper through pkexec, which asks for the password.

        on_ready is called when the helper says "ready", on_failure if it
        cannot start or stops.
        """
        self.on_ready = on_ready
        self.on_failure = on_failure
        try:
            self.helper.start([sys.executable, ROOT_HELPER])
        except GLib.Error as e:
            on_failure(f"Could not start the installer helper: {e.message}")

    def send(self, obj):
        """Send one command to the helper."""
        try:
            self.helper.send(obj)
        except GLib.Error as e:
            if self.on_failure:
                self.on_failure(f"The installer helper is not running: {e.message}")

    def run_step(self, name, args, on_log, on_done):
        """Run one install.sh --root-step; on_log gets its lines, on_done its code."""
        self.on_log, self.on_step_done = on_log, on_done
        self.send({"cmd": "step", "name": name, "args": args})

    def on_error_line(self, line):
        """The helper's error output goes to the log."""
        if self.on_log:
            self.on_log(line)

    def on_exit(self, refused, details):
        """The helper stopped by itself: tell the key test and the installer."""
        if refused:
            msg = "The password dialog was closed, so nothing can be installed."
        else:
            msg = "The installer helper stopped unexpectedly." + (
                f"\n\n{details}" if details else "")
        if self.key_panel is not None:
            self.key_panel.on_source_error(msg)
        if self.on_failure:
            self.on_failure(msg)

    def on_message(self, msg):
        """Route one message from the helper to the running step or the key test."""
        kind = msg.get("type")
        if kind == "ready":
            self.on_ready()
        elif kind == "log" and self.on_log:
            self.on_log(msg.get("text", ""))
        elif kind == "step-done" and self.on_step_done:
            callback, self.on_step_done = self.on_step_done, None
            callback(msg.get("code", 1))
        elif kind == "keys-ready" and self.key_panel is not None:
            self.key_panel.on_source_ready()
        elif kind in ("press", "release") and self.key_panel is not None:
            self.key_panel.on_source_event(msg)
        elif kind == "error":
            text = msg.get("message", "Unknown error")
            if self.key_panel is not None:
                self.key_panel.on_source_error(text)
            elif self.on_log:
                self.on_log("ERROR: " + text)

    # Key source interface for KeyTestPanel and FnKeysPanel.
    def key_source(self):
        helper = self

        class Source:
            def start(self, panel):
                helper.key_panel = panel
                helper.send({"cmd": "keys-start"})

            def stop(self):
                helper.send({"cmd": "keys-stop"})
                helper.key_panel = None

        return Source()

    def stop(self):
        """Stop the helper; it restarts keyd if needed."""
        self.helper.stop()


class DemoHelper:
    """Pretends to install, for --demo (no root, nothing changes)."""

    FAKE = {
        "components": [
            "Step 1/4: keyd",
            "==> Distribution: demo (x86_64)",
            "==> keyd is not installed; it will be built from source (works on x86_64 and ARM).",
            "==> Installing: git gcc make",
            "Package git-2.47.0 is already installed.",
            "Package make-4.4.1 is already installed.",
            "Dependencies resolved. Nothing to do. Complete!",
            "==> Downloading keyd v2.6.0",
            "==> Building keyd",
            "==> Installing keyd to /usr/local",
        ],
        "config": [
            "==> Using key codes from keycodes.txt",
            "Step 3/4: keyd config",
            "==> Wrote /etc/keyd/keyboard-like-mac.conf  (pc layout, keyboards: *)",
            "==> keyd is running.",
        ],
        "gnome": [
            "Step 4/4: GNOME settings",
            "==> GNOME settings updated (originals saved to ~/.config/keyboard-like-mac/).",
        ],
        "restore": [
            "Restoring the keyboard (keyd)",
            "==> Removed /etc/keyd/keyboard-like-mac.conf",
            "==> keyd was not installed before: service stopped and disabled.",
            "==> keyd removed.",
        ],
        "gnome-restore": [
            "Restoring GNOME settings",
            "==> GNOME settings restored.",
            "==> Defaults restored.",
        ],
    }

    def start(self, on_ready, on_failure):
        """The fake "password" is accepted after half a second."""
        GLib.timeout_add(500, lambda: on_ready() or GLib.SOURCE_REMOVE)

    def run_step(self, name, args, on_log, on_done):
        """Print the FAKE lines of the step, one every 250 ms, then succeed."""
        lines = list(self.FAKE.get(name, []))

        def tick():
            if lines:
                on_log(lines.pop(0))
                return GLib.SOURCE_CONTINUE
            on_done(0)
            return GLib.SOURCE_REMOVE
        GLib.timeout_add(250, tick)

    def key_source(self):
        return None  # KeyTestPanel fakes presses itself in demo mode

    def stop(self):
        """Nothing runs, so there is nothing to stop."""


def run_user_command(argv, on_log, on_done):
    """Run a command as the desktop user and stream its output."""
    flags = Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_MERGE
    try:
        proc = Gio.Subprocess.new(argv, flags)
    except GLib.Error as e:
        on_log(f"ERROR: {e.message}")
        on_done(1)
        return
    stream = Gio.DataInputStream.new(proc.get_stdout_pipe())

    # Read to the end, then report the exit code (1 if it was killed).
    def on_line(s, result):
        try:
            line, _ = s.read_line_finish_utf8(result)
        except GLib.Error:
            line = None
        if line is None:
            proc.wait_async(None, lambda p, r: on_done(p.get_exit_status()
                                                       if p.get_if_exited() else 1))
            return
        on_log(line)
        s.read_line_async(GLib.PRIORITY_DEFAULT, None, on_line)
    stream.read_line_async(GLib.PRIORITY_DEFAULT, None, on_line)


# ---------------------------------------------------------------------------
# Widgets
# ---------------------------------------------------------------------------

def title_label(text, css="big-title"):
    """The big bold line at the top of a page."""
    label = Gtk.Label(label=text, xalign=0, wrap=True)
    label.add_css_class(css)
    return label


def text_label(text, markup=False, dim=False):
    """A wrapping paragraph; markup for Pango markup, dim for grey text."""
    label = Gtk.Label(xalign=0, wrap=True)
    if markup:
        label.set_markup(text)
    else:
        label.set_text(text)
    if dim:
        label.add_css_class("dim-label")
    return label


def button_row(*buttons):
    """The buttons at the bottom right of a page."""
    row = Gtk.Box(spacing=12, halign=Gtk.Align.END)
    for b in buttons:
        row.append(b)
    return row


class LogPage(Gtk.Box):
    """A list of steps with status icons and a terminal-like log below."""

    def __init__(self, title, intro, steps):
        super().__init__(orientation=Gtk.Orientation.VERTICAL)
        box = ktg.page_box()
        box.set_vexpand(True)
        self.append(box)
        box.append(title_label(title))
        self.intro = text_label(intro)
        box.append(self.intro)

        self.rows = {}
        steps_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        for key, text in steps:
            row = Gtk.Box(spacing=10)
            row.add_css_class("step-row")
            icon = Gtk.Stack()
            spinner = Gtk.Spinner()
            icon.add_named(Gtk.Label(label="○"), "todo")
            icon.add_named(spinner, "busy")
            ok = Gtk.Label(label="✓")
            ok.add_css_class("step-ok")
            icon.add_named(ok, "ok")
            fail = Gtk.Label(label="✗")
            fail.add_css_class("step-fail")
            icon.add_named(fail, "fail")
            icon.set_size_request(20, -1)
            row.append(icon)
            row.append(Gtk.Label(label=text, xalign=0))
            steps_box.append(row)
            self.rows[key] = (icon, spinner)
        box.append(steps_box)

        expander = Gtk.Expander(label="Details (terminal output)", expanded=True)
        self.view = Gtk.TextView(editable=False, cursor_visible=False, monospace=True,
                                 wrap_mode=Gtk.WrapMode.WORD_CHAR)
        self.view.add_css_class("terminal")
        self.buffer = self.view.get_buffer()
        scroller = Gtk.ScrolledWindow(vexpand=True, min_content_height=200)
        scroller.add_css_class("terminal-frame")
        scroller.set_child(self.view)
        self.scroller = scroller
        expander.set_child(scroller)
        expander.set_vexpand(True)
        box.append(expander)

        self.status = text_label("")
        box.append(self.status)
        self.buttons = Gtk.Box(spacing=12, halign=Gtk.Align.END)
        box.append(self.buttons)

    def set_step(self, key, state):
        """The icon of a step: "todo", "busy", "ok" or "fail"."""
        icon, spinner = self.rows[key]
        spinner.set_spinning(state == "busy")
        icon.set_visible_child_name(state)

    def busy_step(self):
        """The key of the step that is running, or None."""
        for key, (icon, _spinner) in self.rows.items():
            if icon.get_visible_child_name() == "busy":
                return key
        return None

    def log(self, text):
        """Add a line to the log and scroll to it."""
        end = self.buffer.get_end_iter()
        self.buffer.insert(end, text.rstrip("\n") + "\n")
        mark = self.buffer.create_mark(None, self.buffer.get_end_iter(), False)
        self.view.scroll_to_mark(mark, 0.0, False, 0.0, 1.0)

    def set_status(self, text, error=False):
        """The line under the log; red for errors."""
        self.status.set_text(text)
        if error:
            self.status.add_css_class("error-text")
        else:
            self.status.remove_css_class("error-text")

    def set_buttons(self, *buttons):
        """Replace the buttons of the page."""
        child = self.buttons.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self.buttons.remove(child)
            child = nxt
        for b in buttons:
            self.buttons.append(b)


def mapping_diagram(right_alt=True, right_ctrl=True):
    """PC keys (top) -> Mac roles (bottom)."""
    grid = Gtk.Grid(column_spacing=8, row_spacing=4, halign=Gtk.Align.CENTER)
    columns = [("Ctrl", "left", "Control", "tap: language"),
               ("Win", "left", "Option", ""), ("Alt", "left", "Command", ""),
               ("Space", "", "Space", "")]
    columns.append(("Alt", "right", "Command" if right_alt else "AltGr", ""))
    columns.append(("Ctrl", "right", "Option" if right_ctrl else "Control", ""))
    for col, (pc, side, mac, note) in enumerate(columns):
        space = pc == "Space"
        top = ktg.KeyCap(pc, side=side, space=space, classes=("small",))
        grid.attach(top, col, 0, 1, 1)
        arrow = Gtk.Label(label="↓")
        arrow.add_css_class("arrow")
        grid.attach(arrow, col, 1, 1, 1)
        bottom = ktg.KeyCap(mac, side="Mac", space=space, classes=("small", "ok"))
        bottom.status.set_text(note)
        bottom.status.add_css_class("role")
        grid.attach(bottom, col, 2, 1, 1)
    return grid


CHEAT_SHEET = [
    ("Ctrl (tap)", "Switch input language"),
    ("Cmd + C / V / X / Z", "Copy / paste / cut / undo"),
    ("Control + C", "Terminal: stop the program (Cmd + C copies)"),
    ("Cmd + Tab", "Switch applications"),
    ("Cmd + Space", "Search (GNOME overview)"),
    ("Cmd + Q / H", "Close window / minimize"),
    ("Cmd + ← / →", "Start / end of line"),
    ("Option + ← / →", "Previous / next word"),
    ("Control + ← / →", "Previous / next desktop"),
    ("Cmd + Shift + 4 · Win + Alt + Shift + S", "Screenshot"),
    ("Cmd + Ctrl + Q · Win + Alt + L", "Lock screen"),
    ("Win + Alt (+ key)", "PC Win key: tap = overview, Win + Alt + R = Win + R"),
]


class FnKeysPanel(Gtk.Box):
    """Press Fn+F1..F12: shortcuts such keys send are left as they are."""

    SKIPPED = (("Screen brightness", "Screen off", "Keyboard light", "RGB lighting"),
               ("Volume and mute", "Play / pause / next", "Webcam on / off", "Sleep"),
               ("Airplane mode", "Wi-Fi / Bluetooth", "Performance / fan mode"))

    # Skip waits this long for the second press, in case it sends nothing.
    SKIP_LOCK_SECONDS = 10

    def __init__(self, path, source, on_done, on_cancel, demo=False):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        for side in ("top", "bottom", "start", "end"):
            getattr(self, f"set_margin_{side}")(16 if side in ("top", "bottom") else 24)
        self.path, self.source, self.on_done, self.demo = path, source, on_done, demo
        self.test = kt.FnTest(kt.read_fnkeys(path))
        self.overview = ktg.OverviewKey(enabled=not demo)
        self.running = False
        self.unlock_id = 0

        self.counter = text_label("", dim=True)
        self.title = title_label("")
        for widget in (self.counter, self.title, text_label(
                "Press each Fn key twice: the second press switches back what the first "
                "one changed.")):
            self.append(widget)

        big = Gtk.Box(spacing=16, halign=Gtk.Align.CENTER)
        big.append(ktg.KeyCap("Fn", classes=("big", "held")))
        plus = Gtk.Label(label="+")
        plus.add_css_class("big-title")
        plus.add_css_class("dim-label")
        big.append(plus)
        self.big = ktg.KeyCap("F1", classes=("big", "held"))
        big.append(self.big)
        self.append(big)

        row = Gtk.Box(spacing=8, halign=Gtk.Align.CENTER)
        self.caps = [ktg.KeyCap(f"F{n}", side="Fn", classes=("small", "narrow"))
                     for n in range(1, 13)]
        for cap in self.caps:
            row.append(cap)
        self.append(row)

        self.status = text_label("", dim=True)
        self.status.set_halign(Gtk.Align.CENTER)
        self.append(self.status)

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        box.add_css_class("fn-skip-list")
        box.append(Gtk.Label(label="<b>Skip these keys, they work as they are:</b>",
                             use_markup=True))
        columns = Gtk.Box(spacing=24, homogeneous=True)
        for names in self.SKIPPED:
            column = Gtk.Label(label="\n".join(f"•  {name}" for name in names),
                               xalign=0, yalign=0, halign=Gtk.Align.CENTER)
            columns.append(column)
        box.append(columns)
        box.append(Gtk.Label(
            label="<b>Do press: screenshot, second screen, lock, microphone and any key you "
                  "are not sure of.</b>", use_markup=True, wrap=True))
        self.append(box)

        # One line: the hint, or the call for the second press.
        self.hint = Gtk.Label(wrap=True, justify=Gtk.Justification.CENTER)
        self.append(self.hint)

        # Not focusable: keys pressed during the test must not click them.
        def button(label, action):
            b = Gtk.Button(label=label, focusable=False)
            b.connect("clicked", lambda *_: action())
            return b

        self.skip = button("Skip  →", self.on_skip)
        self.skip.add_css_class("fn-skip")
        self.skip.set_halign(Gtk.Align.CENTER)
        self.append(self.skip)
        self.append(Gtk.Box(vexpand=True))
        self.append(button_row(button("Cancel", on_cancel), button("Skip all", self.finish)))
        self.update()

    def start(self):
        """Turn the overview key off and start reading the keyboards."""
        self.overview.disable()
        if self.source is not None:
            self.running = True
            self.source.start(self)

    def update(self):
        """Draw the current key: title, caps, status line, hint and Skip."""
        test = self.test
        if test.done:
            return
        self.counter.set_text(f"Fn key {test.index} of 12")
        self.title.set_text(f"Press Fn + F{test.index}" + (" again" if test.again else ""))
        self.big.label.set_text(f"F{test.index}")
        if test.again:
            self.hint.set_markup(f"✓ Caught! Now press Fn + F{test.index} once more.")
            self.hint.add_css_class("fn-again")
        else:
            self.hint.set_text("No reaction to this key combination? Then the system handles "
                               "it itself and there is nothing to change: click Skip.")
            self.hint.remove_css_class("fn-again")
        for n, cap in enumerate(self.caps, 1):
            status = test.status.get(f"f{n}", "")
            if n == test.index:
                cap.set_state("current", status)
            else:
                cap.set_state("ok" if status in ("kept", "works") else "", status)
        last = f"f{test.index if test.again else test.index - 1}"
        state = test.status.get(last)
        if state is None:
            text = "Waiting for the key…"
        elif state == "kept":
            text = (f"Recorded: this key sends {kt.chord_text(test.kept[last])}, "
                    "it will be left as it is")
        elif state == "works":
            text = "✓ This key needs no change"
        else:
            text = "Skipped"
        self.status.set_text(text)
        self.lock_skip(test.again)

    def lock_skip(self, locked):
        """Grey out Skip while the second press is awaited.

        It comes back by itself after SKIP_LOCK_SECONDS, in case that press
        sends nothing.
        """
        if self.unlock_id:
            GLib.source_remove(self.unlock_id)
            self.unlock_id = 0
        self.skip.set_sensitive(not locked)
        if locked:
            self.unlock_id = GLib.timeout_add_seconds(self.SKIP_LOCK_SECONDS, self.unlock)

    def unlock(self):
        """Timer: make Skip clickable again."""
        self.unlock_id = 0
        self.skip.set_sensitive(True)
        return GLib.SOURCE_REMOVE

    def changed(self):
        """The test moved on: redraw, or finish after F12."""
        if self.test.done:
            self.finish()
        else:
            self.update()

    def on_skip(self):
        """The Skip button."""
        self.test.skip()
        self.changed()

    def on_source_ready(self):
        """Nothing to do: the page is already waiting for keys."""
        pass

    def on_source_event(self, msg):
        """A key event from the helper, by its keyd name."""
        if msg.get("keyd") and msg["keyd"] != "?" and not self.test.done:
            before = (self.test.index, self.test.again)
            self.test.key(msg["keyd"], msg.get("type") == "press")
            if before != (self.test.index, self.test.again):
                self.changed()

    def on_source_error(self, message):
        """The helper failed: show why."""
        self.running = False
        self.status.set_text(message)

    def finish(self):
        """Save the kept shortcuts to keycodes.txt and go on."""
        kept = self.test.kept
        self.cleanup()
        try:
            kt.write_fnkeys(self.path, kept)
        except OSError as e:
            print(f"Could not save the Fn keys to {self.path}: {e.strerror}")
        self.on_done()

    def cleanup(self):
        """Stop reading keys and give the overview key back."""
        self.lock_skip(False)
        if self.running:
            self.running = False
            self.source.stop()
        self.overview.restore()


# ---------------------------------------------------------------------------
# Installer window
# ---------------------------------------------------------------------------

class InstallerWindow(Gtk.ApplicationWindow):
    """The installer: one window, one Gtk.Stack of pages.

    welcome -> components -> test -> fnkeys -> review -> apply -> done, and
    restore. Pages that depend on earlier answers are built when they are
    shown (replace_page). after_password says what to do once the helper
    runs: install or restore, whichever button started it.
    """

    def __init__(self, app, opts):
        super().__init__(application=app, title="Mac keyboard")
        self.set_default_size(DEFAULT_WIDTH, DEFAULT_HEIGHT)
        self.set_size_request(MIN_WIDTH, MIN_HEIGHT)
        self.opts = opts
        self.demo = opts.demo
        self.helper = DemoHelper() if self.demo else RootHelper()
        self.helper_started = False
        self.osinfo = os_release()
        self.pm = package_manager(self.osinfo)
        self.key_panel = None
        self.fn_panel = None
        self.after_password = self.on_helper_ready
        # Before anything changes: backup.txt is the state to restore later.
        self.take_backup()

        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.SLIDE_LEFT_RIGHT,
                               vexpand=True)
        self.stack.add_named(self.build_welcome(), "welcome")
        self.components = LogPage(
            "Installing components",
            self.components_intro(),
            [("password", "Administrator rights (password)"),
             ("components", f"Build tools and keyd{self.pm_suffix()}")])
        self.stack.add_named(self.components, "components")
        self.set_child(self.stack)
        self.close_confirmed = False    # the user chose to close during a step
        self.connect("close-request", self.on_close)

    # -- backup of the previous state -------------------------------------------

    def take_backup(self):
        """Save the current state to backup.txt, unless the layout was applied already."""
        if self.demo:
            return
        try:
            subprocess.run(["bash", INSTALL_SH, "--backup", "--backup-file", self.opts.backup_file],
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired):
            pass

    def mark_applied(self):
        """Note in backup.txt that the layout is being applied.

        From then on install.sh keeps that backup instead of taking a new one,
        so that Restore goes back to the state before the first installation.
        """
        if self.demo:
            return
        try:
            subprocess.run(["bash", INSTALL_SH, "--mark-applied", "--backup-file",
                            self.opts.backup_file], stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            pass

    def restore_info(self):
        """(available, text) for the Restore button."""
        if self.demo == "restore":
            return True, "The Mac layout was applied on 2026-12-19 10:00."
        values = backup_values(self.opts.backup_file)
        if values.get("applied"):
            return True, (f"The Mac layout was applied on {values['applied'][:16]}. The state "
                          f"before it is saved in {os.path.basename(self.opts.backup_file)}.")
        if os.path.exists(KEYD_CONFIG) or os.path.exists(OLD_KEYD_CONFIG):
            return True, "The Mac layout is applied (without a saved backup)."
        return False, ""

    def restore_button(self, label="Restore defaults"):
        """The red Restore button, with its confirmation dialog."""
        b = Gtk.Button(label=label)
        b.add_css_class("destructive-action")
        b.connect("clicked", self.on_restore_clicked)
        return b

    def on_restore_clicked(self, *_):
        """Ask before restoring (not in a demo)."""
        if self.demo:
            self.start_restore()
            return
        dialog = Gtk.AlertDialog(
            message="Restore the defaults?",
            detail="The Mac layout is removed, the keyd service and the GNOME shortcuts "
                   "go back to how they were before the first installation.")
        dialog.set_buttons(["Cancel", "Restore"])
        dialog.set_cancel_button(0)
        dialog.set_default_button(1)

        def answered(d, result):
            try:
                if d.choose_finish(result) == 1:
                    self.start_restore()
            except GLib.Error:
                pass
        dialog.choose(self, None, answered)

    def start_restore(self):
        """Show the restore page and get the helper running (the password)."""
        self.restore_page = LogPage(
            "Restoring the defaults",
            "Everything goes back to how it was before the first installation.",
            [("password", "Administrator rights (password)"),
             ("restore", "Keyboard: keyd configs and service"),
             ("gnome", "GNOME settings (as your user)")])
        self.replace_page("restore", self.restore_page)
        self.restore_page.set_buttons(self.cancel_button())
        self.after_password = self.on_restore_ready
        if self.helper_started:
            self.on_restore_ready()
            return
        self.restore_page.set_step("password", "busy")
        self.restore_page.set_status("Waiting for the password dialog…")
        self.helper.start(lambda: self.after_password(), self.on_helper_failure)

    def on_restore_ready(self):
        """The helper runs: restore the system part (keyd) first."""
        self.helper_started = True
        page = self.restore_page
        page.set_step("password", "ok")
        page.set_step("restore", "busy")
        page.set_status("Restoring…")
        args = ["--backup-file", self.opts.backup_file]
        page.log("$ install.sh --root-step restore")
        self.helper.run_step("restore", args, page.log, self.on_restore_system_done)

    def on_restore_system_done(self, code):
        """Then the GNOME settings, as the desktop user, not as root."""
        page = self.restore_page
        if code != 0:
            page.set_step("restore", "fail")
            page.set_status("Restoring failed. See the details above.", error=True)
            page.set_buttons(self.close_button(), self.retry_button(self.on_restore_ready))
            return
        page.set_step("restore", "ok")
        page.set_step("gnome", "busy")
        page.log("$ install.sh --gnome-restore")
        if self.demo:
            self.helper.run_step("gnome-restore", [], page.log, self.on_restore_gnome_done)
        else:
            run_user_command(["bash", INSTALL_SH, "--gnome-restore", "--backup-file",
                              self.opts.backup_file], page.log, self.on_restore_gnome_done)

    def on_restore_gnome_done(self, code):
        """Restore finished: show the result."""
        page = self.restore_page
        page.set_step("gnome", "ok" if code == 0 else "fail")
        if code != 0:
            page.set_status("The keyboard is restored, but the GNOME settings could not be. "
                            "See the details above.", error=True)
        else:
            page.set_status("Done: your keyboard works as it did before. Log out and back in "
                            "if a shortcut still behaves oddly.")
        if self.opts.screenshots:
            GLib.timeout_add(300, self.save_shot, "restore")
        close = Gtk.Button(label="Close")
        close.add_css_class("suggested-action")
        close.connect("clicked", lambda *_: self.close())
        page.set_buttons(close)
        if self.demo:
            GLib.timeout_add(1500, lambda: self.close() or GLib.SOURCE_REMOVE)

    # -- helpers ----------------------------------------------------------------

    def pm_suffix(self):
        """" (packages via dnf)" or "", for the texts."""
        return f" (packages via {self.pm})" if self.pm else ""

    def components_intro(self):
        """The text above the steps of the components page."""
        return ("The keyd service is downloaded and built for your computer; missing build "
                f"tools are installed{self.pm_suffix()}. This can take a minute or two.")

    def replace_page(self, name, widget):
        """Put a newly built page in place of the old one and show it."""
        ktg.replace_page(self.stack, name, widget)
        self.stack.set_visible_child_name(name)
        self.set_focus_visible(False)
        if self.opts.screenshots:
            GLib.timeout_add(700, self.save_shot, name)

    def show(self, name):
        """Show a page that exists already."""
        self.stack.set_visible_child_name(name)
        # Key presses (key test, terminal) turn on GTK's focus ring; a new
        # page should not start with a ring around its first control.
        self.set_focus_visible(False)
        if self.opts.screenshots:
            GLib.timeout_add(700, self.save_shot, name)

    def save_shot(self, name):
        """Save a PNG of the window (development, --screenshots)."""
        ktg.save_shot(self, self.opts.screenshots, name, prefix="installer-")
        return GLib.SOURCE_REMOVE

    # -- page 1: welcome --------------------------------------------------------

    def build_welcome(self):
        """The first page: what the program does, this system, and Restore if
        the layout is applied.
        """
        box = ktg.page_box()
        box.append(title_label("Make your keyboard work like a Mac"))
        box.append(text_label(
            "The keys next to the space bar get their Mac roles, and the usual Mac "
            "shortcuts start to work: Cmd+C, Cmd+Tab, Cmd+Space and more."))
        box.append(mapping_diagram())

        name = self.osinfo.get("PRETTY_NAME", "Unknown Linux")
        if self.pm in ("apt", "dnf"):
            system = f"<b>{GLib.markup_escape_text(name)}</b> · packages are installed with <b>{self.pm}</b>"
        elif self.pm == "rpm-ostree":
            system = (f"<b>{GLib.markup_escape_text(name)}</b> · image-based system: build tools "
                      "may need <tt>rpm-ostree install gcc make git</tt> first")
        else:
            system = (f"<b>{GLib.markup_escape_text(name)}</b> · not Fedora or Ubuntu: missing "
                      "build tools (gcc, make, git) must be installed by hand")
        box.append(text_label(system, markup=True))

        steps = Gtk.Label(xalign=0, wrap=True)
        steps.set_markup(
            "<b>What happens next</b>\n"
            "1.  Install the keyd key remapping service\n"
            "2.  A one-minute test of your keys, and of the Fn keys if you like\n"
            "3.  Apply the Mac layout and adjust GNOME shortcuts")
        box.append(steps)
        box.append(Gtk.Box(vexpand=True))
        available, restore_text = self.restore_info()
        if available:
            box.append(text_label(
                f"<b>Already installed.</b> {GLib.markup_escape_text(restore_text)} "
                "<b>Restore defaults</b> undoes everything.", markup=True))
        else:
            box.append(text_label(
                "Your password is asked once, in a system dialog. The current state is saved "
                "first, so everything can be restored later.", dim=True))

        cancel = Gtk.Button(label="Cancel")
        cancel.connect("clicked", lambda *_: self.close())
        start = Gtk.Button(label="Install again" if available else "Install")
        start.add_css_class("suggested-action")
        start.connect("clicked", self.on_install)
        buttons = [cancel, start]
        if available:
            buttons.insert(0, self.restore_button())
        box.append(button_row(*buttons))
        return box

    # -- page 2: components -----------------------------------------------------

    def on_install(self, *_):
        """The Install button: get the helper running (the password)."""
        self.show("components")
        page = self.components
        page.set_buttons(self.cancel_button())
        page.set_step("password", "busy")
        page.set_status("Waiting for the password dialog…")
        self.after_password = self.on_helper_ready
        if self.helper_started:
            self.on_helper_ready()
            return
        self.helper.start(lambda: self.after_password(), self.on_helper_failure)

    def on_helper_ready(self):
        """The helper runs: install keyd and the build tools."""
        self.helper_started = True
        # From now on things change: keep backup.txt as the state to restore.
        self.mark_applied()
        page = self.components
        page.set_step("password", "ok")
        page.set_step("components", "busy")
        page.set_status("Installing… (see the details below)")
        page.log(f"$ install.sh --root-step components{self.pm_suffix()}")
        self.helper.run_step("components", [], page.log, self.on_components_done)

    def on_helper_failure(self, message):
        """The helper could not start or stopped: mark the running step failed.

        Only a LogPage shows it here; the key test pages show their own error.
        """
        self.helper_started = False
        page = self.stack.get_visible_child()
        if isinstance(page, LogPage):
            for key in page.rows:
                icon, _ = page.rows[key]
                if icon.get_visible_child_name() == "busy":
                    page.set_step(key, "fail")
            page.set_status(message, error=True)
            retry = self.start_restore if page is getattr(self, "restore_page", None) else self.on_install
            page.set_buttons(self.close_button(), self.retry_button(retry))

    def on_components_done(self, code):
        """keyd is installed: go on to the key test."""
        page = self.components
        if code != 0:
            page.set_step("components", "fail")
            page.set_status("Installing the components failed. See the details above; "
                            "the Linux troubleshooting section of README.md may help.", error=True)
            page.set_buttons(self.close_button(), self.retry_button(self.on_helper_ready))
            return
        page.set_step("components", "ok")
        page.set_status("Done.")
        if self.opts.screenshots:
            # Give GTK a frame to draw the finished log before the snapshot.
            GLib.timeout_add(300, self.save_shot, "components")
        GLib.timeout_add(900, self.start_key_test)

    # -- page 3: key test -------------------------------------------------------

    def start_key_test(self):
        """Show a new key test page, reading the keys through the helper."""
        if self.key_panel is not None:
            self.key_panel.cleanup()
        self.key_panel = ktg.KeyTestPanel(
            self.opts.keycodes, self.helper.key_source(), on_done=self.on_test_done,
            on_cancel=self.close, demo=self.demo,
            shots=self.opts.screenshots, done_label="Continue", password_note=False,
            saved_results=self.opts.keycodes, on_reuse=self.on_reuse_results)
        self.replace_page("test", self.key_panel)
        if self.demo == "quit":
            GLib.timeout_add(800, lambda: self.key_panel.on_start() or GLib.SOURCE_REMOVE)
        return GLib.SOURCE_REMOVE

    def on_test_done(self):
        """The key test is done: go on to the Fn keys."""
        self.key_panel.cleanup()
        self.start_fn_keys()

    def on_reuse_results(self):
        """The saved results were taken: the Fn keys in them count too.

        Without saved Fn keys the step is shown: it may never have been done.
        """
        if kt.read_fnkeys(self.opts.keycodes):
            self.key_panel.cleanup()
            self.on_fn_done()
        else:
            self.on_test_done()

    # -- Fn keys ----------------------------------------------------------------

    def start_fn_keys(self):
        """Show the Fn keys test."""
        self.fn_panel = FnKeysPanel(
            self.opts.keycodes, self.helper.key_source(), on_done=self.on_fn_done,
            on_cancel=self.close, demo=bool(self.demo))
        self.replace_page("fnkeys", self.fn_panel)
        self.fn_panel.start()
        if self.demo == "quit":
            # Skip F1, F2 needs no change, F3 is caught and waits for the second press.
            def send(*keys):
                for kind, order in (("press", keys), ("release", keys[::-1])):
                    for key in order:
                        self.fn_panel.on_source_event({"type": kind, "keyd": key})

            self.fn_panel.on_skip()
            send("brightnessdown")
            send("brightnessdown")
            send("leftmeta", "leftshift", "s")
            GLib.timeout_add(1500, lambda: self.fn_panel.finish() or GLib.SOURCE_REMOVE)

    def on_fn_done(self):
        """The Fn keys are done: show the review page."""
        self.replace_page("review", self.build_review())
        if self.demo == "quit":
            GLib.timeout_add(1500, lambda: self.on_apply() or GLib.SOURCE_REMOVE)

    # -- page 4: review ---------------------------------------------------------

    def build_review(self):
        """The review page: the layout to apply and its options.

        The options start from install.sh's command line (it found AltGr in
        the input sources and passed --keep-altgr).
        """
        box = ktg.page_box()
        box.append(title_label("Your Mac layout"))
        box.append(text_label(
            "Left <b>Ctrl</b> works as <b>Control</b> when held and switches the input "
            "language when tapped (like the Globe key).", markup=True))

        self.diagram_holder = Gtk.Box(halign=Gtk.Align.CENTER)
        box.append(self.diagram_holder)

        options = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        altgr_note = ("your layout types characters with AltGr: leave it off"
                      if self.opts.keep_altgr else
                      "turn off to keep AltGr for typing special characters")
        self.opt_ralt = Gtk.CheckButton(label=f"Right Alt becomes Command ({altgr_note})",
                                        active=not self.opts.keep_altgr)
        self.opt_rctrl = Gtk.CheckButton(label="Right Ctrl becomes Option",
                                         active=not self.opts.keep_right_ctrl)
        self.opt_apple = Gtk.CheckButton(
            label="Apple keyboards keep their Mac key order (fn, control, option, command)",
            active=not self.opts.no_apple)
        self.opt_gnome = Gtk.CheckButton(
            label="Adjust GNOME shortcuts (Cmd+Tab, layout switch, screenshots, …) — recommended",
            active=not self.opts.skip_gnome)
        for check in (self.opt_ralt, self.opt_rctrl):
            check.connect("toggled", lambda *_: self.update_diagram())
        for check in (self.opt_ralt, self.opt_rctrl, self.opt_apple, self.opt_gnome):
            options.append(check)
        box.append(options)
        self.update_diagram()

        kept = kt.read_fnkeys(self.opts.keycodes)
        if kept:
            box.append(text_label("What these keys send is left as it is: " + ", ".join(
                f"Fn+{key.upper()} ({kt.chord_text(chord)})" for key, chord in kept.items())
                + "."))
        box.append(Gtk.Box(vexpand=True))
        results = text_label(f"Key test results: {os.path.basename(self.opts.keycodes)}", dim=True)
        results.set_tooltip_text(self.opts.keycodes)
        box.append(results)
        again = Gtk.Button(label="Test keys again")
        again.connect("clicked", lambda *_: self.start_key_test())
        apply = Gtk.Button(label="Apply")
        apply.add_css_class("suggested-action")
        apply.connect("clicked", self.on_apply)
        box.append(button_row(self.cancel_button(), again, apply))
        return box

    def update_diagram(self):
        """Draw the diagram again after a check box changed."""
        child = self.diagram_holder.get_first_child()
        if child is not None:
            self.diagram_holder.remove(child)
        self.diagram_holder.append(mapping_diagram(
            right_alt=self.opt_ralt.get_active(), right_ctrl=self.opt_rctrl.get_active()))

    # -- page 5: apply ----------------------------------------------------------

    def on_apply(self, *_):
        """Write the keyd config as root, with the options of the review page.

        The AltGr choice is always passed: install.sh must not detect it
        again and overrule the user.
        """
        steps = [("config", "Keyboard layout (keyd config, start the service)")]
        if self.opt_gnome.get_active():
            steps.append(("gnome", "GNOME shortcuts (as your user)"))
        self.apply_page = LogPage("Applying the layout",
                                  "Almost done: the keyboard layout is written and enabled.", steps)
        self.replace_page("apply", self.apply_page)
        self.apply_page.set_buttons(self.cancel_button())
        args = ["--keycodes", self.opts.keycodes, "--backup-file", self.opts.backup_file]
        args.append("--no-keep-altgr" if self.opt_ralt.get_active() else "--keep-altgr")
        if self.opts.xkb_layout:
            args += ["--xkb-layout", self.opts.xkb_layout]
        if not self.opt_rctrl.get_active():
            args.append("--keep-right-ctrl")
        if not self.opt_apple.get_active():
            args.append("--no-apple")
        if self.opts.mac_keyboard:
            args += ["--mac-keyboard", self.opts.mac_keyboard]
        self.apply_page.set_step("config", "busy")
        self.apply_page.log("$ install.sh --root-step config " + " ".join(args))
        self.helper.run_step("config", args, self.apply_page.log, self.on_config_done)

    def on_config_done(self, code):
        """keyd runs the layout: then the GNOME shortcuts, as the desktop user."""
        page = self.apply_page
        if code != 0:
            page.set_step("config", "fail")
            page.set_status("Applying the layout failed. See the details above.", error=True)
            page.set_buttons(self.close_button(), self.retry_button(self.on_apply))
            return
        page.set_step("config", "ok")
        if self.opts.screenshots:
            GLib.timeout_add(300, self.save_shot, "apply")
        if "gnome" not in page.rows:
            self.finish()
            return
        page.set_step("gnome", "busy")
        page.log("$ install.sh --gnome-step")
        if self.demo:
            self.helper.run_step("gnome", [], page.log, self.on_gnome_done)
        else:
            run_user_command(["bash", INSTALL_SH, "--gnome-step"], page.log, self.on_gnome_done)

    def on_gnome_done(self, code):
        """GNOME is done: show the last page, or offer to continue anyway."""
        page = self.apply_page
        page.set_step("gnome", "ok" if code == 0 else "fail")
        if code != 0:
            page.set_status("The keyboard layout works, but the GNOME shortcuts could not be "
                            "changed. See the details above.", error=True)
            page.set_buttons(self.close_button(), self.continue_button())
            return
        self.finish()

    # -- page 6: done -----------------------------------------------------------

    def finish(self):
        """Show the last page after a short pause."""
        GLib.timeout_add(500, lambda: self.replace_page("done", self.build_done())
                         or GLib.SOURCE_REMOVE)
        if self.demo == "quit":
            GLib.timeout_add(2000, lambda: self.close() or GLib.SOURCE_REMOVE)

    def build_done(self):
        """The last page: shortcuts to try, and how to undo everything."""
        box = ktg.page_box()
        box.append(title_label("Your keyboard now works like a Mac"))
        box.append(text_label(
            "Try a few shortcuts right away. <b>Cmd</b> is your <b>Alt</b> key, "
            "<b>Option</b> is <b>Win</b>:", markup=True))
        grid = Gtk.Grid(column_spacing=24, row_spacing=6)
        for row, (keys, action) in enumerate(CHEAT_SHEET):
            k = Gtk.Label(label=keys, xalign=0)
            k.add_css_class("heading")
            grid.attach(k, 0, row, 1, 1)
            grid.attach(Gtk.Label(label=action, xalign=0), 1, row, 1, 1)
        box.append(grid)
        box.append(Gtk.Box(vexpand=True))
        box.append(text_label(
            "<b>If something goes wrong:</b> press <b>Backspace + Escape + Enter</b> together "
            "to switch the remapping off at once. <b>Restore defaults</b> (here, or on "
            "the first page when you run the installer again) undoes everything.", markup=True))
        close = Gtk.Button(label="Finish")
        close.add_css_class("suggested-action")
        close.connect("clicked", lambda *_: self.close())
        box.append(button_row(self.restore_button(), close))
        return box

    # -- buttons / closing ------------------------------------------------------

    def cancel_button(self):
        """A Cancel button, which closes the window."""
        b = Gtk.Button(label="Cancel")
        b.connect("clicked", lambda *_: self.close())
        return b

    def close_button(self):
        """A Close button."""
        b = Gtk.Button(label="Close")
        b.connect("clicked", lambda *_: self.close())
        return b

    def retry_button(self, action):
        """A "Try again" button that runs action."""
        b = Gtk.Button(label="Try again")
        b.add_css_class("suggested-action")
        b.connect("clicked", lambda *_: action())
        return b

    def continue_button(self):
        """A Continue button to the last page (after a GNOME failure)."""
        b = Gtk.Button(label="Continue")
        b.add_css_class("suggested-action")
        b.connect("clicked", lambda *_: self.replace_page("done", self.build_done()))
        return b

    def confirm_close(self, step):
        """Ask before closing while a step runs; "Close" closes the window."""
        if step == "components":
            detail = ("The command that is running now is finished first, so that no "
                      "package is left half installed. Then the installation stops.")
        else:
            detail = ("Settings are being changed, which takes a few seconds. Closing "
                      "now can leave them half changed.")
        dialog = Gtk.AlertDialog(message="Close while the installer is working?", detail=detail)
        dialog.set_buttons(["Keep open", "Close"])
        dialog.set_cancel_button(0)
        dialog.set_default_button(0)

        def answered(d, result):
            try:
                if d.choose_finish(result) == 1:
                    self.close_confirmed = True
                    self.close()
            except GLib.Error:
                pass
        dialog.choose(self, None, answered)

    def on_close(self, *_):
        """Clean up when the window closes: keys, overview key and the helper.

        Returning False lets the window close; True keeps it open, to ask
        first while a step runs (waiting for the password does not count).
        """
        page = self.stack.get_visible_child()
        step = page.busy_step() if isinstance(page, LogPage) else None
        if step not in (None, "password") and not self.close_confirmed:
            self.confirm_close(step)
            return True
        if self.key_panel is not None:
            self.key_panel.cleanup()
        if self.fn_panel is not None:
            self.fn_panel.cleanup()
        self.helper.stop()
        return False


class InstallerApp(Gtk.Application):
    """The application of the installer; NON_UNIQUE as for the key test."""

    def __init__(self, opts):
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.opts = opts

    def do_startup(self):
        """Load libadwaita, both style sheets and the icon."""
        Gtk.Application.do_startup(self)
        if ktg.Adw is not None:
            ktg.Adw.init()
        ktg.install_css()
        ktg.use_app_icon()
        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        from gi.repository import Gdk
        Gtk.StyleContext.add_provider_for_display(
            Gdk.Display.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def do_activate(self):
        """Open the window; a --demo quit or restore run goes on by itself."""
        win = InstallerWindow(self, self.opts)
        win.present()
        if self.opts.screenshots:
            GLib.timeout_add(700, win.save_shot, "welcome")
        if self.opts.demo == "quit":
            GLib.timeout_add(1200, lambda: win.on_install() or GLib.SOURCE_REMOVE)
        elif self.opts.demo == "restore":
            GLib.timeout_add(1200, lambda: win.on_restore_clicked() or GLib.SOURCE_REMOVE)


def main():
    """Parse the options (install.sh passes them on) and run the installer."""
    parser = argparse.ArgumentParser(description="Graphical installer.")
    parser.add_argument("--keycodes", default=kt.DEFAULT_OUTPUT,
                        help="where key test results are saved / read")
    parser.add_argument("--keep-altgr", action="store_true")
    parser.add_argument("--xkb-layout", default="",
                        help="layout Cmd shortcuts follow (install.sh --xkb-layout)")
    parser.add_argument("--keep-right-ctrl", action="store_true")
    parser.add_argument("--skip-gnome", action="store_true")
    parser.add_argument("--no-apple", action="store_true")
    parser.add_argument("--backup-file", default=DEFAULT_BACKUP,
                        help="previous state, saved before the first installation")
    parser.add_argument("--mac-keyboard", default="",
                        help="vendor:product ids of keyboards with Mac key order")
    parser.add_argument("--demo", nargs="?", const="manual", choices=("manual", "quit", "restore"),
                        help="development: walk through without root; nothing is installed")
    parser.add_argument("--screenshots", metavar="DIR",
                        help="with --demo: save a PNG of every page to DIR")
    opts = parser.parse_args()
    if opts.screenshots and not opts.demo:
        opts.demo = "quit"
    if not opts.demo:
        ktg.install_user_icon(APP_ID, "Mac keyboard", os.path.join(ROOT, "install.sh"))
    return InstallerApp(opts).run([sys.argv[0]])


if __name__ == "__main__":
    sys.exit(main())
