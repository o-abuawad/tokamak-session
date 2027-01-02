import os
import subprocess
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
INSTALL_SH = REPO_ROOT / "install.sh"


def load_install_module() -> types.ModuleType:
    """Extract and execute the embedded Python core directly from install.sh."""
    src = INSTALL_SH.read_text(encoding="utf-8")
    start_marker = "cat <<'__TOKAMAK_PY__' > \"$_TOKAMAK_PY\"\n"
    end_marker = "\n__TOKAMAK_PY__\n"
    start = src.index(start_marker) + len(start_marker)
    end = src.index(end_marker, start)
    py_code = src[start:end]

    mod = types.ModuleType("tokamak_install")
    mod.__file__ = str(INSTALL_SH)
    exec(compile(py_code, str(INSTALL_SH), "exec"), mod.__dict__)
    return mod


tk = load_install_module()

SAMPLE_TOKAMAK_SESSION = """#!/bin/bash
P=/opt/tokamak
D=$XDG_RUNTIME_DIR/systemd/user.control
B=$XDG_RUNTIME_DIR/dbus-1/services
if [ "$1" = --cleanup ]; then
  shift
  rm -f "$B"/org.kde{,.private}.KOnlineAccounts.service
  for n in "$@"; do rm -rf "${D:?}/${n:?}"; done
  exec systemctl --user daemon-reload
fi
export TOKAMAK=1
export QT_PLUGIN_PATH=$P/lib/plugins:$P/lib/qt6/plugins${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}
export QML_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml${QML_IMPORT_PATH:+:$QML_IMPORT_PATH}
export QML2_IMPORT_PATH=$QML_IMPORT_PATH
mkdir -p "$B"
cp "$P"/share/dbus-1/services/org.kde{,.private}.KOnlineAccounts.service "$B/" &&
  busctl --user --quiet call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig
exec "$P/libexec/tokamak-wait" 2 /usr/lib/plasma-dbus-run-session-if-needed "$P/bin/startplasma-wayland" "$0" --cleanup "${installed[@]}"
"""

SAMPLE_RESTORE_SERVICE = """[Unit]
Description=Restore Plasma Session
[Service]
ExecStart=-/usr/lib/qt6/bin/qdbus org.kde.ksmserver /KSMServer org.kde.KSMServerInterface.restoreSession
"""


class TestTokamakSession(unittest.TestCase):
    def test_parse_ver_tuple(self):
        self.assertGreater(tk.parse_ver_tuple("2.43"), tk.parse_ver_tuple("2.39"))
        self.assertGreater(tk.parse_ver_tuple("3.4.36"), tk.parse_ver_tuple("3.4.9"))
        self.assertEqual(tk.parse_ver_tuple("6.12.1"), (6, 12, 1))
        self.assertEqual(tk.parse_ver_tuple(""), ())

    def test_read_elf_abi_on_host_if_present(self):
        qt_core = Path("/opt/tokamak/lib/libQt6Core.so.6")
        if qt_core.exists():
            abi = tk.read_elf_abi(qt_core)
            self.assertTrue(abi["valid"])
            self.assertEqual(abi["machine"], 62)  # EM_X86_64
            self.assertEqual(tk.extract_qt_priv_abi(abi["verdef"]), "Qt_6_PRIVATE_API")
            self.assertIn("libc.so.6", abi["needed"])

    def test_decide_compat_mode_matrix(self):
        tk_req = {"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}

        # Arch / CachyOS
        mode, _ = tk.decide_compat_mode({"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}, tk_req)
        self.assertEqual(mode, "native")

        # Fedora 45: same Qt version, different PRIVATE_API tag
        mode, reason = tk.decide_compat_mode({"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6.12_PRIVATE_API"}, tk_req)
        self.assertEqual(mode, "isolated-qt")
        self.assertIn("Qt_6.12_PRIVATE_API", reason)

        # Older Qt version (e.g. Fedora 44 / Debian)
        mode, reason = tk.decide_compat_mode({"qt_ver": "6.10.2", "qt_priv_abi": "Qt_6_PRIVATE_API"}, tk_req)
        self.assertEqual(mode, "isolated-qt")
        self.assertIn("6.10.2", reason)

    def test_core_system_lib_blocklist(self):
        for blocked in (
            "libc.so.6", "libstdc++.so.6", "libGL.so.1", "libEGL.so.1",
            "libwayland-client.so.0", "libxcb.so.1", "libdbus-1.so.3",
            "libsystemd.so.0", "libpipewire-0.3.so.0", "libpulse.so.0",
        ):
            self.assertTrue(tk.is_core_system_lib(blocked), f"should block {blocked}")

        for allowed in (
            "libmd4c.so.0", "libdisplay-info.so.4", "libQt6OpenGL.so.6",
            "libKWaylandClient.so.6", "libKF6ConfigWidgets.so.6",
            "libjpeg.so.8", "libicui18n.so.78", "libssl.so.4",
        ):
            self.assertFalse(tk.is_core_system_lib(allowed), f"should allow {allowed}")

    def test_resolve_lib_in_root_confinement(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            base = root / "base"
            (base / "usr/lib").mkdir(parents=True)
            real_md4c = base / "usr/lib/libmd4c.so.0.6.0"
            real_md4c.write_bytes(b"elf")
            (base / "usr/lib/libmd4c.so.0").symlink_to("libmd4c.so.0.6.0")
            (base / "usr/lib/libabs.so.0").symlink_to("/usr/lib/libmd4c.so.0.6.0")

            toklib = root / "toklib"
            toklib.mkdir()
            real_di = toklib / "libdisplay-info.so.0.4.0"
            real_di.write_bytes(b"elf")
            (toklib / "libdisplay-info.so.4").symlink_to("libdisplay-info.so.0.4.0")
            (toklib / "libescape.so.0").symlink_to("/etc/hosts")
            (toklib / "libloop.so.0").symlink_to("libloop.so.0")

            self.assertEqual(tk.resolve_lib_in_root(base, "libmd4c.so.0", ("usr/lib",)), str(real_md4c.resolve()))
            self.assertEqual(tk.resolve_lib_in_root(base, "libabs.so.0", ("usr/lib",)), str(real_md4c.resolve()))
            self.assertEqual(tk.resolve_lib_in_root(toklib, "libdisplay-info.so.4"), str(real_di.resolve()))
            self.assertEqual(tk.resolve_lib_in_root(toklib, "libescape.so.0"), "")
            self.assertEqual(tk.resolve_lib_in_root(toklib, "libloop.so.0"), "")

    def test_parse_ldd_output_fedora45_and_capping(self):
        sample = "\n".join([
            "/opt/tokamak/bin/kwin_wayland: /lib64/libQt6OpenGL.so.6: version `Qt_6_PRIVATE_API' not found (required by /opt/tokamak/lib/libQt6Quick.so.6)",
            "/opt/tokamak/bin/kwin_wayland: /opt/tokamak/lib/libQt6WaylandClient.so.6: version `Qt_6.12_PRIVATE_API' not found (required by /lib64/libKWaylandClient.so.6)",
            "/opt/tokamak/bin/kwin_wayland: /opt/tokamak/lib/libQt6Core.so.6: version `Qt_6.12_PRIVATE_API' not found (required by /lib64/libQt6Xml.so.6)",
            "\tlibdisplay-info.so.4 => not found",
            "\tlibmd4c.so.0 => not found",
            "\tlibbz2.so.1.0 => not found",
            "undefined symbol: _ZN14KHamburgerMenu24declareEquivalentActionsERK5QListIP7QActionE\t(/opt/tokamak/bin/dolphin)",
        ] + [f"undefined symbol: sym_{i}, version Qt_6.12_PRIVATE_API\t(/lib64/libQt6OpenGL.so.6)" for i in range(25)])

        parsed = tk.parse_ldd_output(sample, ("/opt/tokamak",))
        self.assertEqual(parsed["not_found"], ["libbz2.so.1.0", "libdisplay-info.so.4", "libmd4c.so.0"])
        self.assertEqual(
            parsed["ver_mismatch_host_libs"],
            ["libKWaylandClient.so.6", "libQt6OpenGL.so.6", "libQt6Xml.so.6"],
        )
        self.assertIn("libQt6OpenGL.so.6", parsed["undef_host_libs"])
        self.assertIn(
            ("_ZN14KHamburgerMenu24declareEquivalentActionsERK5QListIP7QActionE", "/opt/tokamak/bin/dolphin"),
            parsed["undef_internal_syms"],
        )

        formatted = tk.format_ldd_issues(parsed, max_undef=8)
        self.assertTrue(any("(+18 more undefined symbol lines)" in l for l in formatted))

    def test_patch_tokamak_session_native_vs_isolated(self):
        with tempfile.TemporaryDirectory() as td:
            # 1) Isolated-qt mode (Fedora 45): strips inherited host QT_PLUGIN_PATH/QML_IMPORT_PATH
            s1 = Path(td) / "isolated"
            (s1 / "libexec").mkdir(parents=True)
            (s1 / "lib/systemd/user").mkdir(parents=True)
            (s1 / "libexec/tokamak-session").write_text(SAMPLE_TOKAMAK_SESSION, encoding="utf-8")
            (s1 / "lib/systemd/user/plasma-restoresession.service").write_text(SAMPLE_RESTORE_SERVICE, encoding="utf-8")

            fedora_host = {
                "plasma_dbus_helper": "/usr/libexec/plasma-dbus-run-session-if-needed",
                "qt_plugins": "/usr/lib64/qt6/plugins",
                "qt_qml": "/usr/lib64/qt6/qml",
                "qdbus_bin": "/usr/bin/qdbus-qt6",
            }
            tk.patch_tokamak_session_files(s1, fedora_host, "isolated-qt")
            patched = (s1 / "libexec/tokamak-session").read_text(encoding="utf-8")
            self.assertIn("/usr/libexec/plasma-dbus-run-session-if-needed", patched)
            self.assertIn("export QT_PLUGIN_PATH=$P/lib/plugins:$P/lib/qt6/plugins\n", patched)
            self.assertIn("export QML_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml\n", patched)
            self.assertNotIn("/usr/lib64/qt6/plugins", patched)
            self.assertIn('"$P"/share/dbus-1/services/*.service', patched)
            self.assertIn("tokamak-dbus-services", patched)
            self.assertIn("/usr/bin/qdbus-qt6", (s1 / "lib/systemd/user/plasma-restoresession.service").read_text(encoding="utf-8"))
            self.assertEqual(subprocess.run(["bash", "-n", str(s1 / "libexec/tokamak-session")]).returncode, 0)

            # 2) Native mode on non-Arch host: appends host qt6 plugin & QML paths
            s2 = Path(td) / "native_nonarch"
            (s2 / "libexec").mkdir(parents=True)
            (s2 / "libexec/tokamak-session").write_text(SAMPLE_TOKAMAK_SESSION, encoding="utf-8")
            tk.patch_tokamak_session_files(s2, fedora_host, "native")
            patched2 = (s2 / "libexec/tokamak-session").read_text(encoding="utf-8")
            self.assertIn(":/usr/lib64/qt6/plugins\n", patched2)
            self.assertIn(":/usr/lib64/qt6/qml\n", patched2)
            self.assertEqual(subprocess.run(["bash", "-n", str(s2 / "libexec/tokamak-session")]).returncode, 0)

            # 3) Native mode on Arch: leaves tokamak-session verbatim
            s3 = Path(td) / "native_arch"
            (s3 / "libexec").mkdir(parents=True)
            (s3 / "libexec/tokamak-session").write_text(SAMPLE_TOKAMAK_SESSION, encoding="utf-8")
            arch_host = {
                "plasma_dbus_helper": "/usr/lib/plasma-dbus-run-session-if-needed",
                "qt_plugins": "/usr/lib/qt6/plugins",
                "qt_qml": "/usr/lib/qt6/qml",
                "qdbus_bin": "/usr/lib/qt6/bin/qdbus",
            }
            tk.patch_tokamak_session_files(s3, arch_host, "native")
            self.assertEqual((s3 / "libexec/tokamak-session").read_text(encoding="utf-8"), SAMPLE_TOKAMAK_SESSION)

    def test_copy_qt_runtime_trees_curated(self):
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "src_qt6"
            dst = Path(td) / "dst_qt6"
            for rel in (
                "plugins/platforms/libqwayland.so",
                "plugins/imageformats/libqjpeg.so",
                "plugins/imageformats/kimg_exr.so",
                "plugins/sqldrivers/libqsqlite.so",
                "plugins/sqldrivers/libqsqlmysql.so",
                "qml/QtQuick/libqtquick2plugin.so",
                "qml/QtWebEngine/libqtwebengine.so",
                "qml/builtins.qmltypes",
            ):
                p = src / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(b"data")

            tk.copy_qt_runtime_trees(src, dst, curated=True)
            self.assertTrue((dst / "plugins/platforms/libqwayland.so").is_file())
            self.assertTrue((dst / "plugins/imageformats/libqjpeg.so").is_file())
            self.assertFalse((dst / "plugins/imageformats/kimg_exr.so").exists())
            self.assertTrue((dst / "plugins/sqldrivers/libqsqlite.so").is_file())
            self.assertFalse((dst / "plugins/sqldrivers/libqsqlmysql.so").exists())
            self.assertTrue((dst / "qml/QtQuick/libqtquick2plugin.so").is_file())
            self.assertFalse((dst / "qml/QtWebEngine/libqtwebengine.so").exists())
            self.assertTrue((dst / "qml/builtins.qmltypes").is_file())

    def test_find_soname_aliases_mocked_fedora(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tk_src = root / "tk"
            (tk_src / "lib").mkdir(parents=True)
            fed_lib = root / "lib64"
            fed_lib.mkdir()
            (fed_lib / "libbz2.so.1").write_bytes(b"bz2")
            (fed_lib / "liblmdb.so.0.0.0").write_bytes(b"lmdb")

            with mock.patch.object(tk, "candidate_host_libdirs", return_value=[str(fed_lib)]):
                aliases = tk.find_soname_aliases(tk_src, {"libdir": str(fed_lib)})
            self.assertEqual(aliases["libbz2.so.1.0"], str(fed_lib / "libbz2.so.1"))
            self.assertEqual(aliases["liblmdb.so"], str(fed_lib / "liblmdb.so.0.0.0"))

    def test_state_and_compat_manifest_roundtrip(self):
        with tempfile.TemporaryDirectory() as td:
            opt = Path(td)
            (opt / "lib/qt6/plugins/platforms").mkdir(parents=True)
            (opt / "lib/qt6/plugins/platforms/libqwayland.so").write_bytes(b"elf")

            meta = {"version": "202612270254", "built": "2026-12-28T12:59+00:00", "fixes_in": "1342", "sha256": "a" * 64, "source": "iso"}
            tk.write_state_file(opt, meta)
            self.assertEqual(tk.read_state_file(opt / ".tokamak-session-state"), meta)

            compat = {"mode": "isolated-qt", "qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API", "shims": {"libmd4c.so.0": "libmd4c.so.0.6.0"}}
            tk.write_compat_manifest(opt, compat)
            with mock.patch.object(tk, "OPT_DIR", opt), mock.patch.object(tk, "COMPAT_FILE", opt / ".tokamak-compat.json"):
                self.assertTrue(tk.can_reuse_saved_compat({"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}))
                self.assertFalse(tk.can_reuse_saved_compat({"qt_ver": "6.13.0", "qt_priv_abi": "Qt_6_PRIVATE_API"}))

    def test_redact_text(self):
        raw = "path=/home/alice/.local/share user/alice User=alice Refreshed user assets for alice"
        redacted = tk.redact_text(raw, "/home/alice", "alice")
        self.assertNotIn("alice", redacted)
        self.assertIn("~/.local/share", redacted)
        self.assertIn("user/<user>", redacted)
        self.assertIn("User=<user>", redacted)
        self.assertIn("for <user>", redacted)

    def test_reconstruct_self_script_from_pipe(self):
        with tempfile.TemporaryDirectory() as td:
            py_tmp = Path(td) / "embedded.py"
            py_tmp.write_text("print('hello-tokamak')\n", encoding="utf-8")
            dst = Path(td) / "install.sh"
            with mock.patch.dict(os.environ, {"TOKAMAK_SELF_PATH": "", "TOKAMAK_PY_PATH": str(py_tmp)}):
                tk.reconstruct_self_script(dst)
            self.assertEqual(subprocess.run(["bash", "-n", str(dst)]).returncode, 0)
            cp = subprocess.run([str(dst)], capture_output=True, text=True, check=True)
            self.assertEqual(cp.stdout.strip(), "hello-tokamak")


    def test_plan_compat_catches_base_origin_hidden_dep(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tk_src = root / "tk"
            (tk_src / "lib").mkdir(parents=True)
            base = root / "base"
            plug = base / "usr/lib/qt6/plugins/imageformats/libqjpeg.so"
            plug.parent.mkdir(parents=True)
            plug.write_bytes(b"elf")
            real_jpeg = base / "usr/lib/libjpeg.so.8.3.2"
            real_jpeg.write_bytes(b"elf")
            (base / "usr/lib/libjpeg.so.8").symlink_to("libjpeg.so.8.3.2")
            fed_lib = root / "lib64"
            fed_lib.mkdir()

            host = {"libdir": str(fed_lib), "qt_plugins": "", "pkg_manager": "dnf"}
            fake_ldd = mock.Mock(stdout="", stderr="", returncode=0)

            def fake_abi(path):
                if str(path).endswith("libqjpeg.so"):
                    return {"valid": True, "machine": 62, "needed": ["libjpeg.so.8", "libc.so.6"], "verdef": set(), "verneed": {}}
                return {"valid": True, "machine": 62, "needed": ["libc.so.6"], "verdef": set(), "verneed": {}}

            with (
                mock.patch.object(tk, "candidate_host_libdirs", return_value=[str(fed_lib)]),
                mock.patch.object(tk, "read_elf_abi", side_effect=fake_abi),
                mock.patch.object(tk, "run_cmd", return_value=fake_ldd),
            ):
                plan = tk.plan_compat_layer(tk_src, base, host, {"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}, "isolated-qt", False)

            self.assertEqual(plan["shims"].get("libjpeg.so.8"), str(real_jpeg.resolve()))


        # Unbundled Tokamak build (20261231+): no libQt6Core.so.6 in /opt/tokamak/lib
        unbundled = {"qt_ver": "", "qt_min_minor": "6.12", "qt_priv_abi": "Qt_6_PRIVATE_API"}
        mode, _ = tk.decide_compat_mode({"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}, unbundled)
        self.assertEqual(mode, "native")
        mode, _ = tk.decide_compat_mode({"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6.12_PRIVATE_API"}, unbundled)
        self.assertEqual(mode, "isolated-qt")
        mode, _ = tk.decide_compat_mode({"qt_ver": "6.11.0", "qt_priv_abi": "Qt_6_PRIVATE_API"}, unbundled)
        self.assertEqual(mode, "isolated-qt")


class TestTokamakNewLauncher(unittest.TestCase):
    def test_patch_20261231_launcher(self):
        new_sess = """#!/bin/bash
P=/opt/tokamak
export QT_PLUGIN_PATH=$P/lib/plugins:$P/lib/qt6/plugins${QT_PLUGIN_PATH:+:$QT_PLUGIN_PATH}
export QML2_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml${QML2_IMPORT_PATH:+:$QML2_IMPORT_PATH}
unset QML_IMPORT_PATH
N=$(sed -n 's/^TOKAMAK_RELEASE=//p' /usr/lib/extension-release.d/extension-release.tokamak)
/usr/lib/plasma-dbus-run-session-if-needed "$P/bin/startplasma-wayland" &
"""
        with tempfile.TemporaryDirectory() as td:
            s = Path(td)
            (s / "libexec").mkdir()
            (s / "libexec/tokamak-session").write_text(new_sess, encoding="utf-8")
            fed = {
                "plasma_dbus_helper": "/usr/libexec/plasma-dbus-run-session-if-needed",
                "qt_plugins": "/usr/lib64/qt6/plugins",
                "qt_qml": "/usr/lib64/qt6/qml",
                "qdbus_bin": "/usr/bin/qdbus-qt6",
            }
            tk.patch_tokamak_session_files(s, fed, "isolated-qt")
            out = (s / "libexec/tokamak-session").read_text(encoding="utf-8")
            self.assertIn("/usr/libexec/plasma-dbus-run-session-if-needed", out)
            self.assertIn("/opt/tokamak/.tokamak-session-state", out)
            self.assertIn("export QML2_IMPORT_PATH=$P/lib/qml:$P/lib/qt6/qml\n", out)
            self.assertEqual(subprocess.run(["bash", "-n", str(s / "libexec/tokamak-session")]).returncode, 0)


class TestAutoShimSync(unittest.TestCase):
    def test_parse_so_version(self):
        self.assertGreater(tk.parse_so_version("libKF6ConfigWidgets.so.6.34.0"), tk.parse_so_version("libKF6ConfigWidgets.so.6.33.0"))
        self.assertGreater(tk.parse_so_version("libical.so.4.0.9"), tk.parse_so_version("libical.so.4.0"))
        self.assertEqual(tk.parse_so_version("libfoo.so"), ())

    def test_parse_ldd_output_detects_runpath_leak(self):
        sample = "\n".join([
            "\tlibKF6ConfigWidgets.so.6 => /opt/tokamak/lib/libKF6ConfigWidgets.so.6 (0x00007f00)",
            "\tlibQt6Core.so.6 => /usr/lib/libQt6Core.so.6 (0x00007f01)",
            "\tlibkwin.so.6 => /run/tokamak-mount-xyz/raw/opt/tokamak/lib/libkwin.so.6 (0x00007f02)",
        ])
        parsed = tk.parse_ldd_output(
            sample,
            ("/run/tokamak-mount-xyz/raw/opt/tokamak",),
            stale_opt_lib_prefix="/opt/tokamak/lib/",
        )
        self.assertEqual(parsed["leaked_opt_libs"], ["libKF6ConfigWidgets.so.6"])

    def test_plan_compat_carries_leaked_and_transitive_shims_and_drops_when_host_catches_up(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tk_src = root / "tk_src"
            (tk_src / "bin").mkdir(parents=True)
            (tk_src / "lib").mkdir(parents=True)
            dolphin = tk_src / "bin/dolphin"
            dolphin.write_bytes(b"\x7fELFdummy")

            old_opt = root / "opt_tokamak"
            (old_opt / "lib").mkdir(parents=True)
            (old_opt / "lib/libKF6ConfigWidgets.so.6.34.0").write_bytes(b"cw")
            (old_opt / "lib/libKF6ConfigWidgets.so.6").symlink_to("libKF6ConfigWidgets.so.6.34.0")
            (old_opt / "lib/libKF6CalendarCore.so.6.34.0").write_bytes(b"cal")
            (old_opt / "lib/libKF6CalendarCore.so.6").symlink_to("libKF6CalendarCore.so.6.34.0")
            (old_opt / "lib/libical.so.4.0.9").write_bytes(b"ical")
            (old_opt / "lib/libical.so.4.0").symlink_to("libical.so.4.0.9")

            host_lib = root / "host_lib"
            host_lib.mkdir()
            (host_lib / "libKF6ConfigWidgets.so.6.33.0").write_bytes(b"old")
            (host_lib / "libKF6ConfigWidgets.so.6").symlink_to("libKF6ConfigWidgets.so.6.33.0")

            host = {"libdir": str(host_lib), "qt_plugins": "", "pkg_manager": "pacman"}
            old_opt_prefix = str((old_opt / "lib").resolve())

            def fake_run(cmd, env=None, check=False):
                tgt = cmd[-1]
                if tgt.endswith("bin/dolphin"):
                    return mock.Mock(
                        returncode=0,
                        stderr="",
                        stdout=(
                            f"\tlibKF6ConfigWidgets.so.6 => {old_opt_prefix}/libKF6ConfigWidgets.so.6 (0x1)\n"
                            f"\tlibKF6CalendarCore.so.6 => {old_opt_prefix}/libKF6CalendarCore.so.6 (0x2)\n"
                        ),
                    )
                if tgt.endswith("libKF6CalendarCore.so.6.34.0"):
                    return mock.Mock(returncode=0, stderr="", stdout="\tlibical.so.4.0 => not found\n")
                return mock.Mock(returncode=0, stderr="", stdout="")

            with (
                mock.patch.object(tk, "OPT_DIR", old_opt),
                mock.patch.object(tk, "COMPAT_FILE", old_opt / ".tokamak-compat.json"),
                mock.patch.object(tk, "candidate_host_libdirs", return_value=[str(host_lib)]),
                mock.patch.object(tk, "run_cmd", side_effect=fake_run),
            ):
                plan = tk.plan_compat_layer(tk_src, None, host, {"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}, "native", False)

            self.assertIn("libKF6ConfigWidgets.so.6", plan["shims"])
            self.assertIn("libKF6CalendarCore.so.6", plan["shims"])
            self.assertIn("libical.so.4.0", plan["shims"])

            # Once host upgrades to 6.34.0, libKF6ConfigWidgets shim is dropped automatically
            (host_lib / "libKF6ConfigWidgets.so.6").unlink()
            (host_lib / "libKF6ConfigWidgets.so.6.34.0").write_bytes(b"new")
            (host_lib / "libKF6ConfigWidgets.so.6").symlink_to("libKF6ConfigWidgets.so.6.34.0")
            with (
                mock.patch.object(tk, "OPT_DIR", old_opt),
                mock.patch.object(tk, "COMPAT_FILE", old_opt / ".tokamak-compat.json"),
                mock.patch.object(tk, "candidate_host_libdirs", return_value=[str(host_lib)]),
                mock.patch.object(tk, "run_cmd", side_effect=fake_run),
            ):
                plan2 = tk.plan_compat_layer(tk_src, None, host, {"qt_ver": "6.12.1", "qt_priv_abi": "Qt_6_PRIVATE_API"}, "native", False)

            self.assertNotIn("libKF6ConfigWidgets.so.6", plan2["shims"])
            self.assertIn("libKF6CalendarCore.so.6", plan2["shims"])
            self.assertIn("libical.so.4.0", plan2["shims"])


if __name__ == "__main__":
    unittest.main()
