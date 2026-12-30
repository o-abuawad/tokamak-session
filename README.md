# tokamak-session

Install and update the experimental **Tokamak** KDE Plasma session **side-by-side** in `/opt/tokamak` directly from either the standalone **~545 MB** `tokamak_<version>.raw` sysext or an official Tokamak KDE Linux ISO — **without** flashing a USB, replacing your OS, or modifying `/usr`.

> **Unofficial helper scripts only.** This repository does **not** redistribute any KDE or Tokamak binaries, images, or themes.
> Tokamak is a personal design proposal by **Niccolò Venerandi** — official downloads come directly from [nicco.love/tokamak](https://nicco.love/tokamak/#desktop); read the proposal on [The Libre News](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/).

---

## One-command install / update (~545 MB, no 8.5 GB ISO needed)

Fetch and install the latest standalone `tokamak_<version>.raw` directly from upstream R2 (with SHA-256 verification):

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- --update
```

Or install from a local `.raw` or `.iso` file in `~/Downloads/`:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash
```

Prefer to inspect before running?

```bash
git clone https://github.com/o-abuawad/tokamak-session.git
cd tokamak-session
./install.sh --check               # check nicco.love for a new build or rebuild (read-only)
./install.sh --verify              # verify /opt/tokamak, session entry, Qt ABI, links & overrides
./install.sh --report              # print privacy-redacted Markdown debug report for issues
./install.sh --dry-run path.raw    # inspect .raw/.iso, check Qt version & links (no changes)
./install.sh --update              # download ~545 MB .raw, verify SHA-256, and install/stage
```

### Automatic update notifications (default OFF)

The update-check timer is **off by default**. During an interactive install you'll be asked `[y/N]` if you want to enable it, or toggle it anytime:

Enable a lightweight systemd user timer that checks `download.json` + the ~90-byte `.sha256` file **2 minutes after login and every 6 hours** (no background downloads) and sends a desktop notification when a new build or same-version rebuild appears:

```bash
./install.sh --enable-auto-check
```

Disable it anytime:

```bash
./install.sh --disable-auto-check
```

### Updating while logged into Tokamak (`TOKAMAK=1`)

Running `./install.sh --update` inside a live Tokamak session **never** wipes your running `/opt/tokamak`. Instead, it downloads & verifies the new image, stages it into `/opt/tokamak.new`, and lets you choose:

1. **Stage now, log out immediately, and swap automatically** — launches a detached root `systemd-run` unit that waits for your session to exit, atomically swaps `/opt/tokamak` ↔ `/opt/tokamak.new` (~1 second), refreshes `~/.local/share/` assets, and leaves you at the login screen ready to log straight back in.
2. **Stage now and swap on your next logout** — keeps working until you log out normally.
3. **Cancel** — keeps the verified `.raw` in `~/.cache/tokamak-session/`.

### After installing
1. Log out (no reboot needed).
2. On your login screen (SDDM / `plasmalogin`), select **Tokamak** instead of **Plasma (Wayland)**.
3. Inside Tokamak, open **System Settings → Colors & Themes** and apply **Tokamak** or **Tokamak Dark**.

---

## One-command uninstall

Log into your normal **Plasma (Wayland)** session first, then:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/uninstall.sh | bash
```

(Pass `--keep-user-assets` to keep the icons, color schemes, and CSS files in `~/.local/share/`.)

---

## What this touches (and what stays untouched)

| Path | Action |
|---|---|
| `/opt/tokamak/` | Created/atomically swapped — self-contained Tokamak build (+ `.tokamak-session-state` & isolated shims if needed) |
| `/usr/share/wayland-sessions/tokamak.desktop` | Added — creates the **Tokamak** login entry |
| `~/.local/share/` | Copies Tokamak icons, color schemes, Union CSS, Plasma desktoptheme, and Global Themes (skip with `--no-user-assets`) |
| `~/.config/systemd/user/tokamak-update-check.*` | Only created if you run `--enable-auto-check` |
| `~/.cache/tokamak-session/` | Stores latest verified `tokamak_<version>.raw` and `last-notified-sha256` |
| `/usr` & `/usr/lib` | **Untouched** |
| `/usr/share/wayland-sessions/plasma.desktop` | **Untouched** |
| `pacman` / OS packages | **Untouched** |

`tokamak-session` places its systemd user unit overrides into `$XDG_RUNTIME_DIR/systemd/user.control/` only while logged into the Tokamak session and removes them on logout.

---

## How it works

1. In `--check` / `--update` mode, reads `https://nicco.love/tokamak/download.json` and fetches the ~90-byte `tokamak_<version>.raw.sha256` from R2 so **both** version bumps and same-version rebuilds are detected.
2. In `.raw` mode, mounts the standalone EROFS image directly (~545 MB instead of ~8.5 GB). In `.iso` mode, parses the GPT partition table in pure Python to locate `KDELinuxLive` and `KDELinuxLiveExt` and mounts `usr/share/tokamak/tokamak.raw` read-only via `udisksctl` (auto-cleaned on exit).
3. Checks that your host `libQt6Core.so.6.x.y` matches Tokamak's Qt version (warns before continuing on mismatch).
4. Checks `libKGlobalAccelD.so.0` (`kwin_wayland`) and `libKF6ConfigWidgets.so.6` (`dolphin`) for missing symbols against `/usr/lib` — never overwriting a library already bundled in Tokamak; copies from the ISO base image or preserves an existing shim in `/opt/tokamak/lib/` when running `.raw`-only.
5. Verifies core binary links with `ldd -r`, stages into `/opt/tokamak.new`, and swaps atomically into `/opt/tokamak` (either immediately outside Tokamak, or via a detached `systemd-run` unit after logout when inside Tokamak).

---

## Options

| Flag | Description |
|---|---|
| `--check` | Read-only check for a newer build or same-version rebuild |
| `--verify` | Verify installed `/opt/tokamak`, `tokamak.desktop`, Qt ABI, binary links, user assets, shadowing overrides, and live session processes |
| `--report` | Print a privacy-redacted Markdown debug report (OS, Qt, EROFS, tools, links, safe config keys, recent logs) |
| `--update` | Download latest `tokamak_<version>.raw` (~545 MB), verify SHA-256, and install/stage |
| `--enable-auto-check` | Enable notify-only systemd user timer (default OFF; login + every 6 hours) |
| `--disable-auto-check` | Disable and remove the systemd user timer |
| `--stage-logout` | Inside Tokamak: stage update, log out immediately, swap automatically |
| `--stage-on-logout` | Inside Tokamak: stage update and swap on next logout |
| `--notify` | With `--check`: send a desktop notification when an update is available |
| `--dry-run` | Inspect ISO/RAW, check Qt version and binary linking, make **no** changes |
| `--force` | Proceed even if already up to date or host Qt version differs |
| `--no-user-assets` | Skip copying theme assets into `~/.local/share/` |

---

## Requirements & caveats

- **Requirements:** `bash`, `python3`, `curl`, `sha256sum`, `udisksctl` (`udisks2`), kernel EROFS support, `ldd`, and `sudo` or `pkexec`. Optional: `systemd-run`/`loginctl` (for staged logout swaps), `notify-send` (for update notifications), `nm` (for more accurate shim checks).
- **Updates / Qt ABI pinning:** `/opt/tokamak` is built against the exact Qt version in its release (`6.12.1`). When your rolling distro upgrades `qt6-base` across an ABI break, `/opt/tokamak` may stop starting until you update Tokamak — your stock Plasma session remains safe.
- **Rare `.raw`-only shim edge case:** If a future build omits a Frameworks library newer than your host copy *and* you don't already have that shim in `/opt/tokamak/lib/`, pass the full `.iso` once so the installer can grab that library from the base image.
- **No automatic passwordless relogin:** Staged logout updates stop cleanly at the login screen after swapping (~1 second) rather than modifying display-manager autologin configs or storing passwords.
- **Shared `~/.config/`:** Switching Global Theme inside Tokamak updates your normal `~/.config/`. Switch back to Breeze (or your usual theme) in System Settings whenever you like.

## Reporting a bug

If something fails or looks wrong on your distro, run:

```bash
./install.sh --report > tokamak-report.md
```

(Or without cloning: `curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- --report`.)

Paste the generated Markdown into a GitHub issue. It automatically redacts your home path and username, skips personal files/passwords, and includes OS/kernel/EROFS info, Qt versions, bundled library shims, `ldd -r` link checks, shadowing-override checks, relevant config keys, and recent swap/timer logs (`/var/log/tokamak-session-swap.log` and `tokamak-update-check.service`).

## Credits

- **Tokamak design system & builds:** [Niccolò Venerandi](https://nicco.love/tokamak/)
- **Article:** [A proposal for a new KDE styling system (The Libre News)](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/)

## License

MIT License — applies **only** to the scripts and documentation in this repository.
