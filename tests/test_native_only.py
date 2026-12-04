"""Tests for native-only desktop Macs (desktop_engine = "native") with Peekaboo and Lanes Helper absent."""
import importlib.util
import io
import json
import os
import shutil
import stat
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
import native_client
import settings
import wait_for_user


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SRC / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bootstrap_chrome = _load("bootstrap_chrome_native_test", "bootstrap-chrome.py")
detect_profiles = _load("detect_profiles_native_test", "detect-profiles.py")


class FakeClock:
    def __init__(self, start=0.0):
        self.t = float(start)

    def now(self):
        return self.t

    def sleep(self, dt):
        self.t += float(dt)


class FakeMCPProcess:
    """In-memory fake subprocess for NativeMCPClient tests."""

    def __init__(self, handler):
        self._handler = handler
        self.requests = []
        self.closed = False
        self.killed = False
        self._responses = []
        self.stdin = _FakeStdin(self)
        self.stdout = _FakeStdout(self)
        self.stderr = io.StringIO("")

    def _on_line(self, line):
        msg = json.loads(line)
        self.requests.append(msg)
        resp = self._handler(msg)
        if resp is not None:
            self._responses.append(json.dumps(resp) + "\n")

    def wait(self, timeout=None):
        return 0

    def kill(self):
        self.killed = True


class _FakeStdin:
    def __init__(self, proc):
        self._proc = proc
        self._buf = ""

    def write(self, data):
        self._buf += data
        while "\n" in self._buf:
            line, self._buf = self._buf.split("\n", 1)
            if line.strip():
                self._proc._on_line(line)

    def flush(self):
        pass

    def close(self):
        self._proc.closed = True


class _FakeStdout:
    def __init__(self, proc):
        self._proc = proc

    def readline(self):
        if self._proc._responses:
            return self._proc._responses.pop(0)
        return ""

    def close(self):
        pass


class NativeOnlyTests(unittest.TestCase):
    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()
        self.app = self.home / "Applications/MacControlLanes.app"
        self.ctl = self.app / "Contents/Helpers/lanesctl"
        self.absent_peekaboo = {
            "peekaboo_cli": self.home / "absent/peekaboo",
            "peekaboo_app": self.home / "absent/Peekaboo.app",
            "native_app": self.app,
        }

    def _install_fake_native_app(self):
        self.ctl.parent.mkdir(parents=True, exist_ok=True)
        self.ctl.write_text("#!/bin/sh\n")
        self.ctl.chmod(0o700)

    def _sandbox_installer(self):
        config = self.home / "config.toml"
        json_client = self.home / "client.json"
        guidance = self.home / "GEMINI.md"
        targets = {json_client: "json", guidance: "gemini_md"}
        for module, key, value in (
            (install, "CONFIG", config),
            (install, "DATA", self.home / "data"),
            (client_sync, "CONF", self.home),
            (detect_profiles, "CHROME", self.home),
            (sys, "stdin", io.StringIO()),
            (sys, "platform", "darwin"),
        ):
            self.enterContext(patch.object(module, key, value))
        self.enterContext(patch.object(client_sync, "targets", return_value=targets))
        self.enterContext(patch.object(install.platform, "mac_ver", return_value=("15.0", (), "")))
        self.enterContext(patch.object(install.shutil, "which", return_value="/fake/node"))
        self.enterContext(patch.object(subprocess, "check_output", return_value="20"))
        self.enterContext(patch.object(install, "_load_module", return_value=detect_profiles))
        steps = {
            key: self.enterContext(patch.object(install, key))
            for key in (
                "install_peekaboo",
                "ensure_peekaboo_permissions",
                "install_helper",
                "ensure_helper_accessibility",
                "install_native_app",
                "install_engines",
                "stage_release",
                "write_runtime",
                "install_tab_group_extension_and_host",
                "install_launchd_agent",
            )
        }
        steps["install_native_app"].return_value = {"installed": True, "rebuilt": False, "source": "release", "version": "2.1.0"}
        doc_mock = self.enterContext(patch.object(install.doctor, "main", return_value=0))
        return config, guidance, steps, doc_mock

    # 1. Installer (run + --peekaboo-only)
    def test_installer_skips_peekaboo_and_helper_on_native_mac(self):
        config, guidance, steps, doc_mock = self._sandbox_installer()
        config.write_text('desktop_engine = "native"\n[profiles.work]\ndirectory = "Default"\n')

        dry_out = io.StringIO()
        with redirect_stdout(dry_out), patch.object(client_sync, "peekaboo_installed", return_value=False):
            rc = install.main(["--dry-run", "--no-auto-update", "--no-auto-profiles"])
        self.assertEqual(rc, 0)
        self.assertIn("MacControlLanes.app (native desktop engine)", dry_out.getvalue())
        self.assertIn("automated via MacControlLanes.app", dry_out.getvalue())
        self.assertNotIn("Peekaboo 4.9", dry_out.getvalue())

        out = io.StringIO()
        with redirect_stdout(out), patch.object(client_sync, "peekaboo_installed", return_value=False):
            rc = install.main(["--no-auto-update", "--skip-chrome-bootstrap", "--no-auto-profiles"])
        self.assertEqual(rc, 0)
        for skipped in ("install_peekaboo", "ensure_peekaboo_permissions", "install_helper", "ensure_helper_accessibility"):
            steps[skipped].assert_not_called()
        steps["install_native_app"].assert_called_once()
        doc_mock.assert_called_once()
        md = guidance.read_text()
        self.assertNotIn("falls back to Peekaboo", md)
        self.assertIn("`act` accepts `foreground: true`", md)

    def test_peekaboo_only_on_native_mac_checks_native_readiness(self):
        config, _, steps, _ = self._sandbox_installer()
        config.write_text(f'desktop_engine = "native"\n[paths]\nnative_app = "{self.app}"\n')
        self._install_fake_native_app()

        # Dry run
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(install.main(["--peekaboo-only", "--dry-run"]), 0)
        self.assertIn("MacControlLanes.app", out.getvalue())
        steps["install_peekaboo"].assert_not_called()

        # Ready -> exit 0
        out = io.StringIO()
        with redirect_stdout(out), patch.object(launch, "native_desktop_ready", return_value=(self.ctl, None)):
            self.assertEqual(install.main(["--peekaboo-only", "--no-wait"]), 0)
        steps["install_native_app"].assert_called_once()
        steps["install_peekaboo"].assert_not_called()
        steps["ensure_peekaboo_permissions"].assert_not_called()
        steps["install_helper"].assert_not_called()
        self.assertIn("Mac Control Lanes app ready", out.getvalue())

        # Not ready with --no-wait -> exit 2
        out = io.StringIO()
        with redirect_stdout(out), patch.object(launch, "native_desktop_ready", return_value=(None, "app not ready (unpaired)")):
            self.assertEqual(install.main(["--peekaboo-only", "--no-wait"]), 2)
        self.assertIn("WAIT", out.getvalue())

        # Wait mode polls until ready -> exit 0
        states = iter([(None, "app not ready (unpaired)"), (self.ctl, None)])
        out = io.StringIO()
        with redirect_stdout(out), patch.object(install.time, "sleep", lambda _: None), \
                patch.object(launch, "native_desktop_ready", side_effect=lambda *a, **k: next(states)):
            self.assertEqual(install.main(["--peekaboo-only"]), 0)
        self.assertIn("OK   Mac Control Lanes app ready", out.getvalue())

    def test_peekaboo_only_on_peekaboo_mac_unchanged(self):
        config, _, steps, _ = self._sandbox_installer()
        config.write_text('desktop_engine = "peekaboo"\n')
        steps["ensure_peekaboo_permissions"].return_value = True
        with redirect_stdout(io.StringIO()):
            self.assertEqual(install.main(["--peekaboo-only", "--no-wait"]), 0)
        steps["install_peekaboo"].assert_called_once()
        steps["ensure_peekaboo_permissions"].assert_called_once()
        steps["install_native_app"].assert_not_called()

    # 2. Doctor
    def test_doctor_passes_on_native_mac_without_peekaboo_or_helper(self):
        data = self.home / "data"
        data.mkdir(mode=0o700)
        conf = self.home / "conf"
        conf.mkdir(mode=0o700)
        cfg_path = conf / "config.toml"
        cfg_path.write_text(f'desktop_engine = "native"\n[paths]\nnative_app = "{self.app}"\n')
        self._install_fake_native_app()
        (data / "runtime.json").write_text('{"node":"/bin/sh"}')
        (data / "current").symlink_to(ROOT)
        for pkg, version in (("patchright-core", "1.64.3"), ("@playwright/mcp", "0.0.85")):
            manifest = data / "deps/node_modules" / pkg / "package.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({"version": version}))
        for exe in ("agent-chrome-mcp", "agent-remote-mcp", "pair-chrome", "agent-desktop-mcp"):
            (data / exe).symlink_to("/bin/sh")

        cfg = settings.load(cfg_path)
        fake_paths = {**settings.resolved_paths(cfg), **self.absent_peekaboo}
        out = io.StringIO()
        with (
            patch.multiple(doctor, CONFIG=cfg_path, CURRENT=data / "current", DATA=data, BIN=data,
                           DEPS=data / "deps", HOME=self.home, LAUNCHD_PLIST=data / "no-agent",
                           load=lambda **_: cfg, resolved_paths=lambda _: fake_paths),
            patch.object(sys, "platform", "darwin"),
            patch.object(client_sync, "plan", return_value=[]),
            patch.object(doctor, "check_helper", side_effect=AssertionError("check_helper should be skipped")),
            patch.object(launch, "native_desktop_ready", return_value=(self.ctl, None)),
            redirect_stdout(out),
        ):
            rc = doctor.main()
        self.assertEqual(rc, 0, out.getvalue())
        text = out.getvalue()
        self.assertIn("INFO Peekaboo skipped (native desktop engine)", text)
        self.assertIn("INFO Lanes Helper skipped (native desktop engine)", text)
        self.assertIn("OK   Mac Control Lanes app ready", text)
        self.assertNotIn("FAIL ", text)
        self.assertNotIn("WARN ", text)

        # When native app is unready and Peekaboo is absent, WARN omits Peekaboo fallback wording
        warn_out = io.StringIO()
        with redirect_stdout(warn_out):
            self.assertFalse(doctor.check_native_app(fake_paths, ready_fn=lambda p, start: (None, "app not ready (absent)"), data_dir=data))
        self.assertIn("WARN Mac Control Lanes app app not ready (absent)", warn_out.getvalue())
        self.assertNotIn("uses Peekaboo", warn_out.getvalue())

    # 3. update.sh
    def test_update_sh_skips_helper_and_keep_peekaboo_on_native_mac(self):
        if os.environ.get("MCL_UPDATE_LOCKED"):
            self.skipTest("nested inside update.sh")
        if not shutil.which("git"):
            self.skipTest("git not installed")

        origin = self.home / "origin.git"
        work = self.home / "work"
        data_dir = self.home / "data"
        conf_dir = self.home / "conf"
        conf_dir.mkdir(mode=0o700)
        data_dir.mkdir(mode=0o700)
        calls_log = self.home / "calls.log"
        notify_log = self.home / "notify.log"
        notify_cmd = self.home / "notify.sh"
        notify_cmd.write_text(f'#!/bin/sh\nprintf "%s | %s\\n" "$1" "$2" >> "{notify_log}"\n')
        notify_cmd.chmod(0o700)

        subprocess.run(["git", "init", "--bare", "-b", "main", str(origin)], check=True, capture_output=True)
        work.mkdir()
        (work / "README.md").write_text("stub\n")
        git_env = dict(
            os.environ,
            HOME=str(self.home),
            GIT_AUTHOR_NAME="Test",
            GIT_AUTHOR_EMAIL="test@example.org",
            GIT_COMMITTER_NAME="Test",
            GIT_COMMITTER_EMAIL="test@example.org",
        )
        subprocess.run(["git", "-C", str(work), "init", "-b", "main"], check=True, env=git_env, capture_output=True)
        subprocess.run(["git", "-C", str(work), "add", "."], check=True, env=git_env, capture_output=True)
        subprocess.run(["git", "-C", str(work), "commit", "-m", "v1"], check=True, env=git_env, capture_output=True)
        subprocess.run(["git", "-C", str(work), "remote", "add", "origin", str(origin)], check=True, env=git_env, capture_output=True)
        subprocess.run(["git", "-C", str(work), "push", "-u", "origin", "main"], check=True, env=git_env, capture_output=True)
        sha = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()

        # Pre-seed current release at the same SHA with a stub install.py that records calls
        rel = data_dir / "releases" / "rel-stub"
        (rel / "src").mkdir(parents=True)
        (rel / "helper").mkdir(parents=True)
        (rel / ".release-sha").write_text(sha + "\n")
        shutil.copy2(SRC / "settings.py", rel / "src/settings.py")
        (rel / "src/install.py").write_text(
            f"from pathlib import Path\n"
            f"LOG = Path({str(calls_log)!r})\n"
            f"def _rec(name):\n"
            f"    with LOG.open('a') as f: f.write(name + '\\n')\n"
            f"def install_helper():\n"
            f"    _rec('install_helper')\n"
            f"    raise RuntimeError('should not be called on native')\n"
            f"def install_native_app():\n"
            f"    _rec('install_native_app')\n"
            f"    return {{'installed': True, 'rebuilt': False}}\n"
            f"def keep_peekaboo_running(paths):\n"
            f"    _rec('keep_peekaboo_running')\n"
        )
        (data_dir / "current").symlink_to(rel)
        (conf_dir / "config.toml").write_text('desktop_engine = "native"\n')

        env = dict(
            os.environ,
            HOME=str(self.home),
            MCL_DATA_DIR=str(data_dir),
            MCL_CONFIG_DIR=str(conf_dir),
            MCL_REPO_URL=str(origin),
            MCL_GIT_PLAIN="1",
            MCL_UPDATE_NOTIFY_CMD=str(notify_cmd),
        )
        res = subprocess.run([str(ROOT / "update.sh")], env=env, capture_output=True, text=True, check=True)
        self.assertIn("no change", res.stdout)
        recorded = calls_log.read_text().splitlines()
        self.assertIn("install_native_app", recorded)
        self.assertNotIn("install_helper", recorded)
        self.assertFalse(notify_log.exists())

        # Also verify the provision_release guard in update.sh does not call keep_peekaboo_running on native
        update_text = (ROOT / "update.sh").read_text()
        self.assertIn('cfg.get("desktop_engine", "peekaboo") != "native"', update_text)
        self.assertIn('cfg.get("desktop_engine", "peekaboo") == "native"', update_text)

    # 4. launch.py desktop branch when Peekaboo is absent
    def test_launch_native_without_peekaboo_waits_longer_and_execs_native_anyway(self):
        self._install_fake_native_app()
        captured = {}
        wait_args = []

        def fake_ready(paths, *, wait=4.0, **kwargs):
            wait_args.append(wait)
            return None, "app not ready (unpaired)"

        def fake_exec(path, argv):
            captured["argv"] = argv
            raise SystemExit(0)

        paths = {**settings.resolved_paths({}), **self.absent_peekaboo}
        with patch.object(launch, "load", return_value={"desktop_engine": "native"}), \
                patch.object(launch, "resolved_paths", return_value=paths), \
                patch.object(launch, "run_pruner"), \
                patch.object(launch, "native_desktop_ready", side_effect=fake_ready), \
                patch.object(launch.os, "execv", side_effect=fake_exec), \
                patch("sys.stderr", new_callable=io.StringIO) as err:
            with self.assertRaises(SystemExit):
                launch.run("desktop", [])

        self.assertEqual(wait_args, [15.0])
        self.assertIn("--native", captured["argv"])
        self.assertNotIn("--peekaboo", captured["argv"])
        self.assertEqual(
            captured["argv"][-8:],
            [str(self.ctl), "mcp", "--lane", "desktop", "--surface", "compact", "--engine", "native"],
        )
        self.assertIn("launching native lane anyway", err.getvalue())

    def test_launch_native_missing_both_app_and_peekaboo_raises_clear_error(self):
        paths = {**settings.resolved_paths({}), **self.absent_peekaboo}
        with patch.object(launch, "load", return_value={"desktop_engine": "native"}), \
                patch.object(launch, "resolved_paths", return_value=paths), \
                patch.object(launch, "run_pruner"), \
                patch.object(launch, "native_desktop_ready", return_value=(None, f"{self.app} is not installed")):
            with self.assertRaisesRegex(ValueError, "MacControlLanes.app not installed"):
                launch.run("desktop", [])

    # 5. client_sync.py GEMINI.md guidance
    def test_client_sync_gemini_md_native_vs_peekaboo(self):
        with patch.object(client_sync, "peekaboo_installed", return_value=False):
            native_md = client_sync.render_gemini_md(None, {"desktop_engine": "native"}).decode()
        self.assertNotIn("falls back to Peekaboo", native_md)
        self.assertIn("`observe`/`act`/`manage`", native_md)
        self.assertIn("`act` accepts `foreground: true`", native_md)
        self.assertNotIn("inspect_ui", native_md)

        peekaboo_md = client_sync.render_gemini_md(None, {}).decode()
        self.assertIn("inspect_ui", peekaboo_md)
        self.assertIn("`app launch` uses `open -g`", peekaboo_md)

    # 7. native_client.py + bootstrap-chrome.py native path
    def test_native_mcp_client_handshake_poll_and_click(self):
        clk = FakeClock()
        obs_count = {"n": 0}
        spawned_cmds = []

        def handler(msg):
            method = msg.get("method")
            req_id = msg.get("id")
            if method == "initialize":
                return {"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": "2025-06-18", "capabilities": {}}}
            if method == "notifications/initialized":
                return None
            if method == "tools/call":
                name = msg["params"]["name"]
                args = msg["params"]["arguments"]
                if name == "manage":
                    return {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "content": [{"type": "text", "text": "windows"}],
                            "structuredContent": {
                                "result": [
                                    {"window": "w1", "title": "Other Tab - Google Chrome", "bounds": {}},
                                    {"window": "w2", "title": "Playwright MCP Bridge - Chrome Web Store", "bounds": {}},
                                ]
                            },
                        },
                    }
                if name == "observe":
                    obs_count["n"] += 1
                    if args["window"] == "w2" and obs_count["n"] >= 3:
                        return {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": {
                                "content": [{"type": "text", "text": 'e12 btn "Add to Chrome" (100,200,120,36)\n'}],
                                "structuredContent": {"receipt": "rcpt-42"},
                            },
                        }
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": ""}], "structuredContent": {"receipt": "rcpt-empty"}}}
                if name == "act":
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "clicked"}]}}
            return None

        fake_proc = FakeMCPProcess(handler)

        def fake_popen(cmd, **kwargs):
            spawned_cmds.append(cmd)
            return fake_proc

        with native_client.NativeMCPClient(self.ctl, popen=fake_popen, clock=clk.now) as client:
            ok = native_client.click_chrome_button(client, "Add to Chrome", timeout=10.0, clock=clk.now, sleep_fn=clk.sleep)

        self.assertTrue(ok)
        self.assertEqual(
            spawned_cmds,
            [[str(self.ctl), "mcp", "--lane", "desktop", "--surface", "compact", "--engine", "native"]],
        )
        methods = [m["method"] for m in fake_proc.requests]
        self.assertEqual(methods[:2], ["initialize", "notifications/initialized"])
        act_calls = [m["params"]["arguments"] for m in fake_proc.requests if m.get("method") == "tools/call" and m["params"]["name"] == "act"]
        self.assertEqual(act_calls, [{"receipt": "rcpt-42", "steps": [{"op": "click", "ref": "e12"}], "foreground": True}])
        self.assertTrue(fake_proc.closed)

    def test_bootstrap_profile_and_all_native_without_peekaboo(self):
        chrome_dir = self.home / "Chrome"
        tokens_dir = self.home / "tokens"
        tokens_dir.mkdir(mode=0o700)
        self._install_fake_native_app()
        paths = {**self.absent_peekaboo, "tokens_dir": tokens_dir}
        fake_key = "N" * 43
        clk = FakeClock()
        state = {"token_ready": False, "sessions": 0, "clicked": []}

        def fake_runner(cmd, **kwargs):
            self.assertNotIn("peekaboo", " ".join(str(c) for c in cmd).lower())
            if bootstrap_chrome.MANAGE_URL in cmd:
                state["token_ready"] = True
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        def fake_factory(ctl_path):
            state["sessions"] += 1
            self.assertEqual(Path(ctl_path), self.ctl)

            def handler(msg):
                method, req_id = msg.get("method"), msg.get("id")
                if method == "initialize":
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": "2025-06-18", "capabilities": {}}}
                if method == "notifications/initialized":
                    return None
                name = msg["params"]["name"]
                args = msg["params"]["arguments"]
                if name == "manage":
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [], "structuredContent": {"result": [{"window": "w9", "title": "Chrome Web Store"}]}}}
                if name == "observe":
                    wanted = args["find"]["text"]
                    ref = "e12" if wanted == "Add to Chrome" else "e19"
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": f'{ref} btn "{wanted}"\n'}], "structuredContent": {"receipt": f"r-{ref}"}}}
                if name == "act":
                    state["clicked"].append(args)
                    if args["steps"][0]["ref"] == "e19":
                        manifest = chrome_dir / "Profile 1" / "Extensions" / bootstrap_chrome.EXT_ID / "0.6.0_0" / "manifest.json"
                        manifest.parent.mkdir(parents=True, exist_ok=True)
                        manifest.write_text("{}")
                    return {"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "ok"}]}}
                return None

            return native_client.NativeMCPClient(ctl_path, popen=lambda cmd, **kw: FakeMCPProcess(handler), clock=clk.now)

        buf = io.StringIO()
        with redirect_stdout(buf):
            status = bootstrap_chrome.bootstrap_profile(
                "work",
                {"directory": "Profile 1", "label": "Work"},
                paths,
                chrome_dir=chrome_dir,
                runner=fake_runner,
                sleep_fn=clk.sleep,
                read_token_fn=lambda _: fake_key if state["token_ready"] else None,
                desktop_engine="native",
                native_client_factory=fake_factory,
                clock=clk.now,
            )
        self.assertEqual(status, "ok")
        self.assertEqual(state["sessions"], 1)  # both clicks in the same MCP session
        self.assertEqual(
            state["clicked"],
            [
                {"receipt": "r-e12", "steps": [{"op": "click", "ref": "e12"}], "foreground": True},
                {"receipt": "r-e19", "steps": [{"op": "click", "ref": "e19"}], "foreground": True},
            ],
        )
        token_file = tokens_dir / "Profile 1"
        self.assertEqual(stat.S_IMODE(token_file.stat().st_mode), 0o600)
        self.assertEqual(token_file.read_text(), fake_key)

        # bootstrap_all on native config validates lanesctl instead of peekaboo_cli
        cfg = {"desktop_engine": "native", "profiles": {"other": {"directory": "Profile 2"}}}
        with patch.object(bootstrap_chrome, "resolved_paths", return_value=paths), \
                patch.object(bootstrap_chrome, "bootstrap_profile", return_value="ok") as bp, \
                redirect_stdout(io.StringIO()):
            self.assertEqual(bootstrap_chrome.bootstrap_all(cfg, chrome_dir=chrome_dir), 0)
        bp.assert_called_once()
        self.assertEqual(bp.call_args.kwargs["desktop_engine"], "native")

        # Peekaboo config still requires peekaboo_cli
        peek_cfg = {"desktop_engine": "peekaboo", "profiles": {"other": {"directory": "Profile 2"}}}
        with patch.object(bootstrap_chrome, "resolved_paths", return_value=paths):
            with self.assertRaisesRegex(ValueError, "Peekaboo CLI not executable"):
                bootstrap_chrome.bootstrap_all(peek_cfg, chrome_dir=chrome_dir)

    # 8. wait_for_user.py when Peekaboo CLI is absent
    def test_wait_for_user_peekaboo_trusted_absent_cli_does_not_crash(self):
        absent_cli = self.home / "absent/peekaboo"
        with patch.object(wait_for_user, "_peekaboo_cli_path", return_value=absent_cli):
            self.assertFalse(wait_for_user.check_peekaboo_trusted())
            ok, msg = wait_for_user.check_condition("peekaboo_trusted")
            self.assertFalse(ok)
            self.assertIn("not installed", msg)
            self.assertIn("MacControlLanes.app", msg)


if __name__ == "__main__":
    unittest.main()
