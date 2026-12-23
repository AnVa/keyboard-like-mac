#!/usr/bin/env python3
"""Find out what Linux receives from your modifier keys.

Guided mode (default): shows the expected key order left of the space bar,
asks you to press each key in turn, and prints a summary with the matching
install.sh options.

The guided results are saved to local/keycodes.txt in the repository (or the
--output path); install.sh reads that file to build the key mapping.

Raw mode (--raw): prints every key press from every keyboard until Ctrl+C.

For each key press it reports:
  * the device that sent it,
  * the hardware scan code (MSC_SCAN), if the device reports one,
  * the kernel key code and its name (e.g. 29 KEY_LEFTCTRL),
  * the key name to use in keyd configs.

A key that produces nothing is handled by the keyboard firmware and cannot be
remapped by any software. A key that produces only a scan code (no key code)
can still be made visible with a udev hwdb rule.

Needs root (to read /dev/input/event*). Stop keyd first: it grabs keyboards.

Usage: sudo python3 tools/key-test.py [--raw] [--all] [--timeout N] [--output FILE]
"""

import argparse
import glob
import json
import os
import re
import select
import struct
import subprocess
import sys
import time

try:
    import termios
except ImportError:  # pragma: no cover
    termios = None

EV_KEY = 0x01
EV_MSC = 0x04
MSC_SCAN = 0x04
KEY_ENTER = 28
KEY_KPENTER = 96
# The letter pressed with a held key in the combo check: C for the keys left of
# the space bar, M (under the right hand) for those right of it.
KEY_C = 46
KEY_M = 50
# Modifier key codes (Ctrl, Shift, Alt, Meta on both sides, and Fn, which some
# laptops report while it is held).
MODIFIER_CODES = {29, 97, 42, 54, 56, 100, 125, 126, 464}

# struct input_event: struct timeval (two native longs), __u16 type, __u16 code, __s32 value
EVENT_FORMAT = "llHHi"
EVENT_SIZE = struct.calcsize(EVENT_FORMAT)

# Used only if kernel headers are not installed.
FALLBACK_NAMES = {
    1: "KEY_ESC", 14: "KEY_BACKSPACE", 15: "KEY_TAB", 28: "KEY_ENTER",
    29: "KEY_LEFTCTRL", 42: "KEY_LEFTSHIFT", 54: "KEY_RIGHTSHIFT",
    56: "KEY_LEFTALT", 57: "KEY_SPACE", 58: "KEY_CAPSLOCK", 96: "KEY_KPENTER",
    97: "KEY_RIGHTCTRL", 100: "KEY_RIGHTALT", 125: "KEY_LEFTMETA",
    126: "KEY_RIGHTMETA", 127: "KEY_COMPOSE", 143: "KEY_WAKEUP",
    464: "KEY_FN",
}

# Kernel name -> keyd name, where they differ from simple lower-casing.
KEYD_RENAMES = {
    "leftctrl": "leftcontrol",
    "rightctrl": "rightcontrol",
}

# Expected physical keys, left to right. (label, role, expected kernel names)
LEFT_KEYS = [
    ("Ctrl", "ctrl", {"KEY_LEFTCTRL"}),
    ("Win (Super)", "win", {"KEY_LEFTMETA"}),
    ("Alt", "alt", {"KEY_LEFTALT"}),
]
RIGHT_KEYS = [
    ("right Alt (AltGr)", "ralt", {"KEY_RIGHTALT"}),
    ("right Ctrl", "rctrl", {"KEY_RIGHTCTRL"}),
]

# A keyboard with Mac key order (Apple, or Keychron / Logitech in Mac mode).
MAC_LEFT_KEYS = [
    ("fn (Globe)", "mac_fn", {"KEY_FN"}),
    ("control", "mac_ctrl", {"KEY_LEFTCTRL"}),
    ("option", "mac_opt", {"KEY_LEFTALT"}),
    ("command", "mac_cmd", {"KEY_LEFTMETA"}),
]
MAC_RIGHT_KEYS = [
    ("right command", "mac_rcmd", {"KEY_RIGHTMETA"}),
    ("right option", "mac_ropt", {"KEY_RIGHTALT"}),
]

# Keyboards: (title, keys left of the space bar, keys right of it).
LAYOUTS = [
    ("PC keyboard", LEFT_KEYS, RIGHT_KEYS),
    ("Mac keyboard", MAC_LEFT_KEYS, MAC_RIGHT_KEYS),
]

# Roles install.sh understands (see load_keycodes in install.sh).
KNOWN_ROLES = ("ctrl", "win", "alt", "ralt", "rctrl")
MAC_ROLES = ("mac_fn", "mac_ctrl", "mac_opt", "mac_cmd", "mac_rcmd", "mac_ropt")
# Shortcuts the Fn keys send (graphical installer), kept across key tests.
FNKEY_LINE = re.compile(r"^fnkey_(f\d+)=([CAMS]+-[^\s]+)$")
# Lines that belong to the PC keyboard / the Mac keyboard section of keycodes.txt.
PC_LINE = re.compile(r"^(ctrl|win|alt|ralt|rctrl|pc_device)=")
MAC_LINE = re.compile(r"^(mac_[a-z]+|mac_device)=")


def is_right_role(role):
    """Whether a role is a key right of the space bar."""
    return role in ("ralt", "rctrl", "mac_rcmd", "mac_ropt")


# Files this project creates live in local/ (git-ignored, except .gitkeep).
LOCAL_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "local")
DEFAULT_OUTPUT = os.path.join(LOCAL_DIR, "keycodes.txt")

if sys.stdout.isatty():
    BOLD, GREEN, YELLOW, RED, RESET = "\033[1m", "\033[32m", "\033[33m", "\033[31m", "\033[0m"
else:
    BOLD = GREEN = YELLOW = RED = RESET = ""


# ---------------------------------------------------------------------------
# Key names and devices
# ---------------------------------------------------------------------------

def load_key_names():
    """Kernel key code -> name (29 -> "KEY_LEFTCTRL").

    Read from the kernel headers when they are installed, so that every
    key has its name; otherwise the few names in FALLBACK_NAMES.
    """
    names = dict(FALLBACK_NAMES)
    header = "/usr/include/linux/input-event-codes.h"
    try:
        with open(header) as f:
            for line in f:
                m = re.match(r"#define\s+((?:KEY|BTN)_\w+)\s+(0x[0-9a-fA-F]+|\d+)\b", line)
                if m:
                    # Keep the first (canonical) name for each code.
                    names.setdefault(int(m.group(2), 0), m.group(1))
    except OSError:
        pass
    return names


NAMES = load_key_names()


def kernel_name(code):
    """The kernel name of a key code, "unknown(N)" when not known."""
    return NAMES.get(code, f"unknown({code})")


def keyd_name(code):
    """The keyd name of a key code ("leftcontrol"), "?" for buttons and unknowns."""
    kname = kernel_name(code)
    if not kname.startswith("KEY_"):
        return "?"
    name = kname[4:].lower()
    return KEYD_RENAMES.get(name, name)


def device_ids(results):
    """Every device that sent a key in this test, in order."""
    ids = []
    for _, _, presses in results:
        for p in presses:
            if p.code is not None and p.device_id and p.device_id not in ids:
                ids.append(p.device_id)
    return ids


def write_keycodes(path, results, combos=None):
    """Save the guided results in the simple role=keyd_name format install.sh reads.

    A PC keyboard test and a Mac keyboard test are kept side by side: writing
    one keeps the other's lines from the existing file."""
    mac = any(role in MAC_ROLES for _, role, _ in results)
    fnkeys = read_fnkeys(path)
    kept = []
    try:
        with open(path) as f:
            other = MAC_LINE if not mac else PC_LINE
            kept = [line.rstrip("\n") for line in f if other.match(line)]
    except OSError:
        pass
    lines = [
        "# Key test results, written by tools/key-test.py on "
        + time.strftime("%Y-%m-%d %H:%M:%S") + ".",
        "# Read by install.sh. Format: <role>=<keyd key name>; an empty value means",
        "# the key gave no response (firmware-only) or does not exist.",
        "# Re-run tools/key-test.sh to update.",
        "",
    ]
    if mac:
        lines.append("# Mac keyboard (Mac key order: fn, control, option, command).")
        ids = device_ids(results)
        if ids:
            lines.append(f"mac_device={','.join(ids)}")
    else:
        ids = device_ids(results)
        if ids:
            # Lets install.sh ignore a PC test that was done on an Apple keyboard.
            lines.append(f"pc_device={','.join(ids)}")
    for label, role, presses in results:
        coded = [p for p in presses if p.code is not None and keyd_name(p.code) != "?"]
        details = "; ".join(p.describe() for p in presses) or "no response"
        lines.append(f"# {label}: {details}")
        if combos and role in combos:
            lines.append(f"#   combination: {combos[role]}")
        if role in MAC_ROLES or role in KNOWN_ROLES:
            lines.append(f"{role}={keyd_name(coded[0].code) if coded else ''}")
        else:
            lines.append(f"# (role '{role}' is not used by install.sh)")
    tested = {role for _, role, _ in results}
    for role in (KNOWN_ROLES if not mac else ()):
        if role not in tested:
            lines.append(f"# {role}: not tested (install.sh uses the standard code)")
    if kept:
        lines.append("")
        lines.append("# " + ("Mac" if not mac else "PC") + " keyboard, from an earlier test.")
        lines += kept
    lines += fnkey_lines(fnkeys)
    return save_text(path, "\n".join(lines) + "\n")


def save_text(path, text):
    """Write a text file, creating its folder, and return its path."""
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    # The test runs under sudo: give the file to the real user.
    uid, gid = os.environ.get("SUDO_UID"), os.environ.get("SUDO_GID")
    if uid and gid:
        try:
            os.chown(path, int(uid), int(gid))
        except OSError:
            pass
    return path


# ---------------------------------------------------------------------------
# Fn keys: what Fn+F1..F12 send
# ---------------------------------------------------------------------------

# Modifier keys and their letter in a shortcut such as "MS-s".
CHORD_MODS = {"leftcontrol": "C", "rightcontrol": "C", "leftalt": "A", "rightalt": "A",
              "leftmeta": "M", "rightmeta": "M", "leftshift": "S", "rightshift": "S"}
CHORD_NAMES = (("C", "Ctrl+"), ("A", "Alt+"), ("M", "Win+"), ("S", "Shift+"))


def chord_text(chord):
    """"MS-s" -> "Win+Shift+S"."""
    mods, key = chord.split("-", 1)
    return "".join(name for letter, name in CHORD_NAMES if letter in mods) + key.upper()


def read_fnkeys(path):
    """{"f6": "MS-s"} saved in keycodes.txt."""
    try:
        with open(path) as f:
            return dict(m.groups() for m in (FNKEY_LINE.match(line.strip()) for line in f) if m)
    except OSError:
        return {}


def fnkey_lines(kept):
    """keycodes.txt lines for the kept Fn key shortcuts, F1 to F12 in order."""
    return [f"fnkey_{key}={chord}" for key, chord in
            sorted(kept.items(), key=lambda item: int(item[0][1:]))]


def write_fnkeys(path, kept):
    """Replace the fnkey_ lines of keycodes.txt; the other lines are kept."""
    try:
        with open(path) as f:
            lines = [line.rstrip("\n") for line in f if not FNKEY_LINE.match(line.strip())]
    except OSError:
        lines = []
    return save_text(path, "\n".join(lines + fnkey_lines(kept)) + "\n")


class FnTest:
    """Asks for Fn+F1..F12, each twice (the second press switches back what the
    first one changed), and keeps the shortcuts with Ctrl, Alt or Win."""

    def __init__(self, kept=None):
        self.kept = dict(kept or {})
        self.index = 1
        self.again = False      # waiting for the second press
        self.status = {}        # "f1" -> "kept" | "works" | "none"
        self.down = []
        self.sequence = []

    # done: all twelve keys finished. id: the current key, "f1".."f12".
    @property
    def done(self):
        return self.index > 12

    @property
    def id(self):
        return f"f{self.index}"

    def key(self, name, down):
        """A keyd key name went down or up."""
        if self.done:
            return
        if down:
            if name not in self.down:
                self.down.append(name)
                self.sequence.append(name)
            return
        if name not in self.down:
            return
        self.down.remove(name)
        # The key that is not a modifier completes the shortcut when it is
        # released: some keys never send the release of Win.
        if name in CHORD_MODS:
            if not self.down:
                self.sequence = []      # a modifier alone says nothing
            return
        mods = "".join(letter for letter, _ in CHORD_NAMES
                       if any(CHORD_MODS.get(k) == letter for k in self.sequence))
        self.sequence = list(self.down)     # still down for the next key
        if self.again:
            self.advance()
            return
        self.kept.pop(self.id, None)
        if set(mods) & set("CAM"):
            self.kept[self.id] = f"{mods}-{name}"
            self.status[self.id] = "kept"
        else:
            self.status[self.id] = "works"
        self.again = True

    def skip(self):
        """The user skipped this key, or it does nothing."""
        if self.done:
            return
        self.down, self.sequence = [], []
        if not self.again:              # else the first press stays recorded
            self.kept.pop(self.id, None)
            self.status[self.id] = "none"
        self.advance()

    def advance(self):
        """Go on to the next key."""
        self.again = False
        self.index += 1


def read_devices():
    """Map /dev/input/eventN -> (name, has_keys, is_keyboard, "vendor:product")."""
    devices = {}
    try:
        with open("/proc/bus/input/devices") as f:
            text = f.read()
    except OSError:
        return devices
    for block in text.strip().split("\n\n"):
        name, handlers, ev_bits, dev_id = "?", [], 0, None
        for line in block.splitlines():
            if line.startswith("I: "):
                ids = dict(part.split("=", 1) for part in line[3:].split() if "=" in part)
                if "Vendor" in ids and "Product" in ids:
                    dev_id = f"{ids['Vendor'].lower()}:{ids['Product'].lower()}"
            elif line.startswith("N: Name="):
                name = line.split("=", 1)[1].strip().strip('"')
            elif line.startswith("H: Handlers="):
                handlers = line.split("=", 1)[1].split()
            elif line.startswith("B: EV="):
                ev_bits = int(line.split("=", 1)[1], 16)
        for h in handlers:
            if h.startswith("event"):
                devices["/dev/input/" + h] = (name, bool(ev_bits & (1 << EV_KEY)),
                                              "kbd" in handlers, dev_id)
    return devices


def keyd_is_running():
    """Whether a keyd process exists (looked up in /proc, no systemd needed)."""
    for comm in glob.glob("/proc/[0-9]*/comm"):
        try:
            with open(comm) as f:
                if f.read().strip() == "keyd":
                    return True
        except OSError:
            pass
    return False


class KeydPause:
    """Stops keyd while the keyboards are read, and starts it again (root only).

    keyd grabs the keyboards: while it runs, only its virtual keyboard would
    be seen. resume() starts keyd only if pause() stopped it, and is safe to
    call more than once.
    """

    def __init__(self):
        self.paused = False

    def pause(self):
        """Stop keyd if it runs."""
        if keyd_is_running():
            r = subprocess.run(["systemctl", "stop", "keyd"], capture_output=True)
            self.paused = r.returncode == 0

    def resume(self):
        """Start keyd again if we stopped it."""
        if self.paused:
            subprocess.run(["systemctl", "start", "keyd"], capture_output=True)
            self.paused = False


# ---------------------------------------------------------------------------
# Event reading
# ---------------------------------------------------------------------------

class Press:
    """One key press (or a scan code without a key code)."""

    def __init__(self, device, code, scan, device_id=None):
        self.device = device
        self.code = code      # None = scan code only
        self.scan = scan      # None = device sent no scan code
        self.device_id = device_id  # "vendor:product" (as keyd uses it), or None

    def describe(self):
        scan = f"scan {self.scan:x}" if self.scan is not None else "no scan code"
        if self.code is None:
            return f"scan code only ({scan}) from {self.device}"
        dev_id = f" ({self.device_id})" if self.device_id else ""
        return (f"code {self.code} {kernel_name(self.code)}, keyd name '{keyd_name(self.code)}', "
                f"{scan}, from {self.device}{dev_id}")


class Reader:
    """Reads key events from the keyboards (/dev/input/event*) without grabbing.

    The keyboards keep working for the rest of the system while they are
    read. A device sends MSC_SCAN with the hardware scan code just before
    the EV_KEY of the same key; pending_scan keeps it per device until its
    key code arrives.
    """

    def __init__(self, include_all):
        devices = read_devices()
        self.fds = {}
        # A device missing from /proc is opened anyway: better too many than none.
        paths = sorted(glob.glob("/dev/input/event*"), key=lambda p: int(p[len("/dev/input/event"):]))
        for path in paths:
            name, has_keys, is_kbd, dev_id = devices.get(path, ("?", True, True, None))
            if not has_keys or (not is_kbd and not include_all):
                continue
            try:
                self.fds[os.open(path, os.O_RDONLY | os.O_NONBLOCK)] = (path, name, dev_id)
            except OSError as e:
                print(f"skip {path} ({name}): {e.strerror}", file=sys.stderr)
        self.pending_scan = {}

    def close(self):
        """Close all devices."""
        for fd in self.fds:
            os.close(fd)
        self.fds = {}

    def drain(self):
        """Discard queued events (e.g. the Enter used to answer a question)."""
        while self.next_presses(0.05):
            pass
        self.pending_scan = {}

    def next_presses(self, timeout):
        """Wait up to timeout seconds; return the list of presses read."""
        return [p for kind, p in self.next_events(timeout) if kind == "press"]

    def next_events(self, timeout):
        """Like next_presses, but returns ("press" | "release", Press) in order."""
        if not self.fds:
            return []
        ready, _, _ = select.select(list(self.fds), [], [], timeout)
        presses = []
        for fd in ready:
            try:
                data = os.read(fd, EVENT_SIZE * 64)
            except BlockingIOError:
                continue
            except OSError:
                os.close(fd)
                del self.fds[fd]
                continue
            _, dev, dev_id = self.fds[fd]
            for off in range(0, len(data) - EVENT_SIZE + 1, EVENT_SIZE):
                _, _, etype, code, value = struct.unpack_from(EVENT_FORMAT, data, off)
                if etype == EV_MSC and code == MSC_SCAN:
                    if fd in self.pending_scan:
                        # Two scan codes in a row: the previous one had no key code.
                        presses.append(("press", Press(dev, None, self.pending_scan[fd], dev_id)))
                    self.pending_scan[fd] = value & 0xFFFFFFFF
                elif etype == EV_KEY and value == 1:        # 1 = press
                    presses.append(("press", Press(dev, code, self.pending_scan.pop(fd, None), dev_id)))
                elif etype == EV_KEY and value == 0:        # 0 = release
                    self.pending_scan.pop(fd, None)
                    presses.append(("release", Press(dev, code, None, dev_id)))
                elif etype == EV_KEY:                       # 2 = auto-repeat
                    self.pending_scan.pop(fd, None)
        return presses

    def flush_scan_only(self):
        """Scan codes still waiting for a key code after a pause had none."""
        presses = [Press(self.fds[fd][1], None, scan, self.fds[fd][2])
                   for fd, scan in self.pending_scan.items() if fd in self.fds]
        self.pending_scan = {}
        return presses


# ---------------------------------------------------------------------------
# Terminal helpers
# ---------------------------------------------------------------------------

class QuietTerminal:
    """Turn off echo while keys are pressed, so they do not litter the screen."""

    def __enter__(self):
        self.saved = None
        if termios and sys.stdin.isatty():
            self.saved = termios.tcgetattr(sys.stdin)
            new = termios.tcgetattr(sys.stdin)
            new[3] &= ~(termios.ECHO | termios.ICANON)
            termios.tcsetattr(sys.stdin, termios.TCSANOW, new)
        return self

    def __exit__(self, *exc):
        if self.saved is not None:
            termios.tcflush(sys.stdin, termios.TCIFLUSH)
            termios.tcsetattr(sys.stdin, termios.TCSANOW, self.saved)


def ask_yes_no(question, default=True):
    """Ask a yes / no question in the terminal; Enter gives the default.

    Keys pressed during the test are still in the terminal's input: they are
    flushed first, or they would answer the question.
    """
    hint = "[Y/n]" if default else "[y/N]"
    if termios and sys.stdin.isatty():
        termios.tcflush(sys.stdin, termios.TCIFLUSH)
    try:
        answer = input(f"{question} {hint} ").strip().lower()
    except EOFError:
        answer = ""
    if not answer:
        return default
    return answer.startswith("y")


def ask_text(question):
    """Ask for a line of text in the terminal, after flushing earlier keys."""
    if termios and sys.stdin.isatty():
        termios.tcflush(sys.stdin, termios.TCIFLUSH)
    try:
        return input(question).strip()
    except EOFError:
        return ""


# ---------------------------------------------------------------------------
# Guided mode
# ---------------------------------------------------------------------------

def capture_key(reader, label, timeout):
    """Ask for one key. Returns a list of presses ([] = no response)."""
    reader.drain()
    print(f"\n{BOLD}Press and release the {label} key once.{RESET}")
    print(f"  (If nothing happens, press Enter to skip. Waiting up to {int(timeout)} s.)")
    deadline = time.monotonic() + timeout
    with QuietTerminal():
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                return reader.flush_scan_only()
            presses = reader.next_presses(min(left, 0.5))
            if not presses:
                scan_only = reader.flush_scan_only()
                if scan_only:
                    return scan_only
                continue
            if presses[0].code in (KEY_ENTER, KEY_KPENTER) and label.lower() != "enter":
                return []
            # Collect anything else the key sends at the same moment (some keys send combos).
            end = time.monotonic() + 0.3
            while time.monotonic() < end:
                presses += reader.next_presses(max(0.0, end - time.monotonic()))
            presses += reader.flush_scan_only()
            return [p for p in presses if p.code not in (KEY_ENTER, KEY_KPENTER)]


def capture_combo(reader, label, role, single_code, timeout):
    """Second check: hold the key and press a letter. Returns a short text."""
    target_code, target = (KEY_M, "M") if is_right_role(role) else (KEY_C, "C")
    reader.drain()
    print(f"  {BOLD}Now hold {label}, press {target}, then release both.{RESET}"
          "  (Enter skips this check.)")
    held = set()
    deadline = time.monotonic() + timeout
    with QuietTerminal():
        while time.monotonic() < deadline:
            for kind, p in reader.next_events(min(deadline - time.monotonic(), 0.5)) or []:
                if p.code is None:
                    continue
                if kind == "release":
                    held.discard(p.code)
                    continue
                held.add(p.code)
                if p.code in (KEY_ENTER, KEY_KPENTER):
                    return "skipped"
                if p.code in MODIFIER_CODES or p.code == single_code:
                    continue
                name = kernel_name(p.code)
                if p.code != target_code:
                    print(f"  That was {name}. Hold {label} and press {target}.")
                    continue
                if single_code in held:
                    return f"OK: {name} arrived while {label} was held"
                return f"{name} arrived, but {label} was not held"
    return "no key arrived"


def show_result(presses, expected):
    """Print what a key sent, marking the codes a standard keyboard sends."""
    if not presses:
        print(f"  {YELLOW}No response.{RESET} Linux does not see this key "
              "(it is handled by the keyboard firmware).")
        return
    for p in presses:
        mark = GREEN + "OK" + RESET if p.code is not None and kernel_name(p.code) in expected else ">>"
        print(f"  {mark} {p.describe()}")
    if expected and not any(p.code is not None and kernel_name(p.code) in expected for p in presses):
        print(f"  {YELLOW}Unexpected: a standard keyboard sends {', '.join(sorted(expected))} here.{RESET}")


def guided(reader, timeout, output):
    """The guided test in the terminal: choose the keyboard, press each key.

    Each key is pressed alone (which code?) and then held with a letter
    (does it stay held?). The results are printed and saved to output.
    """
    print(f"{BOLD}Modifier key test{RESET}\n")
    print("This tool asks you to press each key and shows what Linux receives.")
    print("Note: GNOME may react to some keys (Win opens the overview; press Win again to close it).\n")
    print("Which keys are left of the space bar on the keyboard you are testing?\n")
    for i, (title, layout, _right) in enumerate(LAYOUTS, 1):
        print(f"  {i}) {title:<28} " + "  ".join(f"[{label}]" for label, _, _ in layout) + "  [ Space ]")
    print(f"  {len(LAYOUTS) + 1}) Other (type the keys yourself)\n")

    choice = ask_text(f"Choose 1-{len(LAYOUTS) + 1} [1]: ") or "1"
    right_keys = RIGHT_KEYS
    if choice.isdigit() and 1 <= int(choice) <= len(LAYOUTS):
        _title, left, right_keys = LAYOUTS[int(choice) - 1]
        keys = list(left)
    else:
        text = ask_text("Type your keys left of Space, left to right, separated by spaces\n"
                        "(for example: Ctrl Win Alt): ")
        labels = text.split() or [label for label, _, _ in LEFT_KEYS]
        known = {label.split()[0].lower(): (role, exp) for label, role, exp in LEFT_KEYS}
        known.update({"super": ("win", {"KEY_LEFTMETA"}), "cmd": ("alt", {"KEY_LEFTALT"}),
                      "option": ("win", {"KEY_LEFTMETA"})})
        keys = [(label, *known.get(label.lower(), (label.lower(), set()))) for label in labels]

    print("\nRight of the space bar this keyboard has: [ Space ]  "
          + "  ".join(f"[{label}]" for label, _, _ in right_keys))
    if ask_yes_no("Also test the keys right of the space bar?", True):
        keys += right_keys

    results = []
    combos = {}
    for label, role, expected in keys:
        presses = capture_key(reader, label, timeout)
        show_result(presses, expected)
        results.append((label, role, presses))
        # A combination with the same key: it must stay held while another key
        # is pressed.
        coded = [p for p in presses if p.code is not None]
        if coded:
            combos[role] = capture_combo(reader, label, role, coded[0].code, timeout)
            print(f"  -> {combos[role]}")

    print(f"\n{BOLD}Summary{RESET}\n")
    print(f"  {'key':<20} {'code':>5}  {'kernel name':<18} {'keyd name':<14} {'scan':<10} device")
    print("  " + "-" * 92)
    for label, _, presses in results:
        if not presses:
            print(f"  {label:<20} {'-':>5}  {'(no response)':<18} {'-':<14} {'-':<10} -")
        for p in presses:
            code = str(p.code) if p.code is not None else "-"
            kname = kernel_name(p.code) if p.code is not None else "(scan code only)"
            kd = keyd_name(p.code) if p.code is not None else "-"
            scan = f"{p.scan:x}" if p.scan is not None else "-"
            print(f"  {label:<20} {code:>5}  {kname:<18} {kd:<14} {scan:<10} {p.device}")

    if output:
        try:
            path = write_keycodes(output, results, combos)
            print(f"\n{BOLD}Saved to {path}{RESET}  (install.sh reads it automatically)")
        except OSError as e:
            print(f"\n{RED}Could not save {output}: {e.strerror}{RESET}")


# ---------------------------------------------------------------------------
# Raw mode
# ---------------------------------------------------------------------------

def raw(reader, seconds):
    """Print every key press until Ctrl+C (or for N seconds)."""
    print("Listening on:")
    for path, name, _ in reader.fds.values():
        print(f"  {path:<20} {name}")
    print("\nPress keys. Ctrl+C to stop.\n")
    print(f"{'device':<36} {'scan':>8}  {'code':>5}  {'kernel name':<20} keyd name")
    print("-" * 90)
    deadline = time.monotonic() + seconds if seconds > 0 else None
    try:
        while reader.fds:
            timeout = 0.5
            if deadline is not None:
                if time.monotonic() >= deadline:
                    break
                timeout = min(timeout, deadline - time.monotonic())
            presses = reader.next_presses(timeout) or reader.flush_scan_only()
            for p in presses:
                scan = f"{p.scan:x}" if p.scan is not None else "-"
                if p.code is None:
                    print(f"{p.device[:36]:<36} {scan:>8}  {'-':>5}  {'(scan code only)':<20} -")
                else:
                    print(f"{p.device[:36]:<36} {scan:>8}  {p.code:>5}  "
                          f"{kernel_name(p.code):<20} {keyd_name(p.code)}")
    except KeyboardInterrupt:
        pass


# ---------------------------------------------------------------------------
# Stream mode: privileged helper for the graphical test (tools/key-test-gui.py)
# ---------------------------------------------------------------------------

def emit(obj):
    """Send one JSON message on stdout, as one line."""
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def press_to_dict(p):
    """A Press as a JSON message for the window."""
    return {
        "type": "press",
        "device": p.device,
        "device_id": p.device_id,
        "code": p.code,
        "scan": p.scan,
        "name": kernel_name(p.code) if p.code is not None else None,
        "keyd": keyd_name(p.code) if p.code is not None else None,
    }


def stream(include_all):
    """Send key presses as JSON lines on stdout until stdin is closed.

    Runs as root (via pkexec). keyd is paused meanwhile.
    """
    keyd = KeydPause()
    keyd.pause()
    reader = Reader(include_all)
    try:
        if not reader.fds:
            emit({"type": "error", "message": "No keyboards could be opened."})
            return
        emit({"type": "ready", "devices": [name for _, name, _ in reader.fds.values()]})
        stdin_fd = sys.stdin.fileno()
        while reader.fds:
            # The GUI closes our stdin (or exits) when it is done.
            ready, _, _ = select.select([stdin_fd], [], [], 0)
            if ready and not os.read(stdin_fd, 4096):
                break
            events = reader.next_events(0.2) or [("press", p) for p in reader.flush_scan_only()]
            for kind, p in events:
                if p.code is not None and kernel_name(p.code).startswith("BTN_"):
                    continue  # mouse / gamepad buttons
                msg = press_to_dict(p)
                msg["type"] = kind
                emit(msg)
    except BrokenPipeError:
        pass
    finally:
        reader.close()
        keyd.resume()


def main():
    """Parse the options and run the chosen mode."""
    parser = argparse.ArgumentParser(description="Show key codes Linux receives.")
    parser.add_argument("--raw", action="store_true",
                        help="print every key press until Ctrl+C instead of the guided test")
    parser.add_argument("--all", action="store_true",
                        help="listen to every device with keys (mice, buttons, ...), not only keyboards")
    parser.add_argument("--timeout", type=float, default=15,
                        help="guided mode: seconds to wait for each key (default: 15)")
    parser.add_argument("--seconds", type=float, default=0,
                        help="raw mode: stop after N seconds (default: until Ctrl+C)")
    parser.add_argument("--stream", action="store_true",
                        help="helper for the graphical test: print presses as JSON lines")
    parser.add_argument("--output", default=DEFAULT_OUTPUT,
                        help=f"guided mode: where to save the results (default: {DEFAULT_OUTPUT}); "
                             "empty string = do not save")
    args = parser.parse_args()

    if os.geteuid() != 0:
        sys.exit("Run as root: sudo python3 " + sys.argv[0])
    if args.stream:
        stream(args.all)
        return
    if keyd_is_running():
        print(f"{YELLOW}WARNING:{RESET} keyd is running and grabs the keyboards; you will only see\n"
              "its virtual keyboard. Stop it first: sudo systemctl stop keyd\n", file=sys.stderr)

    reader = Reader(args.all)
    if not reader.fds:
        sys.exit("No input devices could be opened.")
    try:
        if args.raw:
            raw(reader, args.seconds)
        else:
            guided(reader, args.timeout, args.output)
    except KeyboardInterrupt:
        print("\nInterrupted.")
    finally:
        reader.close()


if __name__ == "__main__":
    main()
