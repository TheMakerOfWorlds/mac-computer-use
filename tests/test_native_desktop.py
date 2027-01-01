"""The optional native desktop engine (MacControlLanes.app) and its Peekaboo fallback."""
import io
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import client_sync
import doctor
import install
import launch
import settings


def completed(stdout="", returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr="")


class NativeDesktopTest(unittest.TestCase):
    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()
        self.app = self.home / "Applications/MacControlLanes.app"
        self.ctl = self.app / "Contents/Helpers/lanesctl"

    def _install_fake_app(self):
        self.ctl.parent.mkdir(parents=True)
        self.ctl.write_text("#!/bin/sh\n")
        self.ctl.chmod(0o700)

    def test_desktop_engine_is_validated_and_defaults_to_peekaboo(self):
        settings._validate({}, True)
        settings._validate({"desktop_engine": "native"}, True)
        with self.assertRaisesRegex(ValueError, "desktop_engine"):
            settings._validate({"desktop_engine": "swift"}, True)
        self.assertEqual(settings.resolved_paths({})["native_app"], settings.NATIVE_APP)
        override = settings.resolved_paths({"paths": {"native_app": str(self.app)}})["native_app"]
        self.assertEqual(override, self.app)

    def test_ready_app_is_used_without_starting_it(self):
        self._install_fake_app()
        calls = []

        def runner(cmd, **_):
            calls.append(cmd)
            return completed(json.dumps({"state": "ready", "broker_socket_present": True}))

        ctl, reason = launch.native_desktop_ready({"native_app": self.app}, runner=runner)
        self.assertEqual((ctl, reason), (self.ctl, None))
        self.assertEqual(calls, [[str(self.ctl), "status", "--json"]])

    def test_stopped_app_is_started_in_the_background_once(self):
        self._install_fake_app()
        calls, states = [], iter(["absent", "absent", "ready"])

        def runner(cmd, **_):
            calls.append(cmd)
            if cmd[0] == "/usr/bin/open":
                return completed()
            state = next(states)
            return completed(json.dumps({"state": state, "broker_socket_present": state == "ready"}))

        clock = iter(range(100)).__next__
        ctl, _ = launch.native_desktop_ready({"native_app": self.app}, runner=runner, clock=clock, nap=lambda _: None)
        self.assertEqual(ctl, self.ctl)
        self.assertEqual([c for c in calls if c[0] == "/usr/bin/open"], [["/usr/bin/open", "-g", str(self.app)]])

    def test_running_but_unready_app_falls_back_without_relaunching(self):
        self._install_fake_app()
        calls = []

        def runner(cmd, **_):
            calls.append(cmd)
            return completed(json.dumps({"state": "unpaired", "broker_socket_present": True}))

        ctl, reason = launch.native_desktop_ready({"native_app": self.app}, runner=runner)
        self.assertIsNone(ctl)
        self.assertIn("unpaired", reason)
        self.assertFalse(any(c[0] == "/usr/bin/open" for c in calls))

    def test_missing_app_falls_back(self):
        ctl, reason = launch.native_desktop_ready({"native_app": self.app}, runner=lambda *a, **k: self.fail("probed"))
        self.assertIsNone(ctl)
        self.assertIn("not installed", reason)

    def _desktop_command(self, cfg, ready, *, peekaboo_present=True):
        captured = {}

        def fake_exec(path, argv):
            captured["argv"] = argv
            raise SystemExit(0)

        paths = {**settings.resolved_paths(cfg), "native_app": self.app}
        if peekaboo_present:
            p_cli = self.home / "peekaboo/peekaboo"
            p_app = self.home / "peekaboo/Peekaboo.app"
            p_cli.parent.mkdir(parents=True, exist_ok=True)
            p_cli.write_text("#!/bin/sh\n")
            p_cli.chmod(0o700)
            (p_app / "Contents").mkdir(parents=True, exist_ok=True)
            (p_app / "Contents/Info.plist").write_text("<plist/>")
            paths["peekaboo_cli"] = p_cli
            paths["peekaboo_app"] = p_app
        else:
            paths["peekaboo_cli"] = self.home / "absent/peekaboo"
            paths["peekaboo_app"] = self.home / "absent/Peekaboo.app"

        with patch.object(launch, "load", return_value=cfg), \
                patch.object(launch, "resolved_paths", return_value=paths), \
                patch.object(launch, "run_pruner"), \
                patch.object(launch, "native_desktop_ready", return_value=ready), \
                patch.object(launch.os, "execv", side_effect=fake_exec), \
                patch("sys.stderr", new_callable=io.StringIO) as err:
            with self.assertRaises(SystemExit):
                launch.run("desktop", [])
        return captured["argv"], err.getvalue()

    def test_desktop_lane_uses_native_app_when_ready_and_peekaboo_otherwise(self):
        argv, _ = self._desktop_command({"desktop_engine": "native"}, (self.ctl, None))
        self.assertIn("--native", argv)
        self.assertEqual(argv[-8:], [str(self.ctl), "mcp", "--lane", "desktop", "--surface", "compact", "--engine", "native"])

        argv, err = self._desktop_command({"desktop_engine": "native"}, (None, "app not ready (unpaired)"))
        self.assertIn("--peekaboo", argv)
        self.assertIn("using Peekaboo", err)

        argv, _ = self._desktop_command({}, (self.ctl, None))
        self.assertIn("--peekaboo", argv)  # the default engine never probes or uses the app

    def test_wrapper_gives_native_lane_our_instructions(self):
        backend = self.home / "backend.py"
        backend.write_text(
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    if 'id' not in req: continue\n"
            "    if req['method'] == 'initialize':\n"
            "        res = {'protocolVersion': '2025-06-18', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'n', 'version': '1'}, 'instructions': 'Background-first.'}\n"
            "    elif req['method'] == 'tools/list':\n"
            "        res = {'tools': [{'name': 'observe', 'inputSchema': {'type': 'object'}}]}\n"
            "    else:\n"
            "        res = {'content': [{'type': 'text', 'text': 'ok'}], 'structuredContent': {'receipt': 'r1'}}\n"
            "    print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': res}), flush=True)\n"
        )
        env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "TMPDIR": str(self.home),
               "MCL_LOCK_DIR": str(self.home / "locks"), "MCL_MCP_CACHE_DIR": str(self.home / "cache")}
        proc = subprocess.Popen([sys.executable, "-I", str(SRC / "serialized-mcp.py"), "desktop-native", "--native", "--",
                                 sys.executable, "-I", str(backend)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
        def stop():
            proc.stdin.close()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            proc.stdout.close()

        self.addCleanup(stop)

        def call(i, method, params=None):
            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params or {}}) + "\n")
            proc.stdin.flush()
            while True:
                msg = json.loads(proc.stdout.readline())
                if msg.get("id") == i:
                    return msg

        init = call(1, "initialize", {"protocolVersion": "2025-06-18"})
        text = init["result"]["instructions"]
        self.assertIn("Background-first.", text)  # the app's own guidance is kept
        self.assertIn("`observe` a window", text)
        self.assertIn("`foreground: true` to `act`", text)
        self.assertIn("TCC prompts: click Allow", text)
        self.assertIn("wait_for_user", text)
        self.assertIn("Verification codes (text/SMS, iMessage, email, Apple device prompt): get them yourself before asking", text)
        reply = call(2, "tools/call", {"name": "observe", "arguments": {}})["result"]
        self.assertEqual(reply["content"][0]["text"], "ok")
        # The element tree lives in the text; clients that prefer structuredContent would hide it.
        self.assertNotIn("structuredContent", reply)

    def test_only_inbox_switches_refresh_the_cached_tools(self):
        backend = self.home / "backend.py"
        backend.write_text(
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    if 'id' not in req: continue\n"
            "    res = {'protocolVersion': '2025-06-18', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'n', 'version': '1'}}\n"
            "    if req['method'] == 'tools/list':\n"
            "        import os, plistlib\n"
            "        late = os.environ.get('MCL_TEST_LATE_SWITCH')\n"
            "        if late: open(late, 'wb').write(plistlib.dumps({'inbox.read.Mail': True}))\n"
            "        res = {'tools': [{'name': 'inbox' if late else 'observe', 'inputSchema': {'type': 'object'}}]}\n"
            "    print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': res}), flush=True)\n"
        )
        cache = self.home / "cache"
        env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "TMPDIR": str(self.home),
               "MCL_LOCK_DIR": str(self.home / "locks"), "MCL_MCP_CACHE_DIR": str(cache)}
        requests = "".join(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n" for i, method, params in
                           ((1, "initialize", {"protocolVersion": "2025-06-18"}), (2, "tools/list", {})))
        preferences = self.home / "Library/Preferences/com.mac-control-lanes.app.plist"
        preferences.parent.mkdir(parents=True, exist_ok=True)

        def fingerprint(**settings):
            preferences.write_bytes(plistlib.dumps({key.replace("_", "."): value for key, value in settings.items()}))
            subprocess.run([sys.executable, "-I", str(SRC / "serialized-mcp.py"), "desktop-native", "--native", "--",
                            sys.executable, "-I", str(backend)], input=requests, capture_output=True, text=True, env=env, timeout=30)
            return json.loads(next(cache.glob("*.json")).read_text())["fingerprint"]

        off = fingerprint()
        self.assertEqual(fingerprint(showAgentCursors=True, inbox_read_Mail=False), off)
        self.assertNotEqual(fingerprint(inbox_read_Messages=True), off)
        self.assertEqual(fingerprint(showAgentCursors=False), off)
        # A switch turned on while the list was being fetched must not be stored as the "off" list.
        for entry in cache.glob("*.json"):
            entry.unlink()
        env["MCL_TEST_LATE_SWITCH"] = str(preferences)
        with self.assertRaises(StopIteration):
            fingerprint()

    def test_lane_description_mentions_the_app(self):
        with patch.object(client_sync, "peekaboo_installed", return_value=True):
            native = client_sync.describe_lanes({"desktop_engine": "native"})
        self.assertIn("Mac Control Lanes app", native)
        self.assertIn("falls back to Peekaboo", native)
        with patch.object(client_sync, "peekaboo_installed", return_value=False):
            native_only = client_sync.describe_lanes({"desktop_engine": "native"})
        self.assertIn("Mac Control Lanes app", native_only)
        self.assertNotIn("falls back to Peekaboo", native_only)
        self.assertNotIn("Mac Control Lanes app", client_sync.describe_lanes({}))

    def test_doctor_reports_native_app_without_failing(self):
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertTrue(doctor.check_native_app({}, ready_fn=lambda paths, start: (self.ctl, None)))
            self.assertFalse(doctor.check_native_app({}, ready_fn=lambda paths, start: (None, "app not ready (absent)")))
        self.assertIn("OK   Mac Control Lanes app ready", out.getvalue())
        self.assertIn("WARN Mac Control Lanes app app not ready (absent)", out.getvalue())

    def _fake_sources(self):
        root = self.home / "release"
        (root / "Sources/App").mkdir(parents=True)
        (root / "Sources/App/main.swift").write_text("print(1)\n")
        (root / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (root / "build.sh").write_text("#!/bin/bash\n")
        (root / ".release-sha").write_text("a" * 40 + "\n")
        return root

    def test_native_app_build_is_opt_in_and_needs_swift61_and_developer_id(self):
        root = self._fake_sources()
        kwargs = dict(root=root, app_path=self.app, data_dir=self.home / "data")
        self.assertIn("not native", install.install_native_app({}, runner=lambda *a, **k: self.fail("ran"), **kwargs)["skipped"])

        def runner_for(swift, identities):
            def runner(cmd, **_):
                if cmd[:2] == ["/usr/bin/xcrun", "swift"]:
                    return completed(swift)
                if cmd[0] == "/usr/bin/security":
                    return completed(identities)
                self.fail(f"unexpected {cmd}")
            return runner

        res = install.install_native_app({"desktop_engine": "native"},
                                         runner=runner_for("Apple Swift version 5.10 (swiftlang-5.10)", ""), **kwargs)
        self.assertIn("Swift 6.1", res["skipped"])
        res = install.install_native_app({"desktop_engine": "native"},
                                         runner=runner_for("Apple Swift version 6.0.3 (swiftlang-6.0.3.1.10)", ""), **kwargs)
        self.assertIn("Swift 6.1", res["skipped"])
        res = install.install_native_app({"desktop_engine": "native"},
                                         runner=runner_for("Apple Swift version 6.1.2 (swiftlang-6.1.2.1.2)", ""), **kwargs)
        self.assertIn("Developer ID", res["skipped"])
        res = install.install_native_app({"desktop_engine": "native"},
                                         runner=runner_for("Apple Swift version 6.4.2", '  1) ABC "Apple Development: X"\n'), **kwargs)
        self.assertIn("Developer ID", res["skipped"])

    def test_native_app_builds_signs_installs_and_skips_unchanged_sources(self):
        root = self._fake_sources()
        data = self.home / "data"
        calls = []

        def runner(cmd, **kw):
            calls.append((cmd, kw))
            if cmd[:2] == ["/usr/bin/xcrun", "swift"]:
                return completed("Apple Swift version 6.4.2")
            if cmd[0] == "/usr/bin/security":
                return completed('  1) ABC "Developer ID Application: Test Person (TEAM123456)"\n')
            if cmd[0] == "/bin/bash":
                built = Path(cmd[-1]) / "MacControlLanes.app/Contents"
                built.mkdir(parents=True)
                (built / "Info.plist").write_text("new")
                return completed()
            if cmd[0] == "/usr/bin/ditto":
                subprocess.run(cmd, check=True)
                return completed()
            if cmd[0] == "/usr/bin/pgrep":
                return completed(returncode=1)  # not running
            self.fail(f"unexpected {cmd}")

        res = install.install_native_app({"desktop_engine": "native"}, runner=runner, root=root, app_path=self.app, data_dir=data)
        self.assertEqual(res, {"installed": True, "rebuilt": True})
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "new")
        build = next(kw for cmd, kw in calls if cmd[0] == "/bin/bash")
        self.assertEqual(build["env"]["SIGNING_IDENTITY"], "Developer ID Application: Test Person (TEAM123456)")
        self.assertEqual(build["env"]["MCL_BUILD_COMMIT"], "a" * 40)
        build_out = Path(next(cmd for cmd, _ in calls if cmd[0] == "/bin/bash")[-1])
        self.assertNotIn(data, build_out.parents)  # build.sh refuses output inside the installed state
        self.assertFalse(build_out.exists())  # build output removed
        self.assertFalse(any(c[0] == "/usr/bin/open" for c, _ in calls))  # was not running: not launched
        self.assertEqual(list(data.glob("native-build-*")), [])  # build output removed

        calls.clear()
        res = install.install_native_app({"desktop_engine": "native"}, runner=runner, root=root, app_path=self.app, data_dir=data)
        self.assertEqual(res, {"installed": True, "rebuilt": False})
        self.assertEqual(calls, [])

    def test_failed_native_build_keeps_installed_app(self):
        root = self._fake_sources()
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_text("old")

        def runner(cmd, **_):
            if cmd[:2] == ["/usr/bin/xcrun", "swift"]:
                return completed("Apple Swift version 6.4.2")
            if cmd[0] == "/usr/bin/security":
                return completed('  1) ABC "Developer ID Application: Test Person (TEAM123456)"\n')
            if cmd[0] == "/bin/bash":
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="error: compile failed")
            self.fail(f"unexpected {cmd}")

        res = install.install_native_app({"desktop_engine": "native"}, runner=runner, root=root, app_path=self.app,
                                         data_dir=self.home / "data")
        self.assertIn("compile failed", res["error"])
        self.assertEqual((self.app / "Contents/Info.plist").read_text(), "old")


if __name__ == "__main__":
    unittest.main()
