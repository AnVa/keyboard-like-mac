#!/usr/bin/env python3
"""Privileged helper for the graphical installer (tools/installer-gui.py).

Started once through pkexec, so the password is asked only once. It reads
commands as JSON lines on stdin and answers with JSON lines on stdout:

  {"cmd": "step", "name": "components" | "config", "args": [...]}
      Runs `install.sh --root-step NAME ARGS` and streams its output:
      {"type": "log", "text": "..."} ... {"type": "step-done", "name": ..., "code": N}

  {"cmd": "keys-start"} / {"cmd": "keys-stop"}
      Starts / stops reading the keyboards for the key test (keyd is paused
      meanwhile): {"type": "press" | "release", "code": ..., ...}

The helper exits when stdin is closed (the installer window closed). A step
that is still running then ends first, see Helper.end_step.
Only the fixed steps and options below are accepted.
"""

import importlib.util
import json
import os
import re
import select
import stat
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL_SH = os.path.join(os.path.dirname(HERE), "install.sh")

# key-test.py has a dash in its name, so it cannot be imported by name.
_spec = importlib.util.spec_from_file_location("key_test", os.path.join(HERE, "key-test.py"))
kt = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(kt)

# This runs as root on behalf of a normal user: these lists are everything
# the user may ask install.sh to do. Keep them in step with the options
# installer-gui.py passes and install.sh accepts in --root-step.
STEPS = {"components", "config", "restore"}
FLAGS = {"--keep-altgr", "--no-keep-altgr", "--keep-right-ctrl", "--no-apple"}
VALUE_OPTIONS = {"--keycodes", "--mac-keyboard", "--backup-file", "--xkb-layout"}
DEVICE_LIST_RE = re.compile(r"^[0-9a-f]{4}:[0-9a-f]{4}(,[0-9a-f]{4}:[0-9a-f]{4})*$")
# An XKB layout and variant, such as "de" or "fr+bepo"; install.sh checks the
# same pattern.
XKB_LAYOUT_RE = re.compile(r"^[A-Za-z0-9_+-]*$")
# Files install.sh reads as root, given by the user.
USER_FILE_OPTIONS = {"--keycodes", "--backup-file"}


def emit(obj):
    """Send one JSON message to the window, as one line."""
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def user_file_ok(path):
    """A file read as root for the user: a plain file of the user (or root).

    A missing file is fine: install.sh then uses its defaults.
    """
    if not os.path.isabs(path):
        return False
    try:
        # lstat, not stat: a symbolic link is refused below, so the user cannot point
        # root at a file of someone else.
        st = os.lstat(path)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    owners = {0}
    if os.environ.get("PKEXEC_UID", "").isdigit():
        owners.add(int(os.environ["PKEXEC_UID"]))
    return stat.S_ISREG(st.st_mode) and st.st_uid in owners


def safe_args(args):
    """Allow only known install.sh options.

    Returns the options unchanged; raises ValueError for anything else,
    also for a value that does not look as expected.
    """
    out, i = [], 0
    while i < len(args):
        arg = args[i]
        if arg in FLAGS:
            out.append(arg)
        elif arg in VALUE_OPTIONS and i + 1 < len(args):
            value = args[i + 1]
            if (arg == "--mac-keyboard" and not DEVICE_LIST_RE.match(value)
                    or arg == "--xkb-layout" and not XKB_LAYOUT_RE.match(value)
                    or arg in USER_FILE_OPTIONS and not user_file_ok(value)):
                raise ValueError(f"bad value for {arg}")
            out += [arg, args[i + 1]]
            i += 1
        else:
            raise ValueError(f"option not allowed: {arg}")
        i += 1
    return out


class Helper:
    """The command loop: one install step and the key reader at a time."""

    def __init__(self):
        self.proc = None
        self.proc_name = None
        self.proc_buf = b""
        self.reader = None
        self.keyd = kt.KeydPause()

    # -- install steps ------------------------------------------------------

    def start_step(self, name, args):
        """Start `install.sh --root-step NAME ARGS`; its output is read in run()."""
        if self.proc is not None:
            emit({"type": "error", "message": "another step is still running"})
            return
        if name not in STEPS:
            emit({"type": "error", "message": f"unknown step {name}"})
            return
        try:
            args = safe_args(args or [])
        except ValueError as e:
            emit({"type": "error", "message": str(e)})
            return
        env = dict(os.environ, LC_ALL="C.UTF-8", TERM="dumb")
        self.proc = subprocess.Popen(
            ["bash", INSTALL_SH, "--root-step", name, *args],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
        self.proc_name = name
        self.proc_buf = b""
        os.set_blocking(self.proc.stdout.fileno(), False)

    def read_step_output(self):
        """Pass on what the running step printed; report its end on EOF."""
        try:
            data = os.read(self.proc.stdout.fileno(), 65536)
        except BlockingIOError:
            return
        if data:
            self.proc_buf += data
            # Progress bars use \r; show each update as a line.
            *lines, self.proc_buf = self.proc_buf.replace(b"\r", b"\n").split(b"\n")
            for line in lines:
                if line.strip():
                    emit({"type": "log", "text": line.decode("utf-8", "replace")})
            return
        if self.proc_buf.strip():
            emit({"type": "log", "text": self.proc_buf.decode("utf-8", "replace")})
        code = self.proc.wait()
        emit({"type": "step-done", "name": self.proc_name, "code": code})
        self.proc = None

    def end_step(self):
        """The window is gone: let the running step end, however long it takes.

        install.sh is never killed, and its output is read until the end: a
        package manager that loses its output or its parent in the middle of a
        transaction can leave the system broken. The components step can stop
        early: on SIGTERM install.sh finishes the current command and stops at
        its next cancel_point. The other steps take seconds and run through, so
        that no settings are left half changed.
        """
        if self.proc_name == "components":
            self.proc.terminate()
        fd = self.proc.stdout.fileno()
        while True:
            ready, _, _ = select.select([fd], [], [], 1)
            if ready:
                if not os.read(fd, 65536):
                    break
            elif self.proc.poll() is not None:
                break  # ended, but something it started keeps the pipe open
        self.proc.wait()
        self.proc = None

    # -- key reading ------------------------------------------------------------

    def keys_start(self):
        """Pause keyd and start reading the keyboards for the key test."""
        if self.reader is not None:
            return
        self.keyd.pause()
        self.reader = kt.Reader(False)
        emit({"type": "keys-ready",
              "devices": [name for _, name, _ in self.reader.fds.values()]})

    def keys_stop(self):
        """Stop reading the keyboards and start keyd again if we paused it."""
        if self.reader is not None:
            self.reader.close()
            self.reader = None
        self.keyd.resume()

    def read_keys(self, timeout):
        """Pass on key events; mouse and gamepad buttons (BTN_*) are left out."""
        events = self.reader.next_events(timeout) or [
            ("press", p) for p in self.reader.flush_scan_only()]
        for kind, p in events:
            if p.code is not None and kt.kernel_name(p.code).startswith("BTN_"):
                continue
            msg = kt.press_to_dict(p)
            msg["type"] = kind
            emit(msg)

    # -- main loop --------------------------------------------------------------

    def handle(self, line):
        """Carry out one command line from the window."""
        try:
            msg = json.loads(line)
        except ValueError:
            emit({"type": "error", "message": "bad command"})
            return
        cmd = msg.get("cmd")
        if cmd == "step":
            self.start_step(msg.get("name"), msg.get("args"))
        elif cmd == "keys-start":
            self.keys_start()
        elif cmd == "keys-stop":
            self.keys_stop()
        else:
            emit({"type": "error", "message": f"unknown command {cmd}"})

    def run(self):
        """Read commands until stdin closes.

        One thread and select(): stdin, the running step's output, and, while
        the key test runs, the keyboards (polled every 50 ms). Whatever
        happens, keyd is started again and a running step comes to its end.
        """
        stdin_fd = sys.stdin.fileno()
        pending = b""
        emit({"type": "ready"})
        try:
            while True:
                fds = [stdin_fd]
                if self.proc is not None:
                    fds.append(self.proc.stdout.fileno())
                ready, _, _ = select.select(fds, [], [], 0 if self.reader else None)
                if stdin_fd in ready:
                    data = os.read(stdin_fd, 65536)
                    if not data:
                        break  # the window was closed
                    pending += data
                    *lines, pending = pending.split(b"\n")
                    for line in lines:
                        if line.strip():
                            self.handle(line.decode("utf-8", "replace"))
                if self.proc is not None and self.proc.stdout.fileno() in ready:
                    self.read_step_output()
                if self.reader is not None:
                    self.read_keys(0.05)
        except BrokenPipeError:
            pass
        finally:
            self.keys_stop()
            if self.proc is not None:
                self.end_step()


def main():
    """Run the helper; it must be root (pkexec)."""
    if os.geteuid() != 0:
        sys.exit("This helper is started by the graphical installer through pkexec.")
    Helper().run()


if __name__ == "__main__":
    main()
