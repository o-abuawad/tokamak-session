# tokamak-session

Install the experimental **Tokamak** KDE Plasma session **side-by-side** in `/opt/tokamak` directly from an official Tokamak KDE Linux ISO — **without** flashing a USB, replacing your OS, or modifying `/usr`.

> **Unofficial helper scripts only.** This repository does **not** redistribute any KDE or Tokamak binaries, images, or themes.
> Tokamak is a personal design proposal by **Niccolò Venerandi** — download the ISO directly from [nicco.love/tokamak](https://nicco.love/tokamak/#desktop) and read the proposal on [The Libre News](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/).

---

## One-command install

1. Download the Tokamak ISO from [nicco.love/tokamak/#desktop](https://nicco.love/tokamak/#desktop) into `~/Downloads/`.
2. Run:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash
```

Or pass a specific ISO path:

```bash
curl -fsSL https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh | bash -s -- /path/to/tokamak-kde-linux_*.iso
```

Prefer to inspect before running?

```bash
git clone https://github.com/o-abuawad/tokamak-session.git
cd tokamak-session
./install.sh --dry-run   # inspect ISO, check Qt version & library links (no changes)
./install.sh             # install /opt/tokamak + login session entry
```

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
| `/opt/tokamak/` | Created (~986 MB) — self-contained Tokamak build (+ isolated `libKGlobalAccelD.so.*` shim if needed) |
| `/usr/share/wayland-sessions/tokamak.desktop` | Added — creates the **Tokamak** login entry |
| `~/.local/share/` | Copies Tokamak icons, color schemes, Union CSS, Plasma desktoptheme, and Global Themes (skip with `--no-user-assets`) |
| `/usr` & `/usr/lib` | **Untouched** |
| `/usr/share/wayland-sessions/plasma.desktop` | **Untouched** |
| `pacman` / OS packages | **Untouched** |

`tokamak-session` places its systemd user unit overrides into `$XDG_RUNTIME_DIR/systemd/user.control/` only while logged into the Tokamak session and removes them on logout.

---

## How it works

1. Parses the GPT partition table of the Tokamak `SYSTEMD-REPART` ISO in pure Python to locate `KDELinuxLive` and `KDELinuxLiveExt`.
2. Mounts both EROFS partitions and `usr/share/tokamak/tokamak.raw` read-only via `udisksctl` (auto-cleaned on exit).
3. Checks that your host `libQt6Core.so.6.x.y` matches the ISO's Qt version (warns before continuing on mismatch).
4. Checks `kwin_wayland` for missing `KGlobalAccelD` symbols and, if needed, copies **only** the matching `libKGlobalAccelD.so.*` from the ISO base image into `/opt/tokamak/lib/`.
5. Copies `/opt/tokamak`, installs `tokamak.desktop`, optionally copies `~/.local/share/` assets, and runs `ldd -r` across core binaries and Union plugins.

---

## Options

| Flag | Description |
|---|---|
| `--dry-run` | Mount ISO, check Qt version and binary linking, make **no** changes |
| `--force` | Proceed even if host Qt version differs from the ISO |
| `--no-user-assets` | Skip copying theme assets into `~/.local/share/` |

---

## Requirements & caveats

- **Requirements:** `bash`, `python3`, `udisksctl` (`udisks2`), kernel EROFS support, `ldd`, and `sudo` or `pkexec`.
- **Tested on:** CachyOS (Plasma `6.8.4`, KWin `6.8.4`, Qt `6.12.1-2.1`, Union `6.8.4-1.1`) with `tokamak-kde-linux_202612210254-style.iso`.
- **Updates / Qt ABI pinning:** `/opt/tokamak` is built against the exact Qt version in its ISO (`6.12.1`). When your rolling distro upgrades `qt6-base` across an ABI break, `/opt/tokamak` may stop starting until you re-run `install.sh` with a newer Tokamak ISO — your stock Plasma session remains safe.
- **Minor optional deps:** `gwenview` inside `/opt/tokamak` may miss `libKDcrawQt6.so.5`, and Dolphin AppImage thumbnails may miss `libappimage.so.1.0`; neither affects the desktop or theme.
- **Shared `~/.config/`:** Switching Global Theme inside Tokamak updates your normal `~/.config/`. Switch back to Breeze (or your usual theme) in System Settings whenever you like.

## Credits

- **Tokamak design system & ISO:** [Niccolò Venerandi](https://nicco.love/tokamak/)
- **Article:** [A proposal for a new KDE styling system (The Libre News)](https://thelibre.news/a-proposal-for-a-new-kde-styling-system/)

## License

MIT License — applies **only** to the scripts and documentation in this repository.
