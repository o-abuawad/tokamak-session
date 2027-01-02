#!/usr/bin/env bash
# uninstall.sh: remove /opt/tokamak, the login entry, update timer, logs, and optional user assets.
set -euo pipefail

KEEP_USER_ASSETS=0
USER_DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tokamak-session"
DATA_DIR="${USER_DATA_DIR}/tokamak-session"
TIMER_NAME="tokamak-update-check"
RM_SCRIPT=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
    [[ -n "$RM_SCRIPT" && -f "$RM_SCRIPT" ]] && rm -f "$RM_SCRIPT"
}
trap cleanup EXIT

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

while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep-user-assets) KEEP_USER_ASSETS=1 ;;
        -h|--help)
            echo "Usage: uninstall.sh [--keep-user-assets]"
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

if [[ "${TOKAMAK:-0}" == "1" ]]; then
    warn "You appear to be logged into the Tokamak session right now."
    warn "Log out and switch to 'Plasma (Wayland)' before uninstalling."
    exit 1
fi

# Remove root-owned files first so a canceled prompt leaves timer/cache intact
command -v sudo >/dev/null 2>&1 || command -v pkexec >/dev/null 2>&1 || die "Neither sudo nor pkexec is available."

RM_SCRIPT="$(mktemp /tmp/tokamak-uninstall.XXXXXX.sh)"
cat > "$RM_SCRIPT" <<'EOF'
#!/bin/sh
set -eu
command -v systemctl >/dev/null 2>&1 && systemctl stop tokamak-session-swap.service >/dev/null 2>&1 || true
rm -rf /opt/tokamak \
       /opt/tokamak.new \
       /opt/tokamak.old \
       /run/tokamak-apply-swap.sh \
       /run/tokamak-update-assets.sh \
       /run/tokamak-desktop.staged \
       /run/tokamak-mount-* \
       /var/log/tokamak-session-swap.log \
       /usr/share/wayland-sessions/tokamak.desktop
EOF
chmod 755 "$RM_SCRIPT"

log "Removing /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop (requires root)..."
run_privileged "$RM_SCRIPT"

log "Disabling update-check timer and clearing caches..."
command -v systemctl >/dev/null 2>&1 && systemctl --user disable --now "${TIMER_NAME}.timer" >/dev/null 2>&1 || true
rm -f "$SYSTEMD_USER_DIR/${TIMER_NAME}.service" "$SYSTEMD_USER_DIR/${TIMER_NAME}.timer"
rm -rf "$DATA_DIR" "$CACHE_DIR"
command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1 || true

if [[ "$KEEP_USER_ASSETS" -eq 0 ]]; then
    log "Removing Tokamak user-space assets from $USER_DATA_DIR/..."
    rm -rf "$USER_DATA_DIR/icons/tokamak" \
           "$USER_DATA_DIR/color-schemes/TokamakDark.colors" \
           "$USER_DATA_DIR/color-schemes/TokamakLight.colors" \
           "$USER_DATA_DIR/plasma/desktoptheme/union" \
           "$USER_DATA_DIR/plasma/look-and-feel/org.kde.tokamak.desktop" \
           "$USER_DATA_DIR/plasma/look-and-feel/org.kde.tokamakdark.desktop" \
           "$USER_DATA_DIR/union/styles/tokamak" \
           "$USER_DATA_DIR/union/styles/tokamak-rtl" \
           "$USER_DATA_DIR/wallpapers/GlassBlue" \
           "$USER_DATA_DIR/wallpapers/GlassDawn" \
           "$USER_DATA_DIR/wallpapers/GlassGreen" \
           "$USER_DATA_DIR/wallpapers/GlassRed" \
           "$USER_DATA_DIR/wallpapers/GlassTokamak" \
           "$USER_DATA_DIR/fonts/tokamak"
    command -v fc-cache >/dev/null 2>&1 && fc-cache -f >/dev/null 2>&1 || true
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
fi

cat <<'EOF'
Done! Tokamak has been removed.
If Tokamak was active, switch back to Breeze (or your preferred theme) in System Settings -> Colors & Themes.
EOF
