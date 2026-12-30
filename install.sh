#!/usr/bin/env bash
# tokamak-session: install, verify, and update /opt/tokamak alongside stock KDE Plasma
# without touching /usr. Fetches official builds from https://nicco.love/tokamak/#desktop
set -euo pipefail

DOWNLOAD_JSON_URL="https://nicco.love/tokamak/download.json"
R2_BASE_URL="https://pub-839752acc89245aba416d6ab3ea4aa2d.r2.dev"
USER_DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tokamak-session"
DATA_DIR="${USER_DATA_DIR}/tokamak-session"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
STATE_FILE="/opt/tokamak/.tokamak-session-state"
TIMER_NAME="tokamak-update-check"

INPUT_PATH=""
MODE="install"        # install | check | update | verify | report | enable-timer | disable-timer
DRY_RUN=0
FORCE=0
COPY_USER_ASSETS=1
NOTIFY=0
STAGE_MODE=""         # "" | logout | on-logout

BASE_LOOP=""
BASE_MNT=""
EXT_LOOP=""
EXT_MNT=""
RAW_LOOP=""
RAW_MNT=""
STAGE_SCRIPT=""
ASSET_SCRIPT=""
TMP_SHIM_DIR=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS] [PATH_TO_TOKAMAK_RAW_OR_ISO]

Installs or updates /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop
from a Tokamak .raw (~545 MB) or KDE Linux ISO (~8.5 GB). Without a path, looks
for a single ~/Downloads/tokamak*.{raw,iso}.

Commands:
  --check                Check upstream download.json and .raw.sha256 (read-only)
  --update               Download latest tokamak_<version>.raw (~545 MB) and install/stage
  --verify               Check /opt/tokamak, desktop entry, Qt ABI, links, assets, overrides
  --report               Print a redacted Markdown debug report to stdout
  --enable-auto-check    Enable notify-only systemd user timer (default OFF; every 6h)
  --disable-auto-check   Disable and remove the update-check timer

Options:
  --dry-run              Check Qt, shims, and links without installing (with --update, still caches .raw)
  --force                Reinstall even if up to date, or skip Qt mismatch prompt
  --no-user-assets       Skip copying theme assets into ~/.local/share/
  --stage-logout         Inside Tokamak: stage update, log out now, swap on exit
  --stage-on-logout      Inside Tokamak: stage update and swap on next logout
  --notify               With --check: send desktop notification when an update is ready
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)               MODE="check" ;;
        --verify)              MODE="verify" ;;
        --report)              MODE="report" ;;
        --update)              MODE="update" ;;
        --enable-auto-check)   MODE="enable-timer" ;;
        --disable-auto-check)  MODE="disable-timer" ;;
        --dry-run)             DRY_RUN=1 ;;
        --force)               FORCE=1 ;;
        --no-user-assets)      COPY_USER_ASSETS=0 ;;
        --notify)              NOTIFY=1 ;;
        --stage-logout)        STAGE_MODE="logout" ;;
        --stage-on-logout)     STAGE_MODE="on-logout" ;;
        -h|--help)             usage; exit 0 ;;
        -*)                    die "Unknown option: $1 (try --help)" ;;
        *)
            [[ -n "$INPUT_PATH" ]] && die "Multiple paths specified: '$INPUT_PATH' and '$1'"
            INPUT_PATH="$1"
            ;;
    esac
    shift
done

cleanup() {
    local rc=$?
    set +e
    [[ -n "$STAGE_SCRIPT" && -f "$STAGE_SCRIPT" ]] && rm -f "$STAGE_SCRIPT"
    [[ -n "$ASSET_SCRIPT" && -f "$ASSET_SCRIPT" ]] && rm -f "$ASSET_SCRIPT"
    [[ -n "$TMP_SHIM_DIR" && -d "$TMP_SHIM_DIR" ]] && rm -rf "$TMP_SHIM_DIR"
    for loop_dev in "$RAW_LOOP" "$EXT_LOOP" "$BASE_LOOP"; do
        if [[ -n "$loop_dev" ]]; then
            udisksctl unmount -b "$loop_dev" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$loop_dev" >/dev/null 2>&1 || true
        fi
    done
    exit "$rc"
}
trap cleanup EXIT

# POSIX single-quote helper (safe under dash and with spaces or '$' in paths)
sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

run_privileged() {
    local script="$1"
    if [[ -t 0 || -t 1 ]] && command -v sudo >/dev/null 2>&1; then
        if ! sudo sh "$script"; then
            command -v pkexec >/dev/null 2>&1 && pkexec sh "$script" || die "Privilege elevation failed."
        fi
    elif command -v pkexec >/dev/null 2>&1; then
        pkexec sh "$script"
    elif command -v sudo >/dev/null 2>&1; then
        sudo sh "$script"
    else
        die "Neither sudo nor pkexec is available."
    fi
}

# Read a key=value entry from /opt/tokamak/.tokamak-session-state
read_state() {
    local key="$1"
    [[ -f "$STATE_FILE" ]] || return 0
    sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1 || true
}

# Fetch latest version, build timestamp, fix count, .raw URL, SHA-256, and size (MB)
fetch_remote_meta() {
    command -v curl >/dev/null 2>&1 || die "Required command not found: curl"
    command -v python3 >/dev/null 2>&1 || die "Required command not found: python3"

    local json sha_line
    json="$(curl -fsSL --max-time 20 "$DOWNLOAD_JSON_URL")" || die "Failed to fetch $DOWNLOAD_JSON_URL"
    REMOTE_META="$(python3 - "$json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print(d.get("version", ""))
print(d.get("built", ""))
print(d.get("fixes_in", ""))
PY
)" || die "Failed to parse $DOWNLOAD_JSON_URL"

    mapfile -t _meta_lines <<< "$REMOTE_META"
    REMOTE_VERSION="${_meta_lines[0]:-}"
    REMOTE_BUILT="${_meta_lines[1]:-}"
    REMOTE_FIXES="${_meta_lines[2]:-}"
    [[ -n "$REMOTE_VERSION" ]] || die "Could not determine latest Tokamak version from download.json."

    REMOTE_RAW_URL="${R2_BASE_URL}/tokamak_${REMOTE_VERSION}.raw"
    REMOTE_SHA_URL="${REMOTE_RAW_URL}.sha256"

    sha_line="$(curl -fsSL --max-time 20 "$REMOTE_SHA_URL")" || die "Failed to fetch $REMOTE_SHA_URL"
    REMOTE_SHA256="$(printf '%s\n' "$sha_line" | awk '{print $1}' | head -n 1)"
    [[ "$REMOTE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Invalid SHA-256 from $REMOTE_SHA_URL: $sha_line"

    REMOTE_RAW_BYTES="$(LC_ALL=C curl -fsSLI --max-time 20 "$REMOTE_RAW_URL" 2>/dev/null \
        | awk -F': ' 'tolower($1)=="content-length"{gsub(/\r/,"",$2); val=$2} END{print val}' || true)"
    if [[ "$REMOTE_RAW_BYTES" =~ ^[0-9]+$ ]]; then
        REMOTE_RAW_MB="$(( (REMOTE_RAW_BYTES + 524288) / 1048576 ))"
    else
        REMOTE_RAW_MB="?"
    fi
}

# Detect host libdir across Arch (/usr/lib), Debian/Ubuntu (/usr/lib/<arch>-linux-gnu), and Fedora (/usr/lib64)
detect_host_libdir() {
    local d multi="/usr/lib/$(uname -m)-linux-gnu" match
    shopt -s nullglob
    for d in /usr/lib "$multi" /usr/lib/x86_64-linux-gnu /usr/lib64; do
        match=("$d"/libQt6Core.so.6.*.*)
        if [[ ${#match[@]} -gt 0 ]]; then
            shopt -u nullglob
            printf '%s' "$d"
            return 0
        fi
    done
    shopt -u nullglob
    printf '/usr/lib'
}

find_host_lib() {
    local soname="$1" d multi="/usr/lib/$(uname -m)-linux-gnu"
    for d in "$(detect_host_libdir)" /usr/lib "$multi" /usr/lib/x86_64-linux-gnu /usr/lib64; do
        if [[ -e "$d/$soname" ]]; then
            printf '%s' "$d/$soname"
            return 0
        fi
    done
    return 1
}

# Find Plasma's D-Bus wrapper across Arch (/usr/lib), Fedora/openSUSE (/usr/libexec), and Debian/Ubuntu
find_plasma_dbus_helper() {
    local p multi="/usr/lib/$(uname -m)-linux-gnu/libexec/plasma-dbus-run-session-if-needed"
    for p in \
        /usr/lib/plasma-dbus-run-session-if-needed \
        /usr/libexec/plasma-dbus-run-session-if-needed \
        /usr/lib64/plasma-dbus-run-session-if-needed \
        /usr/lib64/libexec/plasma-dbus-run-session-if-needed \
        "$multi" \
        /usr/lib/x86_64-linux-gnu/libexec/plasma-dbus-run-session-if-needed
    do
        [[ -x "$p" ]] && { printf '%s' "$p"; return 0; }
    done
    command -v plasma-dbus-run-session-if-needed 2>/dev/null || return 1
}

# Find Qt 6 qdbus across Arch (/usr/lib/qt6/bin/qdbus), Fedora (qdbus-qt6), and Debian/Ubuntu
find_qdbus() {
    local p multi="/usr/lib/$(uname -m)-linux-gnu/qt6/bin/qdbus"
    for p in \
        /usr/lib/qt6/bin/qdbus \
        /usr/lib64/qt6/bin/qdbus \
        "$multi" \
        /usr/lib/x86_64-linux-gnu/qt6/bin/qdbus
    do
        [[ -x "$p" ]] && { printf '%s' "$p"; return 0; }
    done
    for p in qdbus6 qdbus-qt6 qdbus; do
        command -v "$p" 2>/dev/null && return 0
    done
    return 1
}

qt_ver() {
    local libdir="$1" f matches
    shopt -s nullglob
    matches=("$libdir"/libQt6Core.so.6.*.*)
    shopt -u nullglob
    [[ ${#matches[@]} -gt 0 ]] || return 0
    f="${matches[0]##*/}"
    printf '%s' "${f#libQt6Core.so.}"
}

list_matching_libs() {
    local pattern="$1" out="" f
    shopt -s nullglob
    for f in $pattern; do
        out+="${out:+,}${f##*/}"
    done
    shopt -u nullglob
    printf '%s' "${out:-none}"
}

# Verify shared-library links across core binaries and Union plugins
check_links() {
    local prefix="$1" ldpath="$2" fail=0 f errs
    for f in \
        "$prefix/bin/kwin_wayland" \
        "$prefix/bin/kwin_wayland_wrapper" \
        "$prefix/bin/plasmashell" \
        "$prefix/bin/startplasma-wayland" \
        "$prefix/bin/systemsettings" \
        "$prefix/bin/dolphin" \
        "$prefix/bin/krunner" \
        "$prefix/bin/kded6" \
        "$prefix/lib/libkwin.so.6" \
        "$prefix/lib/libUnion.so.6" \
        "$prefix/lib/plugins/styles/UnionWidgetsStyle.so" \
        "$prefix/lib/plugins/union/"*.so
    do
        [[ -e "$f" ]] || continue
        errs="$(LC_ALL=C LD_LIBRARY_PATH="$ldpath" ldd -r "$f" 2>&1 | grep -E 'not found|undefined symbol' || true)"
        if [[ -n "$errs" ]]; then
            warn "Link issues in $f:"
            printf '%s\n' "$errs" >&2
            fail=1
        else
            ok "$f"
        fi
    done
    return "$fail"
}

# Install and enable the notify-only systemd user timer
enable_auto_check() {
    command -v systemctl >/dev/null 2>&1 || die "systemctl is required for --enable-auto-check."
    command -v curl >/dev/null 2>&1 || die "curl is required for --enable-auto-check."
    mkdir -p "$DATA_DIR" "$SYSTEMD_USER_DIR" "$CACHE_DIR"

    # Guard against curl | bash where $0 can resolve to /usr/bin/bash
    local self_src="${BASH_SOURCE[0]:-}"
    if [[ -n "$self_src" && -f "$self_src" && "$self_src" != /dev/fd/* ]]; then
        install -m 755 "$(readlink -f "$self_src")" "$DATA_DIR/install.sh"
    else
        curl -fsSL -o "$DATA_DIR/install.sh" \
            "https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh"
        chmod 755 "$DATA_DIR/install.sh"
    fi

    cat > "$SYSTEMD_USER_DIR/${TIMER_NAME}.service" <<EOF
[Unit]
Description=Check for new Tokamak desktop builds
After=network-online.target

[Service]
Type=oneshot
ExecStart=$DATA_DIR/install.sh --check --notify
EOF

    cat > "$SYSTEMD_USER_DIR/${TIMER_NAME}.timer" <<EOF
[Unit]
Description=Periodically check for new Tokamak desktop builds

[Timer]
OnStartupSec=2min
OnUnitActiveSec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl --user daemon-reload
    systemctl --user enable --now "${TIMER_NAME}.timer"
    ok "Enabled ${TIMER_NAME}.timer (checks 2 min after login and every 6 hours)."
    log "Notifications only (no background downloads). Run '$DATA_DIR/install.sh --update' when notified."
}

# --- Timer enable / disable ---------------------------------------------------
if [[ "$MODE" == "enable-timer" ]]; then
    enable_auto_check
    exit 0
fi

if [[ "$MODE" == "disable-timer" ]]; then
    command -v systemctl >/dev/null 2>&1 && systemctl --user disable --now "${TIMER_NAME}.timer" >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_USER_DIR/${TIMER_NAME}.service" "$SYSTEMD_USER_DIR/${TIMER_NAME}.timer"
    rm -rf "$DATA_DIR"
    command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload || true
    ok "Disabled and removed ${TIMER_NAME}.timer."
    exit 0
fi

# --- Verify mode (read-only) --------------------------------------------------
if [[ "$MODE" == "verify" ]]; then
    VFAIL=0
    log "Verifying Tokamak installation..."

    if [[ ! -d /opt/tokamak ]]; then
        warn "/opt/tokamak is not installed."
        exit 1
    fi
    ok "/opt/tokamak exists"

    if [[ -f "$STATE_FILE" ]]; then
        log "Installed build state:"
        sed 's/^/    /' "$STATE_FILE"
    else
        warn "No .tokamak-session-state found (run --update once to record checksum)."
    fi

    DESKTOP_ENTRY="/usr/share/wayland-sessions/tokamak.desktop"
    if [[ -f "$DESKTOP_ENTRY" ]] && grep -q '^Exec=/opt/tokamak/libexec/tokamak-session$' "$DESKTOP_ENTRY"; then
        ok "$DESKTOP_ENTRY"
    else
        warn "Missing or unexpected $DESKTOP_ENTRY"
        VFAIL=1
    fi

    if [[ -x /opt/tokamak/libexec/tokamak-session ]]; then
        ok "/opt/tokamak/libexec/tokamak-session is executable"
        DBUS_REF="$(grep -oE '/[^[:space:]]*plasma-dbus-run-session-if-needed' /opt/tokamak/libexec/tokamak-session | head -n 1 || true)"
        if [[ -n "$DBUS_REF" && -x "$DBUS_REF" ]]; then
            ok "Session D-Bus helper exists: $DBUS_REF"
        else
            warn "Missing session D-Bus helper referenced by tokamak-session: ${DBUS_REF:-unknown}"
            warn "Re-run install.sh with the latest version (or install plasma-workspace)."
            VFAIL=1
        fi
    else
        warn "/opt/tokamak/libexec/tokamak-session is missing or not executable"
        VFAIL=1
    fi

    if [[ -d /opt/tokamak/share/union/styles/tokamak ]]; then
        ok "Tokamak Union style present (/opt/tokamak/share/union/styles/tokamak)"
    else
        warn "Tokamak Union style missing (/opt/tokamak/share/union/styles/tokamak)"
        VFAIL=1
    fi

    HOST_LIBDIR="$(detect_host_libdir)"
    TK_QT="$(qt_ver /opt/tokamak/lib)"
    HOST_QT="$(qt_ver "$HOST_LIBDIR")"
    if [[ -n "$TK_QT" && -n "$HOST_QT" && "$TK_QT" == "$HOST_QT" ]]; then
        ok "Qt version match: Tokamak $TK_QT == Host $HOST_QT ($HOST_LIBDIR)"
    else
        warn "Qt version mismatch (Tokamak: ${TK_QT:-unknown}, Host: ${HOST_QT:-unknown} in $HOST_LIBDIR)"
        VFAIL=1
    fi

    log "Checking core binary and Union plugin links..."
    command -v ldd >/dev/null 2>&1 || die "Required command not found: ldd"
    check_links /opt/tokamak /opt/tokamak/lib || VFAIL=1

    log "Checking user-space theme assets and overrides..."
    for asset in \
        "$USER_DATA_DIR/icons/tokamak" \
        "$USER_DATA_DIR/plasma/desktoptheme/union" \
        "$USER_DATA_DIR/union/styles/tokamak"
    do
        [[ -e "$asset" ]] && ok "$asset" || warn "Missing user asset (skipped with --no-user-assets): $asset"
    done

    if [[ -f "$USER_DATA_DIR/color-schemes/TokamakDark.colors" || -f "$USER_DATA_DIR/color-schemes/TokamakLight.colors" ]]; then
        ok "$USER_DATA_DIR/color-schemes/Tokamak*.colors"
    else
        warn "Missing Tokamak color schemes in $USER_DATA_DIR/color-schemes/"
    fi

    if [[ -d "$USER_DATA_DIR/plasma/look-and-feel/org.kde.tokamakdark.desktop" || -d "$USER_DATA_DIR/plasma/look-and-feel/org.kde.tokamak.desktop" ]]; then
        ok "$USER_DATA_DIR/plasma/look-and-feel/org.kde.tokamak*.desktop"
    else
        warn "Missing Tokamak Look-and-Feel packages in $USER_DATA_DIR/plasma/look-and-feel/"
    fi

    if [[ -d "$USER_DATA_DIR/plasma/shells/org.kde.plasma.desktop" ]]; then
        warn "Shadowing shell override detected: $USER_DATA_DIR/plasma/shells/org.kde.plasma.desktop"
        warn "This can override Tokamak's Panel.qml and break fullscreen panel hiding."
    else
        ok "No shadowing shell override in $USER_DATA_DIR/plasma/shells/"
    fi

    if [[ "${TOKAMAK:-0}" == "1" ]]; then
        log "Live Tokamak session detected; checking running processes..."
        for proc in kwin_wayland plasmashell; do
            pid="$(pidof "$proc" 2>/dev/null | awk '{print $1}' || true)"
            if [[ -n "$pid" ]]; then
                exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
                if [[ "$exe" == /opt/tokamak/* ]]; then
                    ok "$proc running from $exe"
                else
                    warn "$proc running from $exe (expected /opt/tokamak/...)"
                    VFAIL=1
                fi
            fi
        done
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl --user is-enabled "${TIMER_NAME}.timer" >/dev/null 2>&1; then
            ok "Update-check timer: enabled"
        else
            log "Update-check timer: disabled (enable with --enable-auto-check)"
        fi
    fi

    if [[ "$VFAIL" -eq 0 ]]; then
        ok "Verification passed."
        exit 0
    fi
    warn "Verification found one or more issues above."
    exit 1
fi

# --- Debug report mode (read-only, redacted Markdown) -------------------------
if [[ "$MODE" == "report" ]]; then
    redact() {
        local u
        u="$(id -un 2>/dev/null || true)"
        python3 -c '
import sys
home, user = sys.argv[1], sys.argv[2]
data = sys.stdin.read()
if home:
    data = data.replace(home, "~")
if user:
    data = data.replace(f"/home/{user}", "~").replace(f"user/{user}", "user/<user>")
    data = data.replace(f"User={user}", "User=<user>")
sys.stdout.write(data)
' "$HOME" "$u"
    }

    HOST_LIBDIR="$(detect_host_libdir)"
    HOST_QT_R="$(qt_ver "$HOST_LIBDIR")"
    TK_QT_R="$(qt_ver /opt/tokamak/lib)"
    {
        echo "## tokamak-session debug report"
        echo ""
        echo "### System"
        echo '```text'
        [[ -r /etc/os-release ]] && grep -E '^(PRETTY_NAME|ID|VERSION_ID)=' /etc/os-release || true
        echo "kernel=$(uname -r)"
        echo "arch=$(uname -m)"
        if grep -qw erofs /proc/filesystems 2>/dev/null; then
            echo "erofs=loaded"
        elif command -v modinfo >/dev/null 2>&1 && modinfo erofs >/dev/null 2>&1; then
            echo "erofs=module-available"
        else
            echo "erofs=missing"
        fi
        echo "session_type=${XDG_SESSION_TYPE:-unknown}"
        echo "desktop_session=${DESKTOP_SESSION:-unknown}"
        echo "locale=${LC_ALL:-${LANG:-unset}}"
        echo "selinux=$(command -v getenforce >/dev/null 2>&1 && getenforce 2>/dev/null || echo unavailable)"
        echo "TOKAMAK=${TOKAMAK:-0}"
        echo "host_libdir=$HOST_LIBDIR"
        echo "host_qt=${HOST_QT_R:-unknown}"
        echo "plasma_dbus_helper=$(find_plasma_dbus_helper || echo MISSING)"
        echo "qdbus_bin=$(find_qdbus || echo MISSING)"
        echo '```'
        echo ""

        echo "### Tokamak Install"
        echo '```text'
        if [[ -d /opt/tokamak ]]; then
            echo "opt_tokamak=present"
            if [[ -f "$STATE_FILE" ]]; then
                echo "--- .tokamak-session-state ---"
                cat "$STATE_FILE"
            else
                echo "state_file=missing"
            fi
            echo "tokamak_qt=${TK_QT_R:-unknown}"
            echo "tokamak_style=$(test -d /opt/tokamak/share/union/styles/tokamak && echo present || echo missing)"
            echo "bundled_kglobalacceld=$(list_matching_libs '/opt/tokamak/lib/libKGlobalAccelD.so.*.*')"
            echo "bundled_kconfigwidgets=$(list_matching_libs '/opt/tokamak/lib/libKF6ConfigWidgets.so.6.*.*')"
            if [[ -f /opt/tokamak/libexec/tokamak-session ]]; then
                echo "tokamak_session_helper=$(grep -oE '/[^[:space:]]*plasma-dbus-run-session-if-needed' /opt/tokamak/libexec/tokamak-session | head -n 1 || echo none)"
            fi
        else
            echo "opt_tokamak=missing"
        fi
        echo "pending_new=$(test -d /opt/tokamak.new && echo yes || echo no)"
        echo "pending_old=$(test -d /opt/tokamak.old && echo yes || echo no)"
        if [[ -f /usr/share/wayland-sessions/tokamak.desktop ]]; then
            echo "desktop_entry=present ($(grep '^Exec=' /usr/share/wayland-sessions/tokamak.desktop | head -n1))"
        else
            echo "desktop_entry=missing"
        fi
        echo "shadow_shell_override=$(test -d "$USER_DATA_DIR/plasma/shells/org.kde.plasma.desktop" && echo YES_WARNING || echo no)"
        if [[ "${TOKAMAK:-0}" == "1" ]]; then
            for proc in kwin_wayland plasmashell; do
                pid="$(pidof "$proc" 2>/dev/null | awk '{print $1}' || true)"
                [[ -n "$pid" ]] && echo "running_${proc}=$(readlink "/proc/$pid/exe" 2>/dev/null || echo unknown)"
            done
        fi
        echo '```'
        echo ""

        echo "### Tools"
        echo '```text'
        for t in bash python3 curl sha256sum udisksctl ldd nm systemd-run loginctl runuser qdbus6 qdbus-qt6 notify-send restorecon sudo pkexec kreadconfig6; do
            command -v "$t" >/dev/null 2>&1 && echo "$t=ok" || echo "$t=MISSING"
        done
        echo '```'
        echo ""

        echo "### Relevant Config (safe keys only)"
        echo '```text'
        if command -v kreadconfig6 >/dev/null 2>&1; then
            echo "widgetStyle=$(kreadconfig6 --file kdeglobals --group KDE --key widgetStyle)"
            echo "unionStyle=$(kreadconfig6 --file kdeglobals --group KDE --key unionStyle)"
            echo "ColorScheme=$(kreadconfig6 --file kdeglobals --group General --key ColorScheme)"
            echo "accentColorFromWallpaper=$(kreadconfig6 --file kdeglobals --group General --key accentColorFromWallpaper)"
            echo "Icons.Theme=$(kreadconfig6 --file kdeglobals --group Icons --key Theme)"
            echo "plasmarc.Theme=$(kreadconfig6 --file plasmarc --group Theme --key name)"
            echo "kdecoration2.library=$(kreadconfig6 --file kwinrc --group org.kde.kdecoration2 --key library)"
            echo "Plugins.morphEnabled=$(kreadconfig6 --file kwinrc --group Plugins --key morphEnabled)"
            echo "ScreenEdges.RemainActiveOnFullscreen=$(kreadconfig6 --file kwinrc --group ScreenEdges --key RemainActiveOnFullscreen)"
            echo "TabBox.LayoutName=$(kreadconfig6 --file kwinrc --group TabBox --key LayoutName)"
        else
            echo "kreadconfig6=missing"
        fi
        command -v systemctl >/dev/null 2>&1 && echo "update_timer=$(systemctl --user is-enabled "${TIMER_NAME}.timer" 2>/dev/null || echo disabled)"
        echo '```'
        echo ""

        echo "### Link Check"
        echo '```text'
        if [[ -d /opt/tokamak ]] && command -v ldd >/dev/null 2>&1; then
            check_links /opt/tokamak /opt/tokamak/lib 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' || true
        else
            echo "skipped (missing /opt/tokamak or ldd)"
        fi
        echo '```'
        echo ""

        echo "### Recent Logs"
        echo '```text'
        if [[ -r /var/log/tokamak-session-swap.log ]]; then
            echo "--- /var/log/tokamak-session-swap.log (tail 30) ---"
            tail -n 30 /var/log/tokamak-session-swap.log
        else
            echo "--- /var/log/tokamak-session-swap.log: not present ---"
        fi
        if command -v journalctl >/dev/null 2>&1; then
            echo "--- tokamak-update-check.service (tail 15) ---"
            journalctl --user -u "${TIMER_NAME}.service" -n 15 --no-pager 2>/dev/null || echo "(unavailable)"
        fi
        echo '```'
    } | redact
    exit 0
fi

# --- Check mode (read-only) ---------------------------------------------------
if [[ "$MODE" == "check" ]]; then
    fetch_remote_meta
    LOCAL_VERSION="$(read_state version)"
    LOCAL_BUILT="$(read_state built)"
    LOCAL_SHA256="$(read_state sha256)"

    log "Latest upstream build: $REMOTE_VERSION (built $REMOTE_BUILT, ${REMOTE_FIXES} fixes, ~${REMOTE_RAW_MB} MB .raw)"
    log "Latest .raw SHA-256:   $REMOTE_SHA256"

    if [[ ! -d /opt/tokamak ]]; then
        log "Status: Tokamak is not installed yet."
        exit 0
    fi

    if [[ -n "$LOCAL_SHA256" && "$LOCAL_SHA256" == "$REMOTE_SHA256" ]]; then
        ok "Up to date (installed $LOCAL_VERSION, built $LOCAL_BUILT)."
        exit 0
    fi

    if [[ -n "$LOCAL_SHA256" ]]; then
        warn "Tokamak update available: $REMOTE_VERSION (built $REMOTE_BUILT, ${REMOTE_FIXES} fixes, ~${REMOTE_RAW_MB} MB). Previously: $LOCAL_VERSION ($LOCAL_BUILT)."
    else
        warn "Tokamak build $REMOTE_VERSION is available (~${REMOTE_RAW_MB} MB, built $REMOTE_BUILT, ${REMOTE_FIXES} fixes). Installed copy has no recorded checksum yet."
    fi
    log "To update: install.sh --update"

    if [[ "$NOTIFY" -eq 1 ]] && command -v notify-send >/dev/null 2>&1; then
        mkdir -p "$CACHE_DIR"
        NOTIFIED_FILE="$CACHE_DIR/last-notified-sha256"
        LAST_NOTIFIED=""
        [[ -f "$NOTIFIED_FILE" ]] && LAST_NOTIFIED="$(cat "$NOTIFIED_FILE" 2>/dev/null || true)"
        if [[ "$LAST_NOTIFIED" != "$REMOTE_SHA256" ]]; then
            notify-send -a "Tokamak Session" -i system-software-update \
                "Tokamak update available ($REMOTE_VERSION)" \
                "Built ${REMOTE_BUILT} · ${REMOTE_FIXES} fixes · ~${REMOTE_RAW_MB} MB\nRun: ${DATA_DIR}/install.sh --update" || true
            printf '%s\n' "$REMOTE_SHA256" > "$NOTIFIED_FILE"
        fi
    fi
    exit 0
fi

# --- Update mode (download standalone tokamak_<version>.raw) ------------------
META_VERSION=""
META_BUILT=""
META_FIXES=""
META_SHA256=""
META_SOURCE="local"

if [[ "$MODE" == "update" ]]; then
    for cmd in curl sha256sum; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
    fetch_remote_meta

    META_VERSION="$REMOTE_VERSION"
    META_BUILT="$REMOTE_BUILT"
    META_FIXES="$REMOTE_FIXES"
    META_SHA256="$REMOTE_SHA256"
    META_SOURCE="raw"

    LOCAL_SHA256="$(read_state sha256)"
    log "Latest upstream build: $REMOTE_VERSION (built $REMOTE_BUILT, ${REMOTE_FIXES} fixes, ~${REMOTE_RAW_MB} MB .raw)"

    if [[ "$FORCE" -ne 1 && "$DRY_RUN" -ne 1 && -n "$LOCAL_SHA256" && "$LOCAL_SHA256" == "$REMOTE_SHA256" ]]; then
        ok "Already up to date ($REMOTE_VERSION, built $REMOTE_BUILT). Use --force to reinstall."
        exit 0
    fi

    mkdir -p "$CACHE_DIR"
    CACHED_RAW="$CACHE_DIR/tokamak_${REMOTE_VERSION}.raw"
    PART_RAW="${CACHED_RAW}.part"

    NEED_DL=1
    if [[ -f "$CACHED_RAW" ]]; then
        log "Found cached $CACHED_RAW; verifying SHA-256..."
        CUR_SHA="$(sha256sum "$CACHED_RAW" | awk '{print $1}')"
        if [[ "$CUR_SHA" == "$REMOTE_SHA256" ]]; then
            ok "Cached .raw matches expected SHA-256; skipping download."
            NEED_DL=0
        else
            warn "Cached .raw checksum mismatch; re-downloading."
            rm -f "$CACHED_RAW"
        fi
    fi

    if [[ "$NEED_DL" -eq 1 ]]; then
        find "$CACHE_DIR" -maxdepth 1 -type f -name 'tokamak_*.raw' ! -name "tokamak_${REMOTE_VERSION}.raw" -delete 2>/dev/null || true
        log "Downloading tokamak_${REMOTE_VERSION}.raw (~${REMOTE_RAW_MB} MB)..."
        curl -fL --progress-bar -o "$PART_RAW" "$REMOTE_RAW_URL" || { rm -f "$PART_RAW"; die "Download failed: $REMOTE_RAW_URL"; }
        log "Verifying SHA-256..."
        DL_SHA="$(sha256sum "$PART_RAW" | awk '{print $1}')"
        if [[ "$DL_SHA" != "$REMOTE_SHA256" ]]; then
            rm -f "$PART_RAW"
            die "SHA-256 mismatch! Expected $REMOTE_SHA256, got $DL_SHA"
        fi
        mv -f "$PART_RAW" "$CACHED_RAW"
        ok "Verified tokamak_${REMOTE_VERSION}.raw."
    fi

    INPUT_PATH="$CACHED_RAW"
fi

# --- Locate and mount image ---------------------------------------------------
for cmd in python3 udisksctl ldd readlink; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

if [[ -z "$INPUT_PATH" ]]; then
    shopt -s nullglob
    matches=("$HOME"/Downloads/tokamak*.raw "$HOME"/Downloads/tokamak*.iso)
    shopt -u nullglob
    [[ ${#matches[@]} -eq 0 ]] && die "No Tokamak .raw or .iso found in ~/Downloads/. Run with --update or pass a path."
    [[ ${#matches[@]} -gt 1 ]] && die "Multiple Tokamak files found in ~/Downloads. Please pass one path explicitly."
    INPUT_PATH="${matches[0]}"
fi

[[ -f "$INPUT_PATH" ]] || die "File not found: $INPUT_PATH"
INPUT_PATH="$(readlink -f "$INPUT_PATH")"

IMG_TYPE="$(python3 - "$INPUT_PATH" <<'PY'
import sys
with open(sys.argv[1], "rb") as f:
    f.seek(512)
    gpt = f.read(8)
    f.seek(1024)
    erofs = f.read(4)
if gpt == b"EFI PART":
    print("iso")
elif erofs == b"\xe2\xe1\xf5\xe0":
    print("raw")
else:
    sys.exit("Unrecognized image format (expected GPT ISO or EROFS tokamak.raw)")
PY
)" || die "Failed to identify image type for $INPUT_PATH"

loop_attach() {
    local file="$1" offset="$2" size="$3" out dev
    if [[ -n "$offset" && -n "$size" ]]; then
        out="$(LC_ALL=C udisksctl loop-setup -r -o "$offset" -s "$size" --no-partition-scan -f "$file")"
    else
        out="$(LC_ALL=C udisksctl loop-setup -r --no-partition-scan -f "$file")"
    fi
    dev="$(printf '%s\n' "$out" | sed -n 's/.* as \(\/dev\/loop[0-9]\+\).*/\1/p')"
    [[ -n "$dev" ]] || die "Failed to parse loop device from udisksctl output: $out"
    printf '%s' "$dev"
}

loop_mount() {
    local dev="$1" out mnt
    out="$(LC_ALL=C udisksctl mount -t erofs -o ro -b "$dev")"
    mnt="$(printf '%s\n' "$out" | sed -n 's/.* at \(.*\)$/\1/p')"
    [[ -n "$mnt" && -d "$mnt" ]] || die "Failed to parse mount point from udisksctl output: $out"
    printf '%s' "$mnt"
}

if [[ "$IMG_TYPE" == "iso" ]]; then
    log "Using ISO: $INPUT_PATH"
    log "Reading GPT partition table..."
    PART_INFO="$(python3 - "$INPUT_PATH" <<'PY'
import struct, sys

sector = 512
with open(sys.argv[1], "rb") as f:
    f.seek(sector)
    hdr = f.read(92)
    if len(hdr) < 92 or hdr[:8] != b"EFI PART":
        sys.exit("Not a valid GPT image (missing EFI PART header)")
    part_lba = struct.unpack_from("<Q", hdr, 72)[0]
    num_entries = struct.unpack_from("<I", hdr, 80)[0]
    entry_size = struct.unpack_from("<I", hdr, 84)[0]
    f.seek(part_lba * sector)
    for _ in range(num_entries):
        entry = f.read(entry_size)
        if len(entry) < 128:
            break
        if entry[:16] == b"\x00" * 16:
            continue
        first_lba, last_lba = struct.unpack_from("<QQ", entry, 32)
        name = entry[56:128].decode("utf-16le").rstrip("\x00")
        print(f"{name}\t{first_lba * sector}\t{(last_lba - first_lba + 1) * sector}")
PY
)" || die "Failed to parse GPT partitions inside ISO."

    BASE_OFFSET="" BASE_SIZE=""
    EXT_OFFSET="" EXT_SIZE=""
    while IFS=$'\t' read -r pname poff psize; do
        case "$pname" in
            *KDELinuxLiveExt*) EXT_OFFSET="$poff"; EXT_SIZE="$psize" ;;
            *KDELinuxLive*)    BASE_OFFSET="$poff"; BASE_SIZE="$psize" ;;
        esac
    done <<< "$PART_INFO"

    [[ -n "$BASE_OFFSET" && -n "$BASE_SIZE" ]] || die "Could not locate KDELinuxLive partition inside ISO."
    [[ -n "$EXT_OFFSET" && -n "$EXT_SIZE" ]]   || die "Could not locate KDELinuxLiveExt partition inside ISO."

    log "Mounting ISO partitions read-only..."
    BASE_LOOP="$(loop_attach "$INPUT_PATH" "$BASE_OFFSET" "$BASE_SIZE")"
    BASE_MNT="$(loop_mount "$BASE_LOOP")"
    EXT_LOOP="$(loop_attach "$INPUT_PATH" "$EXT_OFFSET" "$EXT_SIZE")"
    EXT_MNT="$(loop_mount "$EXT_LOOP")"

    RAW_FILE="$EXT_MNT/usr/share/tokamak/tokamak.raw"
    [[ -f "$RAW_FILE" ]] || die "tokamak.raw not found inside KDELinuxLiveExt ($RAW_FILE)"
    RAW_LOOP="$(loop_attach "$RAW_FILE" "" "")"
    RAW_MNT="$(loop_mount "$RAW_LOOP")"
    [[ -z "$META_SOURCE" || "$META_SOURCE" == "local" ]] && META_SOURCE="iso"
else
    log "Using standalone Tokamak image: $INPUT_PATH"
    log "Mounting EROFS image read-only..."
    RAW_LOOP="$(loop_attach "$INPUT_PATH" "" "")"
    RAW_MNT="$(loop_mount "$RAW_LOOP")"
    [[ -z "$META_SHA256" ]] && META_SHA256="$(sha256sum "$INPUT_PATH" | awk '{print $1}')"
    [[ "$META_SOURCE" == "local" ]] && META_SOURCE="raw"
fi

TK_SRC="$RAW_MNT/opt/tokamak"
DESKTOP_SRC="$RAW_MNT/usr/share/wayland-sessions/tokamak.desktop"
[[ -d "$TK_SRC" ]]      || die "Missing $TK_SRC inside tokamak.raw"
[[ -f "$DESKTOP_SRC" ]] || die "Missing $DESKTOP_SRC inside tokamak.raw"

if [[ -d "$TK_SRC/share/union/styles/tokamak" ]]; then
    log "Tokamak visual style: included in this build."
else
    warn "Tokamak visual style (share/union/styles/tokamak) was NOT found in this build."
fi

# --- Qt version and isolated shim checks --------------------------------------
HOST_LIBDIR="$(detect_host_libdir)"
if [[ -n "$BASE_MNT" ]]; then
    PKG_QT="$(qt_ver "$BASE_MNT/usr/lib")"
    [[ -z "$PKG_QT" ]] && PKG_QT="$(qt_ver "$BASE_MNT/usr/lib/x86_64-linux-gnu")"
    [[ -z "$PKG_QT" ]] && PKG_QT="$(qt_ver "$BASE_MNT/usr/lib64")"
else
    PKG_QT="$(qt_ver "$TK_SRC/lib")"
fi
HOST_QT="$(qt_ver "$HOST_LIBDIR")"
log "Qt version — Tokamak: ${PKG_QT:-unknown}, Host: ${HOST_QT:-unknown} ($HOST_LIBDIR)"

if [[ -n "$PKG_QT" && -n "$HOST_QT" && "$PKG_QT" != "$HOST_QT" ]]; then
    warn "Qt version mismatch (Tokamak uses $PKG_QT, host uses $HOST_QT)."
    warn "Tokamak binaries in /opt/tokamak are built against Qt $PKG_QT and may fail to launch."
    if [[ "$FORCE" -ne 1 && "$DRY_RUN" -ne 1 ]]; then
        if [[ -t 0 ]]; then
            read -r -p "Continue anyway? [y/N] " ans
            [[ "$ans" =~ ^[Yy]$ ]] || die "Aborted due to Qt mismatch. Re-run with --force to override."
        else
            die "Qt mismatch in non-interactive mode. Re-run with --force to override."
        fi
    fi
fi

# Isolated shim check: never overwrite a copy already bundled inside $TK_SRC/lib/.
# Picks from the ISO base image when available, or preserves an existing shim in /opt/tokamak/lib/.
declare -a SHIM_SRCS=()
declare -a SHIM_NAMES=()
declare -a SHIM_SONAMES=()

check_shim() {
    local soname="$1" consumer="$2" glob_pat="$3"
    [[ -e "$TK_SRC/lib/$soname" ]] && {
        log "Build already bundles $soname inside /opt/tokamak/lib/; skipping shim."
        return 0
    }
    [[ -e "$consumer" ]] || return 0

    local src="" host_lib="" needed=0 undef_syms="" base_match=() host_match=()
    if [[ -n "$BASE_MNT" ]]; then
        shopt -s nullglob
        base_match=("$BASE_MNT"/usr/lib/${glob_pat} "$BASE_MNT"/usr/lib/x86_64-linux-gnu/${glob_pat} "$BASE_MNT"/usr/lib64/${glob_pat})
        shopt -u nullglob
        [[ ${#base_match[@]} -gt 0 ]] && src="${base_match[0]}"
    fi
    if [[ -z "$src" && -d /opt/tokamak/lib ]]; then
        shopt -s nullglob
        host_match=(/opt/tokamak/lib/${glob_pat})
        shopt -u nullglob
        [[ ${#host_match[@]} -gt 0 ]] && src="${host_match[0]}"
    fi

    host_lib="$(find_host_lib "$soname" || true)"
    if [[ -z "$host_lib" ]]; then
        needed=1
    elif command -v nm >/dev/null 2>&1 && [[ -n "$src" && -f "$src" ]]; then
        # Exact check: undefined consumer symbols that src defines and host_lib lacks
        undef_syms="$(comm -12 \
            <(LC_ALL=C nm -D -u "$consumer" 2>/dev/null | awk '{print $NF}' | sort -u) \
            <(LC_ALL=C nm -D --defined-only "$src" 2>/dev/null | awk '{print $NF}' | sort -u) \
            | comm -23 - <(LC_ALL=C nm -D --defined-only "$host_lib" 2>/dev/null | awk '{print $NF}' | sort -u) \
            | head -n 1 || true)"
        [[ -n "$undef_syms" ]] && needed=1
    else
        LC_ALL=C LD_LIBRARY_PATH="$TK_SRC/lib" ldd -r "$consumer" 2>&1 | grep -q 'undefined symbol:' && needed=1 || true
    fi

    [[ "$needed" -eq 1 ]] || return 0

    if [[ -n "$src" && -f "$src" ]]; then
        [[ -z "$BASE_MNT" ]] && log "Preserving existing isolated shim ${src##*/} from /opt/tokamak/lib/."
        SHIM_SRCS+=("$src")
        SHIM_NAMES+=("${src##*/}")
        SHIM_SONAMES+=("$soname")
        log "Will install isolated shim ${src##*/} into /opt/tokamak/lib/ (leaving host libs untouched)."
    else
        warn "${consumer##*/} needs a newer $soname, but none was found locally or in a base image. Use the full ISO instead."
    fi
}

check_shim "libKGlobalAccelD.so.0" "$TK_SRC/lib/libkwin.so.6" "libKGlobalAccelD.so.*.*"
check_shim "libKF6ConfigWidgets.so.6" "$TK_SRC/bin/dolphin" "libKF6ConfigWidgets.so.6.*.*"

LD_CHECK="$TK_SRC/lib"
if [[ "${#SHIM_SRCS[@]}" -gt 0 ]]; then
    TMP_SHIM_DIR="$(mktemp -d)"
    for i in "${!SHIM_SRCS[@]}"; do
        ln -sfn "${SHIM_SRCS[$i]}" "$TMP_SHIM_DIR/${SHIM_SONAMES[$i]}"
    done
    LD_CHECK="$TK_SRC/lib:$TMP_SHIM_DIR"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "Dry-run mode: checking core binary links (no files will be modified)..."
    check_links "$TK_SRC" "$LD_CHECK" || warn "Some link warnings occurred (check output above)."
    log "Dry run complete."
    exit 0
fi

log "Verifying core binary links..."
check_links "$TK_SRC" "$LD_CHECK" || warn "Some link warnings occurred (check output above)."

# --- Code generators for install / swap scripts -------------------------------
emit_state_cmds() {
    local target_dir="$1"
    printf 'cat > %s/.tokamak-session-state <<'\''STATEEOF'\''\n' "$(sh_quote "$target_dir")"
    printf 'version=%s\nbuilt=%s\nfixes_in=%s\nsha256=%s\nsource=%s\n' \
        "$META_VERSION" "$META_BUILT" "$META_FIXES" "$META_SHA256" "$META_SOURCE"
    printf 'STATEEOF\nchmod 644 %s/.tokamak-session-state\n' "$(sh_quote "$target_dir")"
}

# Detect host helper paths so tokamak-session works outside Arch (/usr/lib vs /usr/libexec, qdbus vs qdbus-qt6)
HOST_DBUS_HELPER="$(find_plasma_dbus_helper || true)"
if [[ -z "$HOST_DBUS_HELPER" ]]; then
    warn "plasma-dbus-run-session-if-needed not found on host; Tokamak login needs plasma-workspace."
elif [[ "$HOST_DBUS_HELPER" != "/usr/lib/plasma-dbus-run-session-if-needed" ]]; then
    log "Will patch tokamak-session to use $HOST_DBUS_HELPER."
fi
HOST_QDBUS="$(find_qdbus || true)"
if [[ -n "$HOST_QDBUS" && "$HOST_QDBUS" != "/usr/lib/qt6/bin/qdbus" ]]; then
    log "Will patch plasma-restoresession.service to use $HOST_QDBUS."
fi

emit_stage_new_cmds() {
    local i
    printf 'rm -rf /opt/tokamak.new /opt/tokamak.old\n'
    printf 'cp -a %s /opt/tokamak.new\n' "$(sh_quote "$TK_SRC")"
    printf 'chown -R root:root /opt/tokamak.new\n'
    printf 'chmod 755 /opt/tokamak.new/libexec/tokamak-session\n'
    if [[ -n "$HOST_DBUS_HELPER" && "$HOST_DBUS_HELPER" != "/usr/lib/plasma-dbus-run-session-if-needed" ]]; then
        printf 'python3 -c %s /opt/tokamak.new/libexec/tokamak-session /usr/lib/plasma-dbus-run-session-if-needed %s\n' \
            "$(sh_quote 'import sys; p,a,b=sys.argv[1:4]; s=open(p).read(); open(p,"w").write(s.replace(a,b))')" \
            "$(sh_quote "$HOST_DBUS_HELPER")"
    fi
    if [[ -n "$HOST_QDBUS" && "$HOST_QDBUS" != "/usr/lib/qt6/bin/qdbus" ]]; then
        printf 'if [ -f /opt/tokamak.new/lib/systemd/user/plasma-restoresession.service ]; then python3 -c %s /opt/tokamak.new/lib/systemd/user/plasma-restoresession.service /usr/lib/qt6/bin/qdbus %s; fi\n' \
            "$(sh_quote 'import sys; p,a,b=sys.argv[1:4]; s=open(p).read(); open(p,"w").write(s.replace(a,b))')" \
            "$(sh_quote "$HOST_QDBUS")"
    fi
    for i in "${!SHIM_SRCS[@]}"; do
        printf 'install -Dm755 %s /opt/tokamak.new/lib/%s\n' \
            "$(sh_quote "${SHIM_SRCS[$i]}")" "$(sh_quote "${SHIM_NAMES[$i]}")"
        printf 'ln -sfn %s /opt/tokamak.new/lib/%s\n' \
            "$(sh_quote "${SHIM_NAMES[$i]}")" "$(sh_quote "${SHIM_SONAMES[$i]}")"
    done
    emit_state_cmds "/opt/tokamak.new"
}

emit_selinux_relabel_cmds() {
    cat <<'SELINUXEOF'
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ] \
   && command -v restorecon >/dev/null 2>&1; then
    restorecon -RF /opt/tokamak /usr/share/wayland-sessions/tokamak.desktop >/dev/null 2>&1 || true
fi
SELINUXEOF
}

emit_user_assets_cmds() {
    local src_root="$1" target_data="$2" target_home="$3"
    printf 'set -eu\n'
    printf 'SRC_ROOT=%s\n' "$(sh_quote "$src_root")"
    printf 'TARGET_DATA=%s\n' "$(sh_quote "$target_data")"
    printf 'TARGET_HOME=%s\n' "$(sh_quote "$target_home")"
    cat <<'ASSETBODY'
mkdir -p "$TARGET_DATA/icons" \
         "$TARGET_DATA/color-schemes" \
         "$TARGET_DATA/plasma/desktoptheme" \
         "$TARGET_DATA/plasma/look-and-feel" \
         "$TARGET_DATA/union/styles"

copy_dir() {
    src="$1"
    dst="$2"
    [ -d "$src" ] || return 0
    rm -rf "$dst"
    cp -a "$src" "$dst"
    chmod -R u+w "$dst"
}

copy_dir "$SRC_ROOT/share/icons/tokamak" "$TARGET_DATA/icons/tokamak"
if [ -d "$TARGET_DATA/icons/tokamak" ]; then
    command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f "$TARGET_DATA/icons/tokamak" >/dev/null 2>&1 || true
fi
copy_dir "$SRC_ROOT/share/plasma/desktoptheme/union" "$TARGET_DATA/plasma/desktoptheme/union"

for f in "$SRC_ROOT"/share/color-schemes/Tokamak*.colors; do
    [ -f "$f" ] || continue
    cp -a "$f" "$TARGET_DATA/color-schemes/"
    chmod u+w "$TARGET_DATA/color-schemes/$(basename "$f")"
done
for d in "$SRC_ROOT"/share/plasma/look-and-feel/org.kde.tokamak*.desktop; do
    copy_dir "$d" "$TARGET_DATA/plasma/look-and-feel/$(basename "$d")"
done
for d in "$SRC_ROOT"/share/union/styles/tokamak*; do
    copy_dir "$d" "$TARGET_DATA/union/styles/$(basename "$d")"
done
HOME="$TARGET_HOME"
export HOME
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
ASSETBODY
}

# --- Live Tokamak session: stage & atomic swap on logout ----------------------
if [[ "${TOKAMAK:-0}" == "1" ]]; then
    warn "You are currently logged into the Tokamak session."
    if [[ -z "$STAGE_MODE" ]]; then
        if [[ -t 0 ]]; then
            printf '\nHow would you like to apply this update safely?\n'
            printf '  1) Stage now, log out immediately, and swap automatically (returns to login screen)\n'
            printf '  2) Stage now and swap automatically the next time you log out\n'
            printf '  3) Cancel (keep any downloaded file in cache)\n'
            read -r -p "Choose [1/2/3]: " choice
            case "$choice" in
                1) STAGE_MODE="logout" ;;
                2) STAGE_MODE="on-logout" ;;
                *) log "Cancelled. Log out to 'Plasma (Wayland)' and re-run install.sh when ready."; exit 0 ;;
            esac
        else
            warn "Refusing to overwrite /opt/tokamak inside a live Tokamak session."
            warn "Log out to 'Plasma (Wayland)', or re-run with --stage-logout / --stage-on-logout."
            exit 1
        fi
    fi

    command -v systemd-run >/dev/null 2>&1 || die "systemd-run is required for staged logout updates."
    command -v loginctl >/dev/null 2>&1 || die "loginctl is required for staged logout updates."

    SESSION_ID="${XDG_SESSION_ID:-}"
    if [[ -z "$SESSION_ID" ]]; then
        SESSION_ID="$(LC_ALL=C loginctl list-sessions --no-legend 2>/dev/null \
            | awk -v u="$(id -un)" '$3==u && $5!="closing" {print $1; exit}' || true)"
    fi
    [[ -n "$SESSION_ID" ]] || die "Could not determine your current loginctl session ID."

    TARGET_USER="$(id -un)"
    STAGE_SCRIPT="$(mktemp /tmp/tokamak-stage.XXXXXX.sh)"
    {
        printf '#!/bin/sh\nset -eu\n'
        printf 'systemctl stop tokamak-session-swap.service >/dev/null 2>&1 || true\n'
        printf 'systemctl reset-failed tokamak-session-swap.service >/dev/null 2>&1 || true\n'
        printf 'rm -f /run/tokamak-update-assets.sh /run/tokamak-desktop.staged\n'
        emit_stage_new_cmds
        printf 'install -Dm644 %s /run/tokamak-desktop.staged\n' "$(sh_quote "$DESKTOP_SRC")"

        if [[ "$COPY_USER_ASSETS" -eq 1 ]]; then
            printf 'cat > /run/tokamak-update-assets.sh <<'\''ASSETEOF'\''\n'
            emit_user_assets_cmds "/opt/tokamak" "$USER_DATA_DIR" "$HOME"
            printf 'ASSETEOF\nchmod 755 /run/tokamak-update-assets.sh\n'
        fi

        printf 'cat > /run/tokamak-apply-swap.sh <<'\''SWAPEOF'\''\n'
        printf '#!/bin/sh\nset -eu\n'
        printf 'SID=%s\n' "$(sh_quote "$SESSION_ID")"
        printf 'TARGET_USER=%s\n' "$(sh_quote "$TARGET_USER")"
        cat <<'SWAPBODY'
LOG=/var/log/tokamak-session-swap.log
exec >>"$LOG" 2>&1
echo "=== $(date -Iseconds) tokamak-session-swap started ==="
echo "Waiting for session $SID to exit..."
while loginctl show-session "$SID" >/dev/null 2>&1; do
    sleep 0.5
done
sleep 0.5
if [ -d /opt/tokamak.new ]; then
    rm -rf /opt/tokamak.old
    [ -d /opt/tokamak ] && mv /opt/tokamak /opt/tokamak.old
    if mv /opt/tokamak.new /opt/tokamak; then
        echo "Swapped /opt/tokamak.new -> /opt/tokamak"
        rm -rf /opt/tokamak.old
    else
        echo "ERROR: swap failed, rolling back"
        [ -d /opt/tokamak.old ] && mv /opt/tokamak.old /opt/tokamak
        exit 1
    fi
fi
if [ -f /run/tokamak-desktop.staged ]; then
    install -Dm644 /run/tokamak-desktop.staged /usr/share/wayland-sessions/tokamak.desktop
    rm -f /run/tokamak-desktop.staged
    echo "Updated /usr/share/wayland-sessions/tokamak.desktop"
fi
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ] \
   && command -v restorecon >/dev/null 2>&1; then
    restorecon -RF /opt/tokamak /usr/share/wayland-sessions/tokamak.desktop >/dev/null 2>&1 || true
    echo "Restored SELinux labels"
fi
if [ -f /run/tokamak-update-assets.sh ]; then
    if command -v runuser >/dev/null 2>&1; then
        if runuser -u "$TARGET_USER" -- /bin/sh /run/tokamak-update-assets.sh; then
            echo "Refreshed user assets for $TARGET_USER"
        else
            echo "WARN: user asset refresh returned non-zero"
        fi
    else
        echo "WARN: runuser not found; skipped user asset refresh"
    fi
    rm -f /run/tokamak-update-assets.sh
fi
echo "=== $(date -Iseconds) tokamak-session-swap finished ==="
rm -f /run/tokamak-apply-swap.sh
SWAPBODY
        printf 'SWAPEOF\nchmod 700 /run/tokamak-apply-swap.sh\n'
        printf 'systemd-run --unit=tokamak-session-swap --collect /bin/sh /run/tokamak-apply-swap.sh\n'
    } > "$STAGE_SCRIPT"
    chmod 755 "$STAGE_SCRIPT"

    log "Staging new build in /opt/tokamak.new and arming swap on logout (requires root once)..."
    run_privileged "$STAGE_SCRIPT"
    ok "Staged in /opt/tokamak.new — your running session is untouched."

    if [[ "$STAGE_MODE" == "logout" ]]; then
        log "Logging out now. Swap finishes in ~1 second once the session closes — log right back into Tokamak."
        sleep 1
        if [[ -n "$HOST_QDBUS" ]] && "$HOST_QDBUS" org.kde.Shutdown /Shutdown org.kde.Shutdown.logout >/dev/null 2>&1; then
            exit 0
        fi
        loginctl terminate-session "$SESSION_ID"
        exit 0
    fi

    ok "Armed! When you log out, /opt/tokamak will swap atomically (~1 second)."
    exit 0
fi

# --- Standard install (outside Tokamak session) -------------------------------
STAGE_SCRIPT="$(mktemp /tmp/tokamak-session-install.XXXXXX.sh)"
{
    printf '#!/bin/sh\nset -eu\n'
    emit_stage_new_cmds
    cat <<'SWAPINLINE'
[ -d /opt/tokamak ] && mv /opt/tokamak /opt/tokamak.old
if mv /opt/tokamak.new /opt/tokamak; then
    rm -rf /opt/tokamak.old
else
    [ -d /opt/tokamak.old ] && mv /opt/tokamak.old /opt/tokamak
    exit 1
fi
SWAPINLINE
    printf 'install -Dm644 %s /usr/share/wayland-sessions/tokamak.desktop\n' "$(sh_quote "$DESKTOP_SRC")"
    emit_selinux_relabel_cmds
} > "$STAGE_SCRIPT"
chmod 755 "$STAGE_SCRIPT"

log "Installing /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop (requires root)..."
run_privileged "$STAGE_SCRIPT"

if [[ "$COPY_USER_ASSETS" -eq 1 ]]; then
    log "Copying user-space theme assets to $USER_DATA_DIR/..."
    ASSET_SCRIPT="$(mktemp /tmp/tokamak-assets.XXXXXX.sh)"
    emit_user_assets_cmds "$TK_SRC" "$USER_DATA_DIR" "$HOME" > "$ASSET_SCRIPT"
    sh "$ASSET_SCRIPT"
    rm -f "$ASSET_SCRIPT"
    ASSET_SCRIPT=""
fi

log "Verifying installed /opt/tokamak binaries..."
if check_links /opt/tokamak /opt/tokamak/lib; then
    ok "All core Tokamak binaries and plugins resolved cleanly."
else
    warn "Some binaries reported link warnings (see above)."
fi

# Opt-in prompt for notify-only update checks (default OFF)
if [[ -t 0 ]] && command -v systemctl >/dev/null 2>&1 \
   && ! systemctl --user is-enabled "${TIMER_NAME}.timer" >/dev/null 2>&1; then
    printf '\n'
    read -r -p "Enable notify-only background update checks (login + every 6h, default No)? [y/N] " timer_ans
    [[ "$timer_ans" =~ ^[Yy]$ ]] && enable_auto_check
fi

cat <<'EOF'

Done! Next steps:
  1. Log out (no reboot required).
  2. Pick "Tokamak" on the login screen instead of "Plasma (Wayland)".
  3. Open System Settings -> Colors & Themes and apply "Tokamak" or "Tokamak Dark".

Check updates:   install.sh --check
Verify install:  install.sh --verify
Debug report:    install.sh --report
Update (~545MB): install.sh --update
Update timer:    install.sh --enable-auto-check / --disable-auto-check
Uninstall:       uninstall.sh
EOF
