#!/usr/bin/env bash
# uninstall.sh: cleanly remove /opt/tokamak, the Tokamak login session, update timer,
# and optional ~/.local/share assets.
set -euo pipefail

KEEP_USER_ASSETS=0

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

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

log "Disabling update-check timer (if installed)..."
if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now tokamak-update-check.timer >/dev/null 2>&1 || true
fi
rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/tokamak-update-check.service" \
      "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/tokamak-update-check.timer"
rm -rf "${XDG_DATA_HOME:-$HOME/.local/share}/tokamak-session" \
       "${XDG_CACHE_HOME:-$HOME/.cache}/tokamak-session"
command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1 || true

log "Removing /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop (requires root)..."
CMD="systemctl stop tokamak-session-swap.service >/dev/null 2>&1 || true; rm -rf /opt/tokamak /opt/tokamak.new /opt/tokamak.old /run/tokamak-apply-swap.sh /run/tokamak-update-assets.sh /run/tokamak-desktop.staged /var/log/tokamak-session-swap.log /usr/share/wayland-sessions/tokamak.desktop"
if [[ -t 0 || -t 1 ]] && command -v sudo >/dev/null 2>&1; then
    if ! sudo sh -c "$CMD"; then
        command -v pkexec >/dev/null 2>&1 && pkexec sh -c "$CMD" || die "Privilege elevation failed."
    fi
elif command -v pkexec >/dev/null 2>&1; then
    pkexec sh -c "$CMD"
elif command -v sudo >/dev/null 2>&1; then
    sudo sh -c "$CMD"
else
    die "Neither sudo nor pkexec is available."
fi

if [[ "$KEEP_USER_ASSETS" -eq 0 ]]; then
    log "Removing Tokamak user-space assets from ~/.local/share/..."
    rm -rf "$HOME/.local/share/icons/tokamak" \
           "$HOME/.local/share/color-schemes/TokamakDark.colors" \
           "$HOME/.local/share/color-schemes/TokamakLight.colors" \
           "$HOME/.local/share/plasma/desktoptheme/union" \
           "$HOME/.local/share/plasma/look-and-feel/org.kde.tokamak.desktop" \
           "$HOME/.local/share/plasma/look-and-feel/org.kde.tokamakdark.desktop" \
           "$HOME/.local/share/union/styles/tokamak" \
           "$HOME/.local/share/union/styles/tokamak-rtl"
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
fi

cat <<'EOF'
Done! Tokamak has been removed.
If you previously applied the Tokamak theme, switch back to Breeze (or your preferred theme)
in System Settings -> Colors & Themes.
EOF
