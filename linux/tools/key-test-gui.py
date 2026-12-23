#!/usr/bin/env python3
"""Graphical key test for keyboard-like-mac (GTK 4).

Asks the user to press each modifier key and shows what Linux receives.
The window runs as the normal user; reading raw keyboard events needs root,
so a small helper (key-test.py --stream) is started through pkexec, which
asks for the password in a graphical dialog.

KeyTestPanel is also embedded in the graphical installer
(tools/installer-gui.py), which feeds it key events from its own root helper.

The results are saved to keycodes.txt (same format as the terminal test),
which install.sh reads.

Usage: python3 tools/key-test-gui.py [--output FILE] [--demo]
"""

import argparse
import importlib.util
import json
import os
import sys
import time

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gio, GLib, Gtk, Pango  # noqa: E402

try:
    gi.require_version("Adw", "1")
    from gi.repository import Adw  # noqa: E402
except (ValueError, ImportError):
    Adw = None

HERE = os.path.dirname(os.path.abspath(__file__))
HELPER = os.path.join(HERE, "key-test.py")

# Reuse the key tables and the keycodes.txt writer from the terminal test.
_spec = importlib.util.spec_from_file_location("key_test", HELPER)
kt = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(kt)

APP_ID = "io.github.anva.KeyboardLikeMac.KeyTest"

# App icon, shared by the installer and the key test.
ICON_NAME = "io.github.anva.KeyboardLikeMac"
# Icon and .desktop files of the old project name (linux-keyboard-like-mac).
OLD_ICON_NAME = "io.github.anva.LinuxKeyboardLikeMac"
ICON_FILE = os.path.join(HERE, "icon.svg")

# Window size: large enough for the widest key row (laptop + right keys) and
# the summary table without scrolling; can be made bigger, not smaller.
DEFAULT_WIDTH, DEFAULT_HEIGHT = 820, 680
MIN_WIDTH, MIN_HEIGHT = 800, 660

# Keys that are never one of the tested modifiers; they can arrive when the
# user activates a button with the keyboard, so they are ignored.
IGNORED_CODES = {1, 15, 28, 57, 96}  # Esc, Tab, Enter, Space, keypad Enter

# Time to wait for more events after the first one (some keys send several).
COLLECT_MS = 300
# Pause after a result before the next key, so the user sees the result.
NEXT_STEP_MS = 700
# USB vendor ids of Apple keyboards (USB, Bluetooth); install.sh handles them.
APPLE_VENDORS = {"05ac", "004c"}

CSS = b"""
.keycap {
    border: 1px solid alpha(currentColor, 0.35);
    border-radius: 8px;
    padding: 10px 6px;
    min-width: 76px;
    background: alpha(currentColor, 0.06);
}
.keycap label.cap { font-weight: bold; }
.keycap.space { min-width: 120px; opacity: 0.45; }
.keycap.small { padding: 6px 4px; min-width: 52px; }
.keycap.small.space { min-width: 80px; }
.keycap.small.narrow { min-width: 40px; }
.fn-skip-list { background: #ffe9a8; color: #5c3d00; border-radius: 8px; padding: 10px; }
.fn-again { color: #1a6fd6; font-size: 13pt; font-weight: bold; }
button.fn-skip { background: #3584e4; color: white; font-size: 13pt; font-weight: bold;
                 min-width: 220px; min-height: 34px; }
button.fn-skip:disabled { background: #c9c9ce; color: white; opacity: 1; filter: none; }
.skip-hint { font-size: 12pt; }
.keycap.current { background: #3584e4; color: white; border-color: #1c71d8; }
.keycap.ok { background: alpha(#2ec27e, 0.25); border-color: #2ec27e; }
.keycap.none { border-style: dashed; opacity: 0.6; }
.keycap.big { padding: 14px 18px; min-width: 96px; }
.keycap.big label.cap { font-size: 20pt; }
.keycap.big.held { background: alpha(#3584e4, 0.2); border-color: #3584e4; }
.plus { font-size: 24pt; font-weight: bold; opacity: 0.7; }
.instruction { padding: 16px; border-radius: 12px; background: alpha(currentColor, 0.04); }
.instruction-caption { font-size: 12pt; }
.pill { padding: 4px 12px; border-radius: 999px; background: alpha(currentColor, 0.08); }
.pill.active { background: #3584e4; color: white; font-weight: bold; }
.pill.done { background: alpha(#2ec27e, 0.25); }
.big-title { font-size: 22pt; font-weight: bold; }
.step-title { font-size: 26pt; font-weight: bold; }
.choice { padding: 12px; border-radius: 10px; }
.result-ok { color: #26a269; font-weight: bold; }
.result-none { color: #c64600; font-weight: bold; }
"""


def short_label(label):
    """'Win (Super)' -> 'Win', 'right Alt (AltGr)' -> 'Alt'."""
    text = label.split(" (")[0]
    return text.replace("right ", "")


class KeyCap(Gtk.Box):
    """One drawn key with a status line under it."""

    def __init__(self, label, side="", space=False, classes=()):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.cap = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        self.cap.add_css_class("keycap")
        for cls in classes:
            self.cap.add_css_class(cls)
        if space:
            self.cap.add_css_class("space")
        side_label = Gtk.Label(label=side)
        side_label.add_css_class("dim-label")
        side_label.add_css_class("caption")
        name = Gtk.Label(label=label)
        name.add_css_class("cap")
        self.label = name
        self.cap.append(side_label)
        self.cap.append(name)
        # Short text (two lines at most) so the key does not get wider.
        self.status = Gtk.Label(label="", justify=Gtk.Justification.CENTER,
                                wrap=True, max_width_chars=9)
        self.status.add_css_class("caption")
        self.append(self.cap)
        self.append(self.status)

    def set_state(self, state, text=""):
        """Colour the cap ("current", "ok", "none" or "" for plain) and set its status."""
        for cls in ("current", "ok", "none"):
            self.cap.remove_css_class(cls)
        if state:
            self.cap.add_css_class(state)
        self.status.set_text(text)


def key_row(keys, with_space_after_left=True, small=False):
    """keys: list of (label, role). Returns (box, {index: KeyCap})."""
    classes = ("small",) if small else ()
    row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6 if small else 8)
    row.set_halign(Gtk.Align.CENTER)
    caps = {}
    space_added = False
    for i, (label, role) in enumerate(keys):
        is_right = kt.is_right_role(role)
        if is_right and not space_added and with_space_after_left:
            row.append(KeyCap("Space", space=True, classes=classes))
            space_added = True
        cap = KeyCap(short_label(label), side="right" if is_right else "left", classes=classes)
        caps[i] = cap
        row.append(cap)
    if not space_added and with_space_after_left:
        row.append(KeyCap("Space", space=True, classes=classes))
    return row, caps


def page_box():
    """An empty page: a vertical box with the usual margins."""
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    for side in ("top", "bottom", "start", "end"):
        getattr(box, f"set_margin_{side}")(24)
    return box


def replace_page(stack, name, widget):
    """Put a newly built page into the stack in place of the old one with that name."""
    old = stack.get_child_by_name(name)
    if old is not None:
        stack.remove(old)
    stack.add_named(widget, name)


def save_shot(window, directory, name, prefix=""):
    """Save the window as directory/PREFIXNAME.png (development, --screenshots).

    Also prints the least size the content needs, to notice when a page
    would make the window grow.
    """
    width, height = window.get_width(), window.get_height()
    paintable = Gtk.WidgetPaintable.new(window)
    snapshot = Gtk.Snapshot.new()
    paintable.snapshot(snapshot, width, height)
    node = snapshot.to_node()
    if node is None:
        print(f"shot {name}: nothing to render")
        return
    os.makedirs(directory, exist_ok=True)
    texture = window.get_renderer().render_texture(node, None)
    texture.save_to_png(os.path.join(directory, f"{prefix}{name}.png"))
    minimum, _natural = window.get_child().get_preferred_size()
    print(f"shot {name}: window {width}x{height}, content needs at least "
          f"{minimum.width}x{minimum.height}")


class OverviewKey:
    """Keeps the Win key from opening the GNOME overview while keys are tested.

    The overview would hide the window. The key is off only while a test
    runs; restore() puts it back and is safe to call more than once.
    """

    def __init__(self, enabled=True):
        self.enabled = enabled      # False in a demo: change nothing
        self.saved = None           # the overlay-key value while it is off

    @staticmethod
    def settings():
        """GNOME's window manager settings, or None outside GNOME."""
        source = Gio.SettingsSchemaSource.get_default()
        if source is None or source.lookup("org.gnome.mutter", True) is None:
            return None
        return Gio.Settings.new("org.gnome.mutter")

    def disable(self):
        """Turn the overview key off, remembering its value."""
        settings = self.settings() if self.enabled else None
        if settings is None or self.saved is not None:
            return
        self.saved = settings.get_string("overlay-key")
        settings.set_string("overlay-key", "")
        Gio.Settings.sync()

    def restore(self):
        """Give the Win key back to the GNOME overview."""
        settings = self.settings()
        if settings is None or self.saved is None:
            return
        settings.set_string("overlay-key", self.saved)
        Gio.Settings.sync()
        self.saved = None


class KeyTestPanel(Gtk.Box):
    """The whole key test (intro, steps, summary) as one embeddable widget.

    source:      object with start(panel) / stop(); it calls panel.on_source_ready(),
                 panel.on_source_event(msg) and panel.on_source_error(text).
                 None = demo mode (fake presses).
    on_done:     called when the user leaves the summary (or uses saved results).
    on_cancel:   called by the Cancel buttons.
    done_label:  label of the summary's main button ("Close", "Continue").
    saved_results: path of earlier results that may be reused instead of testing.
    on_reuse:    called when the user takes them (default: on_done).
    """

    def __init__(self, output, source, on_done, on_cancel, demo=None, shots=None,
                 done_label="Close", password_note=True, saved_results=None,
                 on_reuse=None):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, vexpand=True, hexpand=True)
        self.shots = shots      # development: directory for window snapshots
        self.output = output
        self.demo = demo
        self.source = source
        self.on_done = on_done
        self.on_reuse = on_reuse or on_done
        self.on_cancel = on_cancel
        self.done_label = done_label
        self.password_note = password_note
        self.saved_results = saved_results
        self.source_running = False
        self.overview = OverviewKey(enabled=not demo)

        self.keys = []          # [(label, role, expected)]
        self.results = []       # [(label, role, [Press])]
        self.mac_layout = False
        self.combos = {}        # role -> long text (saved to keycodes.txt)
        self.combo_short = {}   # role -> short text (summary table)
        self.step = -1
        self.phase = "single"   # "single": press the key alone; "combo": key + other key
        self.single_code = None # code seen for the current key in the single step
        self.held = set()       # codes currently held down
        self.collecting = None  # list of Press while a key is being read
        self.waiting = False

        # Pages: intro -> waiting (for the password) -> test -> summary. The test and
        # summary pages depend on the chosen keys, so they are built when needed and
        # replace the empty boxes added here.
        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.SLIDE_LEFT_RIGHT)
        self.stack.add_named(self.build_intro(), "intro")
        self.stack.add_named(self.build_waiting(), "waiting")
        self.test_page = Gtk.Box()
        self.stack.add_named(self.test_page, "test")
        self.summary_page = Gtk.Box()
        self.stack.add_named(self.summary_page, "summary")
        self.stack.set_vexpand(True)
        self.append(self.stack)

    # -- pages ------------------------------------------------------------------

    def build_intro(self):
        """The first page: the keyboard type and the right-hand keys."""
        box = page_box()

        title = Gtk.Label(label="Let's check your keyboard", xalign=0)
        title.add_css_class("big-title")
        box.append(title)

        text = Gtk.Label(
            xalign=0, wrap=True,
            label="You will be asked to press a few keys one by one, so the installer "
                  "knows exactly what your keyboard sends. It takes about a minute.")
        box.append(text)

        question = Gtk.Label(xalign=0, label="Which keys are left of the space bar?")
        question.add_css_class("heading")
        box.append(question)

        self.layout_buttons = []
        group = None
        for i, (title_text, layout, _right) in enumerate(kt.LAYOUTS):
            choice = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16)
            choice.add_css_class("choice")
            check = Gtk.CheckButton(label=title_text)
            if group is None:
                group = check
                check.set_active(True)
            else:
                check.set_group(group)
            check.set_size_request(220, -1)
            choice.append(check)
            row, _ = key_row([(label, role) for label, role, _ in layout], small=True)
            row.set_halign(Gtk.Align.START)
            choice.append(row)
            # Clicking anywhere on the row selects it.
            click = Gtk.GestureClick()
            click.connect("released", lambda *_a, c=check: c.set_active(True))
            choice.add_controller(click)
            box.append(choice)
            self.layout_buttons.append(check)

        self.right_check = Gtk.CheckButton(
            label="Also test the keys right of the space bar", active=True)
        box.append(self.right_check)

        spacer = Gtk.Box(vexpand=True)
        box.append(spacer)

        if self.password_note:
            note = Gtk.Label(
                xalign=0, wrap=True,
                label="Reading the keyboard needs administrator rights: after you press "
                      "Start, your password will be asked in a system dialog.")
            note.add_css_class("dim-label")
            box.append(note)

        buttons = Gtk.Box(spacing=12, halign=Gtk.Align.END)
        cancel = Gtk.Button(label="Cancel")
        cancel.connect("clicked", lambda *_: self.on_cancel())
        if self.saved_results and os.path.isfile(self.saved_results):
            reuse = Gtk.Button(label="Use previous results")
            reuse.set_tooltip_text(f"Skip the test and use {self.saved_results}")
            reuse.connect("clicked", lambda *_: self.on_reuse())
            buttons.append(reuse)
        start = Gtk.Button(label="Start")
        start.add_css_class("suggested-action")
        start.connect("clicked", self.on_start)
        buttons.append(cancel)
        buttons.append(start)
        box.append(buttons)
        # Focus Start instead of the first choice, and hide the focus ring
        # GTK shows when the window was opened from the keyboard.
        box.connect("map", lambda *_: self.focus_quietly(start))
        return box

    def focus_quietly(self, widget):
        """Focus a widget without showing the focus ring."""
        widget.grab_focus()
        root = widget.get_root()
        if root is not None:
            root.set_focus_visible(False)

    def build_waiting(self):
        """The page shown while the password dialog of pkexec is open."""
        box = page_box()
        box.set_valign(Gtk.Align.CENTER)
        spinner = Gtk.Spinner(spinning=True)
        spinner.set_size_request(48, 48)
        box.append(spinner)
        label = Gtk.Label(label="Waiting for the password dialog…")
        label.add_css_class("heading")
        box.append(label)
        return box

    def build_test_page(self):
        """The page of the steps: what to press, the keyboard row and the status."""
        box = page_box()
        self.step_counter = Gtk.Label(xalign=0)
        self.step_counter.add_css_class("dim-label")
        box.append(self.step_counter)

        # Two checks per key: "1 Press alone" -> "2 Hold + press".
        pills = Gtk.Box(spacing=8)
        self.pill_single = Gtk.Label(label="1 · Press alone")
        self.pill_combo = Gtk.Label(label="2 · Hold + press another key")
        for pill in (self.pill_single, self.pill_combo):
            pill.add_css_class("pill")
            pills.append(pill)
        box.append(pills)

        self.step_title = Gtk.Label(xalign=0, wrap=True)
        self.step_title.add_css_class("step-title")
        box.append(self.step_title)

        # What to press, drawn as big keys, right above the keyboard picture.
        panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        panel.add_css_class("instruction")
        self.instruction = Gtk.Box(spacing=14, halign=Gtk.Align.CENTER)
        self.instruction_caption = Gtk.Label(wrap=True, justify=Gtk.Justification.CENTER)
        self.instruction_caption.add_css_class("instruction-caption")
        panel.append(self.instruction)
        panel.append(self.instruction_caption)
        box.append(panel)

        where = Gtk.Label(label="Where it is on your keyboard:", xalign=0.5)
        where.add_css_class("dim-label")
        where.set_margin_top(8)
        box.append(where)
        row, self.caps = key_row([(label, role) for label, role, _ in self.keys])
        box.append(row)
        box.append(Gtk.Box(vexpand=True))

        self.step_status = Gtk.Label(xalign=0.5, wrap=True)
        self.step_status.add_css_class("heading")
        box.append(self.step_status)
        self.step_hint = Gtk.Label(xalign=0.5, wrap=True, justify=Gtk.Justification.CENTER)
        self.step_hint.add_css_class("dim-label")
        box.append(self.step_hint)
        hint = Gtk.Label(label="Nothing happens, or there is no such key? Click Skip.",
                         xalign=0.5)
        hint.add_css_class("skip-hint")
        box.append(hint)

        buttons = Gtk.Box(spacing=12, halign=Gtk.Align.END)
        cancel = Gtk.Button(label="Cancel")
        cancel.connect("clicked", lambda *_: self.on_cancel())
        # Not focusable: Space or Enter during the test must not click it.
        skip = Gtk.Button(label="Skip", focusable=False)
        skip.connect("clicked", self.on_skip)
        buttons.append(cancel)
        buttons.append(skip)
        box.append(buttons)
        return box

    def build_summary_page(self):
        """The results table; building it also saves them (save_results)."""
        box = page_box()
        title = Gtk.Label(label="Done!", xalign=0)
        title.add_css_class("big-title")
        box.append(title)

        meaning = Gtk.Label(xalign=0, wrap=True)
        meaning.set_markup(self.explain_results())
        box.append(meaning)

        grid = Gtk.Grid(column_spacing=18, row_spacing=8)
        for col, head in enumerate(("Key", "Linux sees", "Name for keyd", "Combination", "Device")):
            h = Gtk.Label(label=head, xalign=0)
            h.add_css_class("heading")
            grid.attach(h, col, 0, 1, 1)
        for row, (label, role, presses) in enumerate(self.results, start=1):
            grid.attach(Gtk.Label(label=label, xalign=0), 0, row, 1, 1)
            coded = [p for p in presses if p.code is not None]
            if coded:
                seen = Gtk.Label(label=kt.kernel_name(coded[0].code), xalign=0)
                seen.add_css_class("result-ok")
                name = kt.keyd_name(coded[0].code)
                device = coded[0].device
            elif presses:
                seen = Gtk.Label(label=f"scan code {presses[0].scan:x} only", xalign=0)
                seen.add_css_class("result-none")
                name, device = "-", presses[0].device
            else:
                seen = Gtk.Label(label="no signal", xalign=0)
                seen.set_tooltip_text("The key is handled by the keyboard itself")
                seen.add_css_class("result-none")
                name, device = "-", ""
            grid.attach(seen, 1, row, 1, 1)
            grid.attach(Gtk.Label(label=name, xalign=0), 2, row, 1, 1)
            combo = Gtk.Label(label=self.combo_short.get(role, "-"), xalign=0)
            combo.set_tooltip_text(self.combos.get(role, ""))
            grid.attach(combo, 3, row, 1, 1)
            dev = Gtk.Label(label=device, xalign=0, ellipsize=Pango.EllipsizeMode.END,
                            max_width_chars=20)
            dev.add_css_class("dim-label")
            dev.set_tooltip_text(device)
            grid.attach(dev, 4, row, 1, 1)
        scroller = Gtk.ScrolledWindow(vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER)
        scroller.set_child(grid)
        box.append(scroller)

        saved = Gtk.Label(xalign=0, wrap=True, selectable=True, max_width_chars=70)
        saved.set_wrap_mode(Pango.WrapMode.WORD_CHAR)  # long paths may break
        saved.add_css_class("dim-label")
        saved.set_text(self.save_results())
        box.append(saved)

        buttons = Gtk.Box(spacing=12, halign=Gtk.Align.END)
        again = Gtk.Button(label="Test again")
        again.connect("clicked", self.on_again)
        close = Gtk.Button(label=self.done_label)
        close.add_css_class("suggested-action")
        close.connect("clicked", lambda *_: self.on_done())
        buttons.append(again)
        buttons.append(close)
        box.append(buttons)
        return box

    # -- flow -------------------------------------------------------------------

    def on_start(self, *_):
        """Start the test with the chosen keyboard type.

        Without a key source (demo) the steps start at once; otherwise the
        source starts the root helper and on_source_ready starts them.
        """
        layout = next(i for i, b in enumerate(self.layout_buttons) if b.get_active())
        _title, left, right = kt.LAYOUTS[layout]
        self.mac_layout = left is kt.MAC_LEFT_KEYS
        self.keys = list(left)
        if self.right_check.get_active():
            self.keys += right
        self.results = []
        self.combos = {}
        self.combo_short = {}
        self.held = set()
        self.step = -1
        replace_page(self.stack, "test", self.build_test_page())
        self.overview.disable()
        if self.source is None:
            self.stack.set_visible_child_name("test")
            self.next_step()
        else:
            self.stack.set_visible_child_name("waiting")
            self.source_running = True
            self.source.start(self)

    def on_again(self, *_):
        """"Test again": back to the first page."""
        self.stack.set_visible_child_name("intro")

    def next_step(self):
        """Move to the next key (single press step)."""
        self.step += 1
        if self.step >= len(self.keys):
            self.finish()
            return GLib.SOURCE_REMOVE
        label, _role, _exp = self.keys[self.step]
        self.phase = "single"
        self.single_code = None
        self.caps[self.step].set_state("current", "now")
        self.step_counter.set_text(f"Key {self.step + 1} of {len(self.keys)}")
        self.set_pills("single")
        self.step_title.set_text(f"Press the {label} key alone")
        self.set_instruction([self.key_cap_spec(self.step)],
                             "Press and release it once, without any other key.")
        self.step_hint.set_text("")
        self.start_waiting()
        return GLib.SOURCE_REMOVE

    def start_combo(self):
        """Second step for the same key: hold it and press another key."""
        label, role, _exp = self.keys[self.step]
        short = short_label(label)
        self.phase = "combo"
        if kt.is_right_role(role):
            # A letter under the right hand.
            self.combo_target, target = kt.KEY_M, "M"
        else:
            self.combo_target, target = kt.KEY_C, "C"
        hint = "This checks that the key stays held while another key is pressed."
        self.combo_target_label = target
        self.caps[self.step].set_state("current", f"hold + {target}")
        self.step_counter.set_text(f"Key {self.step + 1} of {len(self.keys)}")
        self.set_pills("combo")
        side = "right " if kt.is_right_role(role) else ""
        self.step_title.set_text(f"Hold {side}{short}, then press {target}")
        self.set_instruction(
            [self.key_cap_spec(self.step, held=True), (target, "", ())],
            f"1. Press and keep holding {side}{short}   2. Press {target}   3. Release both")
        self.step_hint.set_text(hint)
        self.start_waiting()
        return GLib.SOURCE_REMOVE

    def key_cap_spec(self, index, held=False):
        """(label, side, classes) of a key, for set_instruction."""
        label, role, _exp = self.keys[index]
        side = "right" if kt.is_right_role(role) else "left"
        return (short_label(label), side, ("held",) if held else ())

    def set_instruction(self, caps, caption):
        """caps: [(label, side, classes)], drawn big and joined with '+'."""
        child = self.instruction.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self.instruction.remove(child)
            child = nxt
        for i, (label, side, classes) in enumerate(caps):
            if i:
                plus = Gtk.Label(label="+", valign=Gtk.Align.CENTER)
                plus.add_css_class("plus")
                self.instruction.append(plus)
            cap = KeyCap(label, side=side, classes=("big",) + tuple(classes))
            cap.set_valign(Gtk.Align.CENTER)
            self.instruction.append(cap)
        self.instruction_caption.set_text(caption)

    def set_pills(self, phase):
        """Highlight the step: "1 Press alone" or "2 Hold + press"."""
        for pill in (self.pill_single, self.pill_combo):
            pill.remove_css_class("active")
            pill.remove_css_class("done")
        if phase == "single":
            self.pill_single.add_css_class("active")
        else:
            self.pill_single.add_css_class("done")
            self.pill_combo.add_css_class("active")

    def save_shot(self, name):
        """Save a PNG of the window (development, --screenshots)."""
        if self.shots:
            save_shot(self.get_root(), self.shots, name)
        return GLib.SOURCE_REMOVE

    def start_waiting(self):
        """Wait for the key of the current step (and, in a demo, fake it)."""
        if self.shots:
            GLib.timeout_add(300, self.save_shot, f"{self.step + 1}-{self.phase}")
        self.step_status.set_text("Waiting for the key…")
        self.collecting = None
        self.waiting = True
        if self.demo:
            GLib.timeout_add(600, self.demo_press)

    def on_press(self, press):
        """A key went down: collect it (single step) or check it (combo step).

        The single step collects for COLLECT_MS after the first key, because
        some keys send several codes at once; finish_key then judges them.
        """
        if not self.waiting or press.code in IGNORED_CODES:
            return
        if self.phase == "combo":
            self.on_combo_press(press)
            return
        if self.collecting is None:
            self.collecting = [press]
            GLib.timeout_add(COLLECT_MS, self.finish_key)
        else:
            self.collecting.append(press)

    def on_skip(self, *_):
        """The Skip button: the key sends nothing, or the combo is not checked."""
        if not self.waiting:
            return
        if self.phase == "combo":
            role = self.keys[self.step][1]
            self.combos[role] = "not checked"
            self.combo_short[role] = "skipped"
            self.finish_combo(ok=None)
        else:
            self.collecting = []
            self.finish_key()

    def finish_key(self):
        """End of the single press step."""
        if not self.waiting or self.phase != "single":
            return GLib.SOURCE_REMOVE
        self.waiting = False
        presses = self.collecting or []
        label, role, _expected = self.keys[self.step]
        self.results.append((label, role, presses))
        cap = self.caps[self.step]
        coded = [p for p in presses if p.code is not None]
        if coded:
            self.single_code = coded[0].code
            cap.set_state("ok", "✓ alone")
            self.step_status.set_text(f"✓ Linux sees it as {kt.kernel_name(coded[0].code)}")
        elif presses:
            cap.set_state("none", "scan code")
            self.step_status.set_text("Only a hardware scan code arrived.")
        else:
            cap.set_state("none", "no signal")
            self.step_status.set_text("No signal: this key is handled by the keyboard itself.")
        # Combination check: for every key Linux sees.
        if coded:
            GLib.timeout_add(NEXT_STEP_MS, self.start_combo)
        else:
            GLib.timeout_add(NEXT_STEP_MS, self.next_step)
        return GLib.SOURCE_REMOVE

    def on_combo_press(self, press):
        """A key during the combo step: is it the letter, with the key still held?

        self.held comes from the press and release events of the source, so it
        reflects the physical keys, not what GTK thinks.
        """
        label, role, _exp = self.keys[self.step]
        short = short_label(label)
        code = press.code
        if code is None or code in kt.MODIFIER_CODES or code == self.single_code:
            return  # the held key itself (or another modifier)
        name = kt.kernel_name(code)
        target = self.combo_target_label
        if code != self.combo_target:
            self.step_status.set_text(f"That was {name}. Please hold {short} and press {target}.")
            return
        if self.single_code in self.held:
            self.combos[role] = f"{short} + {target} works ({kt.kernel_name(self.single_code)} held)"
            self.combo_short[role] = f"✓ + {target}"
            self.finish_combo(ok=True, text=f"✓ {short} + {target} works")
        else:
            self.step_status.set_text(
                f"{target} arrived, but {short} was not held at that moment. "
                f"Try again: keep {short} pressed while you press {target}.")

    def finish_combo(self, ok, text=""):
        """End of the combo step; the next key follows after a short pause."""
        self.waiting = False
        cap = self.caps[self.step]
        role = self.keys[self.step][1]
        state = "ok" if self.single_code is not None else "none"
        first = "✓ alone" if self.single_code is not None else "no signal"
        second = self.combo_short.get(role, "")
        cap.set_state(state, f"{first}\n{second}" if second else first)
        if text:
            self.step_status.set_text(text)
        GLib.timeout_add(NEXT_STEP_MS, self.next_step)

    def finish(self):
        """All keys done: stop reading the keyboards and show the summary."""
        self.stop_source()
        self.overview.restore()
        replace_page(self.stack, "summary", self.build_summary_page())
        self.stack.set_visible_child_name("summary")
        root = self.get_root()
        if root is not None:
            root.set_focus_visible(False)
        if self.shots:
            GLib.timeout_add(500, self.save_shot, "9-summary")
        if self.demo == "quit":
            for label, role, presses in self.results:
                print(role, [p.describe() for p in presses], "|", self.combos.get(role))
            GLib.timeout_add(1200, lambda: self.on_done() or GLib.SOURCE_REMOVE)

    def explain_results(self):
        """The sentence above the results table (Pango markup).

        An Apple keyboard is recognized by the vendor ids of the devices that
        sent the keys: install.sh sets those up by itself.
        """
        ids = {p.device_id for _, _, presses in self.results for p in presses if p.device_id}
        apple = bool(ids) and all(i.split(":")[0] in APPLE_VENDORS for i in ids)
        if self.mac_layout:
            if apple:
                return ("This is an <b>Apple keyboard</b>: the installer recognizes every Apple "
                        "keyboard by itself. A tap of <b>fn</b> switches the input language; "
                        "<b>control</b>, <b>option</b> and <b>command</b> work as on a Mac, using the "
                        "key codes measured here.")
            fn_seen = any(role == "mac_fn" and any(p.code is not None for p in presses)
                          for _, role, presses in self.results)
            fn = ("A tap of <b>fn</b> switches the input language" if fn_seen else
                  "<b>fn</b> is handled by the keyboard itself and stays as it is")
            return (f"This keyboard keeps its Mac key order. {fn}; <b>control</b>, <b>option</b> "
                    "and <b>command</b> work as on a Mac. The installer will give it this layout; "
                    "your PC keyboard's results are kept.")
        if apple:
            return ("This is an <b>Apple keyboard</b>. Its keys are already in Mac order, and the "
                    "installer sets up every Apple keyboard automatically, so these results are "
                    "not used. Choose <i>Mac keyboard</i> for it, or test your PC keyboard.")
        return ("Left <b>Ctrl</b> will work as <b>Control</b> when held and switch the input "
                "language when tapped, <b>Win</b> becomes <b>Option</b> and <b>Alt</b> "
                "becomes <b>Command</b>.")

    def save_results(self):
        """Write keycodes.txt; returns the sentence to show under the table."""
        if not self.output:
            return "Results were not saved (no output file)."
        try:
            path = kt.write_keycodes(self.output, self.results, self.combos)
        except OSError as e:
            return f"Could not save the results to {self.output}: {e.strerror}"
        return f"Saved to {path}. The installer will use it automatically."

    # -- key source callbacks ---------------------------------------------------

    def on_source_ready(self):
        """The root helper reads the keyboards: start the first step."""
        if self.stack.get_visible_child_name() == "waiting":
            self.stack.set_visible_child_name("test")
            self.next_step()

    def on_source_event(self, msg):
        """A key event from the root helper, as a JSON message."""
        kind = msg.get("type")
        if kind == "press":
            press = kt.Press(msg.get("device") or "?", msg.get("code"),
                             msg.get("scan"), msg.get("device_id"))
            if press.code is not None:
                self.held.add(press.code)
            self.on_press(press)
        elif kind == "release":
            self.held.discard(msg.get("code"))

    def on_source_error(self, message):
        """The key source failed (e.g. the password dialog was closed)."""
        if not self.source_running:
            return
        self.show_error(message)

    def stop_source(self):
        """Stop the key source, which also restarts keyd."""
        if self.source is not None and self.source_running:
            self.source_running = False
            self.source.stop()

    def show_error(self, message):
        """Show an error and go back to the first page."""
        self.stop_source()
        self.overview.restore()
        dialog = Gtk.AlertDialog(message="Keyboard test", detail=message)
        dialog.show(self.get_root())
        self.stack.set_visible_child_name("intro")

    def cleanup(self):
        """Call when the window closes."""
        self.stop_source()
        self.overview.restore()

    # -- demo (no root, fake presses) -------------------------------------------

    def demo_press(self):
        """Fake events: a standard keyboard where every key works."""
        if not self.waiting:
            return GLib.SOURCE_REMOVE
        _label, role, _expected = self.keys[self.step]
        codes = {"mac_fn": 464, "ctrl": 29, "win": 125, "alt": 56, "ralt": 100, "rctrl": 97,
                 "mac_ctrl": 29, "mac_opt": 56, "mac_cmd": 125, "mac_rcmd": 126,
                 "mac_ropt": 100}

        def fake(kind, code):
            press = kt.Press("Demo keyboard", code, 0x70000 + code, "1234:5678")
            if kind == "press":
                self.held.add(code)
                self.on_press(press)
            else:
                self.held.discard(code)

        mod = codes.get(role, 30)
        if self.phase == "single":
            fake("press", mod)
            fake("release", mod)
        else:
            fake("press", mod)
            fake("press", self.combo_target)
            fake("release", self.combo_target)
            fake("release", mod)
        return GLib.SOURCE_REMOVE


class PkexecProcess:
    """A root helper started through pkexec that talks in JSON lines.

    Its output is read line by line on the GTK main loop, so the window never
    blocks. Closing its stdin tells the helper to exit.

    on_message:  called with each message (a dict). A line that is not JSON
                 arrives as {"type": "log", "text": line}.
    on_exit:     called with (refused, details) when the helper stops by
                 itself, not after stop(). refused: the password dialog was
                 closed or the password refused; details: its last errors.
    on_error_line: called with each line of its error output (optional).
    """

    def __init__(self, on_message, on_exit, on_error_line=None):
        self.on_message = on_message
        self.on_exit = on_exit
        self.on_error_line = on_error_line
        self.proc = None
        self.stdin = None
        self.errors = []

    def start(self, argv):
        """Run argv as root; pkexec asks for the password. Raises GLib.Error."""
        flags = (Gio.SubprocessFlags.STDIN_PIPE | Gio.SubprocessFlags.STDOUT_PIPE
                 | Gio.SubprocessFlags.STDERR_PIPE)
        self.proc = Gio.Subprocess.new(["pkexec", *argv], flags)
        self.stdin = self.proc.get_stdin_pipe()
        self.errors = []
        out = Gio.DataInputStream.new(self.proc.get_stdout_pipe())
        err = Gio.DataInputStream.new(self.proc.get_stderr_pipe())
        err.read_line_async(GLib.PRIORITY_DEFAULT, None, self._on_stderr)
        out.read_line_async(GLib.PRIORITY_DEFAULT, None, self._on_line, self.proc)

    def send(self, obj):
        """Send one command as a JSON line. Raises GLib.Error if the helper is gone."""
        if self.stdin is None:
            return
        self.stdin.write_all((json.dumps(obj) + "\n").encode(), None)
        self.stdin.flush(None)

    def stop(self):
        """Close the helper's stdin: it exits, and restarts keyd if it paused it."""
        self.proc = None
        if self.stdin is not None:
            try:
                self.stdin.close(None)
            except GLib.Error:
                pass
            self.stdin = None

    def _on_stderr(self, stream, result):
        """Keep the error output, for the details if the helper stops."""
        try:
            line, _ = stream.read_line_finish_utf8(result)
        except GLib.Error:
            return
        if line is not None:
            self.errors.append(line)
            if self.on_error_line:
                self.on_error_line(line)
            stream.read_line_async(GLib.PRIORITY_DEFAULT, None, self._on_stderr)

    def _on_line(self, stream, result, proc):
        """One line of output; at its end, find out why the helper stopped.

        proc is the process this read belongs to: after stop() and a new start
        an old read may still finish, and must not be taken for an error.
        126 and 127 are pkexec's exit codes for a dismissed or refused
        authorization.
        """
        try:
            line, _ = stream.read_line_finish_utf8(result)
        except GLib.Error:
            line = None
        if line is None:
            if proc is self.proc:  # not stopped on purpose
                self.proc = None
                proc.wait(None)
                status = proc.get_exit_status() if proc.get_if_exited() else -1
                self.on_exit(status in (126, 127), "\n".join(self.errors[-5:]))
            return
        try:
            msg = json.loads(line)
        except ValueError:
            msg = {"type": "log", "text": line}
        self.on_message(msg)
        stream.read_line_async(GLib.PRIORITY_DEFAULT, None, self._on_line, proc)


class PkexecKeySource:
    """Key events from `key-test.py --stream`, started through pkexec."""

    def __init__(self):
        self.panel = None
        self.helper = PkexecProcess(self.on_message, self.on_exit)

    def start(self, panel):
        """Start the helper; it says "ready" once it reads the keyboards."""
        self.panel = panel
        try:
            self.helper.start([sys.executable, HELPER, "--stream"])
        except GLib.Error as e:
            panel.on_source_error(f"Could not start the key reader: {e.message}")

    def on_message(self, msg):
        """Pass one message on to the panel."""
        kind = msg.get("type")
        if kind == "ready":
            self.panel.on_source_ready()
        elif kind == "error":
            self.panel.on_source_error(msg.get("message", "Unknown error"))
        elif kind in ("press", "release"):
            self.panel.on_source_event(msg)

    def on_exit(self, refused, details):
        """The helper stopped by itself: tell the user why."""
        if refused:
            self.panel.on_source_error(
                "The password dialog was closed, so the keyboard cannot be read. "
                "Press Start to try again.")
        else:
            self.panel.on_source_error("The key reader stopped unexpectedly." +
                                       (f"\n\n{details}" if details else ""))

    def stop(self):
        """Stop the helper."""
        self.helper.stop()


def _write_if_changed(path, data):
    """Write data to path unless it is already there; True if written."""
    try:
        with open(path, "rb") as f:
            if f.read() == data:
                return False
    except OSError:
        pass
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    return True


def install_user_icon(app_id, name, exec_line):
    """Give the window the project icon in GNOME (call before the app runs).

    GNOME on Wayland takes a window's icon from the .desktop file named after
    its application id, so a hidden one (NoDisplay) and the icon go to the
    user's ~/.local/share; install.sh --restore / --uninstall remove them.
    The shell notices new .desktop files with a short delay, so the first time
    we wait a moment before the window opens.
    """
    data_home = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    icon_path = os.path.join(data_home, "icons", "hicolor", "scalable", "apps",
                             ICON_NAME + ".svg")
    try:
        with open(ICON_FILE, "rb") as f:
            changed = _write_if_changed(icon_path, f.read())
        desktop = (
            "[Desktop Entry]\n"
            "Type=Application\n"
            f"Name={name}\n"
            f"Exec=\"{exec_line}\"\n"
            f"Icon={icon_path}\n"
            "Terminal=false\n"
            "NoDisplay=true\n"
            "Categories=Settings;HardwareSettings;\n"
        )
        changed |= _write_if_changed(
            os.path.join(data_home, "applications", app_id + ".desktop"), desktop.encode())
        for old in (os.path.join(data_home, "icons", "hicolor", "scalable", "apps",
                                 OLD_ICON_NAME + ".svg"),
                    os.path.join(data_home, "applications",
                                 app_id.replace(ICON_NAME, OLD_ICON_NAME) + ".desktop")):
            if os.path.exists(old):
                os.remove(old)
    except OSError as e:
        print(f"Could not install the app icon: {e}", file=sys.stderr)
        return
    if changed:
        time.sleep(1.5)


def use_app_icon():
    """Window icon for desktops that read it from the toolkit (X11)."""
    from gi.repository import Gdk
    display = Gdk.Display.get_default()
    if display is not None:
        Gtk.IconTheme.get_for_display(display).add_search_path(os.path.dirname(ICON_FILE))
    Gtk.Window.set_default_icon_name(ICON_NAME)


def install_css():
    """Load the CSS above for the whole display."""
    provider = Gtk.CssProvider()
    provider.load_from_data(CSS)
    from gi.repository import Gdk
    Gtk.StyleContext.add_provider_for_display(
        Gdk.Display.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)


class KeyTestWindow(Gtk.ApplicationWindow):
    """Stand-alone key test (tools/key-test.sh)."""

    def __init__(self, app, output, demo, shots=None):
        super().__init__(application=app, title="Keyboard test")
        self.set_default_size(DEFAULT_WIDTH, DEFAULT_HEIGHT)
        self.set_size_request(MIN_WIDTH, MIN_HEIGHT)
        source = None if demo else PkexecKeySource()
        self.panel = KeyTestPanel(output, source, on_done=self.close, on_cancel=self.close,
                                  demo=demo, shots=shots)
        self.set_child(self.panel)
        self.connect("close-request", lambda *_: self.panel.cleanup() or False)

    def on_start(self):
        """Start the test (used by the --demo quit run)."""
        self.panel.on_start()

    def save_shot(self, name):
        """Save a PNG of the window (development)."""
        return self.panel.save_shot(name)


class KeyTestApp(Gtk.Application):
    """The application of the stand-alone key test.

    NON_UNIQUE: each start opens its own window instead of reusing one
    that runs already.
    """

    def __init__(self, output, demo, shots=None):
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.output = output
        self.demo = demo
        self.shots = shots

    def do_startup(self):
        """Load libadwaita (for its style), the CSS and the icon."""
        Gtk.Application.do_startup(self)
        if Adw is not None:
            Adw.init()
        install_css()
        use_app_icon()

    def do_activate(self):
        """Open the window; with --demo quit, run through the test by itself."""
        win = KeyTestWindow(self, self.output, self.demo, self.shots)
        win.present()
        if self.demo == "quit":
            if self.shots:
                GLib.timeout_add(400, win.save_shot, "0-intro")
            GLib.timeout_add(800, lambda: win.on_start() or GLib.SOURCE_REMOVE)


def main():
    """Parse the options and run the application."""
    parser = argparse.ArgumentParser(description="Graphical key test.")
    parser.add_argument("--output", default=kt.DEFAULT_OUTPUT,
                        help=f"where to save the results (default: {kt.DEFAULT_OUTPUT})")
    parser.add_argument("--demo", nargs="?", const="manual", choices=("manual", "quit"),
                        help="fake key presses without root (for development); "
                             "'quit' runs through and exits")
    parser.add_argument("--screenshots", metavar="DIR",
                        help="with --demo: save a PNG of every step to DIR (development)")
    # Ignore terminal-only options passed through by key-test.sh (e.g. --all).
    args, _unknown = parser.parse_known_args()
    if not (args.demo or args.screenshots):
        install_user_icon(APP_ID, "Mac keyboard: key test",
                          os.path.join(HERE, "key-test.sh"))
    app = KeyTestApp(args.output, args.demo if args.demo or not args.screenshots else "quit",
                     args.screenshots if args.demo or args.screenshots else None)
    return app.run([sys.argv[0]])


if __name__ == "__main__":
    sys.exit(main())
