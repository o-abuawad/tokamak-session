# tokamak-session

Install, verify, update, and remove Niccolò Venerandi's experimental [Tokamak](https://tokam.ac/) KDE Plasma build as an isolated Wayland session in `/opt/tokamak`, leaving your regular Plasma session and system packages untouched.

This repository contains scripts only. No KDE or Tokamak binaries are redistributed; official builds are fetched from `download.tokam.ac` (with metadata from `nicco.love/tokamak/download.json`, `.raw` images with SHA-256 checksums), or read from a local image you downloaded yourself.

## Screenshots

Running on **CachyOS Linux** (Plasma `6.8.80`, Frameworks `6.34.0`, Qt `6.12.1`, Wayland). Tokamak design by Niccolò Venerandi.

![Tokamak running on CachyOS Linux](screenshots/about-cachyos.png)

## Supported distros & compatibility modes

Tokamak builds are `x86_64` ELF binaries built on KDE Linux (Arch-based, `glibc >= 2.43`, `libstdc++ >= GLIBCXX_3.4.36`, Qt `6.12.1` with `Qt_6_PRIVATE_API`). `install.sh` inspects your host's ELF ABI before installing and picks the right mode automatically:

| Host profile | Examples | Mode | Install source |
| --- | --- | --- | --- |
| Matching Qt version **and** `Qt_6_PRIVATE_API` | Arch, CachyOS, EndeavourOS, Manjaro, Garuda | `native` | Standalone `~563 MB` `.raw` (`--update`) works directly. |
| Compatible glibc/libstdc++, different Qt version **or** private API tag (`Qt_6.12_PRIVATE_API`) | Fedora 45, openSUSE Tumbleweed, Debian Sid/Testing (when glibc/libstdc++ match) | `isolated-qt` | **Full ISO (`~8.7 GB`) once** per Qt release; future `--update` runs stay `~563 MB`. |
| Immutable / read-only `/usr` | Fedora Kinoite, Bazzite, SteamOS, NixOS | Unsupported | Detected upfront; `/usr/share/wayland-sessions/` must be writable. |
| Older glibc/libstdc++, non-`x86_64`, or no Plasma Wayland | Ubuntu LTS, Debian Stable, ARM64, GNOME-only | Unsupported | Detected upfront with exact version requirements. |

Why Fedora 45 needs the full ISO once: Fedora compiles Qt `6.12.1` with `Qt_6.12_PRIVATE_API` instead of `Qt_6_PRIVATE_API` and uses different SONAMEs (`libbz2.so.1`, `liblmdb.so.0.0.0`, `libdisplay-info.so.3`). On a one-time ISO install, `install.sh` bundles the matching Qt 6 runtime, plugins (`platforms/libqwayland.so`, `imageformats`, `sqldrivers`, `tls`), QML (`QtQuick`), and any missing or newer non-core libraries strictly inside `/opt/tokamak/` (never touching `/usr`). Across future `~563 MB` `--update` runs, `install.sh` scans all ELF binaries, libraries, and plugins automatically, carries needed shims forward (including `RUNPATH`-resolved transitive deps), and drops them once the host catches up.

## How it works

The installer mounts the supplied `.raw` or `.iso` read-only in a single privileged step (auto-loading `erofs`/`loop` modules when needed), checks glibc/libstdc++/Qt ELF ABIs and `ldd -r` links, refuses to install if critical session binaries fail to resolve, swaps `/opt/tokamak` atomically via `/opt/tokamak.{new,old}` (with rollback on failure), applies SELinux `bin_t`/`lib_t` labels when SELinux is enabled, and registers one login entry:

```text
/opt/tokamak/
  bin/  lib/  libexec/  share/
  lib/qt6/{plugins,qml}/          # only in isolated-qt mode
  .tokamak-session-state
  .tokamak-compat.json
/usr/share/wayland-sessions/
  tokamak.desktop
~/.local/share/                   # skipped with --no-user-assets
  icons/tokamak/
  color-schemes/Tokamak*.colors
  plasma/desktoptheme/union/
  plasma/look-and-feel/org.kde.tokamak*.desktop
  union/styles/tokamak*
  wallpapers/Glass*
  fonts/tokamak/
```

- **No host package changes:** `/usr/lib`, `/usr/lib64`, `/usr/share/wayland-sessions/plasma.desktop`, and your package manager are untouched. Systemd user unit overrides live in `$XDG_RUNTIME_DIR/systemd/user.control/` only while logged into Tokamak and are cleared on logout.
- **Cross-distro path patching:** Patches `/opt/tokamak/libexec/tokamak-session` and `plasma-restoresession.service` inside `/opt/tokamak` for your distro's `plasma-dbus-run-session-if-needed` (`/usr/libexec/...` on Fedora/openSUSE) and `qdbus` (`qdbus-qt6`, `qdbus6`), reads release hashes from `.tokamak-session-state` for cache resets, and applies `cap_sys_nice=ep` on `/opt/tokamak/bin/kwin_wayland` when `setcap` is available.

## Quick start

### Arch / CachyOS / `native` hosts: install latest `.raw` directly (`~563 MB`)

Run without cloning:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- --update
```

Or clone first to inspect the scripts before running them:

```bash
git clone https://github.com/o-abuawad/tokamak-session.git
cd tokamak-session
chmod +x install.sh uninstall.sh
./install.sh --update
```

### Fedora 45 / non-Arch hosts (or local `.iso` / `.raw`)

Download the Tokamak KDE Linux ISO once from [tokam.ac](https://tokam.ac/), then run:

```bash
git clone https://github.com/o-abuawad/tokamak-session.git
cd tokamak-session
chmod +x install.sh uninstall.sh
./install.sh ~/Downloads/tokamak-kde-linux_*.iso
```

After that one-time ISO install, future updates only need:

```bash
./install.sh --update
```

You can also auto-detect a single `tokamak*.raw` or `tokamak*.iso` in `~/Downloads/`, or preview everything without modifying `/opt/tokamak`:

```bash
./install.sh
./install.sh --dry-run ~/Downloads/tokamak-kde-linux_*.iso
```

### Logging in

1. Log out (no reboot required).
2. Select **Tokamak** on your display manager (SDDM / `plasmalogin`) instead of **Plasma (Wayland)**.
3. Open **System Settings -> Colors & Themes** and apply **Tokamak** or **Tokamak Dark**.

## Updating

```bash
./install.sh --check    # read-only check against tokamak.sha256 + download.json
./install.sh --update   # download newer .raw (~563 MB), verify SHA-256, and install
```

Checks compare the upstream `.raw.sha256` against `/opt/tokamak/.tokamak-session-state`, so same-version rebuilds are detected too. Verified downloads are cached in `~/.cache/tokamak-session/` (older `.raw` files are pruned automatically).

### Updating inside a live Tokamak session

When `TOKAMAK=1`, `install.sh` refuses to overwrite `/opt/tokamak` in place. Instead, it stages `/opt/tokamak.new` and swaps atomically after logout via `tokamak-session-swap.service` (logged to `/var/log/tokamak-session-swap.log`):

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

The timer runs a copy of `install.sh` at `~/.local/share/tokamak-session/install.sh` and deduplicates notifications using `~/.cache/tokamak-session/last-notified-sha256`.

## Command reference

### Modes (`install.sh`)

| Flag | Description |
| --- | --- |
| *(none)* | Install from the given path, or auto-detect a single `~/Downloads/tokamak*.{raw,iso}`. |
| `--check` | Check upstream `tokamak.sha256` and `download.json` (read-only). |
| `--update` | Download the latest `.raw` (`~563 MB`), verify SHA-256, and install or stage. |
| `--verify` | Check `/opt/tokamak`, build state, compat mode, desktop entry, ABI, `ldd -r` links, assets, shell overrides, live processes, and timer status. |
| `--report` | Print a redacted, capped Markdown debug report to stdout. |
| `--enable-auto-check` | Enable the notify-only `systemd --user` update timer. |
| `--disable-auto-check` | Disable and remove the update timer and `~/.local/share/tokamak-session/`. |

### Options (`install.sh`)

| Flag | Description |
| --- | --- |
| `--dry-run` | Mount read-only and check ABI, shims, and links without modifying `/opt/tokamak`. |
| `--force` | Reinstall even if up to date, or bypass ABI/link safety gates. |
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

## Requirements & caveats

- **Core:** `x86_64` Linux with KDE Plasma Wayland (`plasma-workspace`), `bash`, `python3`, `losetup`, `mount`, `ldd`, `sudo` or `pkexec`, and kernel `erofs` support.
- **Optional:** `curl` (faster progress bar; falls back to Python stdlib), `nm` (symbol-level shim detection), `systemctl`/`systemd-run`/`loginctl`/`runuser` (staged swaps and timer), `qdbus6`/`qdbus-qt6` (graceful logout), `notify-send` (notifications), `restorecon`/`chcon` (SELinux labeling), `gtk-update-icon-cache` and `kbuildsycoca6` (cache refresh), `kreadconfig6` and `journalctl` (`--report`).
- **Host private-API Qt 6 apps in `isolated-qt` mode:** Tokamak's own bundled apps (Plasma, KWin, System Settings, Dolphin, Konsole, Kate, Okular, Gwenview, Discover) plus Flatpaks, browsers, GTK/Electron apps, and public-API Qt 6 apps work normally. Unbundled host `/usr/bin/` Qt 6 apps on Fedora that specifically link `Qt_6.12_PRIVATE_API` may fail unless launched with `LD_LIBRARY_PATH` unset.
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

`--report` replaces `$HOME`, `/home/<user>`, `user/<user>`, and `User=<user>` with `~` / `<user>`, caps repetitive `ldd -r` symbol output, queries only a fixed set of KDE/KWin appearance keys, and tails swap/timer logs plus filtered Plasma startup errors. Skim it before posting in case custom log lines contain anything you prefer to omit.

## Credits & license

- Tokamak design and builds: [Niccolò Venerandi](https://tokam.ac/) ([proposal article](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/))
- Scripts and documentation in this repository: MIT License (`LICENSE`)
