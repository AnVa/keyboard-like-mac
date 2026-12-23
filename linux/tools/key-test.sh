#!/usr/bin/env bash
#
# Show which key codes Linux receives from the modifier keys
# and save them to keycodes.txt for install.sh.
#
# In a desktop session a window opens (tools/key-test-gui.py); the password is
# asked in a system dialog (pkexec). Otherwise the test runs in the terminal.
# Missing packages (python3, GTK 4 bindings, pkexec) are installed.
#
# Usage: tools/key-test.sh [--terminal] [--output FILE] [--raw] [--all]

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

# mode: auto (a window if there is a desktop), terminal or gui. --raw only
# exists in the terminal test. Other options go on to the Python program.
mode="auto"
args=()
for arg in "$@"; do
    case "$arg" in
        --terminal) mode="terminal" ;;
        --gui)      mode="gui" ;;
        --raw)      mode="terminal"; args+=("$arg") ;;
        *)          args+=("$arg") ;;
    esac
done

#
# pkg_install - install packages with dnf or apt-get
#
#   Args:    $1 - Fedora packages, $2 - Debian/Ubuntu packages, each a
#            space-separated list (hence unquoted below)
#   Returns: 1 when neither package manager is there.
#
pkg_install() {
    # $1 = Fedora packages, $2 = Debian/Ubuntu packages
    if command -v dnf >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        sudo dnf install -y $1
    elif command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update
        # shellcheck disable=SC2086
        sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y $2
    else
        return 1
    fi
}

if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required; installing it."
    pkg_install python3 python3 || { echo "Please install python3 and re-run." >&2; exit 1; }
fi

#
# have_gtk - whether Python can load GTK 4
#
have_gtk() {
    python3 -c 'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' \
        >/dev/null 2>&1
}

if [[ $mode != terminal && -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
    if ! have_gtk || ! command -v pkexec >/dev/null 2>&1; then
        echo "Installing the packages for the graphical key test (GTK 4, pkexec)."
        # Ubuntu 22.04+ ships pkexec separately; older releases have it in policykit-1.
        pkg_install "python3-gobject gtk4 libadwaita polkit" \
                    "python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 pkexec" \
            || pkg_install "python3-gobject gtk4 polkit" "python3-gi gir1.2-gtk-4.0 policykit-1" \
            || true
    fi
    if have_gtk && command -v pkexec >/dev/null 2>&1; then
        # The window pauses keyd itself (through its privileged helper).
        exec python3 "$here/key-test-gui.py" "${args[@]}"
    fi
    if [[ $mode == gui ]]; then
        echo "The graphical key test is not available (GTK 4 or pkexec missing)." >&2
        exit 1
    fi
    echo "Graphical test not available; running it in the terminal."
fi

# Terminal mode.
keyd_was_active=0
if systemctl is-active --quiet keyd 2>/dev/null; then
    keyd_was_active=1
    echo "Pausing keyd while testing (it grabs the keyboards)."
    sudo systemctl stop keyd
fi

#
# restore - start keyd again if this script stopped it (on any exit)
#
restore() {
    if [[ $keyd_was_active -eq 1 ]]; then
        echo "Restarting keyd."
        sudo systemctl start keyd
    fi
}
trap restore EXIT

# The test reads /dev/input directly, which needs root. Leaving it early
# (Ctrl+C) is not an error of this script.
sudo python3 "$here/key-test.py" "${args[@]}" || true
