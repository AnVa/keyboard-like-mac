#!/usr/bin/env bash
#
# keyboard-like-mac
#
# Makes a Windows/PC keyboard behave like a Mac keyboard on GNOME
# (Fedora, Ubuntu; x86_64 and ARM).
#
# Physical keys (left side)   ->  Mac role
#   Ctrl                      ->  Control; a tap switches the input source
#                                 (like the Mac Globe key)
#   Win / Super               ->  Option
#   Alt                       ->  Command
#
# The Fn key of a PC keyboard is left alone (brightness, volume, ... keep
# working). On Apple keyboards a tap of fn/Globe switches the input source.
#
# Physical keys (right side)  ->  Mac role
#   Alt (AltGr)               ->  Command
#   Ctrl                      ->  Option
#
# Remapping is done by keyd (https://github.com/rvaiya/keyd), a small system
# daemon that works at the kernel input level, so it behaves the same under
# Wayland, X11, in every application and on the text console.
#
# Usage: ./install.sh [options]      (run as a normal user; sudo is used when needed)
#        ./install.sh --help
#
# In a desktop session ./install.sh opens a graphical installer
# (tools/installer-gui.py), which drives the steps of this script;
# --cli keeps everything in the terminal.

#
# STRUCTURE
#
#   Settings and command line     constants, defaults, option parsing
#   Helpers                       messages, confirm, sudo
#   Distribution and packages     detect_distro, install_packages
#   keyd installation             build_keyd, ensure_keyd, uinput
#   keys and the key test         keycodes.txt, resolve_keys
#   keyd config                   generate_config and friends
#   GNOME settings                gs_* helpers, configure_gnome
#   Your own shortcuts            compute_migrations
#   VS Code terminal              configure_vscode
#   Backup and restore            take_backup, restore_system
#   Actions                       do_install, do_uninstall, ...
#   Main                          the last lines: choose the action
#
# FLOW OF AN INSTALLATION
#
#   take_backup -> ensure_keyd (1/4) -> resolve_keys (2/4)
#     -> install_keyd_config (3/4) -> configure_gnome (4/4)
#
# CONVENTIONS
#
#   Functions that print a value use stdout; messages go through info,
#   warn and die. SUDO is empty when running as root (the helper steps of
#   the graphical installer). Every function has a header comment: what it
#   does, its arguments, output, return value and the globals it uses.
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

readonly APP_NAME="keyboard-like-mac"
# Name of the project before it was renamed; its files are still recognized.
readonly OLD_APP_NAME="linux-keyboard-like-mac"
readonly KEYD_REPO="https://github.com/rvaiya/keyd.git"
# The version to build, and the commit its tag must point to: a tag can be
# moved. tests/run.sh reads these lines too (and KEYD_REPO).
readonly KEYD_PINNED_VERSION="v2.6.0"
readonly KEYD_PINNED_COMMIT="7c0aecb8bfd34dc8642bf4eefd2e59c89e61cec3"
readonly KEYD_VERSION="${KEYD_VERSION:-$KEYD_PINNED_VERSION}"
readonly KEYD_MIN_VERSION="2.5.0"
readonly KEYD_CONFIG_DIR="/etc/keyd"
# For kernels built without uinput (NVIDIA Jetson), see build_uinput.
readonly UINPUT_DKMS="${APP_NAME}-uinput"
readonly UINPUT_SRC="/usr/src/${UINPUT_DKMS}-1.0"
readonly UINPUT_LOAD_CONF="/etc/modules-load.d/${APP_NAME}.conf"
# SHA-256 of the kernel's uinput.c (5.10 - 5.15.148, 5.15.185, 5.15.199,
# 6.8.12) and of input-compat.h: nothing else is built.
readonly UINPUT_C_SHA256="79081b8e856c8fe5b345738a036820249cd1603333129cfb3e64798caeb88927
c8f57ec58d76f74bbd3316d489519232fd6666f509c3d66d5232f60b687fa561
c56f09936d9a3c27a6fbae697fe601203da61347ec61ba0f76474b3dcdd2ba7b
a4e0135c953693204bc058a84b211a03946f4d8e9cefcf1940b01dd623bc5b30"
readonly UINPUT_H_SHA256="9cdafd83fcc42d3ea22402558a1b3b3e9092d28292fc0271f162ad92fcb44c0f"
readonly KEYD_CONFIG="${KEYD_CONFIG_DIR}/${APP_NAME}.conf"
# Extra config for Apple keyboards, whose keys are already in Mac order.
readonly KEYD_APPLE_CONFIG="${KEYD_CONFIG_DIR}/${APP_NAME}-apple.conf"
# Extra config for a non-Apple keyboard in Mac mode that went through the key test.
readonly KEYD_MAC_CONFIG="${KEYD_CONFIG_DIR}/${APP_NAME}-mac-keyboard.conf"
# USB vendor ids of Apple keyboards: 05ac (USB), 004c (Bluetooth).
readonly APPLE_VENDORS="05ac 004c"
# hid_apple module parameters (they can swap keys in the kernel).
HID_APPLE_PARAMS="${HID_APPLE_PARAMS:-/sys/module/hid_apple/parameters}"
readonly MARKER_DIR="/usr/local/share/${APP_NAME}"
readonly KEYD_BUILT_MARKER="${MARKER_DIR}/keyd-built-from-source"
readonly OLD_MARKER_DIR="/usr/local/share/${OLD_APP_NAME}"
readonly USER_STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/${APP_NAME}"
readonly GNOME_BACKUP="${USER_STATE_DIR}/gnome-settings-backup.tsv"

# Directory of this script, if it runs from a checkout (empty for `curl | bash`).
SCRIPT_DIR=""
if [[ -n ${BASH_SOURCE[0]:-} && -f ${BASH_SOURCE[0]} ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
KEY_TEST=""
if [[ -n $SCRIPT_DIR && -f $SCRIPT_DIR/tools/key-test.sh && -f $SCRIPT_DIR/tools/key-test.py ]]; then
    KEY_TEST="$SCRIPT_DIR/tools/key-test.sh"
fi

# A tap of left Ctrl shorter than this (ms) switches the input source.
TAP_TIMEOUT_MS="${TAP_TIMEOUT_MS:-200}"

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

ACTION="install"
readonly DEVICE_LIST_RE='^[0-9a-f]{4}:[0-9a-f]{4}(,[0-9a-f]{4}:[0-9a-f]{4})*$'
KEEP_ALTGR=""             # 1 / 0; empty = decided by the keyboard layouts
XKB_LAYOUT=""             # first Latin input source, e.g. de or fr+bepo; empty = detected
KEYMAP=""                 # where that layout has the characters, see load_keymap
KEYMAP_LOADED=0
KEEP_RIGHT_CTRL=0
APPLE_KEYBOARDS=1       # write the Apple keyboard config
MAC_KEYBOARDS=""        # extra vendor:product ids that get the Apple (Mac order) layout
# A keyboard in Mac mode tested with the key test (keycodes.txt mac_* lines).
MAC_DEVICE=""
APPLE_MEASURED=0        # that keyboard is an Apple one: use its codes in the Apple config
MAC_FN="" MAC_CTRL="" MAC_OPT="" MAC_CMD="" MAC_RCMD="" MAC_ROPT=""
ASSUME_YES=0
SKIP_GNOME=0
FORCE_CLI=0
ROOT_STEP=""
CANCELLED=0             # 1 = the graphical installer was closed, see cancel_point
RUN_KEY_TEST=1
KEYCODES_FILE=""        # default chosen below
BACKUP_FILE=""          # previous state (before the first install); default chosen below

# Physical keys, as keyd names. Overridden by the key test results
# (keycodes.txt); an empty value means "this keyboard has no such key".
KEY_CTRL="leftcontrol"
KEY_WIN="leftmeta"
KEY_ALT="leftalt"
KEY_RALT="rightalt"
KEY_RCTRL="rightcontrol"
# Shortcuts the Fn keys send ("MS-s" = Win+Shift+S), left as they are.
FN_CHORDS=()

#
# usage - print the help text
#
#   Output:  the option list on stdout; callers redirect it to stderr on
#            errors.
#   Returns: 0.
#   Reads:   $0, APP_NAME, KEYD_VERSION, TAP_TIMEOUT_MS.
#
usage() {
    cat <<EOF
Usage: $0 [options]

Actions:
  (none)             Install / update the Mac-like layout.
  --uninstall        Remove the layout and restore the saved GNOME settings.
                     keyd itself stays installed.
  --purge            Like --uninstall, and also remove keyd if this script
                     built it from source.
  --restore          Put back the state saved before the first install
                     (keyd configs and service, GNOME settings).
  --backup           Only save the current state (if nothing was applied yet).
  --print-config     Print the keyd config that would be installed, then exit.
  --key-test         Only run the guided key test (saves keycodes.txt).

Options:
  --keep-altgr       Leave right Alt as AltGr.
  --no-keep-altgr    Make right Alt Command. By default AltGr is kept when one
                     of your keyboard layouts types characters with it.
  --xkb-layout NAME  Keyboard layout Cmd shortcuts follow, e.g. de or fr+bepo
                     (default: your first Latin input source).
  --keep-right-ctrl  Leave right Ctrl as Control (default: right Ctrl = Option).
  --mac-keyboard IDS Keyboards with Mac key order (Control, Option, Command),
                     vendor:product, comma-separated. Apple keyboards are
                     recognized automatically; use this for e.g. a Keychron
                     or Logitech keyboard in Mac mode.
  --no-apple         Do not write the Apple keyboard config (Apple keyboards
                     then get the PC layout like every other keyboard).
  --skip-gnome       Do not change any GNOME settings.
  --keycodes FILE    Key test results to use (default: local/keycodes.txt next
                     to this script, or ~/.config/${APP_NAME}/keycodes.txt).
  --no-key-test      Do not offer the key test; use standard key codes.
  --backup-file FILE Where the previous state is saved
                     (default: ~/.local/state/${APP_NAME}/backup.txt).
  --cli              Stay in the terminal (no graphical installer).
  -y, --yes          Non-interactive: answer yes, skip the key test.
  -h, --help         Show this help.

Environment:
  KEYD_VERSION       keyd git tag to build (default: ${KEYD_VERSION}).
  TAP_TIMEOUT_MS     Max tap length for the input source switch (default: ${TAP_TIMEOUT_MS}).
EOF
}

# Parse the command line. An option with a value takes --opt VALUE and
# --opt=VALUE. Actions set ACTION; the other options set the defaults above.
while [[ $# -gt 0 ]]; do
    case "$1" in
        --uninstall)    ACTION="uninstall" ;;
        --purge)        ACTION="purge" ;;
        --restore)      ACTION="restore" ;;
        --backup)       ACTION="backup" ;;
        --mark-applied) ACTION="mark-applied" ;;
        --gnome-restore) ACTION="gnome-restore" ;;
        --backup-file)
            [[ $# -ge 2 ]] || { echo "--backup-file needs a value" >&2; exit 2; }
            BACKUP_FILE="$2"; shift ;;
        --backup-file=*) BACKUP_FILE="${1#*=}" ;;
        --print-config) ACTION="print-config" ;;
        --keep-altgr)   KEEP_ALTGR=1 ;;
        --no-keep-altgr) KEEP_ALTGR=0 ;;
        --xkb-layout)
            [[ $# -ge 2 ]] || { echo "--xkb-layout needs a value" >&2; exit 2; }
            XKB_LAYOUT="$2"; shift ;;
        --xkb-layout=*) XKB_LAYOUT="${1#*=}" ;;
        --keep-right-ctrl) KEEP_RIGHT_CTRL=1 ;;
        --no-apple)     APPLE_KEYBOARDS=0 ;;
        --mac-keyboard)
            [[ $# -ge 2 ]] || { echo "--mac-keyboard needs a value" >&2; exit 2; }
            MAC_KEYBOARDS="$2"; shift ;;
        --mac-keyboard=*) MAC_KEYBOARDS="${1#*=}" ;;
        --skip-gnome)   SKIP_GNOME=1 ;;
        --key-test)     ACTION="key-test" ;;
        --cli)          FORCE_CLI=1 ;;
        # Steps used by the graphical installer.
        --root-step)
            [[ $# -ge 2 ]] || { echo "--root-step needs a value" >&2; exit 2; }
            ACTION="root-step"; ROOT_STEP="$2"; shift ;;
        --gnome-step)   ACTION="gnome-step" ;;
        # Only the VS Code part (used by the tests).
        --vscode-step)  ACTION="vscode-step" ;;
        --vscode-remove) ACTION="vscode-remove" ;;
        --no-key-test)  RUN_KEY_TEST=0 ;;
        --keycodes)
            [[ $# -ge 2 ]] || { echo "--keycodes needs a value" >&2; exit 2; }
            KEYCODES_FILE="$2"; shift ;;
        --keycodes=*)   KEYCODES_FILE="${1#*=}" ;;
        -y|--yes)       ASSUME_YES=1 ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# Default places of the key test results: next to the script in a checkout, in
# the config folder of the user for `curl | bash`.
if [[ -z $KEYCODES_FILE ]]; then
    if [[ -n $KEY_TEST ]]; then
        KEYCODES_FILE="$SCRIPT_DIR/local/keycodes.txt"
    else
        KEYCODES_FILE="$USER_STATE_DIR/keycodes.txt"
    fi
fi
# The backup stays out of the checkout: deleting the folder must not lose it.
OLD_BACKUP_FILES=()
if [[ -z $BACKUP_FILE ]]; then
    BACKUP_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/${APP_NAME}/backup.txt"
    [[ -z $SCRIPT_DIR ]] || OLD_BACKUP_FILES+=("$SCRIPT_DIR/local/backup.txt")
    OLD_BACKUP_FILES+=("$USER_STATE_DIR/backup.txt")
fi

if [[ ! $XKB_LAYOUT =~ ^[A-Za-z0-9_+-]*$ ]]; then
    echo "--xkb-layout takes a layout name such as de or es" >&2
    exit 2
fi

if [[ -n $MAC_KEYBOARDS && ! $MAC_KEYBOARDS =~ $DEVICE_LIST_RE ]]; then
    echo "--mac-keyboard must look like 3434:0121 or 3434:0121,046d:b35b (lower-case hex)" >&2
    exit 2
fi

if [[ ! "$TAP_TIMEOUT_MS" =~ ^[0-9]+$ ]]; then
    echo "TAP_TIMEOUT_MS must be a number" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Colors only when the output is a terminal.
if [[ -t 1 ]]; then
    C_BOLD=$'\e[1m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'; C_RESET=$'\e[0m'
else
    C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_RESET=""
fi

#
# info - message helpers: info, warn, die, title
#
#   Args:    any words; they are printed as one line.
#   Output:  info and title go to stdout, warn and die to stderr. info is
#            green, warn yellow, die red, title bold with a blank line before.
#   Returns: info, warn and title return 0. die prints the error and exits the
#            script with status 1; it never returns.
#   Reads:   C_BOLD, C_GREEN, C_YELLOW, C_RED, C_RESET (empty when stdout is
#            not a terminal).
#
info()  { printf '%s==>%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()   { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
title() { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }

#
# have - test whether a command exists
#
#   Args:    $1  command name.
#   Returns: 0 if the command is found, 1 otherwise.
#
have() { command -v "$1" >/dev/null 2>&1; }

#
# confirm - ask a yes/no question on the terminal
#
#   Args:    $1  question.  $2  default answer, y or n (default y).
#   Returns: 0 for yes, 1 for no.
#   Reads:   ASSUME_YES (-y: always yes).
#   Notes:   Reads /dev/tty and not stdin, so it works when the script is
#            piped from curl. With no terminal the default answer is used.
#
confirm() {
    local question="$1" default="${2:-y}" answer hint
    if [[ $ASSUME_YES -eq 1 ]]; then
        return 0
    fi
    [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
    if [[ ! -r /dev/tty ]]; then
        [[ $default == y ]]
        return
    fi
    printf '%s %s ' "$question" "$hint" >/dev/tty
    read -r answer </dev/tty || answer=""
    answer="${answer:-$default}"
    [[ $answer =~ ^[Yy] ]]
}

SUDO=""
#
# setup_sudo - check that sudo can be used and ask for the password
#
#   Returns: 0. Exits through die if run as root or if sudo is missing.
#   Sets:    SUDO=sudo.
#   Notes:   Root is refused on purpose: GNOME settings belong to the user.
#
setup_sudo() {
    if [[ $EUID -eq 0 ]]; then
        die "Run this script as your normal user, not as root. It calls sudo itself
       (GNOME settings must be changed for your user, not for root)."
    fi
    have sudo || die "sudo is required."
    SUDO="sudo"
    info "Some steps need administrator rights; you may be asked for your password."
    sudo -v || die "Could not obtain sudo rights."
}

#
# version_ge - compare two dotted version numbers
#
#   Args:    $1, $2  versions such as 2.6.0.
#   Returns: 0 if $1 >= $2, 1 otherwise.
#   Notes:   Uses sort -V.
#
version_ge() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

# ---------------------------------------------------------------------------
# Distribution detection and package installation
# ---------------------------------------------------------------------------

PKG_FAMILY=""   # fedora | debian

#
# detect_distro - find out which package manager family this system has
#
#   Sets:    PKG_FAMILY = fedora | debian | ostree | empty (unknown).
#   Output:  the distribution name; warns on image based systems (Silverblue,
#            Kinoite), where build tools may be missing.
#
detect_distro() {
    local id="" id_like=""
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        id="$(. /etc/os-release; echo "${ID:-}")"
        # shellcheck disable=SC1091
        id_like="$(. /etc/os-release; echo "${ID_LIKE:-}")"
    fi
    # ID_LIKE covers the derivatives: Linux Mint, Rocky, Pop!_OS, ...
    case " $id $id_like " in
        *" fedora "*|*" rhel "*|*" centos "*) PKG_FAMILY="fedora" ;;
        *" ubuntu "*|*" debian "*)            PKG_FAMILY="debian" ;;
        *) PKG_FAMILY="" ;;
    esac

    # Image based systems cannot install packages in the usual way.
    if [[ -e /run/ostree-booted ]]; then
        warn "Image-based system detected (Silverblue / Kinoite / etc.)."
        warn "Build tools may be missing; if the build fails, layer them with:"
        warn "  rpm-ostree install gcc make git   (then reboot and re-run)"
        PKG_FAMILY="ostree"
    fi

    info "Distribution: ${id:-unknown} ($(uname -m))"
}

#
# install_packages - install packages by generic name
#
#   Args:    names: git cc make gsettings python3 curl dkms.
#   Returns: 0. Exits through die for an unknown PKG_FAMILY.
#   Reads:   PKG_FAMILY, SUDO.
#   Needs:   root (through sudo); dnf or apt-get.
#
install_packages() {
    local wanted=("$@") pkgs=() name
    [[ ${#wanted[@]} -gt 0 ]] || return 0

    case "$PKG_FAMILY" in
        fedora)
            for name in "${wanted[@]}"; do
                case "$name" in
                    git)       pkgs+=(git) ;;
                    cc)        pkgs+=(gcc glibc-devel kernel-headers) ;;
                    make)      pkgs+=(make) ;;
                    gsettings) pkgs+=(glib2) ;;
                    python3)   pkgs+=(python3) ;;
                    curl)      pkgs+=(curl) ;;
                    dkms)      pkgs+=(dkms) ;;
                esac
            done
            info "Installing: ${pkgs[*]}"
            $SUDO dnf install -y "${pkgs[@]}"
            ;;
        debian)
            for name in "${wanted[@]}"; do
                case "$name" in
                    git)       pkgs+=(git ca-certificates) ;;
                    cc)        pkgs+=(gcc libc6-dev linux-libc-dev) ;;
                    make)      pkgs+=(make) ;;
                    gsettings) pkgs+=(libglib2.0-bin) ;;
                    python3)   pkgs+=(python3) ;;
                    curl)      pkgs+=(curl ca-certificates) ;;
                    # Without recommends: they would add another kernel's headers.
                    dkms)      pkgs+=(dkms --no-install-recommends) ;;
                esac
            done
            info "Installing: ${pkgs[*]}"
            $SUDO apt-get update
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
            ;;
        *)
            die "Missing tools: ${wanted[*]}. Install them with your package manager and re-run."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# keyd installation
# ---------------------------------------------------------------------------

KEYD_BIN=""

#
# find_keyd - look for the keyd binary
#
#   Returns: 0 if found, 1 otherwise.
#   Sets:    KEYD_BIN (PATH, /usr/local/bin, /usr/bin; empty if none).
#
find_keyd() {
    KEYD_BIN=""
    local candidate
    for candidate in "$(command -v keyd 2>/dev/null || true)" /usr/local/bin/keyd /usr/bin/keyd; do
        if [[ -n $candidate && -x $candidate ]]; then
            KEYD_BIN="$candidate"
            return 0
        fi
    done
    return 1
}

#
# keyd_version - print the version of the installed keyd
#
#   Output:  a number such as 2.6.0 on stdout.
#   Reads:   KEYD_BIN (call find_keyd first).
#
keyd_version() {
    "$KEYD_BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1
}

#
# ensure_uinput - make sure the kernel has uinput, which keyd types with
#
#   Returns: 0. Exits through die if uinput is missing and cannot be built.
#   Notes:   Called before any keyboard setting is changed, so that a system
#            that cannot run keyd is left alone.
#
ensure_uinput() {
    [[ -e /dev/uinput ]] && return 0
    info "Loading the uinput kernel module"
    $SUDO modprobe uinput 2>/dev/null && return 0
    warn "The kernel $(uname -r) comes without uinput, which keyd needs."
    build_uinput
}

#
# kernel_tag - name the kernel source tag of a kernel release
#
#   Args:    $1  release, as printed by uname -r.
#   Output:  5.15.199-tegra gives v5.15.199, 6.8.0 gives v6.8.
#
kernel_tag() {
    local v="${1%%[!0-9.]*}"
    echo "v${v%.0}"
}

#
# download_checked - download a file and check its SHA-256
#
#   Args:    $1  URL.  $2  output file.  $3  accepted hashes, one per line.
#   Returns: 0. Exits through die if the download fails or the hash is not in
#            the list.
#   Notes:   Nothing that is not a known version of the source is built.
#
download_checked() {
    local sum
    curl -fsSL "$1" -o "$2" || die "Could not download $1"
    sum="$(sha256sum "$2" | cut -d' ' -f1)"
    grep -qx "$sum" <<<"$3" \
        || die "$1 is not a known version of the source, so it is not built. Please report your kernel: $(uname -r)"
}

#
# build_uinput - build the kernel's own uinput module
#
#   Returns: 0. Exits through die on any failure.
#   Reads:   UINPUT_* constants, PKG_FAMILY, SUDO.
#   Needs:   root, kernel headers, dkms, curl. Needed on kernels built without
#            uinput, such as NVIDIA Jetson.
#   Notes:   DKMS builds the module again after a kernel update. It is loaded
#            at boot through UINPUT_LOAD_CONF.
#
build_uinput() {
    local kernel headers url work
    kernel="$(uname -r)"
    headers="/lib/modules/$kernel/build"
    [[ -n $PKG_FAMILY ]] || detect_distro
    # A module is built against the headers of the running kernel.
    if [[ ! -f $headers/Makefile ]]; then
        info "Installing the headers of this kernel"
        case "$PKG_FAMILY" in
            fedora) $SUDO dnf install -y "kernel-devel-$kernel" || true ;;
            debian)
                $SUDO apt-get update || true
                if [[ $kernel == *tegra* ]]; then
                    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-l4t-kernel-headers || true
                else
                    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "linux-headers-$kernel" || true
                fi ;;
        esac
        [[ -f $headers/Makefile ]] \
            || die "The headers of kernel $kernel are not installed, so uinput cannot be built."
    fi

    local missing=()
    cancel_point
    # The tools of the build; install what is missing.
    have curl || missing+=(curl)
    have cc || have gcc || missing+=(cc)
    have make || missing+=(make)
    have dkms || missing+=(dkms)
    [[ ${#missing[@]} -eq 0 ]] || install_packages "${missing[@]}"

    cancel_point
    info "Building uinput for kernel $kernel"
    # Take the source of this kernel version. Only a file with a known SHA-256
    # is built.
    url="https://raw.githubusercontent.com/gregkh/linux/$(kernel_tag "$kernel")/drivers/input"
    work="$(mktemp -d)"
    download_checked "$url/misc/uinput.c" "$work/uinput.c" "$UINPUT_C_SHA256"
    download_checked "$url/input-compat.h" "$work/input-compat.h" "$UINPUT_H_SHA256"

    $SUDO dkms remove "$UINPUT_DKMS/1.0" --all >/dev/null 2>&1 || true
    # Start clean, then lay the sources out as a DKMS package.
    $SUDO rm -rf "$UINPUT_SRC"
    $SUDO install -D -m 0644 "$work/uinput.c" "$UINPUT_SRC/misc/uinput.c"
    $SUDO install -m 0644 "$work/input-compat.h" "$UINPUT_SRC/input-compat.h"
    rm -rf "$work"
    echo "obj-m := uinput.o" | $SUDO tee "$UINPUT_SRC/misc/Makefile" >/dev/null
    # The DKMS recipe: build uinput.o from misc/ against the kernel source,
    # and again after every kernel update.
    $SUDO tee "$UINPUT_SRC/dkms.conf" >/dev/null <<'EOF'
PACKAGE_NAME="keyboard-like-mac-uinput"
PACKAGE_VERSION="1.0"
BUILT_MODULE_NAME[0]="uinput"
BUILT_MODULE_LOCATION[0]="misc/"
DEST_MODULE_LOCATION[0]="/kernel/drivers/input/misc"
MAKE[0]="make -C ${kernel_source_dir} M=${dkms_tree}/${PACKAGE_NAME}/${PACKAGE_VERSION}/build/misc modules"
CLEAN="true"
AUTOINSTALL="yes"
EOF
    # Add, build and install; a failure of any of the three stops here.
    $SUDO dkms add "$UINPUT_DKMS/1.0" >/dev/null || die "dkms could not add uinput."
    $SUDO dkms build "$UINPUT_DKMS/1.0" || die "uinput did not build for kernel $kernel."
    $SUDO dkms install "$UINPUT_DKMS/1.0" --force || die "uinput could not be installed."
    # Load it now. With Secure Boot the kernel refuses an unsigned module.
    $SUDO modprobe uinput \
        || die "uinput was built but the kernel does not load it (Secure Boot refuses unsigned modules)."
    echo "uinput" | $SUDO tee "$UINPUT_LOAD_CONF" >/dev/null
    info "uinput is built and loaded."
}

#
# remove_uinput - remove the uinput module that build_uinput made
#
#   Returns: 0. Does nothing if this script did not build it.
#
remove_uinput() {
    [[ -d $UINPUT_SRC ]] || return 0
    $SUDO modprobe -r uinput >/dev/null 2>&1 || true
    $SUDO dkms remove "$UINPUT_DKMS/1.0" --all >/dev/null 2>&1 || true
    $SUDO rm -rf "$UINPUT_SRC" "$UINPUT_LOAD_CONF"
    info "Removed the uinput module built by this script."
}

#
# cancel_point - stop here if the graphical installer was closed
#
#   Reads:   CANCELLED, set by the TERM trap in do_root_step.
#   Returns: 0, or exits with 143.
#   Notes:   Called only between commands and where nothing is half done: a
#            running dnf, apt or dkms is never interrupted, that could leave
#            the package database broken.
#
cancel_point() {
    [[ $CANCELLED -eq 1 ]] || return 0
    warn "The installer was closed: stopping here."
    exit 143
}

#
# build_keyd - build keyd from source and install it in /usr/local
#
#   Returns: 0. Exits through die on failure.
#   Reads:   KEYD_VERSION, KEYD_PINNED_*, KEYD_REPO.
#   Sets:    the marker KEYD_BUILT_MARKER, which tells purge_keyd that the
#            script installed keyd.
#   Needs:   root, git, a C compiler, make (installed when missing).
#   Notes:   The pinned tag must point to KEYD_PINNED_COMMIT. Sets an EXIT
#            trap that removes the build folder.
#
build_keyd() {
    local missing=() workdir
    have git  || missing+=(git)
    have cc || have gcc || missing+=(cc)
    have make || missing+=(make)
    if [[ ${#missing[@]} -gt 0 ]]; then
        install_packages "${missing[@]}"
    fi
    # Kernel input headers are needed for the build.
    if [[ ! -e /usr/include/linux/uinput.h ]]; then
        install_packages cc
    fi
    cancel_point

    workdir="$(mktemp -d)"
    # Remove the build folder however the script ends.
    # shellcheck disable=SC2064
    trap "rm -rf '$workdir'" EXIT

    info "Downloading keyd ${KEYD_VERSION}"
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$KEYD_VERSION" \
        "$KEYD_REPO" "$workdir/keyd"
    # A tag can be moved. The pinned version must still be the commit that was
    # reviewed.
    if [[ $KEYD_VERSION == "$KEYD_PINNED_VERSION" \
            && $(git -C "$workdir/keyd" rev-parse HEAD) != "$KEYD_PINNED_COMMIT" ]]; then
        die "keyd ${KEYD_VERSION} is not the expected commit ${KEYD_PINNED_COMMIT}; not building it."
    fi

    cancel_point
    info "Building keyd"
    make -C "$workdir/keyd" -j"$(nproc 2>/dev/null || echo 2)" >/dev/null

    # The last chance: from here to the marker everything belongs together.
    cancel_point
    info "Installing keyd to /usr/local"
    $SUDO make -C "$workdir/keyd" PREFIX=/usr/local install >/dev/null
    $SUDO mkdir -p "$MARKER_DIR"
    echo "$KEYD_VERSION" | $SUDO tee "$KEYD_BUILT_MARKER" >/dev/null

    rm -rf "$workdir"
    trap - EXIT

    # keyd runs as its own group: create it and tell systemd about the new
    # service.
    if have systemd-sysusers; then
        $SUDO systemd-sysusers >/dev/null 2>&1 || true
    fi
    $SUDO systemctl daemon-reload
}

#
# ensure_keyd - step 1 of 4: have keyd installed
#
#   Returns: 0. Exits through die if keyd is not there afterwards.
#   Sets:    KEYD_BIN.
#   Notes:   Builds keyd when it is missing or older than KEYD_MIN_VERSION,
#            then checks uinput.
#
ensure_keyd() {
    title "Step 1/4: keyd"
    if find_keyd; then
        local v
        v="$(keyd_version)"
        if [[ -n $v ]] && version_ge "$v" "$KEYD_MIN_VERSION"; then
            info "keyd $v is already installed at $KEYD_BIN"
        else
            warn "keyd ${v:-unknown} at $KEYD_BIN is older than $KEYD_MIN_VERSION; building $KEYD_VERSION."
            build_keyd
        fi
    else
        info "keyd is not installed; it will be built from source (works on x86_64 and ARM)."
        build_keyd
    fi
    find_keyd || die "keyd was not found after installation."
    ensure_uinput
}

#
# keyd_service_active - test whether the keyd service runs
#
#   Returns: 0 if systemd reports it active.
#
keyd_service_active() {
    systemctl is-active --quiet keyd 2>/dev/null
}

#
# is_apple_id - test whether a keyboard id is an Apple one
#
#   Args:    $1  vendor:product, lower case hex.
#   Returns: 0 if the vendor is in APPLE_VENDORS.
#
is_apple_id() {
    local v
    for v in $APPLE_VENDORS; do [[ $1 == "$v":* ]] && return 0; done
    return 1
}

#
# without_apple_ids - drop Apple keyboards from a list of ids
#
#   Args:    $1  comma separated vendor:product ids.
#   Output:  the list without Apple ids; they have a config of their own.
#
without_apple_ids() {
    local id id_list=() kept=()
    IFS=',' read -r -a id_list <<<"$1"
    for id in "${id_list[@]}"; do is_apple_id "$id" || kept+=("$id"); done
    local IFS=','; echo "${kept[*]}"
}

#
# load_mac_keycodes - read the Mac keyboard part of keycodes.txt
#
#   Args:    $1  keycodes file.
#   Sets:    MAC_FN, MAC_CTRL, MAC_OPT, MAC_CMD, MAC_RCMD, MAC_ROPT,
#            MAC_DEVICE, APPLE_MEASURED.
#   Notes:   A test that gave one code to two keys, or no Command key, is
#            ignored. A test made on an Apple keyboard only corrects the codes
#            of the Apple config (APPLE_MEASURED).
#
load_mac_keycodes() {
    local file="$1" line role value
    # Lines look like mac_ctrl=leftcontrol. Other lines are skipped.
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^(mac_[a-z]+)=([a-z0-9_:,]*)$ ]] || continue
        role="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
        case "$role" in
            mac_fn)   MAC_FN="$value" ;;
            mac_ctrl) MAC_CTRL="$value" ;;
            mac_opt)  MAC_OPT="$value" ;;
            mac_cmd)  MAC_CMD="$value" ;;
            mac_rcmd) MAC_RCMD="$value" ;;
            mac_ropt) MAC_ROPT="$value" ;;
            mac_device) [[ $value =~ $DEVICE_LIST_RE ]] && MAC_DEVICE="$value" ;;
        esac
    done <"$file"
    [[ -n $MAC_DEVICE ]] || return 0
    # Apple keyboards are covered by the Apple config; a test done on one only
    # corrects the key codes of that config.
    local apple_test=0 others
    others="$(without_apple_ids "$MAC_DEVICE")"
    if [[ -n $others ]]; then MAC_DEVICE="$others"; else apple_test=1; fi
    # One code for two keys means a key was pressed by mistake.
    local name seen=" "
    for name in "$MAC_FN" "$MAC_CTRL" "$MAC_OPT" "$MAC_CMD" "$MAC_RCMD" "$MAC_ROPT"; do
        [[ -z $name ]] && continue
        if [[ $seen == *" $name "* ]]; then
            warn "keycodes: the Mac keyboard test used '$name' for two keys; ignoring it."
            warn "Re-run the key test and choose 'Mac keyboard': $0 --key-test"
            MAC_DEVICE=""
            return 0
        fi
        seen+="$name "
    done
    # Without a Command key the Mac layout makes no sense.
    if [[ -z $MAC_CMD ]]; then
        warn "keycodes: the Mac keyboard's command key gave no response; ignoring that test."
        MAC_DEVICE=""
        return 0
    fi
    if [[ $apple_test -eq 1 ]]; then
        APPLE_MEASURED=1
        MAC_DEVICE=""
    fi
}

#
# load_keycodes - read keycodes.txt (role=keyd_name lines)
#
#   Args:    $1  keycodes file.
#   Sets:    KEY_CTRL, KEY_WIN, KEY_ALT, KEY_RALT, KEY_RCTRL, FN_CHORDS, and
#            the MAC_* variables.
#   Returns: 0. Exits through die if one code is used for two roles.
#   Notes:   Results of a PC test made on an Apple keyboard are ignored.
#
load_keycodes() {
    local file="$1" line role value roles=" ctrl win alt ralt rctrl "
    local -A seen=()

    # The Mac keyboard part first, then the shortcuts of the Fn keys.
    load_mac_keycodes "$file"
    FN_CHORDS=()
    # fnkey_f6=MS-s: a shortcut that an Fn key sends (see fn_chord_bindings).
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^fnkey_f[0-9]+=([CAMS]+-[^[:space:]]+)$ ]] && FN_CHORDS+=("${BASH_REMATCH[1]}")
    done <"$file"

    # Results from an Apple keyboard describe Mac key order, not a PC keyboard.
    local devices
    devices="$(sed -n 's/^pc_device=//p' "$file" | tail -n 1)"
    if [[ -n $devices && $devices =~ $DEVICE_LIST_RE && -z $(without_apple_ids "$devices") ]]; then
        warn "keycodes: the key test was done on an Apple keyboard ($devices)."
        warn "Apple keyboards are set up automatically; ignoring these results."
        warn "Re-run the key test on your PC keyboard: $0 --key-test"
        return 0
    fi
    # The five roles of a PC keyboard. Other lines are skipped.
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^([a-z_]+)=([a-z0-9_:,]*)$ ]] || continue
        role="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
        [[ $roles == *" $role "* ]] || continue
        case "$role" in
            ctrl)
                if [[ -n $value ]]; then
                    KEY_CTRL="$value"
                else
                    warn "keycodes: left Ctrl gave no response; assuming the standard code."
                fi ;;
            win)   KEY_WIN="$value" ;;
            alt)   KEY_ALT="$value" ;;
            ralt)  KEY_RALT="$value" ;;
            rctrl) KEY_RCTRL="$value" ;;
        esac
    done <"$file"

    # The same physical code for two roles means a key was pressed by mistake.
    local name
    for role in ctrl win alt ralt rctrl; do
        case "$role" in
            ctrl) name="$KEY_CTRL" ;; win) name="$KEY_WIN" ;; alt) name="$KEY_ALT" ;;
            ralt) name="$KEY_RALT" ;; rctrl) name="$KEY_RCTRL" ;;
        esac
        [[ -z $name ]] && continue
        if [[ -n ${seen[$name]:-} ]]; then
            die "keycodes: '$name' is used for both '${seen[$name]}' and '$role'.
       Re-run the key test: $0 --key-test"
        fi
        seen[$name]="$role"
    done
}

#
# show_keycodes - print the key test results in a short table
#
#   Args:    $1  keycodes file.
#   Output:  one line per role, "(no response)" for an empty value.
#
show_keycodes() {
    local role value
    while IFS='=' read -r role value; do
        [[ $role =~ ^(ctrl|win|alt|ralt|rctrl|mac_[a-z]+)$ ]] || continue
        printf '    %-9s %s\n' "$role" "${value:-(no response)}"
    done <"$1"
}

#
# run_key_test - run the guided key test
#
#   Returns: 0, or the status of the test. Exits through die if the test is
#            not available (no git checkout).
#   Reads:   KEY_TEST, KEYCODES_FILE.
#   Needs:   a terminal on /dev/tty.
#
run_key_test() {
    [[ -n $KEY_TEST ]] || die "The key test is not available (run the installer from a git checkout)."
    bash "$KEY_TEST" --output "$KEYCODES_FILE" </dev/tty
}

#
# resolve_keys - step 2 of 4: find out what the modifier keys send
#
#   Sets:    KEY_*, MAC_* and FN_CHORDS, through load_keycodes.
#   Notes:   Offers the key test when it can run. Without results the standard
#            key codes are used.
#
resolve_keys() {
    title "Step 2/4: Your keys"
    local interactive=1
    [[ $ASSUME_YES -eq 1 || ! -r /dev/tty ]] && interactive=0

    if [[ -f $KEYCODES_FILE ]]; then
        info "Key test results found: $KEYCODES_FILE"
        show_keycodes "$KEYCODES_FILE"
        if [[ $interactive -eq 1 && -n $KEY_TEST && $RUN_KEY_TEST -eq 1 ]] \
            && confirm "Run the key test again?" n; then
            run_key_test
        fi
    elif [[ $interactive -eq 1 && -n $KEY_TEST && $RUN_KEY_TEST -eq 1 ]]; then
        info "The key test shows what Linux receives from each modifier key"
        info "(you will be asked to press Ctrl, Win, Alt, ... one by one)."
        info "In a desktop session it opens in a window; close it when it says Done."
        if confirm "Run the key test now? (recommended)" y; then
            run_key_test
        fi
    fi

    if [[ -f $KEYCODES_FILE ]]; then
        load_keycodes "$KEYCODES_FILE"
        info "Using key codes from $KEYCODES_FILE"
    else
        info "No key test results; using the standard key codes."
    fi
}

# ---------------------------------------------------------------------------
# keyd config
# ---------------------------------------------------------------------------

#
# hid_apple_param - read a parameter of the hid_apple driver
#
#   Args:    $1  parameter name, e.g. swap_opt_cmd.
#   Output:  the value as a number; 0 when it is not set.
#   Reads:   HID_APPLE_PARAMS.
#   Notes:   Reads sysfs when the module is loaded, else the modprobe.d files.
#
hid_apple_param() {
    local name="$1" v=""
    if [[ -d $HID_APPLE_PARAMS ]]; then
        [[ -r $HID_APPLE_PARAMS/$name ]] && v="$(<"$HID_APPLE_PARAMS/$name")"
    else
        v="$(cat /etc/modprobe.d/*.conf /usr/lib/modprobe.d/*.conf 2>/dev/null \
            | sed -n 's/^[[:space:]]*options[[:space:]]\{1,\}hid_apple[[:space:]]//p' \
            | grep -o "${name}=[^[:space:]]*" | tail -n 1 | cut -d= -f2)" || true
    fi
    case "$v" in Y|y) v=1 ;; N|n) v=0 ;; esac
    [[ $v =~ ^[0-9]+$ ]] || v=0
    echo "$v"
}

#
# apple_keys - key codes an Apple keyboard sends for its modifiers
#
#   Sets:    APPLE_FN, APPLE_CTRL, APPLE_OPT, APPLE_CMD, APPLE_ROPT,
#            APPLE_RCMD.
#   Notes:   Applies the swaps that hid_apple may do in the kernel, in the
#            order of the driver. The helper swap_codes exists only inside.
#
apple_keys() {
    APPLE_FN=fn APPLE_CTRL=leftcontrol APPLE_OPT=leftalt APPLE_CMD=leftmeta
    APPLE_ROPT=rightalt APPLE_RCMD=rightmeta
    local var
    swap_codes() {   # $1 $2: swap these two codes in every APPLE_* variable
        for var in APPLE_FN APPLE_CTRL APPLE_OPT APPLE_CMD APPLE_ROPT APPLE_RCMD; do
            if [[ ${!var} == "$1" ]]; then printf -v "$var" '%s' "$2"
            elif [[ ${!var} == "$2" ]]; then printf -v "$var" '%s' "$1"; fi
        done
    }
    # The driver swaps in this order: fn and left Ctrl, then Option and
    # Command, then Control and Command.
    [[ $(hid_apple_param swap_fn_leftctrl) != 0 ]] && swap_codes fn leftcontrol
    # swap_opt_cmd: 1 swaps the keys of both sides, 2 only the left ones.
    case "$(hid_apple_param swap_opt_cmd)" in
        0) ;;
        2) swap_codes leftalt leftmeta ;;
        *) swap_codes leftalt leftmeta; swap_codes rightalt rightmeta ;;
    esac
    if [[ $(hid_apple_param swap_ctrl_cmd) != 0 ]]; then
        swap_codes leftcontrol leftmeta; swap_codes rightcontrol rightmeta
    fi
    unset -f swap_codes
}

#
# apply_measured_apple_keys - use the codes the key test measured
#
#   Reads:   MAC_*.
#   Sets:    APPLE_*.
#   Notes:   A key that gave no response keeps its expected code, unless
#            another key sends that code.
#
apply_measured_apple_keys() {
    local used=" $MAC_FN $MAC_CTRL $MAC_OPT $MAC_CMD $MAC_RCMD $MAC_ROPT " name var measured
    for name in FN CTRL OPT CMD RCMD ROPT; do
        var="APPLE_$name" measured="MAC_$name"
        if [[ -n ${!measured} ]]; then
            printf -v "$var" '%s' "${!measured}"
        elif [[ $used == *" ${!var} "* ]]; then
            printf -v "$var" '%s' ""
        fi
    done
}

#
# fn_chord_bindings - let shortcuts sent by Fn keys reach the system
#
#   Output:  keyd sections on stdout. Fn+F6 that sends Win+Shift+S (MS-s) is
#            passed on, although Win and Alt have Mac roles.
#   Reads:   FN_CHORDS, KEY_ALT, KEY_WIN.
#   Notes:   Typed by hand, the same keys do the same. Alt+Tab is skipped:
#            Cmd+Tab already sends it. Not renamed by relabel_keys.
#
fn_chord_bindings() {
    local chord mods key layer target m
    for chord in ${FN_CHORDS[@]+"${FN_CHORDS[@]}"}; do
        # A chord is MODS-key: MS-s is Win+Shift+S. Find the keyd layer that
        # those physical keys hold, and what to send there.
        mods="${chord%%-*}" key="${chord#*-}" layer="" target=""
        # Cmd+Tab already sends Alt+Tab, and keeps the switcher open.
        [[ $key == tab && ( $mods == A || $mods == AS ) ]] && continue
        # Ctrl is the Control layer, Alt is Command, Win is Option.
        [[ $mods == *C* ]] && layer="control"
        [[ $mods == *A* && -n $KEY_ALT ]] && layer+="${layer:+"+"}cmd"
        [[ $mods == *M* && -n $KEY_WIN ]] && layer+="${layer:+"+"}opt"
        [[ -n $layer ]] || continue
        # keyd writes the modifiers in this order, then the key: C-A-M-S-key.
        for m in C A M S; do
            [[ $mods == *"$m"* ]] && target+="$m-"
        done
        target+="$key"
        # Windows' screenshot shortcut; GNOME takes the screenshot with Print.
        [[ $chord == MS-s ]] && target=print
        [[ $mods == *S* ]] && layer+="+shift"
        printf '\n# Sent by an Fn key.\n[%s]\n%s = %s\n' "$layer" "$key" "$target"
    done
}

#
# input_sources - the input sources of the user
#
#   Output:  the gsettings string, e.g. [('xkb', 'us'), ('xkb', 'fr')]. Empty
#            when it cannot be read, e.g. as root.
#   Reads:   XKB_SOURCES, which replaces the real value in the tests.
#
input_sources() {
    if [[ -n ${XKB_SOURCES+set} ]]; then
        echo "$XKB_SOURCES"
    elif [[ $EUID -ne 0 ]] && have gsettings; then
        gsettings get org.gnome.desktop.input-sources sources 2>/dev/null || true
    fi
}

#
# xkb_sources - the XKB layouts among the input sources
#
#   Output:  layout or layout+variant, one per line (de, fr+bepo).
#
xkb_sources() {
    input_sources | grep -o "('xkb', '[^']*')" | sed "s/.*, '//; s/')$//" || true
}

#
# layout_needs_altgr - does a layout type characters with AltGr?
#
#   Returns: 0 if one of the input sources does (@, the euro sign, accents),
#            so that right Alt must stay as it is.
#
layout_needs_altgr() {
    local source
    while read -r source; do
        [[ $source == *intl* || $source == *altgr* ]] && return 0
        case "${source%%+*}" in
            at|be|br|ca|ch|cz|de|dk|ee|es|fi|fo|fr|gb|hr|hu|ie|is|it|latam|lt|lv|mk|no|pl|pt|ro|rs|se|si|sk|tr)
                return 0 ;;
        esac
    done <<<"$(xkb_sources)"
    return 1
}

#
# xkb_keymap - where a layout has its characters
#
#   Args:    $1  layout or layout+variant.
#   Output:  name=position for every letter and punctuation mark that is not
#            where a US keyboard has it; the position is empty if no key types
#            it without Shift.
#   Returns: 0, or 1 for a non-Latin layout or an unknown one.
#   Needs:   python3 and libxkbcommon. Works for any layout (AZERTY, Dvorak,
#            BEPO, German, ...).
#
xkb_keymap() {
    python3 -I - "$1" 2>/dev/null <<'PY'
import ctypes as c
import sys


class Names(c.Structure):
    _fields_ = [(n, c.c_char_p) for n in ("rules", "model", "layout", "variant", "options")]


x = c.CDLL("libxkbcommon.so.0")
x.xkb_context_new.restype = c.c_void_p
x.xkb_keymap_new_from_names.restype = c.c_void_p
x.xkb_keymap_new_from_names.argtypes = [c.c_void_p, c.c_void_p, c.c_int]
x.xkb_keymap_key_get_syms_by_level.argtypes = [
    c.c_void_p, c.c_uint32, c.c_uint32, c.c_uint32, c.POINTER(c.POINTER(c.c_uint32))]
x.xkb_keysym_get_name.argtypes = [c.c_uint32, c.c_char_p, c.c_size_t]

layout, _, variant = sys.argv[1].partition("+")
names = Names(b"evdev", b"pc105", layout.encode(), variant.encode(), b"")
keymap = x.xkb_keymap_new_from_names(x.xkb_context_new(0), c.byref(names), 0)
if not keymap:
    sys.exit(1)

# keyd key names and their evdev codes.
codes = {}
for first, row in ((2, "1 2 3 4 5 6 7 8 9 0 minus equal"),
                   (16, "q w e r t y u i o p leftbrace rightbrace"),
                   (30, "a s d f g h j k l semicolon apostrophe"),
                   (43, "backslash z x c v b n m comma dot slash"),
                   (86, "102nd")):
    for offset, key in enumerate(row.split()):
        codes[key] = first + offset

typed = {}   # keysym name -> the keys that type it unshifted
for key, code in codes.items():
    syms = c.POINTER(c.c_uint32)()
    if x.xkb_keymap_key_get_syms_by_level(keymap, code + 8, 0, 0, c.byref(syms)):
        buf = c.create_string_buffer(64)
        x.xkb_keysym_get_name(syms[0], buf, len(buf))
        typed.setdefault(buf.value.decode(), []).append(key)

letters = "abcdefghijklmnopqrstuvwxyz"
if sum(letter in typed for letter in letters) < 20:
    sys.exit(1)

# keyd name -> keysym name
wanted = {letter: letter for letter in letters}
wanted.update(minus="minus", equal="equal", leftbrace="bracketleft",
              rightbrace="bracketright", semicolon="semicolon", apostrophe="apostrophe",
              comma="comma", dot="period", slash="slash", backslash="backslash")
moved = []
for name, sym in wanted.items():
    keys = typed.get(sym, [])
    if name not in keys:
        moved.append(f"{name}={keys[0] if keys else ''}")
print(" ".join(moved))
PY
}

#
# load_keymap - read the layout once, before it is needed
#
#   Reads:   XKB_LAYOUT.
#   Sets:    KEYMAP, KEYMAP_LOADED.
#   Notes:   Call it before relabel_keys or key_position, outside of $(...),
#            or the result is lost with the subshell. US needs no map.
#
load_keymap() {
    [[ $KEYMAP_LOADED -eq 0 ]] || return 0
    KEYMAP_LOADED=1
    case "$XKB_LAYOUT" in ""|us) return 0 ;; esac
    if ! KEYMAP="$(xkb_keymap "$XKB_LAYOUT")"; then
        warn "Cannot read the keyboard layout \"$XKB_LAYOUT\"; Cmd shortcuts are placed as on a US keyboard."
        KEYMAP=""
    fi
}

#
# key_position - the key that types a character
#
#   Args:    $1  keyd name of the character.
#   Output:  the keyd name of the key; empty if no key types it.
#   Reads:   KEYMAP.
#
key_position() {
    local pair
    for pair in $KEYMAP; do
        if [[ ${pair%%=*} == "$1" ]]; then
            echo "${pair#*=}"
            return
        fi
    done
    echo "$1"
}

#
# latin_source - the input source that Cmd shortcuts follow
#
#   Output:  the first Latin source (de, fr+bepo, ...); empty if none.
#   Notes:   Shortcuts cannot follow a layout switch, so the first one
#            decides.
#
latin_source() {
    local source
    while read -r source; do
        [[ -n $source ]] || continue
        if [[ $source == us ]] || ! have python3 || xkb_keymap "$source" >/dev/null; then
            echo "$source"
            return
        fi
    done <<<"$(xkb_sources)"
}

#
# warn_mixed_layouts - warn if Latin sources place letters differently
#
#   Reads:   XKB_LAYOUT.
#   Notes:   The letters y and z are not used by any Cmd shortcut.
#
warn_mixed_layouts() {
    local source map letters first="-"
    have python3 || return 0
    while read -r source; do
        [[ -n $source ]] || continue
        map=""
        if [[ $source != us ]]; then
            map="$(xkb_keymap "$source")" || continue
        fi
        letters="$(tr ' ' '\n' <<<"$map" | grep '^[a-x]=' | tr '\n' ' ')" || true
        if [[ $first == "-" ]]; then
            first="$letters"
        elif [[ $letters != "$first" ]]; then
            warn "Your input sources place letters differently:"
            warn "Cmd shortcuts follow $XKB_LAYOUT. See --xkb-layout."
            return
        fi
    done <<<"$(xkb_sources)"
}

#
# relabel_keys - rename characters in bindings to the keys that type them
#
#   Args:    stdin: a keyd config.
#   Output:  the same config on stdout, so that Cmd+Q is on the Q key. A
#            binding for a character that no key types is left out.
#   Reads:   KEYMAP.
#   Notes:   keyd knows key positions, not characters.
#
relabel_keys() {
    [[ -n $KEYMAP ]] || { cat; return; }
    awk -v map="$KEYMAP" '
        BEGIN {
            # map is a list like "a=q m=semicolon": character=key that types
            # it.
            n = split(map, pairs, " ")
            for (i = 1; i <= n; i++) { split(pairs[i], kv, "="); pos[kv[1]] = kv[2] }
        }
        # Keep track of the section. Comments, the [ids] and [global] sections
        # and lines without = pass through as they are.
        /^\[/ { section = $0 }
        /^#/ || / *= */ == 0 || section == "[ids]" || section == "[global]" { print; next }
        {
            # A line is "key = value": rename the key, and the character at
            # the end of the value (C-S-q).
            key = $1; value = substr($0, length(key) + 4)
            if (key in pos) {
                if (pos[key] == "") next
                key = pos[key]
            }
            prefix = ""; name = value
            if (match(value, /^([CMASG]-)+/)) {
                prefix = substr(value, 1, RLENGTH)
                name = substr(value, RLENGTH + 1)
            }
            if (name in pos) {
                if (pos[name] == "") next
                value = prefix pos[name]
            }
            print key " = " value
        }'
}

#
# generate_config - the complete keyd config of one keyboard group
#
#   Args:    $1  layout: pc | apple | mac.  $2  the ids for [ids].
#   Output:  the config on stdout.
#   Notes:   generate_layout, relabeled for the user's layout, then the Fn
#            chords, which are fixed positions and stay as they are.
#
generate_config() {
    # $1 = pc | apple (Mac key order) | mac (measured Mac order); $2 = [ids] line
    local tmp
    load_keymap
    tmp="$(mktemp)"
    generate_layout "$@" >"$tmp"
    relabel_keys <"$tmp"
    rm -f "$tmp"
    # Fn keys send fixed positions: these are not renamed.
    if [[ ${1:-pc} == pc ]]; then
        fn_chord_bindings
    fi
}

#
# generate_layout - the layout itself, for a US keyboard
#
#   Args:    $1  pc (PC key order), apple (Mac key order) or mac (Mac key
#            order, measured by the key test).  $2  the ids for [ids].
#   Output:  the config on stdout.
#   Reads:   KEY_*, APPLE_*, MAC_*, KEEP_ALTGR, KEEP_RIGHT_CTRL,
#            TAP_TIMEOUT_MS.
#   Sets:    MIGRATED, MOVED (through compute_migrations).
#   Notes:   The fixed text is in here-documents. A composite layer comes
#            after the layers it is made of.
#
generate_layout() {
    local layout="${1:-pc}" ids="${2:-*}"
    ids="${ids//,/$'\n'}"   # one id per line
    MIGRATED=() MOVED=()
    if [[ $layout == pc ]]; then
        compute_migrations
    fi
    # Which physical keys play which role: a PC layout uses the KEY_* codes, a
    # keyboard with Mac key order uses APPLE_* (or the codes that the key test
    # measured).
    if [[ $layout == apple ]]; then
        apple_keys
        if [[ $APPLE_MEASURED -eq 1 && $APPLE_KEYBOARDS -eq 1 ]]; then
            apply_measured_apple_keys
        fi
    elif [[ $layout == mac ]]; then
        # Codes measured by the key test; a key with no response is left alone.
        APPLE_FN="$MAC_FN" APPLE_CTRL="$MAC_CTRL" APPLE_OPT="$MAC_OPT" APPLE_CMD="$MAC_CMD"
        APPLE_RCMD="$MAC_RCMD" APPLE_ROPT="$MAC_ROPT"
    fi
    # The head of the file: a header, the global settings and the ids of the
    # keyboards.
    cat <<EOF
# Generated by ${APP_NAME} (install.sh). Re-run the installer instead of editing.
$(if [[ $layout == apple || $layout == mac ]]; then
    echo "# layout: ${layout} (keys already in Mac order)"
    echo "# keys: fn=${APPLE_FN:-none} control=${APPLE_CTRL} option=${APPLE_OPT} command=${APPLE_CMD} right-command=${APPLE_RCMD} right-option=${APPLE_ROPT}"
else
    echo "# layout: ${layout}"
    echo "# keys: ctrl=${KEY_CTRL} win=${KEY_WIN:-none} alt=${KEY_ALT:-none} ralt=${KEY_RALT:-none} rctrl=${KEY_RCTRL:-none}"
fi)
#
# Emergency exit: press Backspace + Escape + Enter together to stop keyd.

[global]
# A tap of left Ctrl only counts if it is shorter than this (ms), so holding
# Ctrl (e.g. Ctrl+mouse wheel) never switches the input source.
overload_tap_timeout = ${TAP_TIMEOUT_MS}

[ids]
${ids}

[main]
EOF
    # [main]: the modifier keys. On a PC the physical Ctrl, Win and Alt get
    # their Mac roles; on a keyboard with Mac key order they have them
    # already.
    if [[ $layout == apple || $layout == mac ]]; then
        if [[ -n $APPLE_FN ]]; then
            echo "# fn/Globe: tap = next input source (Super+Space), hold = Fn layer. The"
            echo "# keyboard's own fn functions (brightness, volume, ...) keep working."
            echo "${APPLE_FN} = overload(macfn, M-space)"
        fi
        echo "# control, option, command keep their Mac roles."
        [[ -n $APPLE_CTRL ]] && echo "${APPLE_CTRL} = layer(control)"
        [[ -n $APPLE_OPT ]] && echo "${APPLE_OPT} = layer(opt)"
        [[ -n $APPLE_CMD ]] && echo "${APPLE_CMD} = layer(cmd)"
        [[ -n $APPLE_RCMD ]] && echo "${APPLE_RCMD} = layer(cmd)"
        if [[ $KEEP_ALTGR -eq 0 && -n $APPLE_ROPT ]]; then
            echo "${APPLE_ROPT} = layer(opt)"
        fi
    else
        cat <<EOF
# Ctrl -> tap = next input source (Super+Space), hold = Control.
${KEY_CTRL} = overload(control, M-space)
EOF
    fi
    if [[ $layout != apple && $layout != mac ]]; then
        if [[ $(old_xkb_options) == *"'ctrl:swapcaps'"* ]]; then
            # Was the XKB option "Swap Ctrl and Caps Lock": Caps Lock stays Control.
            echo "capslock = layer(control)"
        fi
        if [[ -n $KEY_WIN ]]; then
            echo "# Win -> Mac Option."
            echo "${KEY_WIN} = layer(opt)"
        fi
        if [[ -n $KEY_ALT ]]; then
            echo "# Alt -> Mac Command."
            echo "${KEY_ALT} = layer(cmd)"
        fi
        if [[ $KEEP_ALTGR -eq 0 && -n $KEY_RALT ]]; then
            echo "# Right Alt -> Mac right Command."
            echo "${KEY_RALT} = layer(cmd)"
        fi
        if [[ $KEEP_RIGHT_CTRL -eq 0 && -n $KEY_RCTRL ]]; then
            echo "# Right Ctrl -> Mac right Option."
            echo "${KEY_RCTRL} = layer(opt)"
        fi
    fi

    cat <<'EOF'

# Command: everything not listed here is sent as Ctrl+key
# (Cmd+S = Ctrl+S, Cmd+Shift+T = Ctrl+Shift+T, ...).
# Modifiers held together with Command are kept, so Cmd+Shift+Left
# selects to the start of the line.
[cmd:C]
# Copy / paste as Ctrl+Insert / Shift+Insert: applications take them like
# Ctrl+C / Ctrl+V, and terminals do not treat them as an interrupt, so
# Cmd+C copies there while Control+C stops the program, as on a Mac.
c = C-insert
v = S-insert
# App switcher: hold Cmd, press Tab repeatedly (Shift+Tab goes back).
tab = swapm(app_switch_state, A-tab)
# Switch between windows of the same application.
` = swapm(app_switch_state, A-grave)
# Text navigation.
left = home
right = end
up = C-home
down = C-end
# Delete to line start / end.
backspace = macro(S-home backspace)
delete = macro(S-end delete)
# Spotlight -> GNOME overview / search.
space = macro(leftmeta)
# Quit / hide / minimize.
q = A-f4
h = M-h
m = M-h

# Active while Cmd is held after Cmd+Tab: behaves as Alt so the
# GNOME switcher stays open until Cmd is released.
[app_switch_state:A]

# Option: everything not listed is sent as Alt+key.
[opt:A]
left = C-left
right = C-right
backspace = C-backspace
delete = C-delete
# Letters stay Alt+letter, so application shortcuts like Alt+V keep working.
# The PC's Win+letter shortcuts are on Win+Alt+letter ([cmd+opt] below).
EOF

    if [[ $layout == apple || ( $layout == mac && -n $MAC_FN ) ]]; then
        cat <<'EOF'

# Fn layer (hold fn on a keyboard with Mac key order).
[macfn]
left = home
right = end
up = pageup
down = pagedown
backspace = delete
EOF
    fi

    cat <<'EOF'

# Screenshots: Cmd+Shift+3 = full screen, Cmd+Shift+4 / 5 = screenshot UI.
[cmd+shift]
3 = S-print
4 = print
5 = print
# Cmd+Shift+C / V stay Ctrl+Shift+C / V (inspect element, paste as plain text).
c = C-S-c
v = C-S-v

# Cmd+Option+Left/Right = previous/next tab. Cmd+Option+Esc ("Force Quit")
# closes the window; GNOME offers to force quit an application that hangs.
[cmd+opt]
left = C-pageup
right = C-pagedown
esc = A-f4
# Win+Alt+key (Option+Command) = the PC's Super+key shortcuts;
# Win+Alt+I = developer tools, as Cmd+Option+I on a Mac.
i = C-S-i
a = M-a
b = M-b
c = M-c
d = M-d
e = M-e
f = M-f
g = M-g
h = M-h
j = M-j
k = M-k
l = M-l
m = M-m
n = M-n
o = M-o
p = M-p
q = M-q
r = M-r
s = M-s
t = M-t
u = M-u
v = M-v
w = M-w
x = M-x
y = M-y
z = M-z
0 = M-0
1 = M-1
2 = M-2
3 = M-3
4 = M-4
5 = M-5
6 = M-6
7 = M-7
8 = M-8
9 = M-9

# Win+Alt+Shift+S = screenshot of an area (Win+Shift+S on Windows).
[cmd+opt+shift]
s = print

# Cmd+Ctrl+Q = lock screen, Cmd+Ctrl+F = full screen.
[control+cmd]
q = M-l
f = f11

# Control+Left/Right = previous / next desktop (Spaces), Control+Up = all
# windows (Mission Control). Word jumps are on Option, as on a Mac.
[control]
left = M-pageup
right = M-pagedown
up = macro(leftmeta)
EOF

    if [[ $layout == apple || ( $layout == mac && -n $MAC_FN ) ]]; then
        cat <<'EOF'

# Fn+Ctrl+Arrows = tile windows (macOS 15 style) via GNOME Super+Arrows.
[control+macfn]
left = M-left
right = M-right
up = M-up
down = M-down
EOF
    fi

    # Left Option + left Command tapped together, with no other key = a tap of
    # the PC's Win key (Super: GNOME overview). Held with a key they still
    # make the [cmd+opt] layer (Win+Alt+R = Super+R).
    local opt_key cmd_key
    if [[ $layout == apple || $layout == mac ]]; then
        opt_key="$APPLE_OPT" cmd_key="$APPLE_CMD"
    else
        opt_key="$KEY_WIN" cmd_key="$KEY_ALT"
    fi
    if [[ -n $opt_key && -n $cmd_key ]]; then
        printf '\n[opt]\n%s = overload(cmd, macro(leftmeta))\n' "$cmd_key"
        printf '\n[cmd]\n%s = overload(opt, macro(leftmeta))\n' "$opt_key"
    fi

    # Your own shortcuts on the physical keys you used before (sections may
    # repeat in keyd; the bindings are added to the layer).
    local layer
    for layer in $(migrated_layers); do
        echo
        echo "[$layer]"
        migrated_for "$layer"
    done
}

#
# config_plan - which config files to write
#
#   Output:  lines of "<path> <layout> <ids>": the PC config for every
#            keyboard, one for Apple keyboards and Mac mode keyboards, and one
#            for a keyboard tested in Mac mode.
#   Reads:   APPLE_KEYBOARDS, MAC_KEYBOARDS, MAC_DEVICE.
#
config_plan() {
    echo "$KEYD_CONFIG pc *"
    if [[ $APPLE_KEYBOARDS -eq 1 || -n $MAC_KEYBOARDS ]]; then
        # Apple keyboards (all models, by vendor id) and keyboards in Mac mode.
        local apple_ids=() v
        if [[ $APPLE_KEYBOARDS -eq 1 ]]; then
            for v in $APPLE_VENDORS; do apple_ids+=("k:$v"); done
        fi
        [[ -n $MAC_KEYBOARDS ]] && apple_ids+=("k:${MAC_KEYBOARDS//,/,k:}")
        local IFS=','
        echo "$KEYD_APPLE_CONFIG apple ${apple_ids[*]}"
    fi
    if [[ -n $MAC_DEVICE ]]; then
        echo "$KEYD_MAC_CONFIG mac k:${MAC_DEVICE//,/,k:}"
    fi
}

#
# warn_other_keyd_configs - warn about configs that are not ours
#
#   Returns: 0. Exits through die if the user does not want to go on.
#   Notes:   keyd uses only one config for a keyboard.
#
warn_other_keyd_configs() {
    local f others=()
    shopt -s nullglob
    for f in "$KEYD_CONFIG_DIR"/*.conf; do
        [[ $f == "$KEYD_CONFIG" || $f == "$KEYD_APPLE_CONFIG" \
            || $f == "$KEYD_MAC_CONFIG" ]] && continue
        others+=("$f")
    done
    shopt -u nullglob
    if [[ ${#others[@]} -gt 0 ]]; then
        warn "Other keyd configs exist: ${others[*]}"
        warn "If they match the same keyboards, only one of them will be used."
        confirm "Continue anyway?" n || die "Aborted. Move those files away and re-run."
    fi
}

#
# install_keyd_config - step 3 of 4: write the keyd config and start keyd
#
#   Returns: 0. Exits through die if keyd rejects the config or does not
#            start.
#   Needs:   root (through sudo), python3 for the layout map.
#   Notes:   Each config is checked with keyd check before it is installed.
#            Configs of earlier runs that are no longer needed are removed.
#
install_keyd_config() {
    # load_keymap reads the keyboard layout with python3.
    have python3 || install_packages python3
    title "Step 3/4: keyd config"
    local path layout ids tmp plan written=()
    plan="$(config_plan)"
    report_migrations
    warn_other_keyd_configs
    $SUDO mkdir -p "$KEYD_CONFIG_DIR"
    # One file for each line of the plan. A config is installed only after
    # keyd check has accepted it.
    while read -r path layout ids; do
        tmp="$(mktemp --suffix=.conf)"
        generate_config "$layout" "$ids" >"$tmp"
        if ! "$KEYD_BIN" check "$tmp" >/dev/null 2>&1; then
            "$KEYD_BIN" check "$tmp" || true
            rm -f "$tmp"
            die "The generated keyd config did not pass 'keyd check'. Please report this bug."
        fi
        $SUDO install -m 0644 "$tmp" "$path"
        rm -f "$tmp"
        written+=("$path")
        info "Wrote $path  ($layout layout, keyboards: $ids)"
    done <<<"$plan"

    # Drop per-keyboard configs from an earlier run if they are no longer needed.
    local old
    for old in "$KEYD_APPLE_CONFIG" "$KEYD_MAC_CONFIG" $(old_configs); do
        if [[ " ${written[*]} " != *" $old "* && -f $old ]]; then
            $SUDO rm -f "$old"
            info "Removed $old"
        fi
    done

    # Start keyd at boot, and make a running keyd read the new config.
    $SUDO systemctl enable keyd >/dev/null 2>&1 || true
    if keyd_service_active; then
        $SUDO "$KEYD_BIN" reload >/dev/null 2>&1 || $SUDO systemctl restart keyd
    else
        $SUDO systemctl restart keyd
    fi
    # Give the service a moment to fail, if it is going to.
    sleep 1
    keyd_service_active || die "keyd failed to start. See: journalctl -u keyd"
    info "keyd is running."
}

# ---------------------------------------------------------------------------
# GNOME settings
# ---------------------------------------------------------------------------

#
# gs_exists - test whether a GNOME setting can be changed
#
#   Args:    $1  schema.  $2  key.
#   Returns: 0 if it exists and is writable.
#
gs_exists() {
    gsettings writable "$1" "$2" >/dev/null 2>&1
}

#
# gs_backup - save the original value of a setting, once
#
#   Args:    $1  schema.  $2  key.
#   Sets:    a line in GNOME_BACKUP; restore_gnome puts it back.
#
gs_backup() {
    local schema="$1" key="$2" value
    mkdir -p "$USER_STATE_DIR"
    touch "$GNOME_BACKUP"
    if ! awk -F'\t' -v s="$schema" -v k="$key" '$1 == s && $2 == k { found = 1 } END { exit !found }' "$GNOME_BACKUP"; then
        value="$(gsettings get "$schema" "$key")"
        printf '%s\t%s\t%s\n' "$schema" "$key" "$value" >>"$GNOME_BACKUP"
    fi
}

#
# gs_set - change a setting, after saving its value
#
#   Args:    $1  schema.  $2  key.  $3  new value (GVariant text).
#   Returns: 0, also when the setting does not exist.
#
gs_set() {
    local schema="$1" key="$2" value="$3"
    gs_exists "$schema" "$key" || return 0
    gs_backup "$schema" "$key"
    gsettings set "$schema" "$key" "$value"
}

#
# gs_list_items - the items of a GVariant list of strings
#
#   Args:    $1  value as gsettings prints it.
#   Output:  the items without quotes, one per line.
#
gs_list_items() {
    local raw="$1"
    raw="${raw#@as }"
    raw="${raw#[}"
    raw="${raw%]}"
    [[ -z ${raw// /} ]] && return 0
    printf '%s\n' "$raw" | sed -e "s/', '/\n/g" -e "s/^ *'//" -e "s/' *$//"
}

#
# gs_make_list - build a GVariant list of strings
#
#   Args:    stdin: the items, one per line.
#   Output:  the list; @as [] for no items.
#
gs_make_list() {
    local out="" item
    while IFS= read -r item; do
        [[ -z $item ]] && continue
        out+="${out:+, }'${item}'"
    done
    if [[ -z $out ]]; then
        echo "@as []"
    else
        echo "[${out}]"
    fi
}

#
# gs_add - add an item to a list setting, if it is not there
#
#   Args:    $1  schema.  $2  key.  $3  item, e.g. <Super>space.
#   Returns: 0.
#
gs_add() {
    local schema="$1" key="$2" item="$3" current
    gs_exists "$schema" "$key" || return 0
    current="$(gsettings get "$schema" "$key")"
    if grep -qxF -- "$item" <<<"$(gs_list_items "$current")"; then
        return 0
    fi
    gs_backup "$schema" "$key"
    gsettings set "$schema" "$key" "$( { gs_list_items "$current"; echo "$item"; } | gs_make_list)"
}

#
# gs_remove_matching - remove the items of a list setting that match
#
#   Args:    $1  schema.  $2  key.  $3  extended regular expression.
#   Returns: 0.
#
gs_remove_matching() {
    local schema="$1" key="$2" regex="$3" current
    gs_exists "$schema" "$key" || return 0
    current="$(gsettings get "$schema" "$key")"
    if ! grep -qE -- "$regex" <<<"$(gs_list_items "$current")"; then
        return 0
    fi
    gs_backup "$schema" "$key"
    gsettings set "$schema" "$key" "$(gs_list_items "$current" | grep -vE -- "$regex" | gs_make_list)"
}

# Copy / paste of the GNOME terminals: Cmd+C / Cmd+V send Ctrl+Insert /
# Shift+Insert, so the terminals get those shortcuts.
readonly TERMINAL_KEYS=(
    "org.gnome.Ptyxis.Shortcuts copy-clipboard"
    "org.gnome.Ptyxis.Shortcuts paste-clipboard"
    "org.gnome.Terminal.Legacy.Keybindings:/org/gnome/terminal/legacy/keybindings/ copy"
    "org.gnome.Terminal.Legacy.Keybindings:/org/gnome/terminal/legacy/keybindings/ paste"
)

#
# set_terminal_copy_paste - give GNOME terminals Ctrl+Insert / Shift+Insert
#
#   Reads:   TERMINAL_KEYS.
#   Notes:   Cmd+C and Cmd+V send these keys. The old values are backed up
#            first.
#
set_terminal_copy_paste() {
    local entry schema key value wanted
    for entry in "${TERMINAL_KEYS[@]}"; do
        read -r schema key <<<"$entry"
        gs_exists "$schema" "$key" || continue
        case "$key" in
            copy*) wanted="'<Control>Insert'" ;;
            *)     wanted="'<Shift>Insert'" ;;
        esac
        value="$(gsettings get "$schema" "$key")"
        [[ $value == "$wanted" ]] && continue
        gs_set "$schema" "$key" "$wanted"
        info "Terminal ${key}: ${value} -> ${wanted} (Cmd+C / Cmd+V)."
    done
}

#
# configure_gnome - step 4 of 4: adjust GNOME shortcuts
#
#   Returns: 0. Does nothing with --skip-gnome or outside GNOME.
#   Reads:   SKIP_GNOME.
#   Notes:   Every change goes through gs_add, gs_remove_matching or gs_set,
#            which keep the original for restore_gnome.
#
configure_gnome() {
    title "Step 4/4: GNOME settings"
    if [[ $SKIP_GNOME -eq 1 ]]; then
        info "Skipped (--skip-gnome)."
        return
    fi
    if ! have gsettings; then
        install_packages gsettings || true
    fi
    if ! have gsettings || ! gs_exists org.gnome.desktop.wm.keybindings switch-input-source; then
        warn "GNOME settings are not available; skipping. On other desktops, bind"
        warn "'switch input source' to Super+Space and 'switch applications' to Alt+Tab yourself."
        return
    fi
    if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} && -z ${XDG_RUNTIME_DIR:-} ]]; then
        warn "No desktop session found; run the installer from a terminal inside GNOME."
        return
    fi

    local wm=org.gnome.desktop.wm.keybindings
    local shell=org.gnome.shell.keybindings
    local media=org.gnome.settings-daemon.plugins.media-keys
    local input=org.gnome.desktop.input-sources

    # XKB modifier swaps would be applied on top of keyd and break the layout.
    gs_remove_matching "$input" xkb-options "$XKB_CONFLICT_RE"

    # Tap on left Ctrl sends Super+Space.
    gs_add "$wm" switch-input-source '<Super>space'
    gs_add "$wm" switch-input-source-backward '<Shift><Super>space'

    # Cmd+Tab sends Alt+Tab; Ctrl+Tab must stay free for browser tabs (as on a Mac).
    gs_remove_matching "$wm" switch-applications '^(<Shift>)?<(Control|Primary)>Tab$'
    gs_remove_matching "$wm" switch-applications-backward '^(<Shift>)?<(Control|Primary)>(<Shift>)?Tab$'
    gs_remove_matching "$wm" switch-windows '^<Alt>Tab$'
    gs_remove_matching "$wm" switch-windows-backward '^<Shift><Alt>Tab$'
    gs_add "$wm" switch-applications '<Alt>Tab'
    gs_add "$wm" switch-applications-backward '<Shift><Alt>Tab'
    gs_add "$wm" switch-group '<Alt>Above_Tab'
    gs_add "$wm" switch-group-backward '<Shift><Alt>Above_Tab'

    # Targets of other Command shortcuts.
    gs_add "$wm" close '<Alt>F4'
    gs_add "$wm" minimize '<Super>h'
    gs_add "$media" screensaver '<Super>l'
    gs_add "$shell" toggle-application-view '<Super>a'
    gs_add "$shell" toggle-message-tray '<Super>v'
    gs_add "$wm" switch-to-workspace-left '<Super>Page_Up'
    gs_add "$wm" switch-to-workspace-right '<Super>Page_Down'
    gs_add "$shell" show-screenshot-ui 'Print'
    gs_add "$shell" screenshot '<Shift>Print'
    set_terminal_copy_paste

    # Cmd+Space taps Super, which must open the overview.
    if gs_exists org.gnome.mutter overlay-key && [[ "$(gsettings get org.gnome.mutter overlay-key)" == "''" ]]; then
        gs_set org.gnome.mutter overlay-key "'Super_L'"
    fi

    local sources
    sources="$(gsettings get "$input" sources)"
    if [[ "$(grep -o "('" <<<"$sources" | wc -l)" -lt 2 ]]; then
        warn "Only one input source is configured. Add a second one in"
        warn "Settings > Keyboard > Input Sources to use the Ctrl tap switch."
    fi

    info "GNOME settings updated (originals saved to $GNOME_BACKUP)."
}

#
# restore_gnome - put the saved GNOME settings back (uninstall)
#
#   Reads:   GNOME_BACKUP.
#   Notes:   restore_gnome_state does the full restore from backup.txt.
#
restore_gnome() {
    if [[ ! -f $GNOME_BACKUP ]]; then
        info "No saved GNOME settings to restore."
        return
    fi
    if ! have gsettings; then
        warn "gsettings not found; cannot restore $GNOME_BACKUP"
        return
    fi
    local schema key value
    while IFS=$'\t' read -r schema key value; do
        [[ -z $schema ]] && continue
        gs_exists "$schema" "$key" || continue
        gsettings set "$schema" "$key" "$value" || warn "Could not restore $schema $key"
    done <"$GNOME_BACKUP"
    rm -f "$GNOME_BACKUP"
    rmdir "$USER_STATE_DIR" 2>/dev/null || true
    info "GNOME settings restored."
}

# ---------------------------------------------------------------------------
# Your own shortcuts: keep the physical keys that triggered them
# ---------------------------------------------------------------------------
#
# Shortcuts the user set up (not GNOME defaults) were pressed with physical
# keys that may now send other modifiers: an XKB swap such as
# ctrl:swap_lalt_lctl is removed, and Alt / Win get Mac roles. For keys the
# Mac layout does not use itself (F1-F24, Print, ...), keyd sends the old
# combination again, so e.g. physical Ctrl+F6 still means the old Alt+F6.

# dconf folders with keyboard shortcuts (saved completely in backup.txt).
readonly DCONF_DIRS=(
    /org/gnome/desktop/wm/keybindings/
    /org/gnome/shell/keybindings/
    /org/gnome/settings-daemon/plugins/media-keys/
    /org/gnome/mutter/keybindings/
    /org/gnome/mutter/wayland/keybindings/
)

#
# dconf_dir_schema - the schema name of a dconf folder
#
#   Args:    $1  folder, e.g. /org/gnome/shell/keybindings/.
#   Output:  org.gnome.shell.keybindings.
#
dconf_dir_schema() {
    local s="${1#/}"; s="${s%/}"
    echo "${s//\//.}"
}

#
# accels_of - the accelerators in a GVariant value
#
#   Args:    $1  value as gsettings prints it.
#   Output:  one accelerator per line, e.g. <Control><Alt>t.
#
accels_of() {
    grep -oE "'(<[A-Za-z0-9_]+>)*[A-Za-z0-9_]+'" <<<"$1" | tr -d "'" || true
}

#
# user_binding_lines - list the shortcuts the user added
#
#   Args:    $1  backup file whose gnome lines hold older values, which win
#            over the current ones; or an empty string.
#   Output:  binding<TAB>where<TAB>accelerator for every accelerator that
#            differs from the GNOME defaults.
#   Needs:   dconf and gsettings.
#
user_binding_lines() {
    local overrides="$1" dir schema dump section key value def acc where
    have dconf && have gsettings || return 0
    for dir in "${DCONF_DIRS[@]}"; do
        schema="$(dconf_dir_schema "$dir")"
        # A dump has sections: [/] holds the plain keys, the others custom
        # shortcuts.
        dump="$(dconf dump "$dir" 2>/dev/null)" || continue
        while IFS=$'\t' read -r section key value; do
            [[ -n $key ]] || continue
            if [[ $section == / ]]; then
                where="$schema $key"
                if [[ -n $overrides && -f $overrides ]]; then
                    local old
                    old="$(awk -F'\t' -v s="$schema" -v k="$key" \
                        '$1 == "gnome" && $2 == s && $3 == k { print $4 }' "$overrides")"
                    [[ -n $old ]] && value="$old"
                fi
                # The memory backend answers with the default value: only
                # accelerators that differ from it were added by the user.
                def="$(GSETTINGS_BACKEND=memory gsettings get "$schema" "$key" 2>/dev/null)" || def=""
            else
                [[ $key == binding ]] || continue   # custom shortcuts
                where="$schema $section"
                def=""
            fi
            while IFS= read -r acc; do
                [[ -n $acc ]] || continue
                grep -qxF -- "$acc" <<<"$(accels_of "$def")" && continue
                printf 'binding\t%s\t%s\n' "$where" "$acc"
            done <<<"$(accels_of "$value")"
        done < <(awk '/^\[/ { s = substr($0, 2, length($0) - 2); next }
                      /=/ { i = index($0, "="); printf "%s\t%s\t%s\n", s, substr($0, 1, i - 1), substr($0, i + 1) }' \
                      <<<"$dump")
    done
}

# XKB options that remap the modifier codes keyd sends (left Ctrl / Alt / Win):
# applied after keyd, they would scramble the layout, so they are removed.
# Others (ctrl:nocaps, caps:escape, compose:..., grp:...) stay.
readonly XKB_CONFLICT_RE='^(ctrl:(swap_lalt_lctl|swap_lalt_lctl_lwin|swap_lwin_lctl|swapcaps|swapcaps_hyper|lctrl_meta)|altwin:.*)$'

#
# keyd_key_name - map a GNOME key name to a keyd key name
#
#   Args:    $1  GNOME key name: A, F6, Page_Up, period, ...
#   Output:  the keyd name.
#   Returns: 0, or 1 if keyd has no name for the key.
#
keyd_key_name() {
    local k="$1"
    case "$k" in
        [A-Za-z]) echo "${k,,}" ;;
        [0-9]) echo "$k" ;;
        F[0-9]|F1[0-9]|F2[0-4]) echo "f${k#F}" ;;
        Print) echo print ;;
        Pause) echo pause ;;
        Scroll_Lock) echo scrolllock ;;
        Insert) echo insert ;;
        Delete) echo delete ;;
        Home) echo home ;;
        End) echo end ;;
        Page_Up|Prior) echo pageup ;;
        Page_Down|Next) echo pagedown ;;
        Left|Right|Up|Down) echo "${k,,}" ;;
        Tab) echo tab ;;
        space) echo space ;;
        Return) echo enter ;;
        Escape) echo esc ;;
        BackSpace) echo backspace ;;
        grave|Above_Tab) echo grave ;;
        minus) echo minus ;;
        equal) echo equal ;;
        bracketleft) echo leftbrace ;;
        bracketright) echo rightbrace ;;
        semicolon) echo semicolon ;;
        apostrophe) echo apostrophe ;;
        comma) echo comma ;;
        period) echo dot ;;
        slash) echo slash ;;
        backslash) echo backslash ;;
        *) return 1 ;;
    esac
}

#
# mac_layer_keys - keys the Mac layout binds itself in a layer
#
#   Args:    $1  layer, e.g. cmd or cmd+opt.
#   Output:  the keyd key names, separated by spaces.
#   Notes:   A shortcut of the user on one of them cannot be kept: the Mac
#            shortcut wins. A new Mac binding must be added here.
#
mac_layer_keys() {
    case "$1" in
        cmd) echo "c v tab grave left right up down backspace delete space q h m" ;;
        opt) echo "left right backspace delete" ;;
        cmd+opt+shift) echo "s" ;;
        control) echo "left right up" ;;
        cmd+shift) echo "3 4 5 c v" ;;
        cmd+opt) echo "left right esc i a b c d e f g h j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9" ;;
        control+cmd) echo "q f" ;;
    esac
}

#
# mac_provides - actions the Mac layout does itself
#
#   Args:    $1  "schema key" of a GNOME setting.
#   Returns: 0 for Cmd+Tab, the window group and the input source switch:
#            their old keys are not lost.
#
mac_provides() {
    case "$1" in
        "org.gnome.desktop.wm.keybindings switch-applications"*) return 0 ;;
        "org.gnome.desktop.wm.keybindings switch-group"*) return 0 ;;
        "org.gnome.desktop.wm.keybindings switch-input-source"*) return 0 ;;
    esac
    return 1
}

#
# old_xkb_options - XKB options from before the first installation
#
#   Output:  the value saved in backup.txt; empty without a backup.
#   Reads:   BACKUP_FILE.
#
old_xkb_options() {
    [[ -f $BACKUP_FILE ]] || return 0
    awk -F'\t' '$1 == "gnome" && $3 == "xkb-options" { print $4 }' "$BACKUP_FILE"
}

#
# compute_migrations - find out which user shortcuts keep their keys
#
#   Sets:    MIGRATED: layer<TAB>key<TAB>target<TAB>accelerator<TAB>where.
#            MOVED: accelerator<TAB>where, for shortcuts that cannot be kept.
#   Reads:   BACKUP_FILE, KEY_ALT, KEY_WIN.
#   Notes:   Works out which physical key sent which modifier before (from the
#            old XKB options) and after, and writes a keyd binding for every
#            shortcut whose keys changed.
#
compute_migrations() {
    MIGRATED=() MOVED=()
    [[ -f $BACKUP_FILE ]] || return 0
    grep -q $'^binding\t' "$BACKUP_FILE" || return 0
    load_keymap

    # Modifier each physical key sent before ("" = none), from the old XKB options.
    local xkb old_ctrl=C old_alt=A old_win=M old_caps=""
    xkb="$(old_xkb_options)"
    case "$xkb" in *"'ctrl:nocaps'"*) old_caps=C ;; esac
    case "$xkb" in *"'ctrl:swapcaps'"*) old_caps=C old_ctrl="" ;; esac
    case "$xkb" in *"'ctrl:lctrl_meta'"*) old_ctrl=M ;; esac
    case "$xkb" in
        *"'ctrl:swap_lalt_lctl_lwin'"*) old_alt=C old_ctrl=M old_win=A ;;
        *"'ctrl:swap_lalt_lctl'"*) old_ctrl=A old_alt=C ;;
    esac
    case "$xkb" in *"'ctrl:swap_lwin_lctl'"*) old_win=C old_ctrl=M ;; esac
    case "$xkb" in
        *"'altwin:swap_lalt_lwin'"*|*"'altwin:swap_alt_win'"*) old_alt=M old_win=A ;;
        *"'altwin:ctrl_win'"*) old_win=C ;;
        *"'altwin:ctrl_alt_win'"*) old_alt=C old_win=A ;;
    esac

    # Modifier each physical key sends now, and the keyd layer it holds.
    local new_ctrl=C new_alt=C new_win=A new_caps=""
    [[ -n $KEY_ALT ]] || new_alt=A
    [[ -n $KEY_WIN ]] || new_win=M
    [[ $old_caps == C ]] && new_caps=C   # nocaps stays in XKB; swapcaps moves to keyd

    # One saved binding per line. For each, ask: which physical keys did the
    # user press, and what do those keys send now? If that differs, bind the
    # old combination in the layer of those keys.
    local kind where acc mods key m i nonshift shift phys p newmods layer keyd_key target
    local mig_seen="" sorted_old sorted_new position taken k
    while IFS=$'\t' read -r kind where acc; do
        [[ $kind == binding ]] || continue
        # <Control><Alt>t: the modifiers are Control and Alt, the key is t.
        mods="$(grep -oE '<[A-Za-z]+>' <<<"$acc" | tr -d '<>' | tr '\n' ' ')" || true
        key="${acc##*>}"
        nonshift="" shift=""
        for m in $mods; do
            case "$m" in
                Control|Primary|Ctrl) m=C ;;
                Alt) m=A ;;
                Super) m=M ;;
                Shift) shift=S; continue ;;
                *) nonshift="?"; break ;;
            esac
            [[ $nonshift == *"$m"* ]] || nonshift+="$m"
        done
        # Skip a shortcut with no modifier, or with one that is not known
        # (Hyper, Meta, ...).
        [[ -n $nonshift && $nonshift != *"?"* ]] || continue

        # The physical keys that produced these modifiers before.
        phys=""
        for ((i = 0; i < ${#nonshift}; i++)); do
            m="${nonshift:i:1}"
            if [[ $old_ctrl == "$m" ]]; then p=ctrl
            elif [[ $old_alt == "$m" ]]; then p=alt
            elif [[ $old_win == "$m" ]]; then p=win
            elif [[ $old_caps == "$m" ]]; then p=caps
            else p=""; fi
            [[ -n $p && " $phys " != *" $p "* ]] && phys+="$p "
        done
        [[ -n $phys ]] || continue   # not reachable with the left-side keys anyway

        # What those keys send now.
        newmods=""
        for p in $phys; do
            case "$p" in ctrl) m="$new_ctrl" ;; alt) m="$new_alt" ;; win) m="$new_win" ;; caps) m="$new_caps" ;; esac
            [[ -n $m && $newmods != *"$m"* ]] && newmods+="$m"
        done
        # keyd layer of those keys: e.g. "control+cmd", plus "+shift" for Shift.
        layer=""
        for p in ctrl alt win caps; do
            [[ " $phys " == *" $p "* ]] || continue
            case "$p" in
                ctrl|caps) m="control" ;;
                alt) [[ -n $KEY_ALT ]] && m=cmd || m="" ;;
                win) [[ -n $KEY_WIN ]] && m=opt || m="" ;;
            esac
            [[ -n $m ]] || { layer="?"; break; }
            [[ "+$layer+" == *"+$m+"* ]] || layer+="${layer:+"+"}$m"
        done
        [[ -n $shift && $layer != "?" ]] && layer+="+shift"

        keyd_key="$(keyd_key_name "$key")" || keyd_key=""
        position="" taken=" "
        if [[ -n $keyd_key ]]; then
            position="$(key_position "$keyd_key")"
            [[ -n $position ]] || keyd_key=""
        fi
        if [[ -n $keyd_key && $layer != "?" ]]; then
            # The keys the Mac layout uses in this layer.
            for k in $(mac_layer_keys "$layer") $(mac_layer_keys "${layer%+shift}"); do
                taken+="$(key_position "$k") "
            done
        fi
        # Compare the modifiers as sets: CA and AC are the same.
        sorted_old="$(grep -o . <<<"$nonshift" | sort | tr -d '\n')"
        sorted_new="$(grep -o . <<<"$newmods" | sort | tr -d '\n')"
        if [[ $sorted_new == "$sorted_old" ]]; then
            # Same modifiers, but the Mac layout may use these keys itself
            # (e.g. Cmd+Space opens the overview): say so.
            if [[ -n $keyd_key && $layer != "?" ]] && ! mac_provides "$where" \
                && [[ $taken == *" $position "* ]]; then
                MOVED+=("$acc"$'\t'"$where")
            fi
            continue
        fi

        # A Mac shortcut on the same keys wins (with Shift too: Cmd+Shift+Left
        # selects to the line start through the plain Cmd+Left binding).
        if [[ $layer != "?" && -n $keyd_key ]] \
            && [[ $taken != *" $position "* ]]; then
            target=""
            [[ $nonshift == *C* ]] && target+="C-"
            [[ $nonshift == *A* ]] && target+="A-"
            [[ $nonshift == *M* ]] && target+="M-"
            [[ -n $shift ]] && target+="S-"
            target+="$keyd_key"
            if grep -q "^$layer $keyd_key " <<<"$mig_seen"; then
                grep -qx "$layer $keyd_key $target" <<<"$mig_seen" || MOVED+=("$acc"$'\t'"$where")
                continue
            fi
            mig_seen+="$layer $keyd_key $target"$'\n'
            MIGRATED+=("$layer"$'\t'"$keyd_key"$'\t'"$target"$'\t'"$acc"$'\t'"$where")
        else
            MOVED+=("$acc"$'\t'"$where")
        fi
    done <"$BACKUP_FILE"
}

#
# migrated_for - the keyd lines of one layer of migrated shortcuts
#
#   Args:    $1  layer.
#   Output:  a comment and a binding for each shortcut.
#   Reads:   MIGRATED.
#
migrated_for() {
    local entry layer key target acc where
    for entry in "${MIGRATED[@]}"; do
        IFS=$'\t' read -r layer key target acc where <<<"$entry"
        [[ $layer == "$1" ]] || continue
        echo "# Your shortcut ${acc} (${where}) keeps its old keys."
        echo "${key} = ${target}"
    done
}

#
# migrated_layers - the layers that got migrated shortcuts
#
#   Output:  layer names, once each, in a stable order.
#   Reads:   MIGRATED.
#
migrated_layers() {
    local entry layer
    for entry in "${MIGRATED[@]}"; do
        IFS=$'\t' read -r layer _ <<<"$entry"
        echo "$layer"
    done | awk '!seen[$0]++'
}

#
# report_migrations - tell the user what happens to their shortcuts
#
#   Output:  which shortcuts were kept, and which now need other keys.
#   Sets:    MIGRATED and MOVED, through compute_migrations.
#
report_migrations() {
    local entry layer key target acc where
    compute_migrations
    for entry in "${MIGRATED[@]}"; do
        IFS=$'\t' read -r layer key target acc where <<<"$entry"
        info "Kept your shortcut ${acc} (${where}) on the same physical keys."
    done
    if [[ ${#MOVED[@]} -gt 0 ]]; then
        warn "These shortcuts of yours now need other keys (they collide with a Mac shortcut"
        warn "or cannot be remapped); rebind them in Settings > Keyboard if needed:"
        for entry in "${MOVED[@]}"; do
            IFS=$'\t' read -r acc where <<<"$entry"
            warn "  ${acc}  (${where})"
        done
    fi
}

# ---------------------------------------------------------------------------
# Backup of the previous state and restore
# ---------------------------------------------------------------------------
#
# backup.txt is written before anything changes, and only while nothing has
# been applied yet ("applied=" is appended once the installation starts).
# Lines: key=value facts, "gnome<TAB>schema<TAB>key<TAB>value" and
# "keyd_file<TAB>name<TAB>base64 content".

# Every GNOME key configure_gnome may change.
readonly GNOME_KEYS=(
    "org.gnome.desktop.input-sources xkb-options"
    "org.gnome.desktop.wm.keybindings switch-input-source"
    "org.gnome.desktop.wm.keybindings switch-input-source-backward"
    "org.gnome.desktop.wm.keybindings switch-applications"
    "org.gnome.desktop.wm.keybindings switch-applications-backward"
    "org.gnome.desktop.wm.keybindings switch-windows"
    "org.gnome.desktop.wm.keybindings switch-windows-backward"
    "org.gnome.desktop.wm.keybindings switch-group"
    "org.gnome.desktop.wm.keybindings switch-group-backward"
    "org.gnome.desktop.wm.keybindings close"
    "org.gnome.desktop.wm.keybindings minimize"
    "org.gnome.settings-daemon.plugins.media-keys screensaver"
    "org.gnome.shell.keybindings show-screenshot-ui"
    "org.gnome.shell.keybindings screenshot"
    "org.gnome.shell.keybindings toggle-application-view"
    "org.gnome.shell.keybindings toggle-message-tray"
    "org.gnome.desktop.wm.keybindings switch-to-workspace-left"
    "org.gnome.desktop.wm.keybindings switch-to-workspace-right"
    "org.gnome.mutter overlay-key"
    "${TERMINAL_KEYS[@]}"
)

# ---------------------------------------------------------------------------
# VS Code terminal
# ---------------------------------------------------------------------------

# The terminal inside VS Code has its own shortcuts: give it the Ctrl+Insert /
# Shift+Insert that Cmd+C / Cmd+V send. Only our marked block is added to (and
# later removed from) keybindings.json.
readonly VSCODE_BEGIN="// ${APP_NAME}: begin (terminal copy / paste)"
readonly VSCODE_END="// ${APP_NAME}: end"

#
# vscode_keybinding_files - keybindings.json of every installed VS Code
#
#   Output:  the paths, one per line: VS Code, Insiders, VSCodium, Cursor, the
#            Flatpak versions, and their profiles.
#
vscode_keybinding_files() {
    local config="${XDG_CONFIG_HOME:-$HOME/.config}" entry command dir profile
    for entry in "code:$config/Code" "code-insiders:$config/Code - Insiders" \
        "codium:$config/VSCodium" "cursor:$config/Cursor" \
        ":$HOME/.var/app/com.visualstudio.code/config/Code" \
        ":$HOME/.var/app/com.vscodium.codium/config/VSCodium"; do
        command="${entry%%:*}" dir="${entry#*:}/User"
        # Installed: it has a settings folder, or its command exists.
        [[ -d $dir ]] || { [[ -n $command ]] && have "$command"; } || continue
        echo "$dir/keybindings.json"
        for profile in "$dir"/profiles/*/keybindings.json; do
            [[ -f $profile ]] && echo "$profile"
        done
    done
}

#
# vscode_block - the bindings added to keybindings.json
#
#   Output:  the block between VSCODE_BEGIN and VSCODE_END: Ctrl+Insert and
#            Shift+Insert in the terminal.
#   Notes:   It goes first in the array: later entries win in VS Code, so
#            bindings of the user still take priority.
#
vscode_block() {
    cat <<EOF
    ${VSCODE_BEGIN}
    { "key": "ctrl+insert",  "command": "workbench.action.terminal.copySelection", "when": "terminalFocus" },
    { "key": "shift+insert", "command": "workbench.action.terminal.paste",         "when": "terminalFocus" },
    ${VSCODE_END}
EOF
}

#
# configure_vscode - add the terminal shortcuts to VS Code
#
#   Notes:   Only our marked block is added, and only once. A file without an
#            array gets one. Edited with awk, comments are kept.
#
configure_vscode() {
    local file tmp
    while IFS= read -r file; do
        [[ -f $file ]] && grep -qF -- "$VSCODE_BEGIN" "$file" && continue
        mkdir -p "$(dirname "$file")"
        tmp="$(mktemp)"
        # Put the block right after the "[" that opens the array (the first one
        # outside comments); a file without one gets a new array.
        BLOCK="$(vscode_block)" awk '
            !done {
                line = $0; i = 1; n = length(line)
                while (i <= n) {
                    two = substr(line, i, 2)
                    if (comment) { if (two == "*/") { comment = 0; i++ } }
                    else if (two == "/*") { comment = 1; i++ }
                    else if (two == "//") break
                    else if (substr(line, i, 1) == "[") {
                        print substr(line, 1, i)
                        print ENVIRON["BLOCK"]
                        if (i < n) print substr(line, i + 1)
                        done = 1
                        next
                    }
                    i++
                }
            }
            { print }
            END { if (!done) { print "["; print ENVIRON["BLOCK"]; print "]" } }
        ' "$([[ -f $file ]] && echo "$file" || echo /dev/null)" >"$tmp"
        cat "$tmp" >"$file"
        rm -f "$tmp"
        info "VS Code terminal: Cmd+C / Cmd+V added to $file"
    done < <(vscode_keybinding_files)
}

#
# remove_vscode_keys - remove our block from keybindings.json
#
#   Notes:   Everything between VSCODE_BEGIN and VSCODE_END goes, nothing
#            else.
#
remove_vscode_keys() {
    local file tmp
    while IFS= read -r file; do
        if [[ ! -f $file ]] || ! grep -qF -- "$VSCODE_BEGIN" "$file"; then
            continue
        fi
        tmp="$(mktemp)"
        awk -v begin="$VSCODE_BEGIN" -v end="$VSCODE_END" '
            index($0, begin) { skip = 1 }
            !skip { print }
            index($0, end) { skip = 0 }
        ' "$file" >"$tmp"
        cat "$tmp" >"$file"
        rm -f "$tmp"
        info "VS Code: removed the terminal shortcuts from $file"
    done < <(vscode_keybinding_files)
}

#
# old_configs - keyd configs from the old project name
#
#   Output:  their paths, one per line.
#
old_configs() {
    local suffix
    for suffix in "" -apple -mac-keyboard; do
        printf '%s\n' "${KEYD_CONFIG_DIR}/${OLD_APP_NAME}${suffix}.conf"
    done
}

#
# our_configs - every keyd config this project writes
#
#   Output:  the paths, one per line, including the old names.
#
our_configs() {
    printf '%s\n' "$KEYD_CONFIG" "$KEYD_APPLE_CONFIG" "$KEYD_MAC_CONFIG"
    old_configs
}

#
# migrate_old_state - move the state folder of the old name, once
#
#   Reads:   OLD_APP_NAME, USER_STATE_DIR.
#
migrate_old_state() {
    local old="${XDG_CONFIG_HOME:-$HOME/.config}/${OLD_APP_NAME}"
    if [[ -d $old && ! -e $USER_STATE_DIR ]]; then
        mv "$old" "$USER_STATE_DIR" 2>/dev/null || true
    fi
}

#
# layout_installed - is a config of ours installed?
#
#   Returns: 0 if any of our_configs exists.
#
layout_installed() {
    local cfg
    while read -r cfg; do [[ -f $cfg ]] && return 0; done <<<"$(our_configs)"
    return 1
}

#
# backup_value - a fact from backup.txt
#
#   Args:    $1  name of a key=value line.
#   Output:  the last value; empty if there is none.
#   Reads:   BACKUP_FILE.
#
backup_value() {
    sed -n "s/^$1=//p" "$BACKUP_FILE" 2>/dev/null | tail -n 1
}

#
# backup_applied - has the layout been applied since the backup?
#
#   Returns: 0 if backup.txt has an applied= line.
#
backup_applied() {
    [[ -f $BACKUP_FILE && -n $(backup_value applied) ]]
}

#
# take_backup - save the state before anything is changed
#
#   Returns: 0.
#   Sets:    BACKUP_FILE (key=value facts, gnome, dconf, binding, keyd_file
#            lines).
#   Notes:   Once the layout is applied the backup is kept as it is, and only
#            missing lines of newer versions are added: it is the state to go
#            back to.
#
take_backup() {
    if backup_applied; then
        # Backups of older versions lack the shortcut folders: add them now.
        # Only the keys in the "gnome" lines were changed since, and those
        # lines keep their old values.
        if ! grep -q $'^dconf\t' "$BACKUP_FILE" && have dconf; then
            local extra
            extra="$(backup_dconf_lines; user_binding_lines "$BACKUP_FILE")"
            printf '%s\n' "$extra" >>"$BACKUP_FILE"
            info "Added your keyboard shortcuts to $BACKUP_FILE"
        fi
        # Keys added to GNOME_KEYS by a newer version: the original value is
        # in $GNOME_BACKUP if we changed the key since, else the current one.
        if have gsettings; then
            local entry schema key value
            for entry in "${GNOME_KEYS[@]}"; do
                read -r schema key <<<"$entry"
                gs_exists "$schema" "$key" || continue
                awk -F'\t' -v s="$schema" -v k="$key" '$1 == "gnome" && $2 == s && $3 == k { f = 1 } END { exit !f }' "$BACKUP_FILE" && continue
                value="$(awk -F'\t' -v s="$schema" -v k="$key" '$1 == s && $2 == k { print $3; exit }' "$GNOME_BACKUP" 2>/dev/null)"
                [[ -n $value ]] || value="$(gsettings get "$schema" "$key")"
                printf 'gnome\t%s\t%s\t%s\n' "$schema" "$key" "$value" >>"$BACKUP_FILE"
            done
        fi
        info "Previous state: kept in $BACKUP_FILE (saved $(backup_value created))."
        return 0
    fi
    # Installed by an old version, without a backup: there is nothing to go
    # back to.
    if [[ ! -f $BACKUP_FILE ]] && layout_installed; then
        warn "The layout was applied earlier without a backup; 'Restore' will only remove it."
        return 0
    fi
    local tmp f name
    mkdir -p "$(dirname "$BACKUP_FILE")"
    # Write to a temporary file and move it into place: a half written backup
    # must never replace a good one.
    tmp="$(mktemp "${BACKUP_FILE}.XXXXXX")"
    {
        echo "# State before ${APP_NAME} changed anything. Restore it with"
        echo "# ./install.sh --restore or the Restore button of the installer."
        echo "created=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "keyd_installed=$(find_keyd && echo yes || echo no)"
        echo "keyd_enabled=$([[ $(systemctl is-enabled keyd 2>/dev/null) == enabled ]] && echo yes || echo no)"
        echo "keyd_active=$(keyd_service_active && echo yes || echo no)"
        if have gsettings; then
            local entry schema key
            for entry in "${GNOME_KEYS[@]}"; do
                read -r schema key <<<"$entry"
                gs_exists "$schema" "$key" || continue
                printf 'gnome\t%s\t%s\t%s\n' "$schema" "$key" "$(gsettings get "$schema" "$key")"
            done
        fi
        backup_dconf_lines
        user_binding_lines ""
        shopt -s nullglob
        # The keyd configs of other people are saved as well (base64), so that
        # a restore brings them back.
        for f in "$KEYD_CONFIG_DIR"/*.conf; do
            name="$(basename "$f")"
            grep -qxF -- "$f" <<<"$(our_configs)" && continue
            if [[ -r $f ]]; then
                printf 'keyd_file\t%s\t%s\n' "$name" "$(base64 -w0 <"$f")"
            else
                echo "# not readable, not saved: $f"
            fi
        done
        shopt -u nullglob
    } >"$tmp"
    mv -f "$tmp" "$BACKUP_FILE"
    chmod 0644 "$BACKUP_FILE"
    info "Saved the previous state to $BACKUP_FILE"
}

#
# backup_dconf_lines - the shortcut folders as they are now
#
#   Output:  dconf<TAB>folder<TAB>base64 of the dump, for every DCONF_DIRS.
#
backup_dconf_lines() {
    have dconf || return 0
    local dir
    for dir in "${DCONF_DIRS[@]}"; do
        printf 'dconf\t%s\t%s\n' "$dir" "$(dconf dump "$dir" 2>/dev/null | base64 -w0)"
    done
}

#
# mark_applied - from now on the backup is the state to go back to
#
#   Sets:    an applied= line in BACKUP_FILE.
#
mark_applied() {
    if [[ -f $BACKUP_FILE ]] && ! backup_applied; then
        echo "applied=$(date '+%Y-%m-%d %H:%M:%S')" >>"$BACKUP_FILE"
    fi
}

#
# purge_keyd - remove keyd, if this script installed it
#
#   Needs:   root (through sudo).
#   Notes:   Looks for the marker that build_keyd wrote. A keyd from the
#            distribution is left in place. Also removes the uinput module.
#
purge_keyd() {
    if [[ -f $KEYD_BUILT_MARKER || -f $OLD_MARKER_DIR/keyd-built-from-source ]]; then
        local p=/usr/local
        $SUDO systemctl disable --now keyd >/dev/null 2>&1 || true
        $SUDO rm -rf "$p/bin/keyd" "$p/bin/keyd-application-mapper" \
            "$p/share/doc/keyd" "$p/share/keyd" \
            "$p/lib/systemd/system/keyd.service" "$p/lib/sysusers.d/keyd.conf"
        $SUDO sh -c "rm -f $p/share/man/man1/keyd*.gz"
        $SUDO groupdel keyd >/dev/null 2>&1 || true
        $SUDO rm -rf "$MARKER_DIR" "$OLD_MARKER_DIR"
        $SUDO systemctl daemon-reload
        info "keyd removed."
        remove_uinput
    else
        info "keyd was not installed by this script; leaving it in place."
    fi
}

#
# remove_our_configs - delete the keyd configs of this project
#
#   Needs:   root (through sudo).
#
remove_our_configs() {
    local cfg
    while read -r cfg; do
        if [[ -f $cfg ]]; then
            $SUDO rm -f "$cfg"
            info "Removed $cfg"
        fi
    done <<<"$(our_configs)"
}

#
# restore_system - the root part of the restore
#
#   Args:    none; reads backup.txt.
#   Notes:   Removes our configs, puts back the saved keyd files and brings
#            the keyd service back to its earlier state (installed, enabled,
#            running). Without a backup only our configs are removed.
#
restore_system() {
    title "Restoring the keyboard (keyd)"
    remove_our_configs
    if [[ ! -f $BACKUP_FILE ]]; then
        warn "No backup found ($BACKUP_FILE); only the layout was removed."
        local remaining=0 f
        shopt -s nullglob
        for f in "$KEYD_CONFIG_DIR"/*.conf; do remaining=1; done
        shopt -u nullglob
        if [[ $remaining -eq 0 ]]; then
            $SUDO systemctl disable --now keyd >/dev/null 2>&1 || true
            info "keyd service stopped and disabled."
        elif keyd_service_active; then
            $SUDO systemctl restart keyd || true
        fi
        return 0
    fi

    # Put back the keyd files from the backup. The file name is checked: the
    # files are written as root, and the data comes from a file the user can
    # edit.
    local kind name data tmp
    while IFS=$'\t' read -r kind name data; do
        [[ $kind == keyd_file ]] || continue
        [[ $name =~ ^[A-Za-z0-9._-]+\.conf$ ]] || continue
        tmp="$(mktemp)"
        if printf '%s' "$data" | base64 -d >"$tmp" 2>/dev/null; then
            $SUDO mkdir -p "$KEYD_CONFIG_DIR"
            $SUDO install -m 0644 "$tmp" "$KEYD_CONFIG_DIR/$name"
            info "Restored $KEYD_CONFIG_DIR/$name"
        else
            warn "Could not decode the saved $name"
        fi
        rm -f "$tmp"
    done <"$BACKUP_FILE"

    if [[ $(backup_value keyd_installed) == no ]]; then
        $SUDO systemctl disable --now keyd >/dev/null 2>&1 || true
        info "keyd was not installed before: service stopped and disabled."
        purge_keyd
    elif [[ $(backup_value keyd_enabled) == no ]]; then
        $SUDO systemctl disable --now keyd >/dev/null 2>&1 || true
        info "keyd service stopped and disabled, as before."
    elif [[ $(backup_value keyd_active) == yes ]]; then
        $SUDO systemctl restart keyd || warn "keyd did not restart; see journalctl -u keyd"
        info "keyd restarted with the previous configs."
    else
        $SUDO systemctl stop keyd >/dev/null 2>&1 || true
        info "keyd stopped, as before."
    fi
}

#
# restore_gnome_state - the user part of the restore
#
#   Notes:   Resets the shortcut folders from backup.txt, puts the saved
#            settings back, removes the icon and the VS Code block, and
#            deletes backup.txt, so that the next run saves a fresh one.
#
restore_gnome_state() {
    title "Restoring GNOME settings"
    if [[ -f $BACKUP_FILE ]] && grep -q $'^dconf\t' "$BACKUP_FILE" && have dconf; then
        # All shortcut folders exactly as saved; the "gnome" lines below then
        # put back the values from before the first installation.
        local d_kind d_dir d_data
        while IFS=$'\t' read -r d_kind d_dir d_data; do
            [[ $d_kind == dconf && $d_dir == /org/gnome/*/ ]] || continue
            dconf reset -f "$d_dir"
            printf '%s' "$d_data" | base64 -d | dconf load "$d_dir" \
                || warn "Could not restore $d_dir"
        done <"$BACKUP_FILE"
        info "Keyboard shortcut folders restored."
    fi
    if [[ -f $BACKUP_FILE ]] && grep -q $'^gnome\t' "$BACKUP_FILE" && have gsettings; then
        local kind schema key value
        while IFS=$'\t' read -r kind schema key value; do
            [[ $kind == gnome ]] || continue
            gs_exists "$schema" "$key" || continue
            gsettings set "$schema" "$key" "$value" || warn "Could not restore $schema $key"
        done <"$BACKUP_FILE"
        rm -f "$GNOME_BACKUP"
        info "GNOME settings restored."
    else
        restore_gnome
    fi
    rm -f "$BACKUP_FILE"
    remove_app_icon
    remove_vscode_keys
    info "Defaults restored. Log out and back in if a shortcut still behaves oddly."
}

#
# do_restore - --restore: put everything back as it was
#
#   Notes:   restore_system, then restore_gnome_state.
#
do_restore() {
    setup_sudo
    restore_system
    restore_gnome_state
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

#
# print_summary - tell what the keyboard does now
#
#   Output:  the key table and the emergency exit.
#
print_summary() {
    title "Done. Your keyboard now works like a Mac keyboard:"
    cat <<EOF
  Ctrl        tap: switch input source   hold: Control
  Win         Option   (Option+Left/Right = word jump, Option+Backspace = delete word)
  Alt         Command  (Cmd+C/V/X/Z/A/S/T/W/..., Cmd+Tab, Cmd+Space, Cmd+Q, Cmd+H)
  right Alt   Command$([[ $KEEP_ALTGR -eq 1 ]] && echo "  (kept as AltGr: --keep-altgr)")
  right Ctrl  Option$([[ $KEEP_RIGHT_CTRL -eq 1 ]] && echo "   (kept as Control: --keep-right-ctrl)")
  Terminal    Cmd+C / Cmd+V copy and paste, Control+C stops the program
$([[ $APPLE_KEYBOARDS -eq 1 || -n $MAC_KEYBOARDS ]] && echo "
Apple keyboards keep their Mac key order: fn tap = switch input source,
control, option and command work as on a Mac.")

Emergency exit if anything goes wrong: press Backspace + Escape + Enter together.
Undo everything: $0 --restore
EOF
}

# ---------------------------------------------------------------------------
# Graphical installer
# ---------------------------------------------------------------------------

#
# have_gui_stack - can the graphical installer run?
#
#   Returns: 0 if python3, pkexec and the GTK 4 bindings are there.
#
have_gui_stack() {
    have python3 && have pkexec && python3 -c \
        'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk' >/dev/null 2>&1
}

#
# maybe_start_gui - open the graphical installer, if possible
#
#   Returns: does not return when the installer starts (exec). Returns 0 when
#            it is not used: --cli, -y, root, no desktop, no checkout, or the
#            GTK stack could not be installed.
#   Notes:   Passes the chosen options on to tools/installer-gui.py.
#
maybe_start_gui() {
    [[ $FORCE_CLI -eq 0 && $ASSUME_YES -eq 0 && $EUID -ne 0 ]] || return 0
    [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]] || return 0
    [[ -n $SCRIPT_DIR && -f $SCRIPT_DIR/tools/installer-gui.py ]] || return 0

    if ! have_gui_stack; then
        info "Preparing the graphical installer (Python GTK 4 bindings, pkexec)."
        setup_sudo
        detect_distro
        case "$PKG_FAMILY" in
            fedora) $SUDO dnf install -y python3 python3-gobject gtk4 polkit || true ;;
            debian)
                $SUDO apt-get update || true
                $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y \
                    python3 python3-gi gir1.2-gtk-4.0 pkexec \
                    || $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y \
                        python3 python3-gi gir1.2-gtk-4.0 policykit-1 \
                    || true ;;
        esac
    fi
    if ! have_gui_stack; then
        warn "The graphical installer is not available; continuing in the terminal."
        return 0
    fi

    # Hand the choices made on the command line to the graphical installer.
    local args=(--keycodes "$KEYCODES_FILE" --backup-file "$BACKUP_FILE")
    [[ $KEEP_ALTGR -eq 1 ]] && args+=(--keep-altgr)
    [[ -z $XKB_LAYOUT ]] || args+=(--xkb-layout "$XKB_LAYOUT")
    [[ $KEEP_RIGHT_CTRL -eq 1 ]] && args+=(--keep-right-ctrl)
    [[ $SKIP_GNOME -eq 1 ]] && args+=(--skip-gnome)
    [[ $APPLE_KEYBOARDS -eq 0 ]] && args+=(--no-apple)
    [[ -n $MAC_KEYBOARDS ]] && args+=(--mac-keyboard "$MAC_KEYBOARDS")
    info "Opening the graphical installer..."
    exec python3 "$SCRIPT_DIR/tools/installer-gui.py" "${args[@]}"
}

#
# do_root_step - one privileged step of the graphical installer
#
#   Reads:   ROOT_STEP: components, restore or config.
#   Returns: 0. Exits through die if not run as root.
#   Notes:   Started by tools/root-helper.py through pkexec. If the window is
#            closed, the helper sends TERM to the components step. bash runs
#            the trap when the current command has ended; cancel_point then
#            stops the step.
#
do_root_step() {
    [[ $EUID -eq 0 ]] || die "--root-step must run as root (it is used by the graphical installer)."
    SUDO=""
    ASSUME_YES=1
    case "$ROOT_STEP" in
        components)
            trap 'CANCELLED=1' TERM
            # Build tools (apt / dnf) and keyd.
            detect_distro
            ensure_keyd
            ;;
        restore)
            restore_system
            ;;
        config)
            find_keyd || die "keyd is not installed."
            ensure_uinput
            if [[ -f $KEYCODES_FILE ]]; then
                load_keycodes "$KEYCODES_FILE"
                info "Using key codes from $KEYCODES_FILE"
            fi
            install_keyd_config
            ;;
        *)
            die "Unknown root step: $ROOT_STEP"
            ;;
    esac
}

#
# do_gnome_step - the GNOME part, as the desktop user
#
#   Returns: 0. Exits through die if run as root.
#   Notes:   Used by the graphical installer; configure_gnome and
#            configure_vscode.
#
do_gnome_step() {
    [[ $EUID -ne 0 ]] || die "--gnome-step must run as the desktop user, not root."
    SUDO="sudo"
    configure_gnome
    configure_vscode
}

#
# do_install - the default action: install or update the layout
#
#   Notes:   Opens the graphical installer if it can. Otherwise: backup, keyd
#            (step 1), keys (2), config (3), GNOME (4), VS Code, summary.
#
do_install() {
    maybe_start_gui
    take_backup
    mark_applied
    setup_sudo
    detect_distro
    ensure_keyd
    resolve_keys
    install_keyd_config
    configure_gnome
    [[ $SKIP_GNOME -eq 1 ]] || configure_vscode
    print_summary
}

#
# remove_app_icon - remove the icon and the hidden launchers of the GUIs
#
#   Notes:   They live in the data folder of the user, under the app id.
#
remove_app_icon() {
    local data="${XDG_DATA_HOME:-$HOME/.local/share}" app id
    for id in KeyboardLikeMac LinuxKeyboardLikeMac; do
        for app in Installer KeyTest; do
            rm -f "$data/applications/io.github.anva.$id.$app.desktop"
        done
        rm -f "$data/icons/hicolor/scalable/apps/io.github.anva.$id.svg"
    done
}

#
# do_uninstall - --uninstall and --purge
#
#   Args:    $1  1 for --purge (remove keyd as well), 0 for --uninstall.
#   Notes:   Removes our configs, restores the saved GNOME settings, takes
#            away the VS Code block and the icon, and moves backup.txt aside
#            (backup.txt.old). keyd itself stays unless purging.
#
do_uninstall() {
    local purge="$1"
    setup_sudo
    title "Removing the Mac-like layout"

    remove_our_configs

    # Other keyd configs may exist: keep the service for them.
    local remaining=0
    shopt -s nullglob
    local f
    for f in "$KEYD_CONFIG_DIR"/*.conf; do remaining=1; done
    shopt -u nullglob

    if [[ $remaining -eq 0 || $purge -eq 1 ]]; then
        $SUDO systemctl disable --now keyd >/dev/null 2>&1 || true
        info "keyd service stopped and disabled."
    elif keyd_service_active; then
        if ! { find_keyd && $SUDO "$KEYD_BIN" reload >/dev/null 2>&1; }; then
            $SUDO systemctl restart keyd
        fi
        info "keyd reloaded (other configs in $KEYD_CONFIG_DIR are kept)."
    fi

    restore_gnome
    remove_vscode_keys
    remove_app_icon
    # A later installation must save the state of that day, not reuse this one.
    if [[ $EUID -ne 0 && -f $BACKUP_FILE ]]; then
        mv -f "$BACKUP_FILE" "$BACKUP_FILE.old"
        info "The saved previous state was moved to $BACKUP_FILE.old"
    fi

    if [[ $purge -eq 1 ]]; then
        purge_keyd
    fi
    info "Done. Log out and back in if some shortcut still behaves oddly."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
#
# Moves the state of earlier versions, works out the keyboard layout and
# AltGr when the user did not say, and runs the chosen ACTION.

[[ $EUID -eq 0 ]] || migrate_old_state

# A backup saved where earlier versions kept it moves to the new place.
case "$ACTION" in
    install|backup|uninstall|purge|restore|gnome-restore|mark-applied)
        for old_backup in ${OLD_BACKUP_FILES[@]+"${OLD_BACKUP_FILES[@]}"}; do
            if [[ $EUID -ne 0 && -f $old_backup && ! -e $BACKUP_FILE ]]; then
                mkdir -p "$(dirname "$BACKUP_FILE")"
                mv "$old_backup" "$BACKUP_FILE"
                info "Moved the saved previous state to $BACKUP_FILE"
            fi
        done ;;
esac

# Decide what the user did not say: the layout that Cmd shortcuts follow, and
# whether AltGr stays as it is.
if [[ -z $XKB_LAYOUT ]]; then
    XKB_LAYOUT="$(latin_source)"
    warn_mixed_layouts
fi
if [[ -z $KEEP_ALTGR ]]; then
    if layout_needs_altgr; then KEEP_ALTGR=1; else KEEP_ALTGR=0; fi
fi

# Run the action. The graphical installer uses root-step and gnome-step.
case "$ACTION" in
    install)      do_install ;;
    root-step)    do_root_step ;;
    gnome-step)   do_gnome_step ;;
    vscode-step)  configure_vscode ;;
    vscode-remove) remove_vscode_keys ;;
    uninstall)    do_uninstall 0 ;;
    restore)      do_restore ;;
    backup)       take_backup ;;
    mark-applied) mark_applied ;;
    gnome-restore)
        [[ $EUID -ne 0 ]] || die "--gnome-restore must run as the desktop user, not root."
        restore_gnome_state ;;
    purge)        do_uninstall 1 ;;
    key-test)
        run_key_test ;;
    print-config)
        if [[ -f $KEYCODES_FILE ]]; then
            load_keycodes "$KEYCODES_FILE"
        fi
        # The plan of the installer, printed. Nothing is installed.
        while read -r path layout ids; do
            echo "### ${path}"
            generate_config "$layout" "$ids"
            echo
        done <<<"$(config_plan)" ;;
esac
