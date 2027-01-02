#!/usr/bin/env bash
# tokamak-session: install, verify, and update /opt/tokamak alongside stock KDE Plasma
# without touching /usr. Fetches official builds from https://nicco.love/tokamak/#desktop
set -euo pipefail

command -v python3 >/dev/null 2>&1 || {
    printf '\033[1;31m[ERR]\033[0m Required command not found: python3\n' >&2
    exit 1
}

_TOKAMAK_SELF="${BASH_SOURCE[0]:-}"
_TOKAMAK_PY="$(mktemp /tmp/tokamak-session.XXXXXX.py)"
trap 'rm -f "$_TOKAMAK_PY"' EXIT

cat <<'__TOKAMAK_PY__' > "$_TOKAMAK_PY"
import argparse
import concurrent.futures
import glob
import hashlib
import json
import os
import platform
import pwd
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

DOWNLOAD_JSON_URL = "https://nicco.love/tokamak/download.json"
TOKAMAK_SHA_URL = "https://download.tokam.ac/updates/v1/stable/tokamak.sha256"
TOKAMAK_FILES_URL = "https://download.tokam.ac/updates/v1/files"
RAW_INSTALL_URL = "https://raw.githubusercontent.com/o-abuawad/tokamak-session/main/install.sh"

OPT_DIR = Path("/opt/tokamak")
OPT_NEW = Path("/opt/tokamak.new")
OPT_OLD = Path("/opt/tokamak.old")
STATE_FILE = OPT_DIR / ".tokamak-session-state"
COMPAT_FILE = OPT_DIR / ".tokamak-compat.json"
DESKTOP_ENTRY = Path("/usr/share/wayland-sessions/tokamak.desktop")
SWAP_LOG = Path("/var/log/tokamak-session-swap.log")
TIMER_NAME = "tokamak-update-check"

# Libraries that must never be copied from an ISO base image onto a host
CORE_SYSTEM_LIB_PREFIXES = (
    "libc.so", "libm.so", "libpthread.so", "libdl.so", "librt.so",
    "libgcc_s.so", "libstdc++.so", "ld-linux", "libresolv.so",
    "libGL", "libEGL", "libGLES", "libOpenGL", "libvulkan", "libdrm", "libgbm",
    "libwayland-", "libX11", "libxcb", "libxkbcommon",
    "libdbus-1", "libsystemd", "libudev", "libpam", "libpolkit",
    "libpipewire", "libpulse",
)

# Same-ABI cross-distro SONAME aliases (safe to symlink inside /opt/tokamak/lib)
SONAME_ALIASES = {
    "libbz2.so.1.0": ("libbz2.so.1",),
    "liblmdb.so": ("liblmdb.so.0", "liblmdb.so.0.0.0"),
}

# Unbundled Qt 6 / KDE libs for isolated-qt mode (skipped when already in /opt/tokamak/lib)
ISOLATED_QT_LIBS = (
    "libQt6Core.so.6",
    "libQt6DBus.so.6",
    "libQt6Gui.so.6",
    "libQt6Network.so.6",
    "libQt6Widgets.so.6",
    "libQt6Qml.so.6",
    "libQt6QmlMeta.so.6",
    "libQt6QmlModels.so.6",
    "libQt6QmlWorkerScript.so.6",
    "libQt6Quick.so.6",
    "libQt6QuickControls2.so.6",
    "libQt6QuickControls2Impl.so.6",
    "libQt6QuickDialogs2.so.6",
    "libQt6QuickEffects.so.6",
    "libQt6QuickLayouts.so.6",
    "libQt6QuickShapes.so.6",
    "libQt6QuickTemplates2.so.6",
    "libQt6QuickWidgets.so.6",
    "libQt6ShaderTools.so.6",
    "libQt6Svg.so.6",
    "libQt6WaylandClient.so.6",
    "libQt6Concurrent.so.6",
    "libQt6Core5Compat.so.6",
    "libQt6EglFSDeviceIntegration.so.6",
    "libQt6EglFsKmsGbmSupport.so.6",
    "libQt6EglFsKmsSupport.so.6",
    "libQt6Multimedia.so.6",
    "libQt6MultimediaQuick.so.6",
    "libQt6MultimediaWidgets.so.6",
    "libQt6NetworkAuth.so.6",
    "libQt6OpenGL.so.6",
    "libQt6OpenGLWidgets.so.6",
    "libQt6Positioning.so.6",
    "libQt6PositioningQuick.so.6",
    "libQt6PrintSupport.so.6",
    "libQt6Sql.so.6",
    "libQt6SvgWidgets.so.6",
    "libQt6Test.so.6",
    "libQt6TextToSpeech.so.6",
    "libQt6UiTools.so.6",
    "libQt6WebChannel.so.6",
    "libQt6WebChannelQuick.so.6",
    "libQt6WebSockets.so.6",
    "libQt6WebView.so.6",
    "libQt6WebViewQuick.so.6",
    "libQt6WlShellIntegration.so.6",
    "libQt6XcbQpa.so.6",
    "libQt6Xml.so.6",
    "libKWaylandClient.so.6",
    "libKF6PurposeWidgets.so.6",
)

# Full Qt 6 plugin subdirs copied into /opt/tokamak/lib/qt6/plugins in isolated-qt mode
ISOLATED_QT_PLUGIN_DIRS = (
    "platforms",
    "iconengines",
    "wayland-decoration-client",
    "wayland-graphics-integration-client",
    "wayland-shell-integration",
    "platforminputcontexts",
    "tls",
    "xcbglintegrations",
    "networkinformation",
    "generic",
    "printsupport",
    "egldeviceintegrations",
    "position",
    "webview",
    "multimedia",
    "texttospeech",
)

# Curated plugin subdirs (avoid pulling OpenEXR/JXL/RAW camera codecs or DB drivers)
ISOLATED_QT_CURATED_PLUGINS = {
    "imageformats": "libq*.so",
    "sqldrivers": "libqsqlite.so",
}

# Core Qt 6 QML modules copied into /opt/tokamak/lib/qt6/qml in isolated-qt mode
ISOLATED_QT_QML_ENTRIES = (
    "Qt",
    "QML",
    "QtCore",
    "QtNetwork",
    "QtQml",
    "QtQuick",
    "Qt5Compat",
    "QtMultimedia",
    "builtins.qmltypes",
    "jsroot.qmltypes",
)

# Core login/desktop targets scanned for linker errors
CRITICAL_REL_TARGETS = (
    "bin/startplasma-wayland",
    "bin/kwin_wayland",
    "bin/kwin_wayland_wrapper",
    "bin/plasmashell",
    "bin/kded6",
    "lib/libkwin.so.6",
    "lib/libUnion.so.6",
    "lib/plugins/styles/UnionWidgetsStyle.so",
    "lib/plugins/union/union-platform-plasma.so",
)

EXTRA_REL_TARGETS = (
    "bin/ksmserver",
    "bin/ksplashqml",
    "bin/systemsettings",
    "bin/dolphin",
    "bin/krunner",
    "lib/libexec/kactivitymanagerd",
    "lib/libexec/xdg-desktop-portal-kde",
    "lib/libexec/org_kde_powerdevil",
    "lib/libexec/polkit-kde-authentication-agent-1",
    "lib/libexec/kscreenlocker_greet",
    "lib/libexec/ksmserver-logout-greeter",
    "bin/plasma-shutdown",
    "lib/qml/org/kde/plasma/private/digitalclock/libdigitalclockplugin.so",
    "lib/qml/org/kde/plasma/private/kicker/libkickerplugin.so",
)

# Distro package hints for common missing non-core libraries
PKG_HINTS = {
    "dnf": {
        "libmd4c.so.0": "md4c",
        "libbz2.so.1.0": "bzip2-libs",
        "liblmdb.so": "lmdb-libs",
        "libcanberra.so.0": "libcanberra",
        "liburing.so.2": "liburing",
        "libb2.so.1": "libb2",
        "libdouble-conversion.so.3": "double-conversion",
        "libxcvt.so.0": "libxcvt",
    },
    "zypper": {
        "libmd4c.so.0": "libmd4c0",
        "libbz2.so.1.0": "libbz2-1",
        "libcanberra.so.0": "libcanberra0",
        "liburing.so.2": "liburing2",
    },
    "apt": {
        "libmd4c.so.0": "libmd4c0",
        "libbz2.so.1.0": "libbz2-1.0",
        "liblmdb.so": "liblmdb0",
        "libcanberra.so.0": "libcanberra0",
        "liburing.so.2": "liburing2",
        "libb2.so.1": "libb2-1",
        "libdouble-conversion.so.3": "libdouble-conversion3",
        "libxcvt.so.0": "libxcvt0",
    },
    "pacman": {
        "libmd4c.so.0": "md4c",
    },
}


# --- Logging and TTY helpers --------------------------------------------------

def _color(code: str, text: str) -> str:
    if sys.stdout.isatty():
        return f"\033[{code}m{text}\033[0m"
    return text


def log(msg: str) -> None:
    print(f"{_color('1;34', '==>')} {msg}", flush=True)


def ok(msg: str) -> None:
    print(f"{_color('1;32', '[OK]')} {msg}", flush=True)


def warn(msg: str) -> None:
    tag = "\033[1;33m[WARN]\033[0m" if sys.stderr.isatty() else "[WARN]"
    print(f"{tag} {msg}", file=sys.stderr, flush=True)


def die(msg: str, code: int = 1) -> None:
    tag = "\033[1;31m[ERR]\033[0m" if sys.stderr.isatty() else "[ERR]"
    print(f"{tag} {msg}", file=sys.stderr, flush=True)
    raise SystemExit(code)


def has_tty() -> bool:
    if sys.stdin.isatty():
        return True
    try:
        with open("/dev/tty", "r", encoding="utf-8"):
            return True
    except OSError:
        return False


def prompt_tty(prompt: str) -> str:
    """Read interactive user input even when script was invoked via curl | bash."""
    if sys.stdin.isatty():
        return input(prompt).strip()
    with open("/dev/tty", "r", encoding="utf-8") as tty_in, open("/dev/tty", "w", encoding="utf-8") as tty_out:
        tty_out.write(prompt)
        tty_out.flush()
        return tty_in.readline().strip()


def run_cmd(cmd: list[str], *, env: dict[str, str] | None = None, check: bool = False) -> subprocess.CompletedProcess:
    merged = os.environ.copy()
    merged["LC_ALL"] = "C"
    if env:
        for k, v in env.items():
            if v is None:
                merged.pop(k, None)
            else:
                merged[k] = v
    return subprocess.run(cmd, capture_output=True, text=True, env=merged, check=check)


def sh_quote(s: str) -> str:
    return "'" + s.replace("'", "'\\''") + "'"


# --- ELF64 ABI inspector (stdlib-only, no readelf/nm dependency) --------------

def parse_ver_tuple(ver: str) -> tuple[int, ...]:
    nums = re.findall(r"\d+", ver)
    return tuple(int(n) for n in nums) if nums else ()


def read_elf_abi(path: str | Path) -> dict:
    """Parse ELF64 machine, DT_NEEDED, SHT_GNU_verdef, and SHT_GNU_verneed."""
    result = {
        "valid": False,
        "machine": 0,
        "needed": [],
        "verdef": set(),
        "verneed": {},
    }
    try:
        data = Path(path).read_bytes()
    except OSError:
        return result

    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return result

    e_machine = struct.unpack_from("<H", data, 18)[0]
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    if e_shoff == 0 or e_shentsize < 64:
        return result

    if e_shnum == 0 and e_shoff + 64 <= len(data):
        e_shnum = struct.unpack_from("<Q", data, e_shoff + 32)[0]

    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        if off + 64 > len(data):
            break
        sh_type = struct.unpack_from("<I", data, off + 4)[0]
        sh_offset, sh_size = struct.unpack_from("<QQ", data, off + 24)
        sh_link = struct.unpack_from("<I", data, off + 40)[0]
        sections.append((sh_type, sh_offset, sh_size, sh_link))

    def read_cstr(strtab: bytes, offset: int) -> str:
        if offset < 0 or offset >= len(strtab):
            return ""
        end = strtab.find(b"\x00", offset)
        if end == -1:
            end = len(strtab)
        return strtab[offset:end].decode("utf-8", "replace")

    result["valid"] = True
    result["machine"] = e_machine

    for sh_type, sh_offset, sh_size, sh_link in sections:
        if sh_link >= len(sections):
            continue
        _, str_off, str_sz, _ = sections[sh_link]
        if str_off + str_sz > len(data) or sh_offset + sh_size > len(data):
            continue
        strtab = data[str_off:str_off + str_sz]

        if sh_type == 6:  # SHT_DYNAMIC
            pos = sh_offset
            end = sh_offset + sh_size
            while pos + 16 <= end:
                d_tag, d_val = struct.unpack_from("<qQ", data, pos)
                if d_tag == 0:
                    break
                if d_tag == 1:  # DT_NEEDED
                    name = read_cstr(strtab, d_val)
                    if name:
                        result["needed"].append(name)
                pos += 16

        elif sh_type == 0x6FFFFFFD:  # SHT_GNU_verdef
            pos = sh_offset
            end = sh_offset + sh_size
            while pos + 20 <= end:
                _ver, _flags, _ndx, vd_cnt, _hash, vd_aux, vd_next = struct.unpack_from("<HHHHIII", data, pos)
                if vd_cnt > 0 and pos + vd_aux + 8 <= end:
                    vda_name = struct.unpack_from("<I", data, pos + vd_aux)[0]
                    name = read_cstr(strtab, vda_name)
                    if name:
                        result["verdef"].add(name)
                if vd_next == 0:
                    break
                pos += vd_next

        elif sh_type == 0x6FFFFFFE:  # SHT_GNU_verneed
            pos = sh_offset
            end = sh_offset + sh_size
            while pos + 16 <= end:
                _ver, vn_cnt, vn_file, vn_aux, vn_next = struct.unpack_from("<HHIII", data, pos)
                fname = read_cstr(strtab, vn_file)
                aux_pos = pos + vn_aux
                for _ in range(vn_cnt):
                    if aux_pos + 16 > end:
                        break
                    _h, _fl, _oth, vna_name, vna_next = struct.unpack_from("<IHHII", data, aux_pos)
                    vname = read_cstr(strtab, vna_name)
                    if vname:
                        result["verneed"].setdefault(fname, set()).add(vname)
                    if vna_next == 0:
                        break
                    aux_pos += vna_next
                if vn_next == 0:
                    break
                pos += vn_next

    return result


def extract_qt_priv_abi(verdef: set[str]) -> str:
    for v in sorted(verdef):
        if v.startswith("Qt_") and v.endswith("_PRIVATE_API"):
            return v
    return ""


def max_prefixed_ver(versions: set[str], prefix: str) -> str:
    best_t: tuple[int, ...] = ()
    best_s = ""
    for v in versions:
        if v.startswith(prefix):
            tail = v[len(prefix):]
            t = parse_ver_tuple(tail)
            if t and t > best_t:
                best_t = t
                best_s = tail
    return best_s


def qt_ver_in_dir(libdir: str | Path) -> str:
    matches = sorted(glob.glob(os.path.join(str(libdir), "libQt6Core.so.6.*.*")))
    if not matches:
        return ""
    return os.path.basename(matches[0]).removeprefix("libQt6Core.so.")


def is_core_system_lib(soname: str) -> bool:
    return any(soname.startswith(p) for p in CORE_SYSTEM_LIB_PREFIXES)


def parse_so_version(path_str: str) -> tuple[int, ...]:
    """Read trailing numeric version from a resolved shared library name."""
    if not path_str:
        return ()
    name = os.path.basename(os.path.realpath(path_str))
    m = re.search(r"\.so\.(\d+(?:\.\d+)*)$", name)
    return parse_ver_tuple(m.group(1)) if m else ()


def is_elf_file(path: Path) -> bool:
    try:
        with path.open("rb") as f:
            return f.read(4) == b"\x7fELF"
    except OSError:
        return False


def collect_internal_subdir_libs(tk_src: Path) -> set[str]:
    """Find bundled .so files living in /opt/tokamak/lib/<subdir>/ (e.g. libDiscoverCommon.so)."""
    lib_dir = tk_src / "lib"
    found: set[str] = set()
    if not lib_dir.is_dir():
        return found
    skip = {"plugins", "qml", "cmake", "pkgconfig", "libreoffice", "python3"}
    for entry in lib_dir.iterdir():
        if not entry.is_dir() or entry.is_symlink() or entry.name in skip or entry.name.startswith("python"):
            continue
        for root, _, files in os.walk(entry):
            for name in files:
                if ".so" in name:
                    found.add(name)
    return found


def collect_all_scan_targets(tk_src: Path) -> tuple[list[Path], list[Path]]:
    """Return (elf_bins_for_full_check, libs_and_plugins_for_missing_check)."""
    bins: list[Path] = []
    seen_bins: set[str] = set()
    for rel in ("bin", "libexec", "lib/libexec"):
        root = tk_src / rel
        if not root.is_dir():
            continue
        for dp, _, files in os.walk(root):
            for name in sorted(files):
                p = Path(dp) / name
                if p.is_symlink() or not p.is_file() or not is_elf_file(p):
                    continue
                s = str(p)
                if s not in seen_bins:
                    seen_bins.add(s)
                    bins.append(p)

    union_dir = tk_src / "lib/plugins/union"
    if union_dir.is_dir():
        for p in sorted(union_dir.glob("*.so")):
            s = str(p)
            if p.is_file() and s not in seen_bins:
                seen_bins.add(s)
                bins.append(p)

    libs: list[Path] = []
    seen_libs: set[str] = set()
    top_lib = tk_src / "lib"
    if top_lib.is_dir():
        for entry in sorted(top_lib.iterdir()):
            if ".so" in entry.name and not entry.is_symlink() and entry.is_file():
                s = str(entry)
                if s not in seen_libs:
                    seen_libs.add(s)
                    libs.append(entry)
    for sub in ("lib/plugins", "lib/qml"):
        root = tk_src / sub
        if not root.is_dir():
            continue
        for dp, _, files in os.walk(root):
            for name in sorted(files):
                if ".so" not in name:
                    continue
                p = Path(dp) / name
                if p.is_symlink() or not p.is_file():
                    continue
                s = str(p)
                if s not in seen_libs and s not in seen_bins:
                    seen_libs.add(s)
                    libs.append(p)
    return bins, libs


def resolve_lib_in_root(root: str | Path, soname: str, subdirs: tuple[str, ...] = ()) -> str:
    """Resolve soname strictly inside root (never escapes to host via absolute symlinks)."""
    root_real = os.path.realpath(str(root))
    root_prefix = root_real if root_real.endswith(os.sep) else root_real + os.sep
    search_dirs = subdirs if subdirs else ("",)
    for sub in search_dirs:
        cand = os.path.join(root_real, sub.lstrip("/"), soname) if sub else os.path.join(root_real, soname)
        cur = cand
        seen = set()
        valid = True
        while os.path.islink(cur):
            if cur in seen:
                valid = False
                break
            seen.add(cur)
            target = os.readlink(cur)
            if os.path.isabs(target):
                norm_t = os.path.normpath(target)
                if norm_t == root_real or norm_t.startswith(root_prefix):
                    cur = norm_t
                elif subdirs:
                    cur = os.path.normpath(os.path.join(root_real, target.lstrip("/")))
                else:
                    valid = False
                    break
            else:
                cur = os.path.normpath(os.path.join(os.path.dirname(cur), target))
            if cur != root_real and not cur.startswith(root_prefix):
                valid = False
                break
        if valid and os.path.isfile(cur):
            real = os.path.realpath(cur)
            if real == root_real or real.startswith(root_prefix):
                return real
    return ""


# --- Host environment discovery -----------------------------------------------

def parse_os_release() -> dict[str, str]:
    info: dict[str, str] = {}
    p = Path("/etc/os-release")
    if not p.is_file():
        return info
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            info[k.strip()] = v.strip().strip('"')
    return info


def detect_erofs_status() -> str:
    try:
        fs = Path("/proc/filesystems").read_text(encoding="utf-8", errors="replace")
        if re.search(r"\berofs\b", fs):
            return "loaded"
    except OSError:
        pass
    if shutil.which("modinfo") and run_cmd(["modinfo", "erofs"]).returncode == 0:
        return "module-available"
    return "missing"


def detect_readonly_usr() -> bool:
    for p in (Path("/usr/share/wayland-sessions"), Path("/usr/share"), Path("/usr")):
        if p.exists():
            try:
                if os.statvfs(str(p)).f_flag & getattr(os, "ST_RDONLY", 1):
                    return True
            except OSError:
                pass
            break
    if Path("/run/ostree-booted").exists():
        return True
    return False


def detect_host_glibc() -> str:
    try:
        val = os.confstr("CS_GNU_LIBC_VERSION")
        if val:
            m = re.search(r"(\d+\.\d+(?:\.\d+)?)", val)
            if m:
                return m.group(1)
    except (AttributeError, ValueError, OSError):
        pass
    if shutil.which("ldd"):
        out = run_cmd(["ldd", "--version"]).stdout
        m = re.search(r"(\d+\.\d+(?:\.\d+)?)", out.splitlines()[0] if out else "")
        if m:
            return m.group(1)
    return ""


def candidate_host_libdirs() -> list[str]:
    arch = platform.machine()
    dirs = ["/usr/lib", f"/usr/lib/{arch}-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/usr/lib64"]
    seen = []
    for d in dirs:
        if d not in seen and os.path.isdir(d):
            seen.append(d)
    return seen


def detect_host_libdir() -> str:
    dirs = candidate_host_libdirs()
    for d in dirs:
        if glob.glob(os.path.join(d, "libQt6Core.so.6.*.*")):
            return d
    for d in dirs:
        if os.path.exists(os.path.join(d, "libc.so.6")):
            return d
    return "/usr/lib"


def find_host_lib(soname: str, primary_libdir: str = "") -> str:
    dirs = ([primary_libdir] if primary_libdir else []) + candidate_host_libdirs()
    seen = set()
    for d in dirs:
        if not d or d in seen:
            continue
        seen.add(d)
        cand = os.path.join(d, soname)
        if os.path.exists(cand):
            return cand
    return ""


def find_host_qt_dir(sub: str, query_key: str, primary_libdir: str) -> str:
    dirs = [os.path.join(primary_libdir, "qt6", sub)] + [os.path.join(d, "qt6", sub) for d in candidate_host_libdirs()]
    for d in dirs:
        if os.path.isdir(d):
            return d
    arch = platform.machine()
    qtpaths_cands = [
        shutil.which("qtpaths6"),
        shutil.which("qtpaths-qt6"),
        "/usr/lib/qt6/bin/qtpaths",
        "/usr/lib64/qt6/bin/qtpaths",
        f"/usr/lib/{arch}-linux-gnu/qt6/bin/qtpaths",
    ]
    for q in qtpaths_cands:
        if q and os.access(q, os.X_OK):
            cp = run_cmd([q, "--query", query_key], env={"LD_LIBRARY_PATH": None})
            p = cp.stdout.strip()
            if cp.returncode == 0 and p and os.path.isdir(p):
                return p
    return ""


def find_plasma_dbus_helper() -> str:
    arch = platform.machine()
    cands = [
        "/usr/lib/plasma-dbus-run-session-if-needed",
        "/usr/libexec/plasma-dbus-run-session-if-needed",
        "/usr/lib64/plasma-dbus-run-session-if-needed",
        "/usr/lib64/libexec/plasma-dbus-run-session-if-needed",
        f"/usr/lib/{arch}-linux-gnu/libexec/plasma-dbus-run-session-if-needed",
        "/usr/lib/x86_64-linux-gnu/libexec/plasma-dbus-run-session-if-needed",
        shutil.which("plasma-dbus-run-session-if-needed"),
    ]
    for c in cands:
        if c and os.access(c, os.X_OK):
            return c
    return ""


def find_qdbus() -> str:
    arch = platform.machine()
    cands = [
        "/usr/lib/qt6/bin/qdbus",
        "/usr/lib64/qt6/bin/qdbus",
        f"/usr/lib/{arch}-linux-gnu/qt6/bin/qdbus",
        "/usr/lib/x86_64-linux-gnu/qt6/bin/qdbus",
        shutil.which("qdbus6"),
        shutil.which("qdbus-qt6"),
        shutil.which("qdbus"),
    ]
    for c in cands:
        if c and os.access(c, os.X_OK):
            return c
    return ""


def detect_pkg_manager() -> str:
    for pm, exe in (("dnf", "dnf"), ("zypper", "zypper"), ("apt", "apt-get"), ("pacman", "pacman")):
        if shutil.which(exe):
            return pm
    return ""


def detect_selinux() -> str:
    if shutil.which("getenforce"):
        cp = run_cmd(["getenforce"])
        if cp.returncode == 0 and cp.stdout.strip():
            return cp.stdout.strip()
    return "unavailable"


def detect_host() -> dict:
    libdir = detect_host_libdir()
    qt_core = os.path.join(libdir, "libQt6Core.so.6")
    qt_priv = extract_qt_priv_abi(read_elf_abi(qt_core)["verdef"]) if os.path.exists(qt_core) else ""
    stdcxx = find_host_lib("libstdc++.so.6", libdir)
    glibcxx = max_prefixed_ver(read_elf_abi(stdcxx)["verdef"], "GLIBCXX_") if stdcxx else ""
    return {
        "arch": platform.machine(),
        "kernel": platform.release(),
        "os_release": parse_os_release(),
        "erofs": detect_erofs_status(),
        "readonly_usr": detect_readonly_usr(),
        "selinux": detect_selinux(),
        "glibc": detect_host_glibc(),
        "glibcxx": glibcxx,
        "libdir": libdir,
        "qt_ver": qt_ver_in_dir(libdir),
        "qt_priv_abi": qt_priv,
        "qt_plugins": find_host_qt_dir("plugins", "QT_INSTALL_PLUGINS", libdir),
        "qt_qml": find_host_qt_dir("qml", "QT_INSTALL_QML", libdir),
        "plasma_dbus_helper": find_plasma_dbus_helper(),
        "qdbus_bin": find_qdbus(),
        "pkg_manager": detect_pkg_manager(),
    }


def user_paths() -> dict[str, Path]:
    home = Path(os.environ.get("HOME", str(Path.home())))
    xdg_data = Path(os.environ.get("XDG_DATA_HOME") or (home / ".local/share"))
    xdg_cache = Path(os.environ.get("XDG_CACHE_HOME") or (home / ".cache"))
    xdg_config = Path(os.environ.get("XDG_CONFIG_HOME") or (home / ".config"))
    return {
        "home": home,
        "user_data": xdg_data,
        "cache": xdg_cache / "tokamak-session",
        "data": xdg_data / "tokamak-session",
        "systemd_user": xdg_config / "systemd/user",
    }


# --- State & compatibility manifest helpers -----------------------------------

def read_state_file(path: Path | None = None) -> dict[str, str]:
    p = path or STATE_FILE
    state: dict[str, str] = {}
    if not p.is_file():
        return state
    for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            state[k.strip()] = v.strip()
    return state


def write_state_file(target_dir: Path, meta: dict[str, str]) -> None:
    p = target_dir / ".tokamak-session-state"
    lines = [
        f"version={meta.get('version', '')}",
        f"built={meta.get('built', '')}",
        f"fixes_in={meta.get('fixes_in', '')}",
        f"sha256={meta.get('sha256', '')}",
        f"source={meta.get('source', '')}",
    ]
    p.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(p, 0o644)


def read_compat_manifest(path: Path | None = None) -> dict:
    p = path or COMPAT_FILE
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}


def write_compat_manifest(target_dir: Path, data: dict) -> None:
    p = target_dir / ".tokamak-compat.json"
    p.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(p, 0o644)


# --- Linker analysis & distro package hints -----------------------------------

def collect_link_targets(prefix: Path, *, qt_plugins_dir: str = "") -> tuple[list[Path], set[str]]:
    targets: list[Path] = []
    critical: set[str] = set()
    for rel in CRITICAL_REL_TARGETS:
        p = prefix / rel
        if p.exists():
            targets.append(p)
            critical.add(str(p))
    for rel in EXTRA_REL_TARGETS:
        p = prefix / rel
        if p.exists():
            targets.append(p)
    for p in sorted((prefix / "lib/plugins/union").glob("*.so")):
        if p not in targets:
            targets.append(p)

    # Check active Qt runtime plugins (isolated /opt/tokamak/lib/qt6/plugins or host qt6 plugins)
    if qt_plugins_dir:
        qroot = Path(qt_plugins_dir)
        for rel, is_crit in (
            ("platforms/libqwayland.so", True),
            ("iconengines/libqsvgicon.so", False),
            ("imageformats/libqjpeg.so", False),
            ("imageformats/libqtiff.so", False),
            ("imageformats/libqwebp.so", False),
            ("sqldrivers/libqsqlite.so", False),
            ("tls/libqopensslbackend.so", False),
        ):
            p = qroot / rel
            if p.exists():
                targets.append(p)
                if is_crit:
                    critical.add(str(p))
    return targets, critical


def parse_ldd_output(
    text: str,
    tk_prefixes: tuple[str, ...],
    stale_opt_lib_prefix: str = "",
) -> dict:
    """Classify ldd -r output into missing libs, version mismatches, undefined symbols, and RUNPATH leaks."""
    not_found: list[str] = []
    ver_mismatch_lines: list[str] = []
    ver_mismatch_host_libs: list[str] = []
    undef_lines: list[str] = []
    undef_host_libs: list[str] = []
    undef_internal_syms: list[tuple[str, str]] = []  # (symbol, internal_consumer_path)
    leaked_opt_libs: list[str] = []

    def is_internal(path_str: str) -> bool:
        return any(path_str.startswith(pref) for pref in tk_prefixes if pref)

    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        m_nf = re.match(r"^(\S+)\s+=>\s+not found$", s)
        if m_nf:
            not_found.append(m_nf.group(1))
            continue

        # Detect libs pulled from the previous live /opt/tokamak/lib via RUNPATH during staging.
        if stale_opt_lib_prefix:
            m_res = re.match(r"^(\S+)\s+=>\s+(\S+)\s+\(", s)
            if m_res:
                soname, resolved = m_res.group(1), m_res.group(2)
                if resolved.startswith(stale_opt_lib_prefix) and not is_internal(resolved):
                    leaked_opt_libs.append(soname)
                    continue

        # Example: /opt/tokamak/bin/kwin_wayland: /lib64/libQt6OpenGL.so.6: version `Qt_6_PRIVATE_API' not found (required by /opt/tokamak/lib/libQt6Quick.so.6)
        m_ver = re.search(r":\s+(\S+):\s+version\s+[`']([^']+)'\s+not found\s+\(required by\s+([^)]+)\)", s)
        if m_ver:
            ver_mismatch_lines.append(s)
            provider, _ver, consumer = m_ver.group(1), m_ver.group(2), m_ver.group(3)
            for candidate_path in (provider, consumer):
                if candidate_path.startswith("/") and not is_internal(candidate_path):
                    ver_mismatch_host_libs.append(os.path.basename(candidate_path))
            continue

        if "undefined symbol:" in s:
            undef_lines.append(s)
            m_u = re.search(r"undefined symbol:\s+([^,\s]+).*?\(([^)]+)\)\s*$", s)
            if m_u:
                sym, upath = m_u.group(1), m_u.group(2)
                if upath.startswith("/") and not is_internal(upath):
                    undef_host_libs.append(os.path.basename(upath))
                elif upath.startswith("/") and is_internal(upath):
                    undef_internal_syms.append((sym, upath))

    return {
        "not_found": sorted(set(not_found)),
        "ver_mismatch_lines": ver_mismatch_lines,
        "ver_mismatch_host_libs": sorted(set(ver_mismatch_host_libs)),
        "undef_lines": undef_lines,
        "undef_host_libs": sorted(set(undef_host_libs)),
        "undef_internal_syms": undef_internal_syms,
        "leaked_opt_libs": sorted(set(leaked_opt_libs)),
    }


def format_ldd_issues(parsed: dict, max_undef: int = 8) -> list[str]:
    lines: list[str] = []
    for l in parsed["ver_mismatch_lines"]:
        lines.append(f"  {l}")
    for lib in parsed["not_found"]:
        lines.append(f"  {lib} => not found")
    seen_undef = []
    for l in parsed["undef_lines"]:
        if l not in seen_undef:
            seen_undef.append(l)
    for l in seen_undef[:max_undef]:
        lines.append(f"  {l}")
    if len(seen_undef) > max_undef:
        lines.append(f"  ... (+{len(seen_undef) - max_undef} more undefined symbol lines)")
    return lines


def check_links(
    prefix: Path,
    ldpath: str,
    *,
    qt_plugins_dir: str = "",
    pkg_manager: str = "",
    max_undef: int = 8,
    print_ok: bool = True,
    print_hints: bool = True,
) -> dict:
    targets, critical = collect_link_targets(prefix, qt_plugins_dir=qt_plugins_dir)
    tk_prefixes = (str(prefix), *ldpath.split(":"))
    all_missing: set[str] = set()
    critical_failures: list[str] = []
    any_fail = False
    report_lines: list[str] = []

    for tgt in targets:
        cp = run_cmd(["ldd", "-r", str(tgt)], env={"LD_LIBRARY_PATH": ldpath})
        combined = (cp.stdout or "") + "\n" + (cp.stderr or "")
        parsed = parse_ldd_output(combined, tk_prefixes)
        has_err = bool(parsed["not_found"] or parsed["ver_mismatch_lines"] or parsed["undef_lines"])
        if has_err:
            any_fail = True
            all_missing.update(parsed["not_found"])
            if str(tgt) in critical and (parsed["not_found"] or parsed["ver_mismatch_lines"]):
                critical_failures.append(str(tgt))
            header = f"[WARN] Link issues in {tgt}:"
            report_lines.append(header)
            details = format_ldd_issues(parsed, max_undef=max_undef)
            report_lines.extend(details)
            if print_ok:
                warn(f"Link issues in {tgt}:")
                for d in details:
                    print(d, file=sys.stderr)
        else:
            report_lines.append(f"[OK] {tgt}")
            if print_ok:
                ok(str(tgt))

    if all_missing and print_hints:
        print_missing_lib_hints(sorted(all_missing), pkg_manager)

    return {
        "ok": not any_fail,
        "critical_ok": len(critical_failures) == 0,
        "critical_failures": critical_failures,
        "missing": sorted(all_missing),
        "lines": report_lines,
    }


def print_missing_lib_hints(missing_libs: list[str], pkg_manager: str) -> None:
    if not missing_libs:
        return
    pm_map = PKG_HINTS.get(pkg_manager, {})
    pkgs: list[str] = []
    other: list[str] = []
    for lib in missing_libs:
        pkg = pm_map.get(lib)
        if pkg:
            pkgs.append(pkg)
        else:
            other.append(lib)
    if pkgs:
        uniq = sorted(set(pkgs))
        cmd_map = {
            "dnf": f"sudo dnf install {' '.join(uniq)}",
            "zypper": f"sudo zypper install {' '.join(uniq)}",
            "apt": f"sudo apt install {' '.join(uniq)}",
            "pacman": f"sudo pacman -S {' '.join(uniq)}",
        }
        if pkg_manager in cmd_map:
            warn(f"Install missing host packages: {cmd_map[pkg_manager]}")
    if other:
        warn(f"Unresolved libraries not provided by the host: {', '.join(other)}")
        warn(
            "If your distro ships a different SONAME or Qt private ABI, run install.sh once with the full "
            "Tokamak ISO (~8.5 GB) so it can isolate them inside /opt/tokamak/lib/."
        )


# --- Upstream metadata & image inspection -------------------------------------

def fetch_remote_meta() -> dict[str, str]:
    try:
        req = urllib.request.Request(DOWNLOAD_JSON_URL, headers={"User-Agent": "tokamak-session"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            d = json.loads(resp.read().decode("utf-8"))
    except Exception as exc:
        die(f"Failed to fetch {DOWNLOAD_JSON_URL}: {exc}")

    version = str(d.get("version", "")).strip()
    if not version:
        die("Could not determine latest Tokamak version from download.json.")

    # Use download.tokam.ac/updates/v1/stable/tokamak.sha256 for the .raw path and hash
    try:
        with urllib.request.urlopen(urllib.request.Request(TOKAMAK_SHA_URL, headers={"User-Agent": "tokamak-session"}), timeout=20) as resp:
            sha_text = resp.read().decode("utf-8").strip()
    except Exception as exc:
        die(f"Failed to fetch {TOKAMAK_SHA_URL}: {exc}")

    first_line = sha_text.splitlines()[0].strip() if sha_text else ""
    parts = first_line.split(None, 1)
    if len(parts) != 2 or not re.fullmatch(r"[0-9a-f]{64}", parts[0]):
        die(f"Invalid manifest line from {TOKAMAK_SHA_URL}: {first_line}")
    sha256 = parts[0]
    rel_raw = parts[1].lstrip("*").strip()
    if not rel_raw.endswith(".raw") or ".." in rel_raw:
        die(f"Unexpected .raw path in {TOKAMAK_SHA_URL}: {rel_raw}")
    raw_url = f"{TOKAMAK_FILES_URL}/{rel_raw}"

    raw_mb = "?"
    try:
        head_req = urllib.request.Request(raw_url, method="HEAD", headers={"User-Agent": "tokamak-session"})
        with urllib.request.urlopen(head_req, timeout=20) as resp:
            cl = resp.headers.get("Content-Length", "")
            if cl.isdigit():
                raw_mb = str((int(cl) + 524288) // 1048576)
    except Exception:
        pass

    return {
        "version": version,
        "built": str(d.get("built", "")).strip(),
        "fixes_in": str(d.get("fixes_in", "")).strip(),
        "sha256": sha256,
        "raw_url": raw_url,
        "raw_mb": raw_mb,
    }


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def identify_image(path: Path) -> str:
    with path.open("rb") as fh:
        fh.seek(512)
        gpt = fh.read(8)
        fh.seek(1024)
        erofs = fh.read(4)
    if gpt == b"EFI PART":
        return "iso"
    if erofs == b"\xe2\xe1\xf5\xe0":
        return "raw"
    die(f"Unrecognized image format (expected GPT ISO or EROFS tokamak.raw): {path}")
    return ""


def parse_iso_partitions(path: Path) -> dict[str, tuple[int, int]]:
    sector = 512
    parts: dict[str, tuple[int, int]] = {}
    with path.open("rb") as fh:
        fh.seek(sector)
        hdr = fh.read(92)
        if len(hdr) < 92 or hdr[:8] != b"EFI PART":
            die("Not a valid GPT image (missing EFI PART header).")
        part_lba = struct.unpack_from("<Q", hdr, 72)[0]
        num_entries = struct.unpack_from("<I", hdr, 80)[0]
        entry_size = struct.unpack_from("<I", hdr, 84)[0]
        fh.seek(part_lba * sector)
        for _ in range(num_entries):
            entry = fh.read(entry_size)
            if len(entry) < 128:
                break
            if entry[:16] == b"\x00" * 16:
                continue
            first_lba, last_lba = struct.unpack_from("<QQ", entry, 32)
            name = entry[56:128].decode("utf-16le", "replace").rstrip("\x00")
            off = first_lba * sector
            size = (last_lba - first_lba + 1) * sector
            if "KDELinuxLiveExt" in name:
                parts["ext"] = (off, size)
            elif "KDELinuxLive" in name:
                parts["base"] = (off, size)
    if "base" not in parts or "ext" not in parts:
        die("Could not locate KDELinuxLive / KDELinuxLiveExt partitions inside ISO.")
    return parts


def download_raw(meta: dict[str, str], cache_dir: Path) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    cached = cache_dir / f"tokamak_{meta['version']}.raw"
    part = cache_dir / f"tokamak_{meta['version']}.raw.part"

    if cached.is_file():
        log(f"Found cached {cached}; verifying SHA-256...")
        if sha256_file(cached) == meta["sha256"]:
            ok("Cached .raw matches expected SHA-256; skipping download.")
            return cached
        warn("Cached .raw checksum mismatch; re-downloading.")
        cached.unlink(missing_ok=True)

    for old in cache_dir.glob("tokamak_*.raw"):
        if old != cached:
            old.unlink(missing_ok=True)

    log(f"Downloading tokamak_{meta['version']}.raw (~{meta['raw_mb']} MB)...")
    if shutil.which("curl"):
        cp = subprocess.run(["curl", "-fL", "--progress-bar", "-o", str(part), meta["raw_url"]])
        if cp.returncode != 0:
            part.unlink(missing_ok=True)
            die(f"Download failed: {meta['raw_url']}")
    else:
        try:
            with urllib.request.urlopen(meta["raw_url"], timeout=60) as resp, part.open("wb") as out:
                shutil.copyfileobj(resp, out, length=1024 * 1024)
        except Exception as exc:
            part.unlink(missing_ok=True)
            die(f"Download failed: {exc}")

    log("Verifying SHA-256...")
    got = sha256_file(part)
    if got != meta["sha256"]:
        part.unlink(missing_ok=True)
        die(f"SHA-256 mismatch! Expected {meta['sha256']}, got {got}")
    part.replace(cached)
    ok(f"Verified tokamak_{meta['version']}.raw.")
    return cached


# --- Mounting & privileged installation engine --------------------------------

class MountStack:
    """Read-only EROFS loop mount manager with guaranteed LIFO teardown."""

    def __init__(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="tokamak-mount-", dir="/run" if os.access("/run", os.W_OK) else "/tmp"))
        self.mounts: list[Path] = []
        self.loops: list[str] = []

    def __enter__(self) -> "MountStack":
        for mod in ("erofs", "loop"):
            if shutil.which("modprobe"):
                run_cmd(["modprobe", mod])
        return self

    def mount_erofs(self, file_path: Path, name: str, offset: int | None = None, size: int | None = None) -> Path:
        cmd = ["losetup", "--find", "--show", "--read-only"]
        if offset is not None and size is not None:
            cmd += ["--offset", str(offset), "--sizelimit", str(size)]
        cmd.append(str(file_path))
        cp = run_cmd(cmd)
        if cp.returncode != 0 or not cp.stdout.strip():
            die(f"losetup failed for {file_path}: {cp.stderr.strip()}")
        loop_dev = cp.stdout.strip()
        self.loops.append(loop_dev)

        mnt = self.root / name
        mnt.mkdir(parents=True, exist_ok=True)
        cp_m = run_cmd(["mount", "-t", "erofs", "-o", "ro", loop_dev, str(mnt)])
        if cp_m.returncode != 0:
            die(f"Failed to mount {loop_dev} as erofs: {cp_m.stderr.strip()}")
        self.mounts.append(mnt)
        return mnt

    def close(self) -> None:
        while self.mounts:
            mnt = self.mounts.pop()
            for _ in range(6):
                cp = run_cmd(["umount", str(mnt)])
                if cp.returncode == 0 or not os.path.ismount(str(mnt)):
                    break
                time.sleep(0.25)
        while self.loops:
            dev = self.loops.pop()
            for _ in range(4):
                cp = run_cmd(["losetup", "-d", dev])
                if cp.returncode == 0:
                    break
                time.sleep(0.2)
        shutil.rmtree(self.root, ignore_errors=True)

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()


def inspect_tokamak_requirements(tk_src: Path, base_mnt: Path | None = None) -> dict:
    min_glibc_t: tuple[int, ...] = ()
    min_glibc = ""
    min_glibcxx_t: tuple[int, ...] = ()
    min_glibcxx = ""
    qt_need_versions: set[str] = set()
    qt_need_priv = ""

    probe_rels = (
        "bin/startplasma-wayland",
        "bin/kwin_wayland",
        "bin/plasmashell",
        "bin/kded6",
        "lib/libQt6Core.so.6",
        "lib/libQt6Gui.so.6",
        "lib/libkwin.so.6",
        "lib/libUnion.so.6",
    )
    for rel in probe_rels:
        p = tk_src / rel
        if not p.exists():
            continue
        abi = read_elf_abi(p)
        all_needs = set().union(*abi["verneed"].values()) if abi["verneed"] else set()
        g = max_prefixed_ver(all_needs, "GLIBC_")
        if g and parse_ver_tuple(g) > min_glibc_t:
            min_glibc_t = parse_ver_tuple(g)
            min_glibc = g
        gx = max_prefixed_ver(all_needs, "GLIBCXX_")
        if gx and parse_ver_tuple(gx) > min_glibcxx_t:
            min_glibcxx_t = parse_ver_tuple(gx)
            min_glibcxx = gx
        for libname, vers in abi["verneed"].items():
            if libname.startswith("libQt6"):
                qt_need_versions.update(vers)
                if not qt_need_priv:
                    qt_need_priv = extract_qt_priv_abi(vers)

    qt_core = tk_src / "lib/libQt6Core.so.6"
    qt_ver = qt_ver_in_dir(tk_src / "lib")
    if qt_core.exists():
        qt_priv = extract_qt_priv_abi(read_elf_abi(qt_core)["verdef"])
    else:
        # Unbundled build (20261231+): fall back to base ISO for exact version and verneed for ABI tag
        if not qt_ver and base_mnt is not None:
            qt_ver = qt_ver_in_dir(base_mnt / "usr/lib")
        qt_priv = qt_need_priv

    qt_min_minor = max_prefixed_ver(
        {v for v in qt_need_versions if re.fullmatch(r"Qt_\d+\.\d+", v)},
        "Qt_",
    )
    return {
        "qt_ver": qt_ver,
        "qt_min_minor": qt_min_minor,
        "qt_priv_abi": qt_priv,
        "qt_bundled": qt_core.exists(),
        "min_glibc": min_glibc,
        "min_glibcxx": min_glibcxx,
        "has_style": (tk_src / "share/union/styles/tokamak").is_dir(),
    }


def decide_compat_mode(host: dict, tk_req: dict) -> tuple[str, str]:
    if tk_req.get("qt_ver"):
        qt_match = bool(host["qt_ver"] and host["qt_ver"] == tk_req["qt_ver"])
    elif tk_req.get("qt_min_minor") and host["qt_ver"]:
        qt_match = parse_ver_tuple(host["qt_ver"]) >= parse_ver_tuple(tk_req["qt_min_minor"])
    else:
        qt_match = bool(host["qt_ver"])

    if tk_req.get("qt_priv_abi"):
        priv_match = bool(host["qt_priv_abi"] and host["qt_priv_abi"] == tk_req["qt_priv_abi"])
    else:
        priv_match = True

    if qt_match and priv_match:
        return "native", "Host Qt version and private ABI match Tokamak."
    reasons = []
    if not qt_match:
        need = tk_req.get("qt_ver") or (f">={tk_req['qt_min_minor']}" if tk_req.get("qt_min_minor") else "unknown")
        reasons.append(f"Qt version host={host['qt_ver'] or 'unknown'} vs tokamak={need}")
    if not priv_match:
        reasons.append(
            f"Qt private ABI host={host['qt_priv_abi'] or 'unknown'} vs tokamak={tk_req['qt_priv_abi'] or 'unknown'}"
        )
    return "isolated-qt", "; ".join(reasons)


def can_reuse_saved_compat(tk_req: dict) -> bool:
    saved = read_compat_manifest()
    if saved.get("mode") != "isolated-qt":
        return False
    if saved.get("qt_ver") != tk_req["qt_ver"] or saved.get("qt_priv_abi") != tk_req["qt_priv_abi"]:
        return False
    if not (OPT_DIR / "lib/qt6/plugins/platforms/libqwayland.so").exists():
        return False
    return True


def find_soname_aliases(tk_src: Path, host: dict) -> dict[str, str]:
    """Return {soname: host_target_path} for safe same-ABI distro SONAME differences."""
    aliases: dict[str, str] = {}
    for soname, alts in SONAME_ALIASES.items():
        if (tk_src / "lib" / soname).exists():
            continue
        if find_host_lib(soname, host["libdir"]):
            continue
        target = ""
        for alt in alts:
            target = find_host_lib(alt, host["libdir"])
            if target:
                break
        if not target:
            for alt in alts:
                for d in [host["libdir"]] + candidate_host_libdirs():
                    m = sorted(glob.glob(os.path.join(d, f"{alt}.*")))
                    if m:
                        target = m[0]
                        break
                if target:
                    break
        if target:
            aliases[soname] = target
    return aliases


def plan_compat_layer(
    tk_src: Path,
    base_mnt: Path | None,
    host: dict,
    tk_req: dict,
    compat_mode: str,
    reuse_existing: bool,
) -> dict:
    """Resolve aliases, isolated Qt compat runtime, and reactive ldd-r shims without modifying /opt."""
    aliases = find_soname_aliases(tk_src, host)
    shims: dict[str, str] = {}  # {soname: real_source_file}
    copy_qt_runtime_from: str = ""  # "base" | "existing" | ""

    base_subdirs = ("usr/lib", f"usr/lib/{platform.machine()}-linux-gnu", "usr/lib/x86_64-linux-gnu", "usr/lib64")

    def queue_shim(soname: str, src_real: str) -> None:
        if not src_real or not os.path.isfile(src_real):
            return
        if (tk_src / "lib" / soname).exists() or soname in shims or soname in aliases:
            return
        shims[soname] = src_real

    def host_needs_shim(soname: str, src_path: str) -> bool:
        host_lib = find_host_lib(soname, host["libdir"])
        if not host_lib:
            return True
        src_ver = parse_so_version(src_path)
        host_ver = parse_so_version(host_lib)
        return bool(src_ver and host_ver and src_ver > host_ver)

    def resolve_shim_source(soname: str) -> str:
        src = resolve_lib_in_root(base_mnt, soname, base_subdirs) if base_mnt is not None else ""
        if not src and (OPT_DIR / "lib").is_dir():
            src = resolve_lib_in_root(OPT_DIR / "lib", soname)
        return src

    # Layer 2: Isolated Qt 6 runtime (plus carry forward saved shims when updating from .raw)
    if compat_mode == "isolated-qt":
        if base_mnt is not None:
            copy_qt_runtime_from = "base"
            for soname in ISOLATED_QT_LIBS:
                if (tk_src / "lib" / soname).exists():
                    continue
                src = resolve_lib_in_root(base_mnt, soname, base_subdirs)
                if src:
                    queue_shim(soname, src)
        elif reuse_existing:
            copy_qt_runtime_from = "existing"
            saved = read_compat_manifest()
            for soname in saved.get("shims", {}):
                if (tk_src / "lib" / soname).exists():
                    continue
                src = resolve_lib_in_root(OPT_DIR / "lib", soname)
                if src:
                    queue_shim(soname, src)
    elif base_mnt is None and (OPT_DIR / "lib").is_dir():
        # Keep previously synced shims on .raw updates until the host catches up.
        saved = read_compat_manifest()
        for soname in saved.get("shims", {}):
            if (tk_src / "lib" / soname).exists() or is_core_system_lib(soname):
                continue
            src = resolve_lib_in_root(OPT_DIR / "lib", soname)
            if src and host_needs_shim(soname, src):
                queue_shim(soname, src)

    internal_subdir_libs = collect_internal_subdir_libs(tk_src)
    stale_opt_prefix = ""
    if (OPT_DIR / "lib").is_dir() and os.path.realpath(str(tk_src)) != os.path.realpath(str(OPT_DIR)):
        stale_opt_prefix = os.path.realpath(str(OPT_DIR / "lib")) + os.sep

    # Build temporary symlink dir so ldd -r sees queued aliases & shims during closure
    with tempfile.TemporaryDirectory(prefix="tokamak-shimcheck-") as tmp_dir:
        tmp_path = Path(tmp_dir)

        def link_into_tmp(soname: str, target: str) -> None:
            dst = tmp_path / soname
            dst.unlink(missing_ok=True)
            dst.symlink_to(target)

        for s, t in aliases.items():
            link_into_tmp(s, t)
        for s, t in shims.items():
            link_into_tmp(s, t)

        ld_check = f"{tk_src / 'lib'}:{tmp_path}"
        if compat_mode == "isolated-qt":
            if copy_qt_runtime_from == "base" and base_mnt is not None:
                qt_plugins_dir = str(base_mnt / "usr/lib/qt6/plugins")
            elif copy_qt_runtime_from == "existing":
                qt_plugins_dir = str(OPT_DIR / "lib/qt6/plugins")
            else:
                qt_plugins_dir = ""
        else:
            qt_plugins_dir = host["qt_plugins"]

        # Layer 3: Scan all ELF bins/libs/plugins automatically (handles not found, version mismatch, undefined symbols, RUNPATH leaks)
        tried: set[str] = set(aliases) | set(shims)
        tk_prefixes = (str(tk_src), str(tmp_path))
        has_nm = bool(shutil.which("nm"))
        nm_sym_cache: dict[str, set[str]] = {}
        ldd_env = {"LD_LIBRARY_PATH": ld_check}

        def get_defined_syms(lib_file: str) -> set[str]:
            if lib_file not in nm_sym_cache:
                cp_nm = run_cmd(["nm", "-D", "--defined-only", lib_file])
                if cp_nm.returncode == 0:
                    nm_sym_cache[lib_file] = {
                        line.split()[-1] for line in cp_nm.stdout.splitlines() if line.strip()
                    }
                else:
                    nm_sym_cache[lib_file] = set()
            return nm_sym_cache[lib_file]

        def run_ldd_one(args: tuple[str, bool]) -> tuple[str, dict]:
            tgt_path, relocate = args
            cmd = ["ldd", "-r", tgt_path] if relocate else ["ldd", tgt_path]
            cp = run_cmd(cmd, env=ldd_env)
            parsed = parse_ldd_output((cp.stdout or "") + "\n" + (cp.stderr or ""), tk_prefixes, stale_opt_prefix)
            return tgt_path, parsed

        core_targets, _ = collect_link_targets(tk_src, qt_plugins_dir=qt_plugins_dir)
        all_bins, all_libs = collect_all_scan_targets(tk_src)
        full_check_set: list[Path] = []
        seen_full: set[str] = set()
        for p in list(core_targets) + all_bins:
            s = str(p)
            if s not in seen_full and p.exists():
                seen_full.add(s)
                full_check_set.append(p)
        fast_check_set = [p for p in all_libs if str(p) not in seen_full and p.exists()]
        checked_shims: set[str] = set()

        for _pass in range(8):
            added = 0
            shim_paths = [Path(p) for p in shims.values() if p not in checked_shims]
            checked_shims.update(str(p) for p in shim_paths)
            if _pass == 0:
                jobs = [(str(p), True) for p in full_check_set] + [(str(p), False) for p in fast_check_set]
                jobs += [(str(p), True) for p in shim_paths]
                scan_for_origin = full_check_set + fast_check_set + shim_paths
            else:
                if not shim_paths:
                    break
                jobs = [(str(p), True) for p in shim_paths]
                scan_for_origin = shim_paths

            candidates: set[str] = set()
            leaked: set[str] = set()
            internal_undefs: list[tuple[str, str]] = []

            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                for _tgt, parsed in pool.map(run_ldd_one, jobs):
                    candidates.update(parsed["not_found"])
                    candidates.update(parsed["ver_mismatch_host_libs"])
                    candidates.update(parsed["undef_host_libs"])
                    leaked.update(parsed["leaked_opt_libs"])
                    internal_undefs.extend(parsed["undef_internal_syms"])

            # Only carry forward RUNPATH-leaked libs if the host is missing them or has an older version.
            for soname in sorted(leaked):
                if soname in tried or soname in internal_subdir_libs or is_core_system_lib(soname):
                    continue
                if (tk_src / "lib" / soname).exists():
                    continue
                src = resolve_shim_source(soname)
                if src and host_needs_shim(soname, src):
                    candidates.add(soname)

            # If an internal Tokamak binary/lib has an undefined symbol (e.g. dolphin needing newer libKF6ConfigWidgets),
            # locate which direct DT_NEEDED library in BASE_MNT (or previous /opt/tokamak/lib) defines it.
            if internal_undefs and has_nm:
                by_consumer: dict[str, set[str]] = {}
                for sym, consumer in internal_undefs:
                    by_consumer.setdefault(consumer, set()).add(sym)
                for consumer, syms in by_consumer.items():
                    for needed_lib in read_elf_abi(consumer)["needed"]:
                        if (
                            needed_lib in tried
                            or needed_lib in internal_subdir_libs
                            or is_core_system_lib(needed_lib)
                            or (tk_src / "lib" / needed_lib).exists()
                        ):
                            continue
                        src = resolve_shim_source(needed_lib)
                        if src and any(s in get_defined_syms(src) for s in syms):
                            candidates.add(needed_lib)

            # Files inside base_mnt resolve $ORIGIN back to base_mnt/usr/lib,
            # which hides missing host libs like libjpeg.so.8 from ldd.
            if base_mnt is not None:
                base_real = os.path.realpath(str(base_mnt))
                base_prefix = base_real if base_real.endswith(os.sep) else base_real + os.sep
                for tgt in scan_for_origin:
                    if not os.path.realpath(str(tgt)).startswith(base_prefix):
                        continue
                    for dep in read_elf_abi(tgt)["needed"]:
                        if dep in tried or dep in internal_subdir_libs or is_core_system_lib(dep):
                            continue
                        if (tk_src / "lib" / dep).exists() or find_host_lib(dep, host["libdir"]):
                            continue
                        candidates.add(dep)

            for soname in sorted(candidates):
                if not soname or soname in tried or soname in internal_subdir_libs or is_core_system_lib(soname):
                    continue
                tried.add(soname)
                src = resolve_shim_source(soname)
                if src:
                    queue_shim(soname, src)
                    link_into_tmp(soname, src)
                    added += 1

            if added == 0:
                break

        link_res = check_links(
            tk_src,
            ld_check,
            qt_plugins_dir=qt_plugins_dir,
            pkg_manager=host["pkg_manager"],
            print_ok=True,
            print_hints=True,
        )

    return {
        "mode": compat_mode,
        "aliases": aliases,
        "shims": shims,
        "copy_qt_runtime_from": copy_qt_runtime_from,
        "link_res": link_res,
    }


def copy_qt_runtime_trees(src_qt_root: Path, dst_qt_root: Path, curated: bool = True) -> None:
    """Copy Qt 6 plugins and QML trees strictly inside /opt/tokamak.new/lib/qt6/."""
    src_plugins = src_qt_root / "plugins"
    dst_plugins = dst_qt_root / "plugins"
    dst_plugins.mkdir(parents=True, exist_ok=True)

    if curated:
        for d in ISOLATED_QT_PLUGIN_DIRS:
            s = src_plugins / d
            if s.is_dir():
                shutil.copytree(s, dst_plugins / d, symlinks=True, dirs_exist_ok=True)
        for d, pat in ISOLATED_QT_CURATED_PLUGINS.items():
            s = src_plugins / d
            if not s.is_dir():
                continue
            out_d = dst_plugins / d
            out_d.mkdir(parents=True, exist_ok=True)
            for item in s.glob(pat):
                if item.is_file() or item.is_symlink():
                    shutil.copy2(item, out_d / item.name, follow_symlinks=False)
    else:
        if src_plugins.is_dir():
            shutil.copytree(src_plugins, dst_plugins, symlinks=True, dirs_exist_ok=True)

    src_qml = src_qt_root / "qml"
    dst_qml = dst_qt_root / "qml"
    dst_qml.mkdir(parents=True, exist_ok=True)
    if curated:
        for entry in ISOLATED_QT_QML_ENTRIES:
            s = src_qml / entry
            if s.is_dir():
                shutil.copytree(s, dst_qml / entry, symlinks=True, dirs_exist_ok=True)
            elif s.is_file() or s.is_symlink():
                shutil.copy2(s, dst_qml / entry, follow_symlinks=False)
    else:
        if src_qml.is_dir():
            shutil.copytree(src_qml, dst_qml, symlinks=True, dirs_exist_ok=True)


def patch_tokamak_session_files(stage_dir: Path, host: dict, compat_mode: str) -> None:
    """Patch hardcoded Arch paths inside /opt/tokamak.new (never host /usr)."""
    sess = stage_dir / "libexec/tokamak-session"
    if sess.is_file():
        text = sess.read_text(encoding="utf-8")
        helper = host["plasma_dbus_helper"]
        if helper and helper != "/usr/lib/plasma-dbus-run-session-if-needed":
            text = text.replace("/usr/lib/plasma-dbus-run-session-if-needed", helper)

        # Read release hash from our state file so KDE caches reset on version changes
        old_rel = "N=$(sed -n 's/^TOKAMAK_RELEASE=//p' /usr/lib/extension-release.d/extension-release.tokamak)"
        new_rel = "N=$(sed -n 's/^sha256=//p' /opt/tokamak/.tokamak-session-state 2>/dev/null)"
        if old_rel in text:
            text = text.replace(old_rel, new_rel, 1)

        qt_plug_line = "export QT_PLUGIN_PATH=$P/lib/plugins:$P/lib/qt6/plugins${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}"
        qt_qml_line = "export QML_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml${QML_IMPORT_PATH:+:$QML_IMPORT_PATH}"
        qt_qml2_line = "export QML2_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml${QML2_IMPORT_PATH:+:$QML2_IMPORT_PATH}"

        if compat_mode == "isolated-qt":
            # Do not inherit or append incompatible host Qt plugin/QML dirs
            text = text.replace(qt_plug_line, "export QT_PLUGIN_PATH=$P/lib/plugins:$P/lib/qt6/plugins")
            text = text.replace(qt_qml_line, "export QML_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml")
            text = text.replace(qt_qml2_line, "export QML2_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml")
            # Register all Tokamak D-Bus services on older builds that only copy KOnlineAccounts
            old_cleanup = '  rm -f "$B"/org.kde{,.private}.KOnlineAccounts.service'
            new_cleanup = (
                '  if [ -f "$XDG_RUNTIME_DIR/tokamak-dbus-services" ]; then\n'
                '    while IFS= read -r _s; do [ -n "$_s" ] && rm -f "$B/$_s"; done < "$XDG_RUNTIME_DIR/tokamak-dbus-services"\n'
                '    rm -f "$XDG_RUNTIME_DIR/tokamak-dbus-services"\n'
                '    busctl --user --quiet call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig || true\n'
                '  fi'
            )
            old_cp = (
                'cp "$P"/share/dbus-1/services/org.kde{,.private}.KOnlineAccounts.service "$B/" &&\n'
                '  busctl --user --quiet call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig'
            )
            new_cp = (
                'touch "$XDG_RUNTIME_DIR/tokamak-dbus-services"\n'
                'for _f in "$P"/share/dbus-1/services/*.service; do\n'
                '  [ -f "$_f" ] || continue\n'
                '  _n=$(basename "$_f")\n'
                '  [ -e "$B/$_n" ] && continue\n'
                '  cp "$_f" "$B/$_n" && printf \'%s\\n\' "$_n" >> "$XDG_RUNTIME_DIR/tokamak-dbus-services"\n'
                'done\n'
                'busctl --user --quiet call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig'
            )
            if old_cleanup in text:
                text = text.replace(old_cleanup, new_cleanup, 1)
            if old_cp in text:
                text = text.replace(old_cp, new_cp, 1)
        else:
            if host["qt_plugins"] and host["qt_plugins"] != "/usr/lib/qt6/plugins" and host["qt_plugins"] not in text:
                text = text.replace(qt_plug_line, f"{qt_plug_line}:{host['qt_plugins']}")
            if host["qt_qml"] and host["qt_qml"] != "/usr/lib/qt6/qml" and host["qt_qml"] not in text:
                text = text.replace(qt_qml_line, f"{qt_qml_line}:{host['qt_qml']}")
                text = text.replace(qt_qml2_line, f"{qt_qml2_line}:{host['qt_qml']}")

        sess.write_text(text, encoding="utf-8")
        os.chmod(sess, 0o755)

    restore_unit = stage_dir / "lib/systemd/user/plasma-restoresession.service"
    if restore_unit.is_file() and host["qdbus_bin"] and host["qdbus_bin"] != "/usr/lib/qt6/bin/qdbus":
        txt = restore_unit.read_text(encoding="utf-8")
        restore_unit.write_text(txt.replace("/usr/lib/qt6/bin/qdbus", host["qdbus_bin"]), encoding="utf-8")


def apply_selinux_labels() -> None:
    if detect_selinux() in ("Disabled", "unavailable"):
        return
    if shutil.which("restorecon"):
        run_cmd(["restorecon", "-RF", str(OPT_DIR), str(DESKTOP_ENTRY)])
    if shutil.which("chcon"):
        for d in (OPT_DIR / "lib", OPT_DIR / "mesa/lib"):
            if d.is_dir():
                run_cmd(["chcon", "-R", "-t", "lib_t", str(d)])
        for d in (OPT_DIR / "bin", OPT_DIR / "libexec", OPT_DIR / "lib/libexec", OPT_DIR / "mesa/libexec"):
            if d.is_dir():
                run_cmd(["chcon", "-R", "-t", "bin_t", str(d)])


def copy_user_assets(src_root: Path, user_data: Path, user_home: Path) -> None:
    for rel in ("icons", "color-schemes", "plasma/desktoptheme", "plasma/look-and-feel", "union/styles", "wallpapers", "fonts"):
        (user_data / rel).mkdir(parents=True, exist_ok=True)

    def copy_tree_writable(src: Path, dst: Path) -> None:
        if not src.is_dir():
            return
        if dst.exists() or dst.is_symlink():
            shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(src, dst, symlinks=True)
        for root, dirs, files in os.walk(dst):
            for name in dirs:
                p = Path(root) / name
                if not p.is_symlink():
                    os.chmod(p, p.stat().st_mode | stat.S_IWUSR)
            for name in files:
                p = Path(root) / name
                if not p.is_symlink():
                    os.chmod(p, p.stat().st_mode | stat.S_IWUSR)

    copy_tree_writable(src_root / "share/icons/tokamak", user_data / "icons/tokamak")
    if (user_data / "icons/tokamak").is_dir() and shutil.which("gtk-update-icon-cache"):
        run_cmd(["gtk-update-icon-cache", "-f", str(user_data / "icons/tokamak")])

    copy_tree_writable(src_root / "share/plasma/desktoptheme/union", user_data / "plasma/desktoptheme/union")

    for f in (src_root / "share/color-schemes").glob("Tokamak*.colors"):
        if f.is_file():
            dst = user_data / "color-schemes" / f.name
            shutil.copy2(f, dst)
            os.chmod(dst, dst.stat().st_mode | stat.S_IWUSR)

    for d in (src_root / "share/plasma/look-and-feel").glob("org.kde.tokamak*.desktop"):
        copy_tree_writable(d, user_data / "plasma/look-and-feel" / d.name)

    for d in (src_root / "share/union/styles").glob("tokamak*"):
        copy_tree_writable(d, user_data / "union/styles" / d.name)

    for d in (src_root / "share/wallpapers").glob("Glass*"):
        copy_tree_writable(d, user_data / "wallpapers" / d.name)

    if (src_root / "share/fonts/tokamak").is_dir():
        copy_tree_writable(src_root / "share/fonts/tokamak", user_data / "fonts/tokamak")
        if shutil.which("fc-cache"):
            run_cmd(["fc-cache", "-f", str(user_data / "fonts/tokamak")], env={"HOME": str(user_home)})

    if shutil.which("kbuildsycoca6"):
        run_cmd(["kbuildsycoca6", "--noincremental"], env={"HOME": str(user_home)})


def stage_to_opt_new(
    tk_src: Path,
    base_mnt: Path | None,
    host: dict,
    tk_req: dict,
    meta: dict[str, str],
    plan: dict,
) -> None:
    shutil.rmtree(OPT_NEW, ignore_errors=True)
    shutil.rmtree(OPT_OLD, ignore_errors=True)

    log("Staging /opt/tokamak.new...")
    cp = run_cmd(["cp", "-a", str(tk_src), str(OPT_NEW)])
    if cp.returncode != 0:
        die(f"Failed to copy {tk_src} to {OPT_NEW}: {cp.stderr.strip()}")
    run_cmd(["chown", "-R", "root:root", str(OPT_NEW)], check=True)

    lib_dst = OPT_NEW / "lib"
    installed_shims: dict[str, str] = {}
    for soname, src_real in plan["shims"].items():
        real_name = os.path.basename(src_real)
        dst_file = lib_dst / real_name
        shutil.copy2(src_real, dst_file)
        os.chmod(dst_file, 0o755)
        os.chown(dst_file, 0, 0)
        if real_name != soname:
            link_path = lib_dst / soname
            link_path.unlink(missing_ok=True)
            link_path.symlink_to(real_name)
        installed_shims[soname] = real_name

    for soname, target in plan["aliases"].items():
        link_path = lib_dst / soname
        link_path.unlink(missing_ok=True)
        link_path.symlink_to(target)

    if plan["copy_qt_runtime_from"] == "base" and base_mnt is not None:
        log("Bundling isolated Qt 6 plugins and QML runtime into /opt/tokamak.new/lib/qt6/...")
        copy_qt_runtime_trees(base_mnt / "usr/lib/qt6", OPT_NEW / "lib/qt6", curated=True)
        run_cmd(["chown", "-R", "root:root", str(OPT_NEW / "lib/qt6")], check=True)
    elif plan["copy_qt_runtime_from"] == "existing" and (OPT_DIR / "lib/qt6").is_dir():
        log("Carrying forward isolated Qt 6 plugins and QML runtime from /opt/tokamak/lib/qt6/...")
        copy_qt_runtime_trees(OPT_DIR / "lib/qt6", OPT_NEW / "lib/qt6", curated=False)
        run_cmd(["chown", "-R", "root:root", str(OPT_NEW / "lib/qt6")], check=True)

    if (OPT_NEW / "bin/kwin_wayland").is_file() and shutil.which("setcap"):
        run_cmd(["setcap", "cap_sys_nice=ep", str(OPT_NEW / "bin/kwin_wayland")])

    patch_tokamak_session_files(OPT_NEW, host, plan["mode"])
    write_state_file(OPT_NEW, meta)
    write_compat_manifest(
        OPT_NEW,
        {
            "mode": plan["mode"],
            "qt_ver": tk_req["qt_ver"],
            "qt_priv_abi": tk_req["qt_priv_abi"],
            "aliases": plan["aliases"],
            "shims": installed_shims,
            "has_qt6_tree": (OPT_NEW / "lib/qt6").is_dir(),
        },
    )


def build_swap_script(session_id: str, target_user: str) -> str:
    return f"""#!/bin/sh
set -eu
LOG={sh_quote(str(SWAP_LOG))}
exec >>"$LOG" 2>&1
SID={sh_quote(session_id)}
TARGET_USER={sh_quote(target_user)}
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
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ]; then
    command -v restorecon >/dev/null 2>&1 && restorecon -RF /opt/tokamak /usr/share/wayland-sessions/tokamak.desktop >/dev/null 2>&1 || true
    if command -v chcon >/dev/null 2>&1; then
        chcon -R -t lib_t /opt/tokamak/lib >/dev/null 2>&1 || true
        [ -d /opt/tokamak/mesa/lib ] && chcon -R -t lib_t /opt/tokamak/mesa/lib >/dev/null 2>&1 || true
        chcon -R -t bin_t /opt/tokamak/bin /opt/tokamak/libexec /opt/tokamak/lib/libexec >/dev/null 2>&1 || true
        [ -d /opt/tokamak/mesa/libexec ] && chcon -R -t bin_t /opt/tokamak/mesa/libexec >/dev/null 2>&1 || true
    fi
    echo "Applied SELinux contexts"
fi
if [ -f /run/tokamak-update-assets.sh ]; then
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$TARGET_USER" -- /bin/sh /run/tokamak-update-assets.sh && echo "Refreshed user assets" || echo "WARN: user asset refresh failed"
    fi
    rm -f /run/tokamak-update-assets.sh
fi
echo "=== $(date -Iseconds) tokamak-session-swap finished ==="
rm -f /run/tokamak-apply-swap.sh
"""


def privileged_apply(job_file: Path) -> int:
    """Single-elevation root worker: mount image, check ABI, stage, swap or arm logout swap."""
    Path(f"{job_file}.started").touch()
    job = json.loads(job_file.read_text(encoding="utf-8"))
    image_path = Path(job["image_path"])
    img_type = job["img_type"]
    meta = dict(job["meta"])
    dry_run = bool(job["dry_run"])
    force = bool(job["force"])
    live_session = bool(job["live_session"])
    copy_assets = bool(job["copy_user_assets"])
    session_id = job.get("session_id", "")
    target_user = job["target_user"]
    user_data = Path(job["user_data"])
    user_home = Path(job["user_home"])

    host = detect_host()
    if host["arch"] != "x86_64":
        die(f"Unsupported architecture '{host['arch']}'. Tokamak builds are x86_64 only.")
    if host["erofs"] == "missing":
        die("Kernel EROFS support is missing (neither built-in nor loadable module).")
    if not dry_run and host["readonly_usr"] and not force:
        die(
            "Detected a read-only /usr (immutable/ostree distro). "
            "Installing /usr/share/wayland-sessions/tokamak.desktop requires a writable /usr."
        )
    if not host["plasma_dbus_helper"]:
        warn("plasma-dbus-run-session-if-needed not found on host; Tokamak login requires KDE Plasma Wayland (plasma-workspace).")

    stack = MountStack()

    def _handle_sig(signum, _frame):
        stack.close()
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)

    with stack:
        base_mnt: Path | None = None
        if img_type == "iso":
            log(f"Using ISO: {image_path}")
            parts = parse_iso_partitions(image_path)
            log("Mounting ISO partitions read-only...")
            base_mnt = stack.mount_erofs(image_path, "base", *parts["base"])
            ext_mnt = stack.mount_erofs(image_path, "ext", *parts["ext"])
            raw_file = ext_mnt / "usr/share/tokamak/tokamak.raw"
            if not raw_file.is_file():
                die(f"tokamak.raw not found inside KDELinuxLiveExt ({raw_file})")
            if not meta.get("sha256"):
                log("Computing SHA-256 of inner tokamak.raw...")
                meta["sha256"] = sha256_file(raw_file)
            if not meta.get("version"):
                m_ver = re.search(r"(\d{12})", image_path.name)
                if m_ver:
                    meta["version"] = m_ver.group(1)
            raw_mnt = stack.mount_erofs(raw_file, "raw")
            meta["source"] = meta.get("source") or "iso"
        else:
            log(f"Using standalone Tokamak image: {image_path}")
            log("Mounting EROFS image read-only...")
            if not meta.get("sha256"):
                meta["sha256"] = sha256_file(image_path)
            raw_mnt = stack.mount_erofs(image_path, "raw")
            meta["source"] = meta.get("source") or "raw"

        tk_src = raw_mnt / "opt/tokamak"
        desktop_src = raw_mnt / "usr/share/wayland-sessions/tokamak.desktop"
        if not tk_src.is_dir() or not desktop_src.is_file():
            die("Invalid Tokamak image: missing /opt/tokamak or tokamak.desktop.")

        tk_req = inspect_tokamak_requirements(tk_src, base_mnt)
        if tk_req["has_style"]:
            log("Tokamak visual style: included in this build.")
        else:
            warn("Tokamak visual style (share/union/styles/tokamak) was NOT found in this build.")

        log(
            f"ABI check — Tokamak: Qt {tk_req['qt_ver'] or '?'} ({tk_req['qt_priv_abi'] or '?'}), "
            f"glibc>={tk_req['min_glibc'] or '?'}, GLIBCXX>={tk_req['min_glibcxx'] or '?'}"
        )
        log(
            f"ABI check — Host:    Qt {host['qt_ver'] or '?'} ({host['qt_priv_abi'] or '?'}) in {host['libdir']}, "
            f"glibc={host['glibc'] or '?'}, GLIBCXX={host['glibcxx'] or '?'}"
        )

        # Hard ABI floor checks (glibc / libstdc++)
        if tk_req["min_glibc"] and host["glibc"] and parse_ver_tuple(host["glibc"]) < parse_ver_tuple(tk_req["min_glibc"]):
            msg = f"Host glibc ({host['glibc']}) is older than Tokamak requires (>= {tk_req['min_glibc']})."
            if not force:
                die(msg + " Tokamak binaries cannot run on this host without a newer glibc.")
            warn(msg + " Continuing because --force was set.")

        if tk_req["min_glibcxx"] and host["glibcxx"] and parse_ver_tuple(host["glibcxx"]) < parse_ver_tuple(tk_req["min_glibcxx"]):
            msg = f"Host libstdc++ (GLIBCXX_{host['glibcxx']}) is older than Tokamak requires (GLIBCXX_{tk_req['min_glibcxx']})."
            if not force:
                die(msg + " Tokamak binaries cannot run on this host without a newer libstdc++.")
            warn(msg + " Continuing because --force was set.")

        compat_mode, reason = decide_compat_mode(host, tk_req)
        reuse_existing = (compat_mode == "isolated-qt" and base_mnt is None and can_reuse_saved_compat(tk_req))
        if compat_mode == "native":
            ok(f"Compatibility mode: native ({reason})")
        else:
            log(f"Compatibility mode: isolated-qt ({reason})")
            if base_mnt is None and not reuse_existing:
                update_hint = ""
                if host["pkg_manager"] == "pacman" and host["qt_priv_abi"] == "Qt_6_PRIVATE_API":
                    update_hint = "  Fastest fix: run 'sudo pacman -Syu' to match Qt, then re-run this command.\n"
                msg = (
                    "Standalone .raw (~560 MB) cannot link against this host's Qt 6 libraries/plugins "
                    f"({reason}).\n"
                    f"{update_hint}"
                    "  Or download the full Tokamak ISO once from https://tokam.ac/\n"
                    "       and run: ./install.sh /path/to/tokamak-kde-linux_*.iso\n"
                    "  install.sh will bundle the matching Qt 6 runtime strictly inside /opt/tokamak/ (never touching /usr).\n"
                    "  Future './install.sh --update' runs will reuse it automatically."
                )
                if not force and not dry_run:
                    die(msg)
                warn(msg)

        log("Resolving compatibility aliases, shims, and verifying binary links...")
        plan = plan_compat_layer(tk_src, base_mnt, host, tk_req, compat_mode, reuse_existing)

        if plan["aliases"]:
            for s, t in sorted(plan["aliases"].items()):
                log(f"  Alias: /opt/tokamak/lib/{s} -> {t}")
        if plan["shims"]:
            log(f"  Isolated shims queued: {len(plan['shims'])} libraries (strictly inside /opt/tokamak/lib/)")

        if dry_run:
            if plan["link_res"]["critical_ok"]:
                ok("Dry run passed: all critical session binaries resolved cleanly.")
                return 0
            warn("Dry run found critical link issues above.")
            return 1

        if not plan["link_res"]["critical_ok"] and not force:
            die(
                "Aborting install because critical session binaries failed link verification: "
                + ", ".join(plan["link_res"]["critical_failures"])
                + "\nFix the missing dependencies above (or install once with the full Tokamak ISO). "
                "Use --force to override."
            )

        stage_to_opt_new(tk_src, base_mnt, host, tk_req, meta, plan)

        if live_session:
            run_cmd(["systemctl", "stop", "tokamak-session-swap.service"])
            run_cmd(["systemctl", "reset-failed", "tokamak-session-swap.service"])
            Path("/run/tokamak-update-assets.sh").unlink(missing_ok=True)
            shutil.copy2(desktop_src, "/run/tokamak-desktop.staged")
            os.chmod("/run/tokamak-desktop.staged", 0o644)

            if copy_assets:
                asset_sh = Path("/run/tokamak-update-assets.sh")
                asset_sh.write_text(
                    f"""#!/bin/sh
set -eu
SRC_ROOT=/opt/tokamak
TARGET_DATA={sh_quote(str(user_data))}
TARGET_HOME={sh_quote(str(user_home))}
mkdir -p "$TARGET_DATA/icons" "$TARGET_DATA/color-schemes" "$TARGET_DATA/plasma/desktoptheme" "$TARGET_DATA/plasma/look-and-feel" "$TARGET_DATA/union/styles" "$TARGET_DATA/wallpapers" "$TARGET_DATA/fonts"
copy_dir() {{ [ -d "$1" ] || return 0; rm -rf "$2"; cp -a "$1" "$2"; chmod -R u+w "$2"; }}
copy_dir "$SRC_ROOT/share/icons/tokamak" "$TARGET_DATA/icons/tokamak"
[ -d "$TARGET_DATA/icons/tokamak" ] && command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f "$TARGET_DATA/icons/tokamak" >/dev/null 2>&1 || true
copy_dir "$SRC_ROOT/share/plasma/desktoptheme/union" "$TARGET_DATA/plasma/desktoptheme/union"
for f in "$SRC_ROOT"/share/color-schemes/Tokamak*.colors; do [ -f "$f" ] || continue; cp -a "$f" "$TARGET_DATA/color-schemes/"; chmod u+w "$TARGET_DATA/color-schemes/$(basename "$f")"; done
for d in "$SRC_ROOT"/share/plasma/look-and-feel/org.kde.tokamak*.desktop; do copy_dir "$d" "$TARGET_DATA/plasma/look-and-feel/$(basename "$d")"; done
for d in "$SRC_ROOT"/share/union/styles/tokamak*; do copy_dir "$d" "$TARGET_DATA/union/styles/$(basename "$d")"; done
for d in "$SRC_ROOT"/share/wallpapers/Glass*; do copy_dir "$d" "$TARGET_DATA/wallpapers/$(basename "$d")"; done
if [ -d "$SRC_ROOT/share/fonts/tokamak" ]; then copy_dir "$SRC_ROOT/share/fonts/tokamak" "$TARGET_DATA/fonts/tokamak"; HOME="$TARGET_HOME" command -v fc-cache >/dev/null 2>&1 && fc-cache -f "$TARGET_DATA/fonts/tokamak" >/dev/null 2>&1 || true; fi
HOME="$TARGET_HOME"; export HOME
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
""",
                    encoding="utf-8",
                )
                os.chmod(asset_sh, 0o755)

            swap_sh = Path("/run/tokamak-apply-swap.sh")
            swap_sh.write_text(build_swap_script(session_id, target_user), encoding="utf-8")
            os.chmod(swap_sh, 0o700)
            cp = run_cmd(["systemd-run", "--unit=tokamak-session-swap", "--collect", "/bin/sh", str(swap_sh)])
            if cp.returncode != 0:
                die(f"Failed to arm tokamak-session-swap.service: {cp.stderr.strip()}")
            ok("Staged in /opt/tokamak.new and armed logout swap (running session untouched).")
            return 0

        # Atomic swap outside Tokamak session
        log("Swapping /opt/tokamak.new -> /opt/tokamak...")
        if OPT_DIR.exists():
            OPT_DIR.rename(OPT_OLD)
        try:
            OPT_NEW.rename(OPT_DIR)
        except OSError as exc:
            if OPT_OLD.exists() and not OPT_DIR.exists():
                OPT_OLD.rename(OPT_DIR)
            die(f"Atomic swap failed (rolled back): {exc}")
        shutil.rmtree(OPT_OLD, ignore_errors=True)

        DESKTOP_ENTRY.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(desktop_src, DESKTOP_ENTRY)
        os.chmod(DESKTOP_ENTRY, 0o644)
        os.chown(DESKTOP_ENTRY, 0, 0)
        apply_selinux_labels()

        ok("Installed /opt/tokamak and /usr/share/wayland-sessions/tokamak.desktop.")
        return 0


def run_privileged_self(job: dict) -> int:
    py_path = os.environ.get("TOKAMAK_PY_PATH") or os.path.abspath(sys.argv[0])
    # Put job.json and .started in a user-owned dir (no sticky bit) so cleanup can always unlink both.
    job_dir = Path(tempfile.mkdtemp(prefix="tokamak-job-"))
    job_path = job_dir / "job.json"
    started = Path(f"{job_path}.started")
    job_path.write_text(json.dumps(job), encoding="utf-8")
    try:
        cmd = [sys.executable, py_path, "--internal-privileged-apply", str(job_path)]
        if os.geteuid() == 0:
            return subprocess.run(cmd).returncode
        if (sys.stdin.isatty() or sys.stdout.isatty()) and shutil.which("sudo"):
            rc = subprocess.run(["sudo", *cmd]).returncode
            # Don't retry with pkexec if sudo actually launched the worker and it exited on purpose.
            if rc == 0 or started.exists():
                return rc
            if shutil.which("pkexec"):
                return subprocess.run(["pkexec", *cmd]).returncode
            return rc
        if shutil.which("pkexec"):
            return subprocess.run(["pkexec", *cmd]).returncode
        if shutil.which("sudo"):
            return subprocess.run(["sudo", *cmd]).returncode
        die("Neither sudo nor pkexec is available.")
        return 1
    finally:
        shutil.rmtree(job_dir, ignore_errors=True)


# --- User-facing commands: timer, check, verify, report, uninstall ------------

def reconstruct_self_script(dst: Path) -> None:
    self_src = os.environ.get("TOKAMAK_SELF_PATH", "")
    if self_src and os.path.isfile(self_src) and not self_src.startswith("/dev/fd/"):
        shutil.copy2(os.path.realpath(self_src), dst)
        os.chmod(dst, 0o755)
        return
    py_path = os.environ.get("TOKAMAK_PY_PATH", "")
    if py_path and os.path.isfile(py_path):
        body = Path(py_path).read_text(encoding="utf-8")
        wrapper = (
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            "command -v python3 >/dev/null 2>&1 || { printf '\\033[1;31m[ERR]\\033[0m Required command not found: python3\\n' >&2; exit 1; }\n"
            '_TOKAMAK_SELF="${BASH_SOURCE[0]:-}"\n'
            '_TOKAMAK_PY="$(mktemp /tmp/tokamak-session.XXXXXX.py)"\n'
            'trap \'rm -f "$_TOKAMAK_PY"\' EXIT\n'
            "cat <<'__TOKAMAK_PY__' > \"$_TOKAMAK_PY\"\n"
            f"{body}"
            f"{'' if body.endswith(chr(10)) else chr(10)}"
            "__TOKAMAK_PY__\n"
            'TOKAMAK_SELF_PATH="$_TOKAMAK_SELF" TOKAMAK_PY_PATH="$_TOKAMAK_PY" python3 "$_TOKAMAK_PY" "$@"\n'
        )
        dst.write_text(wrapper, encoding="utf-8")
        os.chmod(dst, 0o755)
        return
    with urllib.request.urlopen(RAW_INSTALL_URL, timeout=20) as resp:
        dst.write_bytes(resp.read())
    os.chmod(dst, 0o755)


def cmd_enable_timer() -> int:
    if not shutil.which("systemctl"):
        die("systemctl is required for --enable-auto-check.")
    paths = user_paths()
    paths["data"].mkdir(parents=True, exist_ok=True)
    paths["systemd_user"].mkdir(parents=True, exist_ok=True)
    paths["cache"].mkdir(parents=True, exist_ok=True)

    installed_script = paths["data"] / "install.sh"
    reconstruct_self_script(installed_script)

    (paths["systemd_user"] / f"{TIMER_NAME}.service").write_text(
        f"""[Unit]
Description=Check for new Tokamak desktop builds
After=network-online.target

[Service]
Type=oneshot
ExecStart={installed_script} --check --notify
""",
        encoding="utf-8",
    )
    (paths["systemd_user"] / f"{TIMER_NAME}.timer").write_text(
        """[Unit]
Description=Periodically check for new Tokamak desktop builds

[Timer]
OnStartupSec=2min
OnUnitActiveSec=6h
Persistent=true

[Install]
WantedBy=timers.target
""",
        encoding="utf-8",
    )
    run_cmd(["systemctl", "--user", "daemon-reload"], check=True)
    run_cmd(["systemctl", "--user", "enable", "--now", f"{TIMER_NAME}.timer"], check=True)
    ok(f"Enabled {TIMER_NAME}.timer (checks 2 min after login and every 6 hours).")
    log(f"Notifications only (no background downloads). Run '{installed_script} --update' when notified.")
    return 0


def cmd_disable_timer() -> int:
    paths = user_paths()
    if shutil.which("systemctl"):
        run_cmd(["systemctl", "--user", "disable", "--now", f"{TIMER_NAME}.timer"])
    (paths["systemd_user"] / f"{TIMER_NAME}.service").unlink(missing_ok=True)
    (paths["systemd_user"] / f"{TIMER_NAME}.timer").unlink(missing_ok=True)
    shutil.rmtree(paths["data"], ignore_errors=True)
    if shutil.which("systemctl"):
        run_cmd(["systemctl", "--user", "daemon-reload"])
    ok(f"Disabled and removed {TIMER_NAME}.timer.")
    return 0


def cmd_check(notify: bool) -> int:
    meta = fetch_remote_meta()
    state = read_state_file()
    log(
        f"Latest upstream build: {meta['version']} "
        f"(built {meta['built']}, {meta['fixes_in']} fixes, ~{meta['raw_mb']} MB .raw)"
    )
    log(f"Latest .raw SHA-256:   {meta['sha256']}")

    if not OPT_DIR.is_dir():
        log("Status: Tokamak is not installed yet.")
        return 0

    local_sha = state.get("sha256", "")
    if local_sha and local_sha == meta["sha256"]:
        ok(f"Up to date (installed {state.get('version', '?')}, built {state.get('built', '?')}).")
        return 0

    if local_sha:
        warn(
            f"Tokamak update available: {meta['version']} (built {meta['built']}, {meta['fixes_in']} fixes, "
            f"~{meta['raw_mb']} MB). Previously: {state.get('version', '?')} ({state.get('built', '?')})."
        )
    else:
        warn(
            f"Tokamak build {meta['version']} is available (~{meta['raw_mb']} MB, built {meta['built']}, "
            f"{meta['fixes_in']} fixes). Installed copy has no recorded checksum yet."
        )
    log("To update: install.sh --update")

    if notify and shutil.which("notify-send"):
        paths = user_paths()
        paths["cache"].mkdir(parents=True, exist_ok=True)
        notified = paths["cache"] / "last-notified-sha256"
        last = notified.read_text(encoding="utf-8").strip() if notified.is_file() else ""
        if last != meta["sha256"]:
            run_cmd([
                "notify-send", "-a", "Tokamak Session", "-i", "system-software-update",
                f"Tokamak update available ({meta['version']})",
                f"Built {meta['built']} · {meta['fixes_in']} fixes · ~{meta['raw_mb']} MB\n"
                f"Run: {paths['data'] / 'install.sh'} --update",
            ])
            notified.write_text(meta["sha256"] + "\n", encoding="utf-8")
    return 0


def cmd_verify() -> int:
    vfail = False
    host = detect_host()
    paths = user_paths()
    log("Verifying Tokamak installation...")

    if not OPT_DIR.is_dir():
        warn("/opt/tokamak is not installed.")
        return 1
    ok("/opt/tokamak exists")

    state = read_state_file()
    if state:
        log("Installed build state:")
        for k, v in state.items():
            print(f"    {k}={v}")
    else:
        warn("No .tokamak-session-state found (run --update or reinstall to record checksum).")

    compat = read_compat_manifest()
    mode = compat.get("mode", "native")
    log(f"Compatibility mode: {mode}")

    if DESKTOP_ENTRY.is_file() and "Exec=/opt/tokamak/libexec/tokamak-session" in DESKTOP_ENTRY.read_text(encoding="utf-8", errors="replace"):
        ok(str(DESKTOP_ENTRY))
    else:
        warn(f"Missing or unexpected {DESKTOP_ENTRY}")
        vfail = True

    sess = OPT_DIR / "libexec/tokamak-session"
    if sess.is_file() and os.access(sess, os.X_OK):
        ok(f"{sess} is executable")
        stxt = sess.read_text(encoding="utf-8", errors="replace")
        m_db = re.search(r"(/\S*plasma-dbus-run-session-if-needed)", stxt)
        if m_db and os.access(m_db.group(1), os.X_OK):
            ok(f"Session D-Bus helper exists: {m_db.group(1)}")
        else:
            warn(f"Missing session D-Bus helper referenced by tokamak-session: {m_db.group(1) if m_db else 'unknown'}")
            vfail = True

        if mode == "isolated-qt":
            if (OPT_DIR / "lib/qt6/plugins/platforms/libqwayland.so").exists():
                ok("Isolated Qt 6 Wayland platform plugin present (/opt/tokamak/lib/qt6/plugins/platforms/libqwayland.so)")
            else:
                warn("Missing isolated Qt 6 plugins (/opt/tokamak/lib/qt6/plugins/platforms/libqwayland.so)")
                vfail = True
        else:
            if host["qt_plugins"] and host["qt_plugins"] != "/usr/lib/qt6/plugins" and host["qt_plugins"] not in stxt:
                warn(f"tokamak-session does not include host Qt plugins dir ({host['qt_plugins']})")
                vfail = True
            if host["qt_qml"] and host["qt_qml"] != "/usr/lib/qt6/qml" and host["qt_qml"] not in stxt:
                warn(f"tokamak-session does not include host Qt QML dir ({host['qt_qml']})")
                vfail = True
    else:
        warn(f"{sess} is missing or not executable")
        vfail = True

    tk_req = inspect_tokamak_requirements(OPT_DIR)
    if tk_req["has_style"]:
        ok("Tokamak Union style present (/opt/tokamak/share/union/styles/tokamak)")
    else:
        warn("Tokamak Union style missing (/opt/tokamak/share/union/styles/tokamak)")
        vfail = True

    expected_mode, reason = decide_compat_mode(host, tk_req)
    tk_qt_label = tk_req["qt_ver"] or (f">={tk_req['qt_min_minor']}" if tk_req.get("qt_min_minor") else "host")
    if expected_mode == "native":
        ok(f"Qt ABI match: Tokamak {tk_qt_label} ({tk_req['qt_priv_abi'] or 'public'}) == Host {host['qt_ver']} ({host['qt_priv_abi']})")
    elif mode == "isolated-qt" and compat.get("qt_ver") == tk_req["qt_ver"]:
        ok(f"Isolated Qt 6 runtime active for {tk_qt_label} ({reason})")
    else:
        warn(f"Qt ABI mismatch ({reason}) and no matching isolated Qt 6 runtime is installed.")
        vfail = True

    log("Checking core binary, QML, and Wayland plugin links...")
    qt_plugs = str(OPT_DIR / "lib/qt6/plugins") if mode == "isolated-qt" else host["qt_plugins"]
    lres = check_links(OPT_DIR, str(OPT_DIR / "lib"), qt_plugins_dir=qt_plugs, pkg_manager=host["pkg_manager"])
    if not lres["ok"]:
        vfail = True

    log("Checking user-space theme assets and overrides...")
    ud = paths["user_data"]
    for asset in (ud / "icons/tokamak", ud / "plasma/desktoptheme/union", ud / "union/styles/tokamak"):
        if asset.exists():
            ok(str(asset))
        else:
            warn(f"Missing user asset (skipped with --no-user-assets): {asset}")

    if any((ud / "color-schemes").glob("Tokamak*.colors")):
        ok(f"{ud}/color-schemes/Tokamak*.colors")
    else:
        warn(f"Missing Tokamak color schemes in {ud}/color-schemes/")

    if any((ud / "plasma/look-and-feel").glob("org.kde.tokamak*.desktop")):
        ok(f"{ud}/plasma/look-and-feel/org.kde.tokamak*.desktop")
    else:
        warn(f"Missing Tokamak Look-and-Feel packages in {ud}/plasma/look-and-feel/")

    if (ud / "plasma/shells/org.kde.plasma.desktop").is_dir():
        warn(f"Shadowing shell override detected: {ud}/plasma/shells/org.kde.plasma.desktop")
        warn("This can override Tokamak's Panel.qml and break fullscreen panel hiding.")
    else:
        ok(f"No shadowing shell override in {ud}/plasma/shells/")

    if os.environ.get("TOKAMAK") == "1":
        log("Live Tokamak session detected; checking running processes...")
        for proc in ("kwin_wayland", "plasmashell"):
            cp = run_cmd(["pidof", proc])
            pid = cp.stdout.strip().split()[0] if cp.returncode == 0 and cp.stdout.strip() else ""
            if pid:
                try:
                    exe = os.readlink(f"/proc/{pid}/exe")
                    if exe.startswith("/opt/tokamak/"):
                        ok(f"{proc} running from {exe}")
                    else:
                        warn(f"{proc} running from {exe} (expected /opt/tokamak/...)")
                        vfail = True
                except OSError:
                    pass

    if shutil.which("systemctl"):
        if run_cmd(["systemctl", "--user", "is-enabled", f"{TIMER_NAME}.timer"]).returncode == 0:
            ok("Update-check timer: enabled")
        else:
            log("Update-check timer: disabled (enable with --enable-auto-check)")

    if not vfail:
        ok("Verification passed.")
        return 0
    warn("Verification found one or more issues above.")
    return 1


def redact_text(text: str, home: str, user: str) -> str:
    if home:
        text = text.replace(home, "~")
    if user:
        text = text.replace(f"/home/{user}", "~")
        text = text.replace(f"user/{user}", "user/<user>")
        text = text.replace(f"User={user}", "User=<user>")
        text = text.replace(f"for {user}", "for <user>")
    return text


def cmd_report() -> int:
    host = detect_host()
    paths = user_paths()
    state = read_state_file()
    compat = read_compat_manifest()
    out: list[str] = []

    out += ["## tokamak-session debug report", "", "### System", "```text"]
    for k in ("PRETTY_NAME", "ID", "VERSION_ID"):
        if k in host["os_release"]:
            out.append(f"{k}={host['os_release'][k]}")
    out += [
        f"kernel={host['kernel']}",
        f"arch={host['arch']}",
        f"erofs={host['erofs']}",
        f"readonly_usr={'yes' if host['readonly_usr'] else 'no'}",
        f"session_type={os.environ.get('XDG_SESSION_TYPE', 'unknown')}",
        f"desktop_session={os.environ.get('DESKTOP_SESSION', 'unknown')}",
        f"locale={os.environ.get('LC_ALL') or os.environ.get('LANG') or 'unset'}",
        f"selinux={host['selinux']}",
        f"TOKAMAK={os.environ.get('TOKAMAK', '0')}",
        f"host_glibc={host['glibc'] or 'unknown'}",
        f"host_glibcxx={host['glibcxx'] or 'unknown'}",
        f"host_libdir={host['libdir']}",
        f"host_qt={host['qt_ver'] or 'unknown'}",
        f"host_qt_priv_abi={host['qt_priv_abi'] or 'unknown'}",
        f"host_qt_plugins={host['qt_plugins'] or 'MISSING'}",
        f"host_qt_qml={host['qt_qml'] or 'MISSING'}",
        f"plasma_dbus_helper={host['plasma_dbus_helper'] or 'MISSING'}",
        f"qdbus_bin={host['qdbus_bin'] or 'MISSING'}",
        "```", "",
    ]

    out += ["### Tokamak Install", "```text"]
    if OPT_DIR.is_dir():
        tk_req = inspect_tokamak_requirements(OPT_DIR)
        out.append("opt_tokamak=present")
        if state:
            out.append("--- .tokamak-session-state ---")
            for k, v in state.items():
                out.append(f"{k}={v}")
        else:
            out.append("state_file=missing")
        out += [
            f"compat_mode={compat.get('mode', 'native')}",
            f"compat_shims_count={len(compat.get('shims', {}))}",
            f"compat_aliases={','.join(sorted(compat.get('aliases', {}).keys())) or 'none'}",
            f"compat_qt6_tree={'present' if (OPT_DIR / 'lib/qt6').is_dir() else 'none'}",
            f"tokamak_qt={tk_req['qt_ver'] or 'unknown'}",
            f"tokamak_qt_priv_abi={tk_req['qt_priv_abi'] or 'unknown'}",
            f"tokamak_min_glibc={tk_req['min_glibc'] or 'unknown'}",
            f"tokamak_min_glibcxx={tk_req['min_glibcxx'] or 'unknown'}",
            f"tokamak_style={'present' if tk_req['has_style'] else 'missing'}",
        ]
        sess = OPT_DIR / "libexec/tokamak-session"
        if sess.is_file():
            stxt = sess.read_text(encoding="utf-8", errors="replace")
            m_db = re.search(r"(/\S*plasma-dbus-run-session-if-needed)", stxt)
            out.append(f"tokamak_session_helper={m_db.group(1) if m_db else 'none'}")
            for line in stxt.splitlines():
                if line.startswith(("export QT_PLUGIN_PATH=", "export QML_IMPORT_PATH=", "export QML2_IMPORT_PATH=")):
                    out.append(f"tokamak_session_{line.split()[1].split('=')[0].lower()}={line}")
        if host["selinux"] not in ("Disabled", "unavailable") and shutil.which("ls"):
            cp_z = run_cmd(["ls", "-Zd", str(OPT_DIR), str(sess), str(OPT_DIR / "lib"), str(DESKTOP_ENTRY)])
            if cp_z.stdout.strip():
                out.append("--- SELinux contexts ---")
                out.extend(cp_z.stdout.strip().splitlines())
    else:
        out.append("opt_tokamak=missing")
    out += [
        f"pending_new={'yes' if OPT_NEW.is_dir() else 'no'}",
        f"pending_old={'yes' if OPT_OLD.is_dir() else 'no'}",
    ]
    if DESKTOP_ENTRY.is_file():
        ex = next((l for l in DESKTOP_ENTRY.read_text(encoding="utf-8", errors="replace").splitlines() if l.startswith("Exec=")), "")
        out.append(f"desktop_entry=present ({ex})")
    else:
        out.append("desktop_entry=missing")
    out.append(f"shadow_shell_override={'YES_WARNING' if (paths['user_data'] / 'plasma/shells/org.kde.plasma.desktop').is_dir() else 'no'}")
    out += ["```", ""]

    out += ["### Tools", "```text"]
    for t in ("bash", "python3", "curl", "losetup", "mount", "ldd", "systemd-run", "loginctl", "runuser", "qdbus6", "qdbus-qt6", "notify-send", "restorecon", "chcon", "sudo", "pkexec", "kreadconfig6"):
        out.append(f"{t}={'ok' if shutil.which(t) else 'MISSING'}")
    out += ["```", ""]

    out += ["### Relevant Config (safe keys only)", "```text"]
    if shutil.which("kreadconfig6"):
        keys = (
            ("kdeglobals", "KDE", "widgetStyle", "widgetStyle"),
            ("kdeglobals", "KDE", "unionStyle", "unionStyle"),
            ("kdeglobals", "General", "ColorScheme", "ColorScheme"),
            ("kdeglobals", "General", "accentColorFromWallpaper", "accentColorFromWallpaper"),
            ("kdeglobals", "Icons", "Theme", "Icons.Theme"),
            ("plasmarc", "Theme", "name", "plasmarc.Theme"),
            ("kwinrc", "org.kde.kdecoration2", "library", "kdecoration2.library"),
            ("kwinrc", "Plugins", "morphEnabled", "Plugins.morphEnabled"),
            ("kwinrc", "ScreenEdges", "RemainActiveOnFullscreen", "ScreenEdges.RemainActiveOnFullscreen"),
            ("kwinrc", "TabBox", "LayoutName", "TabBox.LayoutName"),
        )
        for cfg, grp, key, label in keys:
            val = run_cmd(["kreadconfig6", "--file", cfg, "--group", grp, "--key", key]).stdout.strip()
            out.append(f"{label}={val}")
    else:
        out.append("kreadconfig6=missing")
    if shutil.which("systemctl"):
        cp_t = run_cmd(["systemctl", "--user", "is-enabled", f"{TIMER_NAME}.timer"])
        out.append(f"update_timer={cp_t.stdout.strip() if cp_t.returncode == 0 else 'disabled'}")
    out += ["```", ""]

    out += ["### Link Check", "```text"]
    if OPT_DIR.is_dir() and shutil.which("ldd"):
        qt_plugs = str(OPT_DIR / "lib/qt6/plugins") if compat.get("mode") == "isolated-qt" else host["qt_plugins"]
        lres = check_links(OPT_DIR, str(OPT_DIR / "lib"), qt_plugins_dir=qt_plugs, print_ok=False, print_hints=False, max_undef=8)
        out.extend(lres["lines"])
    else:
        out.append("skipped (missing /opt/tokamak or ldd)")
    out += ["```", ""]

    out += ["### Recent Logs", "```text"]
    if SWAP_LOG.is_file() and os.access(SWAP_LOG, os.R_OK):
        out.append(f"--- {SWAP_LOG} (tail 30) ---")
        out.extend(SWAP_LOG.read_text(encoding="utf-8", errors="replace").splitlines()[-30:])
    else:
        out.append(f"--- {SWAP_LOG}: not present ---")
    if shutil.which("journalctl"):
        out.append(f"--- {TIMER_NAME}.service (tail 15) ---")
        cp_j = run_cmd(["journalctl", "--user", "-u", f"{TIMER_NAME}.service", "-n", "15", "--no-pager"])
        out.append(cp_j.stdout.strip() or "(empty)")
        out.append("--- Plasma session loader/startup errors (tail 20) ---")
        cp_p = run_cmd([
            "journalctl", "--user",
            "-u", "plasma-kwin_wayland.service",
            "-u", "plasma-plasmashell.service",
            "-u", "plasma-kded6.service",
            "-u", "plasma-ksmserver.service",
            "-g", "shared libraries|platform plugin|undefined symbol|Failed to start|Main process exited|Cannot mix|tokamak-session",
            "-n", "20", "--no-pager",
        ])
        out.append(cp_p.stdout.strip() or "(none)")
    out.append("```")

    user = pwd.getpwuid(os.getuid()).pw_name
    print(redact_text("\n".join(out) + "\n", str(paths["home"]), user), end="")
    return 0


def find_default_image(home: Path) -> Path:
    dl = home / "Downloads"
    matches = sorted(list(dl.glob("tokamak*.raw")) + list(dl.glob("tokamak*.iso")))
    if not matches:
        die("No Tokamak .raw or .iso found in ~/Downloads/. Run with --update or pass a path.")
    if len(matches) > 1:
        die("Multiple Tokamak files found in ~/Downloads/. Please pass one path explicitly.")
    return matches[0]


def detect_session_id(target_user: str) -> str:
    sid = os.environ.get("XDG_SESSION_ID", "")
    if sid:
        return sid
    cp = run_cmd(["loginctl", "list-sessions", "--no-legend"])
    for line in cp.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[2] == target_user and (len(parts) < 5 or parts[4] != "closing"):
            return parts[0]
    return ""


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        prog="install.sh",
        description="Install, verify, and update /opt/tokamak alongside stock KDE Plasma without touching /usr.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""Examples:
  ./install.sh --update                              Download & install latest .raw (~545 MB; Arch-compatible hosts)
  ./install.sh ~/Downloads/tokamak-kde-linux_*.iso   Install from full ISO (also builds isolated Qt 6 compat for Fedora/non-Arch)
  ./install.sh --verify                              Verify installed session, ABI, and shared-library links
  ./install.sh --report > tokamak-report.md          Generate a redacted Markdown debug report""",
    )
    p.add_argument("path", nargs="?", default="", help="Path to a Tokamak .raw or .iso (defaults to single match in ~/Downloads/)")
    p.add_argument("--check", action="store_true", help="Check upstream download.json and .raw.sha256 (read-only)")
    p.add_argument("--update", action="store_true", help="Download latest tokamak_<version>.raw (~545 MB) and install/stage")
    p.add_argument("--verify", action="store_true", help="Verify /opt/tokamak, desktop entry, ABI, links, assets, and overrides")
    p.add_argument("--report", action="store_true", help="Print a redacted Markdown debug report to stdout")
    p.add_argument("--enable-auto-check", action="store_true", help="Enable notify-only systemd user timer (default OFF; every 6h)")
    p.add_argument("--disable-auto-check", action="store_true", help="Disable and remove the update-check timer")
    p.add_argument("--dry-run", action="store_true", help="Inspect image, check ABI/shims/links without modifying /opt/tokamak")
    p.add_argument("--force", action="store_true", help="Reinstall even if up to date, or override ABI/safety gates")
    p.add_argument("--no-user-assets", action="store_true", help="Skip copying theme assets into ~/.local/share/")
    p.add_argument("--stage-logout", action="store_true", help="Inside Tokamak: stage update, log out now, swap on exit")
    p.add_argument("--stage-on-logout", action="store_true", help="Inside Tokamak: stage update and swap on next logout")
    p.add_argument("--notify", action="store_true", help="With --check: send desktop notification when an update is ready")
    p.add_argument("--internal-privileged-apply", metavar="JOB_JSON", help=argparse.SUPPRESS)
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    if args.internal_privileged_apply:
        return privileged_apply(Path(args.internal_privileged_apply))

    if args.enable_auto_check:
        return cmd_enable_timer()
    if args.disable_auto_check:
        return cmd_disable_timer()
    if args.verify:
        return cmd_verify()
    if args.report:
        return cmd_report()
    if args.check:
        return cmd_check(args.notify)

    paths = user_paths()
    host = detect_host()

    # Early unprivileged host checks before downloading 545 MB
    if host["arch"] != "x86_64":
        die(f"Unsupported architecture '{host['arch']}'. Tokamak builds are x86_64 only.")
    if host["erofs"] == "missing":
        die("Kernel EROFS support is missing (neither built-in nor loadable module).")
    if not args.dry_run and host["readonly_usr"] and not args.force:
        die(
            "Detected a read-only /usr (immutable/ostree distro). "
            "Installing /usr/share/wayland-sessions/tokamak.desktop requires a writable /usr."
        )

    meta: dict[str, str] = {"version": "", "built": "", "fixes_in": "", "sha256": "", "source": ""}
    if args.update:
        # Fail fast before downloading 545 MB if host needs isolated-qt and has no saved compat runtime
        if (
            not args.force
            and not args.dry_run
            and host["qt_priv_abi"]
            and host["qt_priv_abi"] != "Qt_6_PRIVATE_API"
            and not read_compat_manifest().get("has_qt6_tree")
        ):
            die(
                f"Host Qt 6 private ABI ({host['qt_priv_abi']}) differs from Tokamak's (Qt_6_PRIVATE_API).\n"
                "  Standalone --update (~545 MB .raw) needs a one-time full ISO install first so install.sh\n"
                "  can isolate the matching Qt 6 runtime inside /opt/tokamak/.\n"
                "  Download the ISO from https://nicco.love/tokamak/#desktop and run:\n"
                "    ./install.sh /path/to/tokamak-kde-linux_*.iso\n"
                "  After that, future './install.sh --update' runs will reuse it automatically."
            )

        remote = fetch_remote_meta()
        meta = {
            "version": remote["version"],
            "built": remote["built"],
            "fixes_in": remote["fixes_in"],
            "sha256": remote["sha256"],
            "source": "raw",
        }
        log(
            f"Latest upstream build: {remote['version']} "
            f"(built {remote['built']}, {remote['fixes_in']} fixes, ~{remote['raw_mb']} MB .raw)"
        )
        local_sha = read_state_file().get("sha256", "")
        if not args.force and not args.dry_run and local_sha and local_sha == remote["sha256"]:
            ok(f"Already up to date ({remote['version']}, built {remote['built']}). Use --force to reinstall.")
            return 0
        image_path = download_raw(remote, paths["cache"])
    else:
        image_path = Path(args.path) if args.path else find_default_image(paths["home"])
        if not image_path.is_file():
            die(f"File not found: {image_path}")
        image_path = image_path.resolve()

    img_type = identify_image(image_path)
    if not meta["source"]:
        meta["source"] = img_type

    live_session = (os.environ.get("TOKAMAK") == "1") and not args.dry_run
    stage_mode = "logout" if args.stage_logout else ("on-logout" if args.stage_on_logout else "")
    session_id = ""
    target_user = pwd.getpwuid(os.getuid()).pw_name

    if live_session:
        warn("You are currently logged into the Tokamak session.")
        if not stage_mode:
            if has_tty():
                print("\nHow would you like to apply this update safely?")
                print("  1) Stage now, log out immediately, and swap automatically (returns to login screen)")
                print("  2) Stage now and swap automatically the next time you log out")
                print("  3) Cancel (keep any downloaded file in cache)")
                choice = prompt_tty("Choose [1/2/3]: ")
                if choice == "1":
                    stage_mode = "logout"
                elif choice == "2":
                    stage_mode = "on-logout"
                else:
                    log("Cancelled. Log out to 'Plasma (Wayland)' and re-run install.sh when ready.")
                    return 0
            else:
                warn("Refusing to overwrite /opt/tokamak inside a live Tokamak session.")
                warn("Log out to 'Plasma (Wayland)', or re-run with --stage-logout / --stage-on-logout.")
                return 1

        for req in ("systemd-run", "loginctl"):
            if not shutil.which(req):
                die(f"{req} is required for staged logout updates.")
        session_id = detect_session_id(target_user)
        if not session_id:
            die("Could not determine your current loginctl session ID.")

    job = {
        "image_path": str(image_path),
        "img_type": img_type,
        "meta": meta,
        "dry_run": args.dry_run,
        "force": args.force,
        "live_session": live_session,
        "copy_user_assets": not args.no_user_assets,
        "session_id": session_id,
        "target_user": target_user,
        "user_data": str(paths["user_data"]),
        "user_home": str(paths["home"]),
    }

    log("Mounting image and running compatibility checks (requires root once)...")
    rc = run_privileged_self(job)
    if rc != 0:
        return rc
    if args.dry_run:
        return 0

    if live_session:
        if stage_mode == "logout":
            log("Logging out now. Swap finishes in ~1 second once the session closes — log right back into Tokamak.")
            time.sleep(1)
            qdbus = host["qdbus_bin"]
            if qdbus and run_cmd([qdbus, "org.kde.Shutdown", "/Shutdown", "org.kde.Shutdown.logout"]).returncode == 0:
                return 0
            run_cmd(["loginctl", "terminate-session", session_id])
            return 0
        ok("Armed! When you log out, /opt/tokamak will swap atomically (~1 second).")
        return 0

    if not args.no_user_assets and OPT_DIR.is_dir():
        log(f"Copying user-space theme assets to {paths['user_data']}/...")
        copy_user_assets(OPT_DIR, paths["user_data"], paths["home"])

    if (
        has_tty()
        and shutil.which("systemctl")
        and run_cmd(["systemctl", "--user", "is-enabled", f"{TIMER_NAME}.timer"]).returncode != 0
    ):
        ans = prompt_tty("\nEnable notify-only background update checks (login + every 6h, default No)? [y/N] ")
        if ans.lower() == "y":
            cmd_enable_timer()

    print(
        """
Done! Next steps:
  1. Log out (no reboot required).
  2. Pick "Tokamak" on the login screen instead of "Plasma (Wayland)".
  3. Open System Settings -> Colors & Themes and apply "Tokamak" or "Tokamak Dark".

Check updates:   install.sh --check
Verify install:  install.sh --verify
Debug report:    install.sh --report
Update (~545MB): install.sh --update
Update timer:    install.sh --enable-auto-check / --disable-auto-check
Uninstall:       uninstall.sh"""
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
__TOKAMAK_PY__

TOKAMAK_SELF_PATH="$_TOKAMAK_SELF" TOKAMAK_PY_PATH="$_TOKAMAK_PY" python3 "$_TOKAMAK_PY" "$@"
