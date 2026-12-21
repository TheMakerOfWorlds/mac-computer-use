import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import settings


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SRC / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


detect_profiles = _load("detect_profiles", "detect-profiles.py")
bootstrap_chrome = _load("bootstrap_chrome", "bootstrap-chrome.py")
save_chrome_token = _load("save_chrome_token", "save-chrome-token.py")
install_mod = _load("install_mod", "install.py")


class OnboardingTest(unittest.TestCase):
    def test_old_repo_name_maps_to_the_renamed_repo(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "config.toml"
            cfg.write_text('repo = "TheMakerOfWorlds/mac-control-lanes"\nnative_app_repo = "themakerofworlds/Mac-Control-Lanes"\n')
            loaded = settings.load(cfg)
            self.assertEqual(loaded["repo"], "TheMakerOfWorlds/mac-computer-use")
            self.assertEqual(loaded["native_app_repo"], "TheMakerOfWorlds/mac-computer-use")
            cfg.write_text('repo = "someone/fork"\n')
            self.assertEqual(settings.load(cfg)["repo"], "someone/fork")
            data = Path(tmp) / "data"
            data.mkdir()
            cfg.write_text('repo = "TheMakerOfWorlds/mac-control-lanes"\n')
            env = dict(os.environ, MCL_CONFIG_DIR=tmp, MCL_DATA_DIR=str(data), MCL_UPDATE_LOCKED="1")
            env.pop("MCL_REPO_URL", None)
            script = (ROOT / "update.sh").read_text()
            body = script[script.index("repo_url() {"):script.index("# Re-exec under")]
            out = subprocess.run(
                ["/bin/sh", "-c", f'PY="{sys.executable}"; CONFIG_DIR="{tmp}"; DATA_DIR="{data}"\n{body}\nrepo_url'],
                env=env, capture_output=True, text=True, check=True,
            ).stdout.strip()
            self.assertEqual(out, "https://github.com/TheMakerOfWorlds/mac-computer-use.git")

    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()

    def _write_fake_local_state(self):
        local_state = self.home / "Local State"
        fixture = {
            "profile": {
                "info_cache": {
                    "Profile 2": {
                        "name": "Acme Work",
                        "user_name": "alex@acme.example",
                    },
                    "Default": {
                        "name": "Person 1",
                        "user_name": "alex.home@example.org",
                    },
                    "Profile 10": {
                        "name": "Acme Work",
                        "user_name": "",
                    },
                    "Profile 3": {
                        "name": "Temp Guest",
                        "user_name": "",
                        "is_ephemeral": True,
                    },
                    "System Profile": {
                        "name": "System",
                        "user_name": "",
                    },
                }
            }
        }
        local_state.write_text(json.dumps(fixture), encoding="utf-8")
        return local_state

    def _sandbox_installer(self):
        self.config = self.home / "config.toml"
        self.json_client = self.home / "client.json"
        self.codex_client = self.home / "codex.toml"
        self.guidance = self.home / "GEMINI.md"
        sync = install_mod.client_sync
        targets = {self.json_client: "json", self.codex_client: "codex", self.guidance: "gemini_md"}
        for module, key, value in (
            (install_mod, "CONFIG", self.config), (install_mod, "DATA", self.home / "data"),
            (sync, "CONF", self.home), (detect_profiles, "CHROME", self.home),
            (sys, "stdin", io.StringIO()), (sys, "platform", "darwin"),
        ):
            self.enterContext(patch.object(module, key, value))
        self.enterContext(patch.object(sync, "targets", return_value=targets))
        self.enterContext(patch.object(install_mod.platform, "mac_ver", return_value=("15.0", (), "")))
        self.enterContext(patch.object(install_mod.shutil, "which", return_value="/fake/node"))
        self.enterContext(patch.object(subprocess, "check_output", return_value="20"))

        def detect_only(name, filename):
            self.assertEqual(filename, "detect-profiles.py", "foreground bootstrap must not be loaded")
            return detect_profiles

        self.enterContext(patch.object(install_mod, "_load_module", side_effect=detect_only))
        self.steps = {key: self.enterContext(patch.object(install_mod, key)) for key in (
            "install_peekaboo", "ensure_peekaboo_permissions", "install_helper", "ensure_helper_accessibility",
            "install_engines", "stage_release", "write_runtime", "install_tab_group_extension_and_host", "install_launchd_agent",
        )}
        self.steps["install_helper"].return_value = {"installed": True, "trusted": True}
        self.doctor = self.enterContext(patch.object(install_mod.doctor, "main", return_value=0))

    def _assert_no_desktop_setup(self):
        for key in ("install_peekaboo", "ensure_peekaboo_permissions", "install_helper", "ensure_helper_accessibility"):
            self.steps[key].assert_not_called()

    def test_dry_run_survives_unreadable_chrome_data(self):
        """The launchd updater may be denied Chrome's data; its staged dry run must still pass."""
        self._sandbox_installer()
        self.config.write_text('[profiles.work]\ndirectory = "Default"\n')
        denied = ValueError("Could not read Chrome Local State: [Errno 1] Operation not permitted")
        with patch.object(detect_profiles, "detect_profiles", side_effect=denied):
            with redirect_stdout(io.StringIO()):
                self.assertEqual(install_mod.main(["--dry-run", "--no-auto-update"]), 0)
            with redirect_stdout(io.StringIO()), self.assertRaises(ValueError):
                install_mod.main(["--no-auto-update", "--skip-chrome-bootstrap"])

    def test_browser_only_dry_run_and_install_preserve_existing_config(self):
        self._sandbox_installer()
        original = ('# desktop = true\n"desktop" = true # local only\nlocal_prefix = "lab"\n'
                    '[profiles.work]\ndirectory = "Default"\n[workers.ci]\nuse = "QA"\n'
                    '[remotes.office]\nssh_host = "office"\ndesktop = false\nprofiles = ["main"]\n')
        self.config.write_text(original)
        initial = install_mod.client_sync.render_json(b'{"mcpServers":{"mine":{"command":"mine"}}}',
                                                      settings.lanes(settings.load(self.config)))
        self.json_client.write_bytes(initial)
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(install_mod.main(["--browser-only", "--dry-run", "--no-auto-update"]), 0)
        self.assertEqual(self.config.read_text(), original)
        self.assertEqual(self.json_client.read_bytes(), initial)
        self.assertEqual(set(self.home.iterdir()), {self.config, self.json_client})
        for step in self.steps.values():
            step.assert_not_called()
        self.doctor.assert_not_called()
        planned = next(line.split(": ", 1)[1] for line in output.getvalue().splitlines() if "Servers:" in line)
        expected = {"chrome-lab-work", "lab-chrome-headless-ci", "chrome-lab-headless", "chrome-office-main"}
        self.assertEqual(set(planned.split(", ")), expected)

        with redirect_stdout(io.StringIO()):
            self.assertEqual(install_mod.main(["--browser-only", "--no-auto-update"]), 0)
        self._assert_no_desktop_setup()
        self.steps["install_launchd_agent"].assert_not_called()
        self.doctor.assert_called_once_with()
        self.assertEqual(self.config.read_text(), original.replace('"desktop" = true', '"desktop" = false'))
        servers = json.loads(self.json_client.read_bytes())["mcpServers"]
        self.assertEqual(servers.pop("mine"), {"command": "mine"})
        self.assertEqual(set(servers), expected)
        self.assertEqual(tomllib.loads(self.codex_client.read_text())["mcp_servers"], servers)
        worker = servers["lab-chrome-headless-ci"]
        self.assertEqual(set(worker), {"command", "args"})
        self.assertEqual(worker["args"], ["--worker", "ci"])
        instructions = self.guidance.read_text()
        self.assertIn("`lab-chrome-headless-ci`: Headless Chrome worker", instructions)
        self.assertIn("own background window behind the user's", instructions)
        self.assertIn("Chrome chooses tab placement", instructions)
        self.assertIn("browser_action_status", instructions)
        self.assertIn("rather than a client's built-in, in-app or preview browser", instructions)
        self.assertNotIn("`peekaboo-lab`", instructions)

    def test_new_browser_only_config_matches_detected_profile_plan_and_stays_quiet(self):
        self._sandbox_installer()
        self._write_fake_local_state()
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(install_mod.main(["--browser-only", "--dry-run"]), 0)
            self.assertFalse(self.config.exists())
            self.assertEqual(install_mod.main(["--browser-only", "--skip-chrome-bootstrap"]), 0)
            self.assertEqual(install_mod.main([]), 0)
        self.assertFalse(settings.load(self.config)["desktop"])
        expected = {"chrome-alex-home", "chrome-acme-work", "chrome-acme-work-2", "chrome-headless"}
        plans = [line.split(": ", 1)[1] for line in output.getvalue().splitlines() if "Servers:" in line]
        self.assertEqual([set(plan.split(", ")) for plan in plans], [expected] * 3)
        self.assertEqual(set(json.loads(self.json_client.read_bytes())["mcpServers"]), expected)
        self._assert_no_desktop_setup()

    def test_browser_only_excludes_peekaboo_only_before_writes(self):
        self._sandbox_installer()
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
            install_mod.main(["--browser-only", "--peekaboo-only"])
        self.assertEqual(error.exception.code, 2)
        self.assertEqual(list(self.home.iterdir()), [])

    def test_tab_groups_stable_install_and_native_host_launch(self):
        root = self.home / "checkout"
        source = root / "extension/tab-groups"
        source.mkdir(parents=True)
        (source / "manifest.json").write_text('{"version":"1"}')
        (source / "background.js").write_text("first")
        (source / "obsolete.js").write_text("old")
        data = self.home / "data"
        installed = data / "tab-groups-extension"
        hosts = self.home / "Chrome/NativeMessagingHosts"
        config = self.home / "config"
        config.mkdir()
        (config / "config.toml").write_text('desktop = false\nchrome_transport = "auto"\n')
        node = self.home / "node"
        node.write_text('#!/bin/sh\nprintf "%s\\n" "$1" "$AGENT_CHROME_CORE_LIB" "$MCL_CONFIG_DIR"\n')
        node.chmod(0o700)
        with patch.multiple(install_mod, ROOT=root, CURRENT=ROOT, BIN=data / "bin", DATA=data, CONFIG=config / "config.toml",
                            TAB_GROUP_EXT_DIR=installed, NATIVE_MESSAGING_DIR=hosts):
            install_mod.write_runtime(str(node), settings.DEFAULT_REPO)
            install_mod.install_tab_group_extension_and_host({"desktop": False})  # default transport: nothing written
            self.assertFalse(installed.exists())
            self.assertFalse(hosts.exists())
            install_mod.install_tab_group_extension_and_host()
            self.assertEqual((installed / "obsolete.js").read_text(), "old")
            (source / "obsolete.js").unlink()
            (source / "background.js").write_text("second")
            install_mod.install_tab_group_extension_and_host()
            self.assertFalse((installed / "obsolete.js").exists())
            self.assertEqual((installed / "background.js").read_text(), "second")
            host_name = settings.TAB_GROUP_HOST_NAME
            manifest = hosts / (host_name + ".json")
            origin = f"chrome-extension://{settings.TAB_GROUP_EXT_ID}/"
            launcher = data / "bin/agent-tab-group-host"
            self.assertEqual(manifest.stat().st_mode & 0o777, 0o644)
            self.assertEqual(json.loads(manifest.read_bytes()), {
                "name": host_name, "description": "Mac Control Lanes native CDP tab-group bridge",
                "path": str(launcher), "type": "stdio", "allowed_origins": [origin]})
            env = dict(HOME=str(self.home))
            for engine, args in (("playwright", []), ("patchright", [origin])):
                core = data / f"deps/node_modules/{engine}-core/lib"
                core.mkdir(parents=True)
                result = subprocess.run([launcher, *args], env=env, check=True, capture_output=True, text=True)
                self.assertEqual(result.stdout.splitlines(), [str(SRC / "tab-group-host.cjs"), str(core), str(config)])
            self.assertNotEqual(subprocess.run([launcher, "chrome-extension://other/"], env=env, capture_output=True).returncode, 0)

    def test_native_cdp_skips_bootstrap_without_disabling_desktop_and_propagates_doctor_failure(self):
        self._sandbox_installer()
        original = 'chrome_transport = "cdp"\n[profiles.work]\ndirectory = "Default"\n'
        self.config.write_text(original)
        self.doctor.return_value = 1
        output, errors = io.StringIO(), io.StringIO()
        with redirect_stdout(output), redirect_stderr(errors):
            self.assertEqual(install_mod.main(["--no-auto-update"]), 1)
        self.assertIn("skipped (native CDP)", output.getvalue())
        self.assertIn("Doctor checks failed", errors.getvalue())
        self.assertEqual(self.config.read_text(), original)
        self.assertIn("peekaboo", json.loads(self.json_client.read_bytes())["mcpServers"])
        self.steps["install_peekaboo"].assert_called_once()
        self.steps["ensure_peekaboo_permissions"].assert_called_once()
        self.steps["install_helper"].assert_called_once()

    def test_detect_profiles_parses_local_state_and_dry_run_is_read_only(self):
        local_state = self._write_fake_local_state()
        detected = detect_profiles.detect_profiles(local_state)
        self.assertEqual([p["directory"] for p in detected], ["Default", "Profile 2", "Profile 10"])
        self.assertEqual(detected[0]["id"], "alex-home")
        self.assertEqual(detected[0]["label"], "Person 1")
        self.assertEqual(detected[0]["account"], "alex.home@example.org")
        self.assertEqual(detected[1]["id"], "acme-work")
        self.assertEqual(detected[1]["account"], "alex@acme.example")
        self.assertEqual(detected[2]["id"], "acme-work-2")
        self.assertEqual(detected[2]["account"], "")
        for p in detected:
            self.assertTrue(p["use"])
            self.assertRegex(p["id"], r"^[a-z][a-z0-9-]{0,31}$")

        config_path = self.home / "config.toml"
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(["--dry-run", "--config", str(config_path), "--local-state", str(local_state)])
        self.assertEqual(rc, 0)
        self.assertFalse(config_path.exists())
        self.assertIn("[profiles.alex-home]", buf.getvalue())
        self.assertIn("[profiles.acme-work]", buf.getvalue())
        self.assertIn("dry run", buf.getvalue().lower())

        # Write with --yes and verify settings.load() validates the generated config.
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(["--yes", "--config", str(config_path), "--local-state", str(local_state)])
        self.assertEqual(rc, 0)
        self.assertTrue(config_path.is_file())
        self.assertEqual(stat.S_IMODE(config_path.stat().st_mode), 0o600)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"alex-home", "acme-work", "acme-work-2"})

        # Re-running against existing config preserves existing entries and adds nothing.
        before = config_path.read_bytes()
        added, wrote = detect_profiles.write_detected_profiles(config_path, local_state)
        self.assertEqual(added, [])
        self.assertFalse(wrote)
        self.assertEqual(config_path.read_bytes(), before)

    def test_detect_profiles_preserves_existing_custom_profile(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'repo = "TheMakerOfWorlds/mac-computer-use"\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n'
            'label = "My Custom Main"\n'
            'use = "Custom hint"\n',
            encoding="utf-8",
        )
        added, wrote = detect_profiles.write_detected_profiles(config_path, local_state)
        self.assertTrue(wrote)
        self.assertEqual([p["directory"] for p in added], ["Profile 2", "Profile 10"])
        cfg = settings.load(config_path)
        self.assertEqual(cfg["profiles"]["primary"]["label"], "My Custom Main")
        self.assertEqual(cfg["profiles"]["primary"]["use"], "Custom hint")
        self.assertIn("acme-work", cfg["profiles"])

    def test_extension_token_validation(self):
        valid_key = "A" * 20 + "b" * 10 + "0" * 10 + "_-z"
        self.assertEqual(len(valid_key), 43)
        self.assertEqual(bootstrap_chrome.parse_extension_token(valid_key), valid_key)
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}\n"),
            valid_key,
        )
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f'PLAYWRIGHT_MCP_EXTENSION_TOKEN="{valid_key}"'),
            valid_key,
        )
        self.assertEqual(
            bootstrap_chrome.parse_extension_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}".encode()),
            valid_key,
        )
        self.assertEqual(save_chrome_token.normalize_token(f"PLAYWRIGHT_MCP_EXTENSION_TOKEN={valid_key}"), valid_key)

        for bad in ("", "too-short", "A" * 42, "A" * 44, "A" * 42 + "!", "PLAYWRIGHT_MCP_EXTENSION_TOKEN=short", None):
            self.assertIsNone(bootstrap_chrome.parse_extension_token(bad))

    def test_clipboard_guard_backs_up_clears_and_restores_on_error(self):
        state = {"clip": b"original user clipboard"}

        def read_fn():
            return state["clip"]

        def write_fn(data):
            state["clip"] = data

        with bootstrap_chrome.ClipboardGuard(read_fn=read_fn, write_fn=write_fn) as guard:
            self.assertEqual(guard.read(), b"")
            write_fn(b"temporary token")
            self.assertEqual(guard.read(), b"temporary token")
        self.assertEqual(state["clip"], b"original user clipboard")

        with self.assertRaises(RuntimeError):
            with bootstrap_chrome.ClipboardGuard(read_fn=read_fn, write_fn=write_fn):
                write_fn(b"other secret")
                raise RuntimeError("boom")
        self.assertEqual(state["clip"], b"original user clipboard")

    def test_bootstrap_profile_mocked_success_skip_and_fallback(self):
        chrome_dir = self.home / "Chrome"
        tokens_dir = self.home / "tokens"
        tokens_dir.mkdir(mode=0o700)
        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "tokens_dir": tokens_dir}
        fake_key = "Z" * 43
        commands = []
        state = {"stage": "store", "token_ready": False}

        def fake_runner(cmd, **kwargs):
            commands.append(cmd)
            if "click" in cmd:
                if state["stage"] == "store":
                    state["stage"] = "confirm"
                else:
                    manifest = (
                        chrome_dir / "Profile 1" / "Extensions" / bootstrap_chrome.EXT_ID / "0.6.0_0" / "manifest.json"
                    )
                    manifest.parent.mkdir(parents=True, exist_ok=True)
                    manifest.write_text("{}", encoding="utf-8")
            if bootstrap_chrome.MANAGE_URL in cmd:
                state["token_ready"] = True
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        def fake_read_token(_profile_dir):
            return fake_key if state["token_ready"] else None

        profile = {"directory": "Profile 1", "label": "Work"}
        buf = io.StringIO()
        with redirect_stdout(buf):
            status = bootstrap_chrome.bootstrap_profile(
                "work",
                profile,
                paths,
                chrome_dir=chrome_dir,
                runner=fake_runner,
                sleep_fn=lambda _: None,
                read_token_fn=fake_read_token,
            )
        self.assertEqual(status, "ok")
        # Key is saved mode 0600 and never printed.
        token_file = tokens_dir / "Profile 1"
        self.assertTrue(token_file.is_file())
        self.assertEqual(stat.S_IMODE(token_file.stat().st_mode), 0o600)
        self.assertEqual(token_file.read_text(), fake_key)
        self.assertNotIn(fake_key, buf.getvalue())
        # Opened 2 tabs (Web Store + manage.html); never sends a blind cmd+w, reports them instead.
        self.assertFalse(any("cmd+w" in c for c in commands))
        self.assertIn("Left open", buf.getvalue())

        # Second run skips because extension and token already exist.
        commands.clear()
        buf = io.StringIO()
        with redirect_stdout(buf):
            status2 = bootstrap_chrome.bootstrap_profile(
                "work",
                profile,
                paths,
                chrome_dir=chrome_dir,
                runner=fake_runner,
                sleep_fn=lambda _: None,
                read_token_fn=fake_read_token,
            )
        self.assertEqual(status2, "skipped")
        self.assertEqual(commands, [])

        # Failure on the Add to Chrome click triggers fallback naming the failed step and still closes tabs.
        fallback_calls = []

        def failing_runner(cmd, **kwargs):
            commands.append(cmd)
            if "click" in cmd:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="click failed")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        status3 = bootstrap_chrome.bootstrap_profile(
            "other",
            {"directory": "Profile 2", "label": "Other"},
            paths,
            chrome_dir=chrome_dir,
            runner=failing_runner,
            sleep_fn=lambda _: None,
            fallback_fn=lambda k, p, step, detail: fallback_calls.append((k, step, detail)),
            read_token_fn=lambda _: None,
        )
        self.assertEqual(status3, "fallback")
        self.assertEqual(fallback_calls, [("other", "click-add-to-chrome", "click failed")])
        self.assertFalse(any("cmd+w" in c for c in commands))

    def test_ensure_peekaboo_permissions_deeplinks_and_polls(self):
        calls = []
        responses = iter(
            [
                json.dumps(
                    {
                        "success": True,
                        "data": {
                            "permissions": [
                                {"name": "Accessibility", "isGranted": False},
                                {"name": "Screen Recording", "isGranted": False},
                            ]
                        },
                    }
                ),
                json.dumps(
                    {
                        "success": True,
                        "data": {
                            "permissions": [
                                {"name": "Accessibility", "isGranted": True},
                                {"name": "Screen Recording", "isGranted": True},
                            ]
                        },
                    }
                ),
            ]
        )

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if "permissions" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout=next(responses), stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "peekaboo_app": Path("/fake/Peekaboo.app")}
        with patch.object(install_mod, "HOME", self.home):
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod.ensure_peekaboo_permissions(paths, runner=fake_runner, sleep_fn=lambda _: None)

        self.assertTrue(any(install_mod.ACCESSIBILITY_PANE in c for c in calls))
        self.assertTrue(any(install_mod.SCREEN_RECORDING_PANE in c for c in calls))
        self.assertTrue(any(c[:3] == ["/usr/bin/open", "-g", "-a"] for c in calls))
        self.assertIn("Grant Peekaboo Accessibility and Screen Recording", buf.getvalue())

    def test_ensure_peekaboo_permissions_no_wait_returns_false_without_polling(self):
        calls = []

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            if "permissions" in cmd:
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps(
                        {
                            "success": True,
                            "data": {
                                "permissions": [
                                    {"name": "Accessibility", "isGranted": True},
                                    {"name": "Screen Recording", "isGranted": False},
                                ]
                            },
                        }
                    ),
                    stderr="",
                )
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        paths = {"peekaboo_cli": Path("/fake/peekaboo"), "peekaboo_app": Path("/fake/Peekaboo.app")}
        with patch.object(install_mod, "HOME", self.home):
            buf = io.StringIO()
            with redirect_stdout(buf):
                ok = install_mod.ensure_peekaboo_permissions(paths, runner=fake_runner, sleep_fn=lambda _: None, wait=False)

        self.assertFalse(ok)
        self.assertFalse(any(install_mod.ACCESSIBILITY_PANE in c for c in calls))
        self.assertTrue(any(install_mod.SCREEN_RECORDING_PANE in c for c in calls))
        self.assertIn("WAIT", buf.getvalue())
        self.assertIn("Screen Recording", buf.getvalue())

    def test_detect_profiles_noninteractive_use_id_and_skip_flags(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = detect_profiles.main(
                [
                    "--yes",
                    "--config",
                    str(config_path),
                    "--local-state",
                    str(local_state),
                    "--id",
                    "Default=personal",
                    "--use",
                    "Default=Personal shopping, email",
                    "--id",
                    "Profile 2=work",
                    "--use",
                    "work=Acme work email and docs",
                    "--skip",
                    "Profile 10",
                ]
            )
        self.assertEqual(rc, 0)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"personal", "work"})
        self.assertEqual(cfg["profiles"]["personal"]["directory"], "Default")
        self.assertEqual(cfg["profiles"]["personal"]["use"], "Personal shopping, email")
        self.assertEqual(cfg["profiles"]["work"]["directory"], "Profile 2")
        self.assertEqual(cfg["profiles"]["work"]["use"], "Acme work email and docs")

        # Invalid format, unknown profile, invalid ID, and duplicate ID all raise ValueError.
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--use", "missing-equals"])
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--use", "Profile 99=Nope"])
        with self.assertRaises(ValueError):
            detect_profiles.main(["--dry-run", "--local-state", str(local_state), "--id", "Default=Bad_ID"])
        with self.assertRaises(ValueError):
            detect_profiles.main(
                ["--dry-run", "--local-state", str(local_state), "--id", "Default=same", "--id", "Profile 2=same"]
            )
        # Explicit ID colliding with an existing profile in config.toml raises ValueError.
        with self.assertRaises(ValueError):
            detect_profiles.main(
                [
                    "--dry-run",
                    "--config",
                    str(config_path),
                    "--local-state",
                    str(local_state),
                    "--id",
                    "Profile 10=personal",
                ]
            )

    def test_bootstrap_peekaboo_cmd_places_bridge_socket_after_leaf_command(self):
        sock = self.home / "Library/Application Support/Peekaboo/bridge.sock"
        sock.parent.mkdir(parents=True, exist_ok=True)
        paths = {"peekaboo_cli": Path("/fake/peekaboo")}
        with patch.object(bootstrap_chrome, "HOME", self.home), patch.object(bootstrap_chrome, "peekaboo_bridge_running", return_value=True):
            click_cmd = bootstrap_chrome._peekaboo_cmd(
                paths, "click", "Add to Chrome", "--app", "Google Chrome", "--foreground", "--wait-for", "10s"
            )
            press_cmd = bootstrap_chrome._peekaboo_cmd(
                paths, "press", "cmd+w", "--app", "Google Chrome", "--foreground"
            )
        self.assertEqual(click_cmd[:2], ["/fake/peekaboo", "click"])
        self.assertEqual(click_cmd[-2:], ["--bridge-socket", str(sock)])
        self.assertEqual(press_cmd[:2], ["/fake/peekaboo", "press"])
        self.assertEqual(press_cmd[-2:], ["--bridge-socket", str(sock)])

    def test_prompt_detect_profiles_noninteractive_auto_merges_and_respects_opt_out(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'repo = "TheMakerOfWorlds/mac-computer-use"\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n'
            'label = "My Custom Main"\n'
            'use = "Custom hint"\n',
            encoding="utf-8",
        )
        fake_stdin = io.StringIO("")
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", fake_stdin),
        ):
            # Opt-out leaves config untouched.
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=False)
            cfg_before = settings.load(config_path)
            self.assertEqual(set(cfg_before["profiles"].keys()), {"primary"})

            # Default non-interactive path additively merges new profiles without overwriting existing ones.
            buf = io.StringIO()
            with redirect_stdout(buf):
                install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
            cfg_after = settings.load(config_path)
            self.assertEqual(set(cfg_after["profiles"].keys()), {"primary", "acme-work", "acme-work-2"})
            self.assertEqual(cfg_after["profiles"]["primary"]["label"], "My Custom Main")
            self.assertEqual(cfg_after["profiles"]["primary"]["use"], "Custom hint")
            self.assertEqual(stat.S_IMODE(config_path.stat().st_mode), 0o600)

    def test_prompt_detect_profiles_honors_skip_profiles(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        config_path.write_text(
            'engine = "patchright"\n'
            'skip_profiles = ["acme-work-2"]\n\n'
            '[profiles.primary]\n'
            'directory = "Default"\n',
            encoding="utf-8",
        )
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", io.StringIO("")),
            redirect_stdout(io.StringIO()),
        ):
            install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
        cfg = settings.load(config_path)
        self.assertEqual(set(cfg["profiles"].keys()), {"primary", "acme-work"})
        self.assertEqual(cfg["skip_profiles"], ["acme-work-2"])

    def test_ensure_helper_accessibility_opens_pane_polls_and_times_out_nonfatally(self):
        calls = []
        statuses = iter([{"ok": True, "trusted": False}, {"ok": True, "trusted": True}])

        def fake_runner(cmd, **kwargs):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        buf = io.StringIO()
        with redirect_stdout(buf):
            ok = install_mod.ensure_helper_accessibility(
                Path("/fake/Lanes Helper.app"),
                runner=fake_runner,
                status_fn=lambda: next(statuses),
                sleep_fn=lambda _: None,
                poll_interval=0.01,
                timeout=5.0,
            )
        self.assertTrue(ok)
        self.assertIn(["/usr/bin/open", install_mod.ACCESSIBILITY_PANE], calls)
        self.assertIn("Accessibility granted", buf.getvalue())

        # Timeout continues non-fatally and returns False.
        calls.clear()
        buf = io.StringIO()
        with redirect_stdout(buf):
            ok2 = install_mod.ensure_helper_accessibility(
                Path("/fake/Lanes Helper.app"),
                runner=fake_runner,
                status_fn=lambda: {"ok": True, "trusted": False},
                sleep_fn=lambda _: None,
                poll_interval=0.01,
                timeout=0.0,
            )
        self.assertFalse(ok2)
        self.assertIn(["/usr/bin/open", install_mod.ACCESSIBILITY_PANE], calls)
        self.assertIn("WARN", buf.getvalue())

    def test_detect_profiles_skip_is_persisted_and_ids_resolve_against_originals(self):
        local_state = self._write_fake_local_state()
        config_path = self.home / "config.toml"
        with redirect_stdout(io.StringIO()):
            rc = detect_profiles.main(
                ["--yes", "--config", str(config_path), "--local-state", str(local_state),
                 "--skip", "Profile 10"]
            )
        self.assertEqual(rc, 0)
        cfg = settings.load(config_path)
        self.assertEqual(cfg["skip_profiles"], ["Profile 10"])
        dirs = {row["directory"] for row in cfg["profiles"].values()}
        self.assertNotIn("Profile 10", dirs)
        # The installer's non-interactive merge honours the saved exclusions.
        with (
            patch.object(install_mod, "CONFIG", config_path),
            patch.object(detect_profiles, "CHROME", local_state.parent),
            patch.object(sys, "stdin", io.StringIO("")),
            redirect_stdout(io.StringIO()),
        ):
            install_mod._prompt_detect_profiles(detect_profiles, auto_profiles=True)
        dirs = {row["directory"] for row in settings.load(config_path)["profiles"].values()}
        self.assertNotIn("Profile 10", dirs)

        detected = [
            {"id": "alpha", "directory": "Default", "label": "A"},
            {"id": "beta", "directory": "Profile 1", "label": "B"},
        ]
        out = detect_profiles.apply_overrides(detected, id_map={"alpha": "beta", "beta": "gamma"})
        self.assertEqual({p["directory"]: p["id"] for p in out}, {"Default": "beta", "Profile 1": "gamma"})

    def test_bootstrap_skips_skip_profiles_and_refreshes_rotated_token(self):
        chrome_dir = self.home / "Chrome"
        manifest = chrome_dir / "Profile 1" / "Extensions" / bootstrap_chrome.EXT_ID / "0.6.0_0" / "manifest.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text("{}", encoding="utf-8")
        tokens_dir = self.home / "tokens"
        tokens_dir.mkdir(mode=0o700)
        token_path = tokens_dir / "Profile 1"
        token_path.write_text("A" * 43)
        token_path.chmod(0o600)
        self.assertTrue(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: "A" * 43))
        self.assertFalse(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: "B" * 43))
        self.assertTrue(bootstrap_chrome.saved_token_current(token_path, chrome_dir / "Profile 1", lambda _: None))
        # Rotated token: bootstrap rewrites the saved file without clicks.
        with redirect_stdout(io.StringIO()):
            status = bootstrap_chrome.bootstrap_profile(
                "work", {"directory": "Profile 1"}, {"peekaboo_cli": Path("/fake"), "tokens_dir": tokens_dir},
                chrome_dir=chrome_dir, runner=lambda *a, **k: self.fail("no commands expected"),
                sleep_fn=lambda _: None, read_token_fn=lambda _: "B" * 43,
            )
        self.assertEqual(status, "ok")
        self.assertEqual(token_path.read_text(), "B" * 43)
        cfg = {"profiles": {"work": {"directory": "Profile 1"}}, "skip_profiles": ["Profile 1"]}
        with patch.object(bootstrap_chrome, "resolved_paths", return_value={"tokens_dir": tokens_dir}), redirect_stdout(io.StringIO()) as out:
            self.assertEqual(bootstrap_chrome.bootstrap_all(cfg, chrome_dir=chrome_dir), 0)
        self.assertIn("All configured", out.getvalue())

    def test_chrome_app_target_prefers_default_user_data_dir(self):
        chrome_dir = Path("/Users/x/Library/Application Support/Google/Chrome")
        ps_out = (
            "  11 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome --user-data-dir=/tmp/other --profile-directory=Profile 1\n"
            "  12 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper --type=renderer\n"
            "  13 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome\n"
        )
        runner = lambda *a, **k: subprocess.CompletedProcess(a[0], 0, stdout=ps_out, stderr="")
        self.assertEqual(bootstrap_chrome._chrome_app_target(chrome_dir, runner=runner), "PID:13")


if __name__ == "__main__":
    unittest.main()
