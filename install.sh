#!/usr/bin/env bash
# tokamak-session: install and update the isolated /opt/tokamak Wayland session
# alongside your existing KDE Plasma installation without touching /usr.
#
# Does NOT redistribute any Tokamak or KDE binaries. Official downloads come from:
#   https://nicco.love/tokamak/#desktop
set -euo pipefail

DOWNLOAD_JSON_URL="https://nicco.love/tokamak/download.json"
R2_BASE_URL="https://pub-839752acc89245aba416d6ab3ea4aa2d.r2.dev"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tokamak-session"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/tokamak-session"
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
KEEP_MOUNT=0

BASE_LOOP=""
BASE_MNT=""
EXT_LOOP=""
EXT_MNT=""
RAW_LOOP=""
RAW_MNT=""
STAGE_SCRIPT=""
TMP_SHIM_DIR=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS] [PATH_TO_TOKAMAK_ISO_OR_RAW]

Installs or updates the self-contained /opt/tokamak desktop session and its
"Tokamak" login entry in /usr/share/wayland-sessions/tokamak.desktop from
either a Tokamak KDE Linux ISO (~8.5 GB) or the standalone Tokamak sysext
.raw image (~545 MB), leaving your stock Plasma session untouched.

If no path is passed in install mode, ~/Downloads/tokamak*.raw or
~/Downloads/tokamak*.iso is auto-detected.

Commands:
  --check                Check nicco.love/tokamak for a new build or rebuild (read-only)
  --verify               Verify installed /opt/tokamak, session entry, Qt ABI, links,
                         user assets, shadowing overrides, and live session status
  --report               Print a privacy-redacted Markdown debug report for bug reports
                         (redirect with: --report > tokamak-report.md)
  --update               Download the latest tokamak_<version>.raw (~545 MB), verify
                         SHA-256, and install it (stages for logout swap if inside Tokamak)
  --enable-auto-check    Enable a systemd user timer that checks for updates and sends
                         a desktop notification (default OFF; no background downloads)
  --disable-auto-check   Disable and remove the background update-check timer

Options:
  --dry-run              Inspect ISO/RAW, check compatibility & links without installing
  --force                Reinstall/continue even if already up to date or Qt differs
  --no-user-assets       Skip copying icons/colors/CSS/Look-and-Feel to ~/.local/share/
  --stage-logout         Inside a Tokamak session: stage update, log out now, auto-swap
  --stage-on-logout      Inside a Tokamak session: stage update, auto-swap on next logout
  --notify               With --check: send a desktop notification if an update is ready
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
            if [[ -n "$INPUT_PATH" ]]; then
                die "Multiple paths specified: '$INPUT_PATH' and '$1'"
            fi
            INPUT_PATH="$1"
            ;;
    esac
    shift
done

cleanup() {
    local rc=$?
    set +e
    [[ -n "$STAGE_SCRIPT" && -f "$STAGE_SCRIPT" ]] && rm -f "$STAGE_SCRIPT"
    [[ -n "$TMP_SHIM_DIR" && -d "$TMP_SHIM_DIR" ]] && rm -rf "$TMP_SHIM_DIR"
    if [[ "$KEEP_MOUNT" -eq 0 ]]; then
        if [[ -n "$RAW_LOOP" ]]; then
            udisksctl unmount -b "$RAW_LOOP" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$RAW_LOOP" >/dev/null 2>&1 || true
        fi
        if [[ -n "$EXT_LOOP" ]]; then
            udisksctl unmount -b "$EXT_LOOP" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$EXT_LOOP" >/dev/null 2>&1 || true
        fi
        if [[ -n "$BASE_LOOP" ]]; then
            udisksctl unmount -b "$BASE_LOOP" >/dev/null 2>&1 || true
            udisksctl loop-delete -b "$BASE_LOOP" >/dev/null 2>&1 || true
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT

run_privileged() {
    local script="$1"
    if [[ -t 0 || -t 1 ]] && command -v sudo >/dev/null 2>&1; then
        if ! sudo sh "$script"; then
            if command -v pkexec >/dev/null 2>&1; then
                pkexec sh "$script"
            else
                die "Privilege elevation failed."
            fi
        fi
    elif command -v pkexec >/dev/null 2>&1; then
        pkexec sh "$script"
    elif command -v sudo >/dev/null 2>&1; then
        sudo sh "$script"
    else
        die "Neither sudo nor pkexec is available."
    fi
}

# Read a key=value line from the installed state file (if present)
read_state() {
    local key="$1"
    [[ -f "$STATE_FILE" ]] || return 0
    sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1 || true
}

# Fetch latest version, built timestamp, fixes_in, raw URL, raw sha256, and raw size (MB)
fetch_remote_meta() {
    command -v curl >/dev/null 2>&1 || die "Required command not found: curl"
    command -v python3 >/dev/null 2>&1 || die "Required command not found: python3"

    local json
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

    local sha_line
    sha_line="$(curl -fsSL --max-time 20 "$REMOTE_SHA_URL")" || die "Failed to fetch $REMOTE_SHA_URL"
    REMOTE_SHA256="$(printf '%s\n' "$sha_line" | awk '{print $1}' | head -n 1)"
    [[ "$REMOTE_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Invalid SHA-256 received from $REMOTE_SHA_URL: $sha_line"

    REMOTE_RAW_BYTES="$(curl -fsSLI --max-time 20 "$REMOTE_RAW_URL" 2>/dev/null \
        | awk -F': ' 'tolower($1)=="content-length"{gsub(/\r/,"",$2); val=$2} END{print val}' || true)"
    if [[ "$REMOTE_RAW_BYTES" =~ ^[0-9]+$ ]]; then
        REMOTE_RAW_MB="$(( (REMOTE_RAW_BYTES + 524288) / 1048576 ))"
    else
        REMOTE_RAW_MB="?"
    fi
}

# Detect host library directory across Arch (/usr/lib), Fedora/openSUSE (/usr/lib64),
# and Debian/Ubuntu (/usr/lib/x86_64-linux-gnu).
detect_host_libdir() {
    local d
    for d in /usr/lib /usr/lib/x86_64-linux-gnu /usr/lib64; do
        if ls "$d"/libQt6Core.so.6.*.* >/dev/null 2>&1; then
            printf '%s' "$d"
            return 0
        fi
    done
    printf '/usr/lib'
}

find_host_lib() {
    local soname="$1" d
    for d in "$(detect_host_libdir)" /usr/lib/x86_64-linux-gnu /usr/lib64 /usr/lib; do
        if [[ -e "$d/$soname" ]]; then
            printf '%s' "$d/$soname"
            return 0
        fi
    done
    return 1
}

qt_ver() {
    local libdir="$1" f
    f="$(ls "$libdir"/libQt6Core.so.6.*.* 2>/dev/null | head -n 1 || true)"
    [[ -n "$f" ]] && basename "$f" | sed 's/^libQt6Core\.so\.//'
}

# Link check helper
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
        errs="$(LD_LIBRARY_PATH="$ldpath" ldd -r "$f" 2>&1 | grep -E 'not found|undefined symbol' || true)"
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

# Reusable helper to enable the notify-only systemd user timer
enable_auto_check() {
    command -v systemctl >/dev/null 2>&1 || die "systemctl is required for --enable-auto-check."
    command -v curl >/dev/null 2>&1 || die "curl is required for --enable-auto-check."
    mkdir -p "$DATA_DIR" "$SYSTEMD_USER_DIR" "$CACHE_DIR"

    # Copy script to a stable path so the timer keeps working even if run from curl/temp
    SELF_PATH="$(readlink -f "${BASH_SOURCE[0]:-$0}")"
    if [[ -f "$SELF_PATH" ]]; then
        install -m 755 "$SELF_PATH" "$DATA_DIR/install.sh"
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
    log "Notifications only — no background downloads. Run '$DATA_DIR/install.sh --update' when notified."
}

# --- Timer enable / disable ---------------------------------------------------
if [[ "$MODE" == "enable-timer" ]]; then
    enable_auto_check
    exit 0
fi

if [[ "$MODE" == "disable-timer" ]]; then
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now "${TIMER_NAME}.timer" >/dev/null 2>&1 || true
    fi
    rm -f "$SYSTEMD_USER_DIR/${TIMER_NAME}.service" "$SYSTEMD_USER_DIR/${TIMER_NAME}.timer"
    rm -rf "$DATA_DIR"
    command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload || true
    ok "Disabled and removed ${TIMER_NAME}.timer."
    exit 0
fi

# --- Verify mode (read-only, safe inside or outside Tokamak) ------------------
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
        warn "No .tokamak-session-state found (pre-updater install; run --update once to record checksum)."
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
        warn "Qt version mismatch — Tokamak: ${TK_QT:-unknown}, Host: ${HOST_QT:-unknown} ($HOST_LIBDIR)"
        VFAIL=1
    fi

    log "Checking core binary and Union plugin links..."
    command -v ldd >/dev/null 2>&1 || die "Required command not found: ldd"
    if ! check_links /opt/tokamak /opt/tokamak/lib; then
        VFAIL=1
    fi

    log "Checking user-space theme assets and overrides..."
    for asset in \
        "$HOME/.local/share/icons/tokamak" \
        "$HOME/.local/share/color-schemes/TokamakDark.colors" \
        "$HOME/.local/share/plasma/desktoptheme/union" \
        "$HOME/.local/share/plasma/look-and-feel/org.kde.tokamakdark.desktop" \
        "$HOME/.local/share/union/styles/tokamak"
    do
        if [[ -e "$asset" ]]; then
            ok "$asset"
        else
            warn "Missing user asset (run without --no-user-assets if desired): $asset"
        fi
    done

    if [[ -d "$HOME/.local/share/plasma/shells/org.kde.plasma.desktop" ]]; then
        warn "Shadowing shell override detected: $HOME/.local/share/plasma/shells/org.kde.plasma.desktop"
        warn "This can override Tokamak's Panel.qml and break fullscreen panel hiding."
    else
        ok "No shadowing shell override in ~/.local/share/plasma/shells/"
    fi

    if [[ "${TOKAMAK:-0}" == "1" ]]; then
        log "Live Tokamak session detected — checking running processes..."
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
            log "Update-check timer: disabled (enable anytime with --enable-auto-check)"
        fi
    fi

    if [[ "$VFAIL" -eq 0 ]]; then
        ok "Verification passed — Tokamak looks good to go!"
        exit 0
    else
        warn "Verification found one or more issues above."
        exit 1
    fi
fi

# --- Debug report mode (read-only, privacy-redacted Markdown) -----------------
if [[ "$MODE" == "report" ]]; then
    redact() {
        local u
        u="$(id -un 2>/dev/null || echo "")"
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
    {
        echo "## tokamak-session debug report"
        echo ""
        echo "### System"
        echo '```text'
        if [[ -r /etc/os-release ]]; then
            grep -E '^(PRETTY_NAME|ID|VERSION_ID)=' /etc/os-release || true
        fi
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
        echo "TOKAMAK=${TOKAMAK:-0}"
        echo "host_libdir=$HOST_LIBDIR"
        echo "host_qt=$(qt_ver "$HOST_LIBDIR" || echo unknown)"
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
            echo "tokamak_qt=$(qt_ver /opt/tokamak/lib || echo unknown)"
            echo "tokamak_style=$(test -d /opt/tokamak/share/union/styles/tokamak && echo present || echo missing)"
            echo "bundled_kglobalacceld=$(ls /opt/tokamak/lib/libKGlobalAccelD.so.*.* 2>/dev/null | xargs -r basename -a | paste -sd, - || echo none)"
            echo "bundled_kconfigwidgets=$(ls /opt/tokamak/lib/libKF6ConfigWidgets.so.6.*.* 2>/dev/null | xargs -r basename -a | paste -sd, - || echo none)"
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
        echo "shadow_shell_override=$(test -d "$HOME/.local/share/plasma/shells/org.kde.plasma.desktop" && echo YES_WARNING || echo no)"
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
        for t in bash python3 curl sha256sum udisksctl ldd nm systemd-run loginctl runuser notify-send sudo pkexec kreadconfig6; do
            if command -v "$t" >/dev/null 2>&1; then
                echo "$t=ok"
            else
                echo "$t=MISSING"
            fi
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
        if command -v systemctl >/dev/null 2>&1; then
            echo "update_timer=$(systemctl --user is-enabled "${TIMER_NAME}.timer" 2>/dev/null || echo disabled)"
        fi
        echo '```'
        echo ""

        echo "### Link Check"
        echo '```text'
        if [[ -d /opt/tokamak ]] && command -v ldd >/dev/null 2>&1; then
            # Strip ANSI color codes for clean Markdown paste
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

# --- Check mode (read-only, safe inside Tokamak) ------------------------------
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

    UPDATE_MSG=""
    if [[ -n "$LOCAL_SHA256" ]]; then
        UPDATE_MSG="Tokamak update available: $REMOTE_VERSION (built $REMOTE_BUILT, ${REMOTE_FIXES} fixes, ~${REMOTE_RAW_MB} MB). Previously: $LOCAL_VERSION ($LOCAL_BUILT)."
        warn "$UPDATE_MSG"
    else
        UPDATE_MSG="Tokamak build $REMOTE_VERSION is available (~${REMOTE_RAW_MB} MB, built $REMOTE_BUILT, ${REMOTE_FIXES} fixes). Installed copy has no recorded checksum yet."
        warn "$UPDATE_MSG"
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
        # Prune older cached .raw files so cache stays bounded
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

# Require helper commands
for cmd in python3 udisksctl ldd readlink; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

# Auto-detect local file if not passed
if [[ -z "$INPUT_PATH" ]]; then
    shopt -s nullglob
    matches=("$HOME"/Downloads/tokamak*.raw "$HOME"/Downloads/tokamak*.iso)
    shopt -u nullglob
    if [[ ${#matches[@]} -eq 0 ]]; then
        die "No Tokamak .raw or .iso found in ~/Downloads/. Run with --update to download the latest ~545 MB .raw, or pass a path."
    elif [[ ${#matches[@]} -gt 1 ]]; then
        die "Multiple Tokamak files found in ~/Downloads. Please specify which one to use as an argument."
    fi
    INPUT_PATH="${matches[0]}"
fi

[[ -f "$INPUT_PATH" ]] || die "File not found: $INPUT_PATH"
INPUT_PATH="$(readlink -f "$INPUT_PATH")"

# Detect image type: standalone EROFS (.raw) vs GPT ISO (.iso)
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
        out="$(udisksctl loop-setup -r -o "$offset" -s "$size" --no-partition-scan -f "$file")"
    else
        out="$(udisksctl loop-setup -r --no-partition-scan -f "$file")"
    fi
    dev="$(printf '%s\n' "$out" | sed -n 's/.* as \(\/dev\/loop[0-9]\+\).*/\1/p')"
    [[ -n "$dev" ]] || die "Failed to parse loop device from udisksctl output: $out"
    printf '%s' "$dev"
}

loop_mount() {
    local dev="$1" out mnt
    out="$(udisksctl mount -t erofs -o ro -b "$dev")"
    mnt="$(printf '%s\n' "$out" | sed -n 's/.* at \(.*\)$/\1/p')"
    [[ -n "$mnt" && -d "$mnt" ]] || die "Failed to parse mount point from udisksctl output: $out"
    printf '%s' "$mnt"
}

if [[ "$IMG_TYPE" == "iso" ]]; then
    log "Using ISO: $INPUT_PATH"
    log "Reading GPT partition table..."
    PART_INFO="$(python3 - "$INPUT_PATH" <<'PY'
import struct, sys

path = sys.argv[1]
sector = 512
with open(path, "rb") as f:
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
        type_guid = entry[:16]
        if type_guid == b"\x00" * 16:
            continue
        first_lba, last_lba = struct.unpack_from("<QQ", entry, 32)
        name = entry[56:128].decode("utf-16le").rstrip("\x00")
        offset = first_lba * sector
        size = (last_lba - first_lba + 1) * sector
        print(f"{name}\t{offset}\t{size}")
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

# Check Qt version compatibility (check base image if ISO, else bundled /opt/tokamak/lib)
HOST_LIBDIR="$(detect_host_libdir)"
if [[ -n "$BASE_MNT" ]]; then
    PKG_QT="$(qt_ver "$BASE_MNT/usr/lib")"
    [[ -z "$PKG_QT" ]] && PKG_QT="$(qt_ver "$BASE_MNT/usr/lib64")"
    [[ -z "$PKG_QT" ]] && PKG_QT="$(qt_ver "$BASE_MNT/usr/lib/x86_64-linux-gnu")"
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

# Generic isolated shim helper: never overwrite a library already bundled in $TK_SRC/lib/.
# When absent, check missing symbols against host /usr/lib/<soname>. If needed, take the
# matching copy from the ISO base image or (in .raw mode) preserve an existing shim in /opt/tokamak/lib/.
declare -a SHIM_SRCS=()
declare -a SHIM_NAMES=()
declare -a SHIM_SONAMES=()

check_shim() {
    local soname="$1" consumer="$2" sym_filter="$3" glob_pat="$4"
    [[ -e "$TK_SRC/lib/$soname" ]] && {
        log "Build already bundles $soname inside /opt/tokamak/lib/; skipping shim."
        return 0
    }
    [[ -e "$consumer" ]] || return 0

    local needed=0 host_lib=""
    host_lib="$(find_host_lib "$soname" || true)"
    if [[ -z "$host_lib" ]]; then
        needed=1
    elif command -v nm >/dev/null 2>&1; then
        local missing_sym
        missing_sym="$(comm -23 \
            <(nm -D -u "$consumer" 2>/dev/null | awk "/${sym_filter}/{print \$NF}" | sort -u) \
            <(nm -D --defined-only "$host_lib" 2>/dev/null | awk '{print $NF}' | sort -u) \
            | head -n 1 || true)"
        [[ -n "$missing_sym" ]] && needed=1
    else
        LD_LIBRARY_PATH="$TK_SRC/lib" ldd -r "$consumer" 2>&1 | grep -q "undefined symbol:.*${sym_filter}" && needed=1 || true
    fi

    [[ "$needed" -eq 1 ]] || return 0

    local src=""
    if [[ -n "$BASE_MNT" ]]; then
        src="$(ls "$BASE_MNT"/usr/lib/${glob_pat} "$BASE_MNT"/usr/lib64/${glob_pat} "$BASE_MNT"/usr/lib/x86_64-linux-gnu/${glob_pat} 2>/dev/null | head -n 1 || true)"
    fi
    if [[ -z "$src" && -d /opt/tokamak/lib ]]; then
        src="$(ls /opt/tokamak/lib/${glob_pat} 2>/dev/null | head -n 1 || true)"
        [[ -n "$src" ]] && log "Preserving existing isolated shim $(basename "$src") from /opt/tokamak/lib/."
    fi

    if [[ -n "$src" && -f "$src" ]]; then
        SHIM_SRCS+=("$src")
        SHIM_NAMES+=("$(basename "$src")")
        SHIM_SONAMES+=("$soname")
        log "Will install isolated shim $(basename "$src") into /opt/tokamak/lib/ (leaving host libs untouched)."
    else
        warn "$(basename "$consumer") needs a newer $soname, but none was found locally or in a base image. Use the full ISO instead."
    fi
}

check_shim "libKGlobalAccelD.so.0" "$TK_SRC/lib/libkwin.so.6" "KGlobalAccelD" "libKGlobalAccelD.so.*.*"
check_shim "libKF6ConfigWidgets.so.6" "$TK_SRC/bin/dolphin" "KHamburgerMenu" "libKF6ConfigWidgets.so.6.*.*"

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

# Verify links before staging/installing
log "Verifying core binary links..."
check_links "$TK_SRC" "$LD_CHECK" || warn "Some link warnings occurred (check output above)."

# POSIX single-quote helper (safe even under dash and with spaces in paths)
sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Helper snippet to copy user-space assets for a target home directory (no outer quotes needed)
emit_user_assets_cmds() {
    local src_root="$1" target_home="$2"
    printf 'set -eu\n'
    printf 'SRC_ROOT=%s\n' "$(sh_quote "$src_root")"
    printf 'TARGET_HOME=%s\n' "$(sh_quote "$target_home")"
    cat <<'ASSETBODY'
mkdir -p "$TARGET_HOME/.local/share/icons" \
         "$TARGET_HOME/.local/share/color-schemes" \
         "$TARGET_HOME/.local/share/plasma/desktoptheme" \
         "$TARGET_HOME/.local/share/plasma/look-and-feel" \
         "$TARGET_HOME/.local/share/union/styles"
if [ -d "$SRC_ROOT/share/icons/tokamak" ]; then
    rm -rf "$TARGET_HOME/.local/share/icons/tokamak"
    cp -a "$SRC_ROOT/share/icons/tokamak" "$TARGET_HOME/.local/share/icons/tokamak"
    chmod -R u+w "$TARGET_HOME/.local/share/icons/tokamak"
    command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f "$TARGET_HOME/.local/share/icons/tokamak" >/dev/null 2>&1 || true
fi
for f in "$SRC_ROOT"/share/color-schemes/Tokamak*.colors; do
    [ -f "$f" ] || continue
    cp -a "$f" "$TARGET_HOME/.local/share/color-schemes/"
    chmod u+w "$TARGET_HOME/.local/share/color-schemes/$(basename "$f")"
done
if [ -d "$SRC_ROOT/share/plasma/desktoptheme/union" ]; then
    rm -rf "$TARGET_HOME/.local/share/plasma/desktoptheme/union"
    cp -a "$SRC_ROOT/share/plasma/desktoptheme/union" "$TARGET_HOME/.local/share/plasma/desktoptheme/union"
    chmod -R u+w "$TARGET_HOME/.local/share/plasma/desktoptheme/union"
fi
for d in "$SRC_ROOT"/share/plasma/look-and-feel/org.kde.tokamak*.desktop; do
    [ -d "$d" ] || continue
    rm -rf "$TARGET_HOME/.local/share/plasma/look-and-feel/$(basename "$d")"
    cp -a "$d" "$TARGET_HOME/.local/share/plasma/look-and-feel/"
    chmod -R u+w "$TARGET_HOME/.local/share/plasma/look-and-feel/$(basename "$d")"
done
for d in "$SRC_ROOT"/share/union/styles/tokamak*; do
    [ -d "$d" ] || continue
    rm -rf "$TARGET_HOME/.local/share/union/styles/$(basename "$d")"
    cp -a "$d" "$TARGET_HOME/.local/share/union/styles/"
    chmod -R u+w "$TARGET_HOME/.local/share/union/styles/$(basename "$d")"
done
HOME="$TARGET_HOME" command -v kbuildsycoca6 >/dev/null 2>&1 && HOME="$TARGET_HOME" kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
ASSETBODY
}

write_state_cmds() {
    local target_dir="$1"
    cat <<EOF
cat > "$target_dir/.tokamak-session-state" <<'STATEEOF'
version=${META_VERSION}
built=${META_BUILT}
fixes_in=${META_FIXES}
sha256=${META_SHA256}
source=${META_SOURCE}
STATEEOF
chmod 644 "$target_dir/.tokamak-session-state"
EOF
}

# --- Live Tokamak session: stage & atomic swap after logout -------------------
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
        SESSION_ID="$(loginctl list-sessions --no-legend 2>/dev/null \
            | awk -v u="$(id -un)" '$3==u && $5!="closing" {print $1; exit}' || true)"
    fi
    [[ -n "$SESSION_ID" ]] || die "Could not determine your current loginctl session ID."

    TARGET_USER="$(id -un)"
    TARGET_HOME="$HOME"
    STAGE_SCRIPT="$(mktemp /tmp/tokamak-stage.XXXXXX.sh)"
    {
        cat <<EOF
#!/bin/sh
set -eu
systemctl stop tokamak-session-swap.service >/dev/null 2>&1 || true
systemctl reset-failed tokamak-session-swap.service >/dev/null 2>&1 || true
rm -rf /opt/tokamak.new /opt/tokamak.old /run/tokamak-update-assets.sh /run/tokamak-desktop.staged
cp -a "$TK_SRC" /opt/tokamak.new
chown -R root:root /opt/tokamak.new
chmod 755 /opt/tokamak.new/libexec/tokamak-session
EOF
        for i in "${!SHIM_SRCS[@]}"; do
            printf 'install -Dm755 "%s" "/opt/tokamak.new/lib/%s"\n' "${SHIM_SRCS[$i]}" "${SHIM_NAMES[$i]}"
            printf 'ln -sfn "%s" "/opt/tokamak.new/lib/%s"\n' "${SHIM_NAMES[$i]}" "${SHIM_SONAMES[$i]}"
        done
        write_state_cmds "/opt/tokamak.new"
        cat <<EOF
install -Dm644 "$DESKTOP_SRC" /run/tokamak-desktop.staged
EOF
        if [[ "$COPY_USER_ASSETS" -eq 1 ]]; then
            cat <<'ASSETHEAD'
cat > /run/tokamak-update-assets.sh <<'ASSETEOF'
ASSETHEAD
            emit_user_assets_cmds "/opt/tokamak" "$TARGET_HOME"
            cat <<'ASSETEOF_END'
ASSETEOF
chmod 755 /run/tokamak-update-assets.sh
ASSETEOF_END
        fi
        cat <<EOF
cat > /run/tokamak-apply-swap.sh <<'SWAPEOF'
#!/bin/sh
set -eu
LOG=/var/log/tokamak-session-swap.log
exec >>"$LOG" 2>&1
echo "=== \$(date -Iseconds) tokamak-session-swap started ==="
SID=${SESSION_ID}
TARGET_USER=${TARGET_USER}
echo "Waiting for session \$SID to exit..."
while loginctl show-session "\$SID" >/dev/null 2>&1; do
    sleep 0.5
done
sleep 0.5
if [ -d /opt/tokamak.new ]; then
    rm -rf /opt/tokamak.old
    if [ -d /opt/tokamak ]; then
        mv /opt/tokamak /opt/tokamak.old
    fi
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
if [ -f /run/tokamak-update-assets.sh ] && command -v runuser >/dev/null 2>&1; then
    if runuser -u "\$TARGET_USER" -- /bin/sh /run/tokamak-update-assets.sh; then
        echo "Refreshed user assets for \$TARGET_USER"
    else
        echo "WARN: user asset refresh returned non-zero"
    fi
    rm -f /run/tokamak-update-assets.sh
fi
echo "=== \$(date -Iseconds) tokamak-session-swap finished ==="
rm -f /run/tokamak-apply-swap.sh
SWAPEOF
chmod 700 /run/tokamak-apply-swap.sh
systemd-run --unit=tokamak-session-swap --collect /bin/sh /run/tokamak-apply-swap.sh
EOF
    } > "$STAGE_SCRIPT"
    chmod 755 "$STAGE_SCRIPT"

    log "Staging new build in /opt/tokamak.new and arming automatic swap on logout (requires root once)..."
    run_privileged "$STAGE_SCRIPT"
    ok "Staged in /opt/tokamak.new — your running session is untouched."

    if [[ "$STAGE_MODE" == "logout" ]]; then
        log "Logging out now. The swap finishes in ~1 second once the session closes — log right back into Tokamak."
        sleep 1
        if command -v qdbus6 >/dev/null 2>&1 && qdbus6 org.kde.Shutdown /Shutdown org.kde.Shutdown.logout >/dev/null 2>&1; then
            exit 0
        fi
        loginctl terminate-session "$SESSION_ID"
        exit 0
    fi

    ok "Armed! When you log out, /opt/tokamak will swap atomically (~1 second). Then log right back into Tokamak."
    exit 0
fi

# --- Standard install (outside Tokamak session) -------------------------------
STAGE_SCRIPT="$(mktemp /tmp/tokamak-session-install.XXXXXX.sh)"
{
    cat <<EOF
#!/bin/sh
set -eu
rm -rf /opt/tokamak.new /opt/tokamak.old
cp -a "$TK_SRC" /opt/tokamak.new
chown -R root:root /opt/tokamak.new
chmod 755 /opt/tokamak.new/libexec/tokamak-session
EOF
    for i in "${!SHIM_SRCS[@]}"; do
        printf 'install -Dm755 "%s" "/opt/tokamak.new/lib/%s"\n' "${SHIM_SRCS[$i]}" "${SHIM_NAMES[$i]}"
        printf 'ln -sfn "%s" "/opt/tokamak.new/lib/%s"\n' "${SHIM_NAMES[$i]}" "${SHIM_SONAMES[$i]}"
    done
    write_state_cmds "/opt/tokamak.new"
    cat <<EOF
if [ -d /opt/tokamak ]; then
    mv /opt/tokamak /opt/tokamak.old
fi
if mv /opt/tokamak.new /opt/tokamak; then
    rm -rf /opt/tokamak.old
else
    [ -d /opt/tokamak.old ] && mv /opt/tokamak.old /opt/tokamak
    exit 1
fi
install -Dm644 "$DESKTOP_SRC" /usr/share/wayland-sessions/tokamak.desktop
EOF
} > "$STAGE_SCRIPT"
chmod 755 "$STAGE_SCRIPT"

log "Installing /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop (requires root)..."
run_privileged "$STAGE_SCRIPT"

# Copy user-space assets into ~/.local/share/ (optional, also works in stock Plasma)
if [[ "$COPY_USER_ASSETS" -eq 1 ]]; then
    log "Copying user-space theme assets to ~/.local/share/..."
    ASSET_SCRIPT="$(mktemp /tmp/tokamak-assets.XXXXXX.sh)"
    emit_user_assets_cmds "$TK_SRC" "$HOME" > "$ASSET_SCRIPT"
    bash "$ASSET_SCRIPT"
    rm -f "$ASSET_SCRIPT"
fi

# Final verification
log "Verifying installed /opt/tokamak binaries..."
if check_links /opt/tokamak /opt/tokamak/lib; then
    ok "All core Tokamak binaries and plugins resolved cleanly."
else
    warn "Some binaries reported link warnings (see above)."
fi

# Optional opt-in prompt for notify-only update checks (default OFF)
if [[ -t 0 ]] && command -v systemctl >/dev/null 2>&1 \
   && ! systemctl --user is-enabled "${TIMER_NAME}.timer" >/dev/null 2>&1; then
    printf '\n'
    read -r -p "Enable notify-only background update checks (login + every 6h, default No)? [y/N] " timer_ans
    if [[ "$timer_ans" =~ ^[Yy]$ ]]; then
        enable_auto_check
    fi
fi

cat <<'EOF'

Done! Next steps:
  1. Log out (no reboot required).
  2. On the login screen, select "Tokamak" instead of "Plasma (Wayland)".
  3. Once inside, open System Settings -> Colors & Themes and apply "Tokamak" or "Tokamak Dark".

To check for updates later:   install.sh --check
To verify your install:       install.sh --verify
To print a debug report:      install.sh --report
To update (~545 MB .raw):     install.sh --update
To toggle update notices:     install.sh --enable-auto-check / --disable-auto-check
To return to normal Plasma:   log out and pick "Plasma (Wayland)".
To remove everything later:   run uninstall.sh from this repository.
EOF
