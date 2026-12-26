#!/usr/bin/env bash
# tokamak-session: install the isolated /opt/tokamak Wayland session from a Tokamak ISO
# alongside your existing KDE Plasma installation without touching /usr.
#
# Does NOT redistribute any Tokamak or KDE binaries. Download the ISO from:
#   https://nicco.love/tokamak/#desktop
set -euo pipefail

ISO_PATH=""
DRY_RUN=0
FORCE=0
COPY_USER_ASSETS=1
KEEP_MOUNT=0

BASE_LOOP=""
BASE_MNT=""
EXT_LOOP=""
EXT_MNT=""
RAW_LOOP=""
RAW_MNT=""
STAGE_SCRIPT=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS] [PATH_TO_TOKAMAK_ISO]

Installs the self-contained /opt/tokamak desktop session and a separate
"Tokamak" login entry in /usr/share/wayland-sessions/tokamak.desktop
from a Tokamak KDE Linux ISO, leaving your stock Plasma session untouched.

If PATH_TO_TOKAMAK_ISO is omitted, ~/Downloads/tokamak*.iso is auto-detected.

Options:
  --dry-run          Inspect ISO, check compatibility, and verify links without installing
  --force            Continue even if host Qt version differs from the ISO Qt version
  --no-user-assets   Skip copying icons/colors/CSS/Look-and-Feel into ~/.local/share/
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)        DRY_RUN=1 ;;
        --force)          FORCE=1 ;;
        --no-user-assets) COPY_USER_ASSETS=0 ;;
        -h|--help)        usage; exit 0 ;;
        -*)               die "Unknown option: $1 (try --help)" ;;
        *)
            if [[ -n "$ISO_PATH" ]]; then
                die "Multiple ISO paths specified: '$ISO_PATH' and '$1'"
            fi
            ISO_PATH="$1"
            ;;
    esac
    shift
done

if [[ "$DRY_RUN" -ne 1 && "${TOKAMAK:-0}" == "1" ]]; then
    warn "You appear to be logged into the Tokamak session right now."
    warn "Log out and switch to 'Plasma (Wayland)' before installing or updating."
    exit 1
fi

cleanup() {
    local rc=$?
    set +e
    [[ -n "$STAGE_SCRIPT" && -f "$STAGE_SCRIPT" ]] && rm -f "$STAGE_SCRIPT"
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

# Require helper commands
for cmd in python3 udisksctl ldd readlink; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

# Auto-detect ISO if not passed
if [[ -z "$ISO_PATH" ]]; then
    shopt -s nullglob
    matches=("$HOME"/Downloads/tokamak*.iso)
    shopt -u nullglob
    if [[ ${#matches[@]} -eq 0 ]]; then
        die "No ISO found in ~/Downloads/tokamak*.iso. Download it from https://nicco.love/tokamak/#desktop or pass its path."
    elif [[ ${#matches[@]} -gt 1 ]]; then
        die "Multiple Tokamak ISOs found in ~/Downloads. Please specify which one to use as an argument."
    fi
    ISO_PATH="${matches[0]}"
fi

[[ -f "$ISO_PATH" ]] || die "ISO file not found: $ISO_PATH"
ISO_PATH="$(readlink -f "$ISO_PATH")"
log "Using ISO: $ISO_PATH"

# Parse GPT partitions using pure Python (no root/fdisk needed)
log "Reading GPT partition table..."
PART_INFO="$(python3 - "$ISO_PATH" <<'PY'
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

log "Mounting ISO partitions read-only..."
BASE_LOOP="$(loop_attach "$ISO_PATH" "$BASE_OFFSET" "$BASE_SIZE")"
BASE_MNT="$(loop_mount "$BASE_LOOP")"

EXT_LOOP="$(loop_attach "$ISO_PATH" "$EXT_OFFSET" "$EXT_SIZE")"
EXT_MNT="$(loop_mount "$EXT_LOOP")"

RAW_FILE="$EXT_MNT/usr/share/tokamak/tokamak.raw"
[[ -f "$RAW_FILE" ]] || die "tokamak.raw not found inside KDELinuxLiveExt ($RAW_FILE)"

RAW_LOOP="$(loop_attach "$RAW_FILE" "" "")"
RAW_MNT="$(loop_mount "$RAW_LOOP")"

TK_SRC="$RAW_MNT/opt/tokamak"
DESKTOP_SRC="$RAW_MNT/usr/share/wayland-sessions/tokamak.desktop"
[[ -d "$TK_SRC" ]]       || die "Missing $TK_SRC inside tokamak.raw"
[[ -f "$DESKTOP_SRC" ]]  || die "Missing $DESKTOP_SRC inside tokamak.raw"

if [[ -d "$TK_SRC/share/union/styles/tokamak" ]]; then
    log "Tokamak visual style: included in this ISO."
else
    warn "Tokamak visual style (share/union/styles/tokamak) was NOT found in this ISO."
fi

# Check Qt version compatibility
qt_ver() {
    local libdir="$1" f
    f="$(ls "$libdir"/libQt6Core.so.6.*.* 2>/dev/null | head -n 1 || true)"
    [[ -n "$f" ]] && basename "$f" | sed 's/^libQt6Core\.so\.//'
}
ISO_QT="$(qt_ver "$BASE_MNT/usr/lib")"
HOST_QT="$(qt_ver "/usr/lib")"
log "Qt version — ISO: ${ISO_QT:-unknown}, Host: ${HOST_QT:-unknown}"

if [[ -n "$ISO_QT" && -n "$HOST_QT" && "$ISO_QT" != "$HOST_QT" ]]; then
    warn "Qt version mismatch (ISO uses $ISO_QT, host uses $HOST_QT)."
    warn "Tokamak binaries in /opt/tokamak are built against Qt $ISO_QT and may fail to launch."
    if [[ "$FORCE" -ne 1 && "$DRY_RUN" -ne 1 ]]; then
        if [[ -t 0 ]]; then
            read -r -p "Continue anyway? [y/N] " ans
            [[ "$ans" =~ ^[Yy]$ ]] || die "Aborted due to Qt mismatch. Re-run with --force to override."
        else
            die "Qt mismatch in non-interactive mode. Re-run with --force to override."
        fi
    fi
fi

# Check whether libKGlobalAccelD shim is needed inside /opt/tokamak/lib/
# Never overwrite a copy already bundled inside the Tokamak tree (newer ISOs ship
# a matching libKGlobalAccelD.so.6.8.80 that is newer than the base image copy).
# When absent, check directly against host /usr/lib/libKGlobalAccelD.so.0 so
# re-installs over an existing /opt/tokamak cannot mask a missing symbol via RUNPATH.
NEED_KGLOBALACCELD_SHIM=0
SHIM_SRC=""
SHIM_NAME=""
if [[ -e "$TK_SRC/lib/libKGlobalAccelD.so.0" ]]; then
    log "ISO already bundles libKGlobalAccelD inside /opt/tokamak/lib/; skipping shim."
elif [[ -f "$TK_SRC/lib/libkwin.so.6" ]] && {
    (
        ! [[ -e /usr/lib/libKGlobalAccelD.so.0 ]] && exit 0
        if command -v nm >/dev/null 2>&1; then
            missing_sym="$(comm -23 \
                <(nm -D -u "$TK_SRC/lib/libkwin.so.6" 2>/dev/null | awk '/KGlobalAccelD/{print $NF}' | sort -u) \
                <(nm -D --defined-only /usr/lib/libKGlobalAccelD.so.0 2>/dev/null | awk '{print $NF}' | sort -u) \
                | head -n 1 || true)"
            [[ -n "$missing_sym" ]] && exit 0
        fi
        LD_LIBRARY_PATH="$TK_SRC/lib" ldd -r "$TK_SRC/bin/kwin_wayland" 2>&1 | grep -q 'undefined symbol:.*KGlobalAccelD'
    )
}; then
    SHIM_SRC="$(ls "$BASE_MNT"/usr/lib/libKGlobalAccelD.so.*.* 2>/dev/null | head -n 1 || true)"
    if [[ -n "$SHIM_SRC" && -f "$SHIM_SRC" ]]; then
        NEED_KGLOBALACCELD_SHIM=1
        SHIM_NAME="$(basename "$SHIM_SRC")"
        log "Will copy isolated shim $SHIM_NAME into /opt/tokamak/lib/ (leaving /usr/lib untouched)."
    else
        warn "kwin_wayland needs a newer libKGlobalAccelD, but none was found in ISO base image."
    fi
fi

# Dry-run linking check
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

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "Dry-run mode: checking core binary links (no files will be modified)..."
    TMP_SHIM=""
    LD_CHECK="$TK_SRC/lib"
    if [[ "$NEED_KGLOBALACCELD_SHIM" -eq 1 ]]; then
        TMP_SHIM="$(mktemp -d)"
        ln -sfn "$SHIM_SRC" "$TMP_SHIM/libKGlobalAccelD.so.0"
        LD_CHECK="$TK_SRC/lib:$TMP_SHIM"
    fi
    check_links "$TK_SRC" "$LD_CHECK" || warn "Some link warnings occurred (check output above)."
    [[ -n "$TMP_SHIM" ]] && rm -rf "$TMP_SHIM"
    log "Dry run complete."
    exit 0
fi

# Prepare privileged install script
STAGE_SCRIPT="$(mktemp /tmp/tokamak-session-install.XXXXXX.sh)"
cat > "$STAGE_SCRIPT" <<EOF
#!/bin/sh
set -eu
rm -rf /opt/tokamak
cp -a "$TK_SRC" /opt/tokamak
chown -R root:root /opt/tokamak
chmod 755 /opt/tokamak/libexec/tokamak-session
EOF

if [[ "$NEED_KGLOBALACCELD_SHIM" -eq 1 ]]; then
    cat >> "$STAGE_SCRIPT" <<EOF
install -Dm755 "$SHIM_SRC" "/opt/tokamak/lib/$SHIM_NAME"
ln -sfn "$SHIM_NAME" /opt/tokamak/lib/libKGlobalAccelD.so.0
EOF
fi

cat >> "$STAGE_SCRIPT" <<EOF
install -Dm644 "$DESKTOP_SRC" /usr/share/wayland-sessions/tokamak.desktop
EOF
chmod 755 "$STAGE_SCRIPT"

# Elevate via sudo if available (interactive tty), else pkexec
log "Installing /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop (requires root)..."
if [[ -t 0 || -t 1 ]] && command -v sudo >/dev/null 2>&1; then
    if ! sudo sh "$STAGE_SCRIPT"; then
        if command -v pkexec >/dev/null 2>&1; then
            pkexec sh "$STAGE_SCRIPT"
        else
            die "Privilege elevation failed."
        fi
    fi
elif command -v pkexec >/dev/null 2>&1; then
    pkexec sh "$STAGE_SCRIPT"
elif command -v sudo >/dev/null 2>&1; then
    sudo sh "$STAGE_SCRIPT"
else
    die "Neither sudo nor pkexec is available."
fi

# Copy user-space assets into ~/.local/share/ (optional, also works in stock Plasma)
if [[ "$COPY_USER_ASSETS" -eq 1 ]]; then
    log "Copying user-space theme assets to ~/.local/share/..."
    mkdir -p "$HOME/.local/share/icons" \
             "$HOME/.local/share/color-schemes" \
             "$HOME/.local/share/plasma/desktoptheme" \
             "$HOME/.local/share/plasma/look-and-feel" \
             "$HOME/.local/share/union/styles"

    if [[ -d "$TK_SRC/share/icons/tokamak" ]]; then
        rm -rf "$HOME/.local/share/icons/tokamak"
        cp -a "$TK_SRC/share/icons/tokamak" "$HOME/.local/share/icons/tokamak"
        chmod -R u+w "$HOME/.local/share/icons/tokamak"
        command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f "$HOME/.local/share/icons/tokamak" >/dev/null 2>&1 || true
    fi
    for f in "$TK_SRC"/share/color-schemes/Tokamak*.colors; do
        [[ -f "$f" ]] || continue
        cp -a "$f" "$HOME/.local/share/color-schemes/"
        chmod u+w "$HOME/.local/share/color-schemes/$(basename "$f")"
    done
    if [[ -d "$TK_SRC/share/plasma/desktoptheme/union" ]]; then
        rm -rf "$HOME/.local/share/plasma/desktoptheme/union"
        cp -a "$TK_SRC/share/plasma/desktoptheme/union" "$HOME/.local/share/plasma/desktoptheme/union"
        chmod -R u+w "$HOME/.local/share/plasma/desktoptheme/union"
    fi
    for d in "$TK_SRC"/share/plasma/look-and-feel/org.kde.tokamak*.desktop; do
        [[ -d "$d" ]] || continue
        rm -rf "$HOME/.local/share/plasma/look-and-feel/$(basename "$d")"
        cp -a "$d" "$HOME/.local/share/plasma/look-and-feel/"
        chmod -R u+w "$HOME/.local/share/plasma/look-and-feel/$(basename "$d")"
    done
    for d in "$TK_SRC"/share/union/styles/tokamak*; do
        [[ -d "$d" ]] || continue
        rm -rf "$HOME/.local/share/union/styles/$(basename "$d")"
        cp -a "$d" "$HOME/.local/share/union/styles/"
        chmod -R u+w "$HOME/.local/share/union/styles/$(basename "$d")"
    done
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
fi

# Final verification
log "Verifying installed /opt/tokamak binaries..."
if check_links /opt/tokamak /opt/tokamak/lib; then
    ok "All core Tokamak binaries and plugins resolved cleanly."
else
    warn "Some binaries reported link warnings (see above)."
fi

cat <<'EOF'

Done! Next steps:
  1. Log out (no reboot required).
  2. On the login screen, select "Tokamak" instead of "Plasma (Wayland)".
  3. Once inside, open System Settings -> Colors & Themes and apply "Tokamak" or "Tokamak Dark".

To return to your normal desktop, log out and pick "Plasma (Wayland)".
To remove everything later, run uninstall.sh from this repository.
EOF
