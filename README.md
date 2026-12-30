# tokamak-session

Install, verify, update, and remove Niccolò Venerandi's experimental [Tokamak](https://nicco.love/tokamak/#desktop) KDE Plasma build as an isolated Wayland session in `/opt/tokamak`, leaving your regular Plasma session and system packages untouched.

This repository contains scripts only. No KDE or Tokamak binaries are redistributed; official builds are fetched from `nicco.love/tokamak/download.json` and Cloudflare R2 (`.raw` images with SHA-256 checksums), or read from a local image you downloaded yourself.

## Screenshots

Running on **CachyOS Linux** (Plasma `6.8.80`, Frameworks `6.34.0`, Qt `6.12.1`, Wayland). Tokamak design by Niccolò Venerandi.

![Tokamak running on CachyOS Linux](screenshots/about-cachyos.png)

## How it works

The installer supports both upstream image formats:

| Source | Approx. size | Notes |
| --- | --- | --- |
| Standalone `.raw` image | `~545 MB` | Default for `--update`. Contains the self-contained Tokamak build. |
| Tokamak KDE Linux ISO | `~8.5 GB` | GPT image with nested EROFS partitions; also provides base-image libraries if a shim is ever needed. |

It mounts the image read-only, checks Qt compatibility and library links, installs into `/opt/tokamak` using atomic `/opt/tokamak.{new,old}` swaps (with automatic rollback if a move fails), and adds a single login entry:

```text
/opt/tokamak/
  bin/  lib/  libexec/  share/
  .tokamak-session-state
/usr/share/wayland-sessions/
  tokamak.desktop
~/.local/share/                  # skipped with --no-user-assets
  icons/tokamak/
  color-schemes/Tokamak*.colors
  plasma/desktoptheme/union/
  plasma/look-and-feel/org.kde.tokamak*.desktop
  union/styles/tokamak*
```

- **Isolated shims:** If a build needs newer `libKGlobalAccelD.so.0` or `libKF6ConfigWidgets.so.6` symbols than your host provides, matching libraries are placed only in `/opt/tokamak/lib/` (never in `/usr/lib`). Existing bundled copies inside a build are never overwritten.
- **No host package changes:** `/usr`, `/usr/lib`, `/usr/share/wayland-sessions/plasma.desktop`, and your package manager are untouched. Systemd user unit overrides are loaded into `$XDG_RUNTIME_DIR/systemd/user.control/` only while logged into Tokamak and cleared on logout.

## Quick start

### Option 1: Install the latest `.raw` directly (`~545 MB`)

Run without cloning:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- --update
```

Or clone first if you prefer to inspect the scripts before running them:

```bash
git clone https://github.com/o-abuawad/tokamak-session.git
cd tokamak-session
chmod +x install.sh uninstall.sh
./install.sh --update
```

### Option 2: Install from a local `.raw` or `.iso`

```bash
# Auto-detects a single tokamak*.raw or tokamak*.iso in ~/Downloads/
./install.sh

# Explicit path
./install.sh ~/Downloads/tokamak_202612270254.raw
./install.sh ~/Downloads/tokamak-kde-linux_202612270254.iso

# Inspect without modifying anything
./install.sh --dry-run ~/Downloads/tokamak_202612270254.raw
```

> If your host's `libKGlobalAccelD.so.0` or `libKF6ConfigWidgets.so.6` is older than a build requires and no shim exists in `/opt/tokamak/lib/` yet, pass the full ISO (`~8.5 GB`) once so the installer can copy the matching library from its base partition.

### Logging in

1. Log out (no reboot required).
2. Select **Tokamak** on your display manager (SDDM / `plasmalogin`) instead of **Plasma (Wayland)**.
3. Open **System Settings -> Colors & Themes** and apply **Tokamak** or **Tokamak Dark**.

## Updating

```bash
./install.sh --check    # read-only check against download.json + .raw.sha256
./install.sh --update   # download newer .raw (~545 MB), verify SHA-256, and install
```

Checks compare the upstream `.raw.sha256` against `/opt/tokamak/.tokamak-session-state`, so same-version rebuilds are detected too. Verified downloads are cached in `~/.cache/tokamak-session/` (older `.raw` files are pruned automatically).

### Updating inside a live Tokamak session

When `TOKAMAK=1`, `install.sh` refuses to overwrite the running `/opt/tokamak` in place. Instead, it stages the verified build into `/opt/tokamak.new` and swaps atomically after logout via a detached `systemd-run` unit (`tokamak-session-swap.service`, logged to `/var/log/tokamak-session-swap.log`):

```bash
./install.sh --update --stage-logout      # stage, log out now, swap (~1s), return to login screen
./install.sh --update --stage-on-logout   # stage and swap the next time you log out
```

Running `./install.sh --update` without either flag opens an interactive prompt to choose between those two or cancel.

### Opt-in update notifications

Background update checks are **disabled by default** and never download images automatically:

```bash
./install.sh --enable-auto-check    # notify 2 min after login and every 6 hours
./install.sh --disable-auto-check   # disable and remove the timer
```

The timer runs a persistent copy of `install.sh` at `~/.local/share/tokamak-session/install.sh` and deduplicates notifications using `~/.cache/tokamak-session/last-notified-sha256`.

## Command reference

### Modes (`install.sh`)

| Flag | Description |
| --- | --- |
| *(none)* | Install from the given path, or auto-detect a single `~/Downloads/tokamak*.{raw,iso}`. |
| `--check` | Check upstream `download.json` and `.raw.sha256` (read-only). |
| `--update` | Download the latest `tokamak_<version>.raw` (`~545 MB`), verify SHA-256, and install or stage. |
| `--verify` | Check `/opt/tokamak`, build state, desktop entry, Union style, Qt match, `ldd -r` links, user assets, shell overrides, live processes, and timer status. |
| `--report` | Print a privacy-redacted Markdown debug report to stdout. |
| `--enable-auto-check` | Enable the notify-only `systemd --user` update timer. |
| `--disable-auto-check` | Disable and remove the update timer and `~/.local/share/tokamak-session/`. |

### Options (`install.sh`)

| Flag | Description |
| --- | --- |
| `--dry-run` | Inspect an image and check Qt compatibility, shims, and links without making changes. |
| `--force` | Reinstall even if already up to date, or bypass the Qt mismatch prompt. |
| `--no-user-assets` | Skip copying theme assets into `~/.local/share/`. |
| `--stage-logout` | Inside Tokamak: stage update, log out immediately, and swap automatically. |
| `--stage-on-logout` | Inside Tokamak: stage update and swap on your next logout. |
| `--notify` | With `--check`: send a desktop notification when an unnotified checksum is available. |
| `-h`, `--help` | Show usage help and exit. |

### `uninstall.sh`

| Flag | Description |
| --- | --- |
| `--keep-user-assets` | Remove the session, timer, caches, and logs, but keep theme assets in `~/.local/share/`. |
| `-h`, `--help` | Show usage help and exit. |

## Uninstall

Log out of Tokamak and switch back to **Plasma (Wayland)** first (`uninstall.sh` refuses to run while `TOKAMAK=1`):

```bash
./uninstall.sh
# or keep the Tokamak theme assets:
./uninstall.sh --keep-user-assets
```

If Tokamak was active, switch back to **Breeze** (or your preferred theme) in **System Settings -> Colors & Themes**.

## Paths managed

| Path | Purpose |
| --- | --- |
| `/opt/tokamak` | Self-contained Tokamak build, isolated shims, and `.tokamak-session-state`. |
| `/opt/tokamak.{new,old}` | Temporary staging and rollback directories during atomic swaps. |
| `/usr/share/wayland-sessions/tokamak.desktop` | Wayland login entry (`Exec=/opt/tokamak/libexec/tokamak-session`). |
| `~/.cache/tokamak-session/` | Cached `tokamak_<version>.raw`, `.part`, and `last-notified-sha256`. |
| `~/.local/share/tokamak-session/` | Copy of `install.sh` used by the optional timer. |
| `~/.config/systemd/user/tokamak-update-check.{service,timer}` | Notify-only update-check units (only when enabled). |
| `~/.local/share/{icons,color-schemes,plasma,union}/...` | Optional user-space theme assets. |
| `/run/tokamak-{apply-swap.sh,update-assets.sh,desktop.staged}` | Ephemeral helpers during live-session swaps. |
| `/var/log/tokamak-session-swap.log` | Log written by `tokamak-session-swap.service`. |

## Requirements & caveats

- **Core:** `bash` (4+), `python3`, `udisksctl` (`udisks2`), `ldd`, `readlink`, `sudo` or `pkexec`, and kernel `erofs` support.
- **Updates / checks:** `curl`, `sha256sum`.
- **Optional:** `nm` (symbol-level shim checks), `systemctl`/`systemd-run`/`loginctl`/`runuser` (staged swaps and timer), `qdbus6` (graceful logout; falls back to `loginctl terminate-session`), `notify-send` (notifications), `gtk-update-icon-cache` and `kbuildsycoca6` (cache refresh), `kreadconfig6` and `journalctl` (richer `--report` output).
- **Qt ABI pinning:** Host library discovery supports `/usr/lib`, `/usr/lib/x86_64-linux-gnu`, and `/usr/lib64`. Tokamak builds target a specific Qt release (`6.12.1` as of `202612270254`; tested on CachyOS). Distros on a different Qt version may fail to launch Tokamak until updated, though stock Plasma stays unaffected.
- **Shared `~/.config/`:** Applying Tokamak changes your regular Plasma appearance settings (colors, icons, fonts, window decoration).
- **No automatic relogin:** Staged logout swaps stop at the login screen instead of altering display-manager autologin settings or storing passwords.

## Troubleshooting & bug reports

Run the built-in health check first:

```bash
./install.sh --verify
```

If you see a warning about `~/.local/share/plasma/shells/org.kde.plasma.desktop`, a local shell override is shadowing Tokamak's `Panel.qml` and can break fullscreen panel hiding.

To file an issue, generate a debug report:

```bash
./install.sh --report > tokamak-report.md
# or without cloning:
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- --report > tokamak-report.md
```

`--report` replaces `$HOME`, `/home/<user>`, `user/<user>`, and `User=<user>` with `~` / `<user>`, queries only a fixed set of KDE/KWin appearance keys, and tails `/var/log/tokamak-session-swap.log` and `tokamak-update-check.service`. Skim it before posting in case custom log lines contain anything you prefer to omit.

## Credits & license

- Tokamak design and builds: [Niccolò Venerandi](https://nicco.love/tokamak/) ([proposal article](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/))
- Scripts and documentation in this repository: MIT License (`LICENSE`)
