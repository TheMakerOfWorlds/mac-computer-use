"""Unit tests for prebuilt signed MacControlLanes.app release installation and updates."""
import hashlib
import io
import json
import os
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))

import doctor
import install
import settings


def completed(stdout="", stderr="", returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr=stderr)


def _make_rsa3072_keypair(work: Path):
    priv = work / "test-meta-priv.pem"
    pub = work / "test-meta-pub.pem"
    subprocess.run(["/usr/bin/openssl", "genrsa", "-out", str(priv), "3072"], check=True, capture_output=True)
    subprocess.run(["/usr/bin/openssl", "rsa", "-in", str(priv), "-pubout", "-out", str(pub)], check=True, capture_output=True)
    return priv, pub


def _sign_bytes(priv: Path, data: bytes, work: Path) -> bytes:
    msg = work / "msg.tmp"
    sig = work / "sig.tmp"
    msg.write_bytes(data)
    subprocess.run(
        ["/usr/bin/openssl", "dgst", "-sha256", "-sign", str(priv), "-out", str(sig), str(msg)],
        check=True,
        capture_output=True,
    )
    out = sig.read_bytes()
    msg.unlink(missing_ok=True)
    sig.unlink(missing_ok=True)
    return out


def _build_valid_app_zip(zip_path: Path, *, marker: str = "v2.1.0"):
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("MacControlLanes.app/Contents/Info.plist", f"plist:{marker}\n")
        info = zipfile.ZipInfo("MacControlLanes.app/Contents/Helpers/lanesctl")
        info.external_attr = (0o100755 << 16)
        zf.writestr(info, "#!/bin/sh\necho ok\n")
        zf.writestr("MacControlLanes.app/Contents/MacOS/MacControlLanes", "bin")


class NativeReleaseClientTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key_dir = tempfile.TemporaryDirectory()
        cls.priv_key, cls.pub_pem = _make_rsa3072_keypair(Path(cls.key_dir.name))

    @classmethod
    def tearDownClass(cls):
        cls.key_dir.cleanup()

    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()
        self.root = self.home / "runtime"
        (self.root / "packaging").mkdir(parents=True)
        shutil.copy2(self.pub_pem, self.root / "packaging/update-root.pem")
        self.app = self.home / "Applications/MacControlLanes.app"
        self.data = self.home / "data"
        self.data.mkdir(mode=0o700)
        self.arch = platform.machine()

    def _add_local_sources(self):
        (self.root / "Sources/App").mkdir(parents=True, exist_ok=True)
        (self.root / "Sources/App/main.swift").write_text("print(1)\n", encoding="utf-8")
        (self.root / "Package.swift").write_text("// swift-tools-version: 6.1\n", encoding="utf-8")
        (self.root / "build.sh").write_text("#!/bin/bash\n", encoding="utf-8")
        (self.root / ".release-sha").write_text("b" * 40 + "\n", encoding="utf-8")

    def _make_release_bundle(
        self,
        *,
        version="2.1.0",
        build=2001,
        team="ABCDE12345",
        zip_builder=None,
        manifest_overrides=None,
        corrupt_sig=False,
    ):
        staging = self.home / f"remote-{version}-{build}"
        staging.mkdir(exist_ok=True)
        archive_name = f"MacControlLanes-{version}.zip"
        zip_path = staging / archive_name
        if zip_builder:
            zip_builder(zip_path)
        else:
            _build_valid_app_zip(zip_path, marker=f"v{version}")
        zip_bytes = zip_path.read_bytes()
        sha = hashlib.sha256(zip_bytes).hexdigest()
        manifest = {
            "schema": 1,
            "channel": "stable",
            "bundleID": "com.mac-control-lanes.app",
            "team": team,
            "tag": f"v{version}",
            "version": version,
            "commit": "c" * 40,
            "build": build,
            "arch": self.arch,
            "asset": archive_name,
            "bytes": len(zip_bytes),
            "sha256": sha,
            "notaryID": "12345678-1234-1234-1234-123456789abc",
        }
        if manifest_overrides:
            manifest.update(manifest_overrides)
        manifest_bytes = json.dumps(manifest).encode("utf-8")
        sig_bytes = _sign_bytes(self.priv_key, manifest_bytes, staging)
        if corrupt_sig:
            sig_bytes = bytes([sig_bytes[0] ^ 0xFF]) + sig_bytes[1:]
        files = {
            "release.json": manifest_bytes,
            "release.json.sig": sig_bytes,
            archive_name: zip_bytes,
        }
        fetched = []

        def fetch_fn(url, dest, timeout=10):
            name = url.rsplit("/", 1)[-1]
            fetched.append(name)
            if name not in files:
                raise OSError(f"404 {name}")
            Path(dest).write_bytes(files[name])

        return manifest, fetch_fn, fetched

    def _make_runner(
        self,
        *,
        candidate_team="ABCDE12345",
        installed_team="ABCDE12345",
        was_running=False,
        health_ok=True,
        codesign_installed_ok=True,
        staple_ok=True,
        spctl_ok=True,
    ):
        calls = []

        def runner(cmd, **kw):
            calls.append(cmd)
            if cmd[0] == "/usr/bin/openssl":
                return subprocess.run(cmd, **kw)
            if cmd[0] == "/usr/bin/ditto":
                if cmd[1:3] == ["-x", "-k"]:
                    with zipfile.ZipFile(cmd[3]) as zf:
                        zf.extractall(cmd[4])
                    ctl = Path(cmd[4]) / "MacControlLanes.app/Contents/Helpers/lanesctl"
                    if ctl.is_file():
                        ctl.chmod(0o755)
                else:
                    shutil.copytree(cmd[1], cmd[2])
                return completed()
            if cmd[0] == "/usr/bin/codesign":
                target = Path(cmd[-1])
                if "--verify" in cmd:
                    if target == self.app and not codesign_installed_ok:
                        return completed(returncode=1, stderr="invalid signature")
                    return completed()
                if "-dv" in cmd:
                    team = installed_team if target == self.app else candidate_team
                    if team is None:
                        return completed(stderr="Identifier=com.mac-control-lanes.app\nSignature=adhoc\n")
                    return completed(
                        stderr=(
                            "Identifier=com.mac-control-lanes.app\n"
                            f"Authority=Developer ID Application: Example ({team})\n"
                            f"TeamIdentifier={team}\n"
                        )
                    )
            if cmd[:3] == ["/usr/bin/xcrun", "stapler", "validate"]:
                return completed(returncode=0 if staple_ok else 1)
            if cmd[0] == "/usr/sbin/spctl":
                return completed(returncode=0 if spctl_ok else 1)
            if cmd[0] == "/usr/bin/pgrep":
                return completed(returncode=0 if was_running else 1)
            if cmd[0] == "/usr/bin/pkill":
                return completed()
            if cmd[0] == "/usr/bin/open":
                return completed()
            if cmd[0].endswith("/lanesctl"):
                if not health_ok:
                    return completed(returncode=1, stderr="crash")
                if was_running:
                    return completed(json.dumps({"state": "ready", "broker_socket_present": True}))
                return completed(json.dumps({"state": "absent", "broker_socket_present": False}))
            if cmd[0] == "gh":
                return completed(returncode=1, stderr="not logged in")
            raise AssertionError(f"Unexpected command: {cmd}")

        return runner, calls

    def test_settings_validates_native_app_release_keys(self):
        settings._validate({"native_app_source": "auto"}, True)
        settings._validate({"native_app_source": "release", "native_app_repo": "org/repo", "native_app_team": "ABCDE12345"}, True)
        settings._validate({"native_app_source": "local"}, True)
        with self.assertRaisesRegex(ValueError, "native_app_source"):
            settings._validate({"native_app_source": "github"}, True)
        with self.assertRaisesRegex(ValueError, "native_app_repo"):
            settings._validate({"native_app_repo": "not-a-repo"}, True)
        with self.assertRaisesRegex(ValueError, "native_app_team"):
            settings._validate({"native_app_team": "short"}, True)

    def test_happy_path_install_then_noop_and_hourly_throttle(self):
        manifest, fetch_fn, fetched = self._make_release_bundle(version="2.1.0", build=2001)
        runner, calls = self._make_runner(was_running=False, health_ok=True)
        cfg = {"desktop_engine": "native", "native_app_source": "release"}

        # 1. Fresh install
        res = install.install_native_app(
            cfg, runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn, now_fn=lambda: 10000.0,
        )
        self.assertEqual(res, {"installed": True, "rebuilt": True, "source": "release", "version": "2.1.0"})
        self.assertIn("plist:v2.1.0", (self.app / "Contents/Info.plist").read_text())
        self.assertEqual(fetched, ["release.json", "release.json.sig", "MacControlLanes-2.1.0.zip"])
        stamp = json.loads((self.data / ".native-app-release.json").read_text())
        self.assertEqual(stamp["version"], "2.1.0")
        self.assertEqual(stamp["sha256"], manifest["sha256"])

        # 2. Within 1 hour -> throttled, zero network calls
        fetched.clear()
        res2 = install.install_native_app(
            cfg, runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn, now_fn=lambda: 11000.0,
        )
        self.assertEqual(res2, {"installed": True, "rebuilt": False, "source": "release", "version": "2.1.0"})
        self.assertEqual(fetched, [])

        # 3. After 1 hour -> checks manifest, sees same release, no zip download
        res3 = install.install_native_app(
            cfg, runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn, now_fn=lambda: 15000.0,
        )
        self.assertEqual(res3, {"installed": True, "rebuilt": False, "source": "release", "version": "2.1.0"})
        self.assertEqual(fetched, ["release.json", "release.json.sig"])
        updated_stamp = json.loads((self.data / ".native-app-release.json").read_text())
        self.assertEqual(updated_stamp["checkedAt"], 15000.0)

    def test_bad_signature_rejected(self):
        _, fetch_fn, fetched = self._make_release_bundle(corrupt_sig=True)
        runner, _ = self._make_runner()
        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "release"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn,
        )
        self.assertIn("signature", res["error"])
        self.assertFalse(self.app.exists())
        self.assertEqual(fetched, ["release.json", "release.json.sig"])

    def test_bad_sha256_rejected(self):
        _, fetch_fn, _ = self._make_release_bundle(manifest_overrides={"sha256": "0" * 64})
        runner, _ = self._make_runner()
        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "release"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn,
        )
        self.assertIn("sha256", res["error"])
        self.assertFalse(self.app.exists())

    def test_team_mismatch_against_installed_app_rejected(self):
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_text("existing-app")
        _, fetch_fn, fetched = self._make_release_bundle(team="NEWTEAM999")
        runner, _ = self._make_runner(installed_team="OLDTEAM111", candidate_team="NEWTEAM999")
        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "release"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn,
        )
        self.assertIn("team change", res["error"])
        self.assertTrue(res["installed"])
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "existing-app")
        self.assertNotIn("MacControlLanes-2.1.0.zip", fetched)

    def test_zip_slip_and_symlink_entries_rejected(self):
        def make_slip(path):
            with zipfile.ZipFile(path, "w") as zf:
                zf.writestr("MacControlLanes.app/Contents/Info.plist", "ok")
                zf.writestr("MacControlLanes.app/../../evil.txt", "boom")

        def make_symlink(path):
            with zipfile.ZipFile(path, "w") as zf:
                zf.writestr("MacControlLanes.app/Contents/Info.plist", "ok")
                info = zipfile.ZipInfo("MacControlLanes.app/Contents/link")
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                zf.writestr(info, "/etc/passwd")

        for label, builder in (("zip-slip", make_slip), ("symlink", make_symlink)):
            with self.subTest(case=label):
                _, fetch_fn, _ = self._make_release_bundle(zip_builder=builder)
                runner, _ = self._make_runner()
                res = install.install_native_app(
                    {"desktop_engine": "native", "native_app_source": "release"},
                    runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
                    build_root=self.home, fetch_fn=fetch_fn,
                )
                self.assertIn("unsafe release archive", res["error"])
                self.assertFalse(self.app.exists())

    def test_atomic_swap_and_rollback_on_failed_health_probe(self):
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_text("old-working-app")
        _, fetch_fn, _ = self._make_release_bundle(version="2.2.0", build=2002)
        runner, calls = self._make_runner(was_running=True, health_ok=False)
        ticks = iter(float(i) for i in range(100)).__next__

        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "release"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=fetch_fn, clock=ticks, nap=lambda _: None,
        )
        self.assertTrue(res["rolled_back"])
        self.assertTrue(res["installed"])
        self.assertIn("rolled back", res["error"])
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "old-working-app")
        self.assertFalse((self.app.with_name(self.app.name + ".previous")).exists())
        self.assertFalse((self.data / ".native-app-release.json").exists())
        # Relaunched new app, then after rollback relaunched restored previous app
        open_calls = [c for c in calls if c[0] == "/usr/bin/open"]
        self.assertEqual(len(open_calls), 2)

    def test_offline_auto_falls_back_to_local_build(self):
        self._add_local_sources()

        def offline_fetch(url, dest, timeout=10):
            raise OSError("network unreachable")

        def runner(cmd, **kw):
            if cmd[0] == "gh":
                return completed(returncode=1)
            if cmd[:2] == ["/usr/bin/xcrun", "swift"]:
                return completed("Apple Swift version 6.2.0")
            if cmd[0] == "/usr/bin/security":
                return completed('  1) ABC "Developer ID Application: Example (ABCDE12345)"\n')
            if cmd[0] == "/bin/bash":
                built = Path(cmd[-1]) / "MacControlLanes.app/Contents"
                built.mkdir(parents=True)
                (built / "Info.plist").write_text("built-locally")
                return completed()
            if cmd[0] == "/usr/bin/ditto":
                shutil.copytree(cmd[1], cmd[2])
                return completed()
            if cmd[0] == "/usr/bin/pgrep":
                return completed(returncode=1)
            raise AssertionError(f"Unexpected command: {cmd}")

        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "auto"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=offline_fetch,
        )
        self.assertEqual(res, {"installed": True, "rebuilt": True})
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "built-locally")

    def test_release_mode_keeps_app_on_failure_without_local_fallback(self):
        self._add_local_sources()
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_text("existing")

        def offline_fetch(url, dest, timeout=10):
            raise OSError("offline")

        def runner(cmd, **kw):
            if cmd[0] == "gh":
                return completed(returncode=1)
            raise AssertionError(f"Should not fall back to local build: {cmd}")

        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "release"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=offline_fetch,
        )
        self.assertTrue(res["installed"])
        self.assertIn("error", res)
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "existing")

    def test_auto_keeps_installed_release_when_github_unreachable(self):
        self._add_local_sources()
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_text("from-release")
        self.data.mkdir(parents=True, exist_ok=True)
        (self.data / ".native-app-release.json").write_text(
            '{"version": "2.0.1", "build": 2001, "sha256": "' + "0" * 64 + '", "team": "ABCDE12345", "checkedAt": 0}')

        def offline_fetch(url, dest, timeout=10):
            raise OSError("offline")

        def runner(cmd, **kw):
            if cmd[0] == "gh":
                return completed(returncode=1)
            raise AssertionError(f"Should not rebuild locally over an installed release: {cmd}")

        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "auto"},
            runner=runner, root=self.root, app_path=self.app, data_dir=self.data,
            build_root=self.home, fetch_fn=offline_fetch,
        )
        self.assertTrue(res["installed"])
        self.assertIn("error", res)
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "from-release")

    def test_local_mode_skips_network_even_when_pem_present(self):
        self._add_local_sources()
        res = install.install_native_app(
            {"desktop_engine": "native", "native_app_source": "local"},
            runner=lambda cmd, **kw: completed("Apple Swift version 5.10"),
            root=self.root, app_path=self.app, data_dir=self.data,
            fetch_fn=lambda *a, **k: self.fail("network should not be called in local mode"),
        )
        self.assertIn("Swift 6.1", res["skipped"])

    def test_non_native_desktop_untouched(self):
        for cfg in ({}, {"desktop": False, "desktop_engine": "native"}, {"desktop_engine": "peekaboo"}):
            with self.subTest(cfg=cfg):
                res = install.install_native_app(
                    cfg,
                    runner=lambda *a, **k: self.fail("should not run"),
                    fetch_fn=lambda *a, **k: self.fail("should not fetch"),
                    root=self.root, app_path=self.app, data_dir=self.data,
                )
                self.assertEqual(res["installed"], False)
                self.assertIn("not native", res["skipped"])

    def test_doctor_reports_install_source_without_network(self):
        ctl = self.app / "Contents/Helpers/lanesctl"
        # Release stamp
        (self.data / ".native-app-release.json").write_text(json.dumps({"version": "2.1.0"}))
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertTrue(doctor.check_native_app({}, ready_fn=lambda p, start: (ctl, None), data_dir=self.data))
        self.assertIn("release v2.1.0", out.getvalue())

        # Local build stamp
        (self.data / ".native-app-release.json").unlink()
        (self.data / ".native-app-source-sha256").write_text("deadbeef\n")
        out2 = io.StringIO()
        with redirect_stdout(out2):
            self.assertTrue(doctor.check_native_app({}, ready_fn=lambda p, start: (ctl, None), data_dir=self.data))
        self.assertIn("local build", out2.getvalue())


if __name__ == "__main__":
    unittest.main()
