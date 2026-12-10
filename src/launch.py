"""Resolve a launcher using only the owning Mac's configuration."""
import importlib
import json
import os
import stat
import subprocess
import sys
import time
from pathlib import Path

from settings import (CHROME, CONF, DATA, DEFAULT_REPO, DEPS, SRC, TAB_GROUP_EXT_ID, atomic_write,
                      chrome_transport, lanes, load, peekaboo_bridge_running, peekaboo_installed, resolved_paths,
                      worker_paths)


def current_extension_token(profile_dir):
    """The Playwright Extension's current pairing token from the profile's Local Storage, or None."""
    try:
        from chrome_leveldb import read_extension_auth_token

        return read_extension_auth_token(profile_dir)
    except Exception:
        return None


def python(script):
    return [sys.executable, "-E", "-s", "-B", str(SRC / script)]


def run_pruner(mode):
    """Start an hourly background sweep of this setup's old output; never delays the lane."""
    try:
        importlib.import_module("prune-agent-output").throttled_prune(mode, background=True)
    except Exception:
        pass


def ensure_short_sockets_dir(env):
    """Patchright's socket paths overflow macOS's 104-byte limit under a long TMPDIR; use a short private dir."""
    if "PWTEST_SOCKETS_DIR" in env or len(env.get("TMPDIR", "")) <= 60:
        return
    directory = Path(f"/tmp/mcl-pw-{os.getuid()}")
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError(f"Unsafe Playwright sockets directory: {directory}")
    env["PWTEST_SOCKETS_DIR"] = str(directory)


_ensure_short_pw_sockets_dir = ensure_short_sockets_dir


def native_desktop_ready(paths, *, start=True, wait=4.0, runner=subprocess.run, clock=time.monotonic, nap=time.sleep):
    """Return (lanesctl path, None) when the Mac Control Lanes app answers, else (None, reason).

    Starts the app in the background once if it is installed but not running, so the desktop lane
    can fall back to Peekaboo instead of failing when the app is missing, unpaired or unhealthy."""
    app = Path(paths["native_app"])
    ctl = app / "Contents/Helpers/lanesctl"
    if not os.access(ctl, os.X_OK):
        return None, f"{app} is not installed"
    status = {}

    def probe():
        nonlocal status
        try:
            res = runner([str(ctl), "status", "--json"], capture_output=True, text=True, timeout=5, check=False)
            status = json.loads(res.stdout or "{}")
        except (OSError, subprocess.SubprocessError, ValueError):
            status = {}
        if not isinstance(status, dict):
            status = {}
        return status.get("state") == "ready"

    if probe():
        return ctl, None
    if start and not status.get("broker_socket_present"):  # installed but not running: start it once
        runner(["/usr/bin/open", "-g", str(app)], capture_output=True, timeout=10, check=False)
        deadline = clock() + wait
        while clock() < deadline:
            nap(0.2)
            if probe():
                return ctl, None
    return None, f"app not ready ({status.get('state', 'unknown')})"


def run(kind, args):
    os.umask(0o077)
    cfg = load(strict=False)  # an invalid entry for another lane must not stop this one
    paths = resolved_paths(cfg)
    os.environ["MCL_REPO"] = cfg.get("repo", DEFAULT_REPO)
    os.environ["MCL_DATA_DIR"] = str(DATA)
    os.environ["MCL_CONFIG_DIR"] = str(CONF)
    os.environ["MCL_LOCK_DIR"] = str(paths["locks_dir"])
    os.environ["MCL_MCP_CACHE_DIR"] = str(paths["mcp_cache_dir"])
    os.environ["MCL_REMOTE_CACHE_DIR"] = str(paths["remote_cache_dir"])
    if kind in ("desktop", "desktop-backend") and not cfg.get("desktop", True):
        raise ValueError("Desktop lane disabled in browser-only mode")
    if kind == "remote":
        remote = cfg["remotes"][args[0]]
        if list(args) not in [s["args"] for s in lanes(cfg).values()]:
            raise ValueError("Unknown remote lane")
        os.environ.update(
            AGENT_REMOTE_LABEL=remote.get("label", args[0]),
            AGENT_REMOTE_TIMEOUT=str(remote.get("timeout", 10)),
        )
        remote_bin = ".local/share/mac-control-lanes/bin/agent-" + args[1] + "-mcp"
        command = python("ssh-mcp-client.py") + [remote["ssh_host"], remote_bin, *args[2:]]
    elif kind == "desktop" and not args:
        run_pruner("peekaboo")
        native = None
        if cfg.get("desktop_engine", "peekaboo") == "native":
            has_peekaboo = peekaboo_installed(paths)
            native, reason = native_desktop_ready(paths, wait=4.0 if has_peekaboo else 15.0)
            if not native:
                if has_peekaboo:
                    print(f"mac-control-lanes: native desktop app unavailable ({reason}); using Peekaboo", file=sys.stderr)
                else:
                    ctl = Path(paths["native_app"]) / "Contents/Helpers/lanesctl"
                    if os.access(ctl, os.X_OK):
                        print(
                            f"mac-control-lanes: native desktop app not ready ({reason}); launching native lane anyway",
                            file=sys.stderr,
                        )
                        native = ctl
                    else:
                        raise ValueError(f"MacControlLanes.app not installed ({reason}) and Peekaboo is not installed")
        if native:
            command = python("serialized-mcp.py") + [
                "desktop-native", "--native", "--",
                str(native), "mcp", "--lane", "desktop", "--surface", "compact", "--engine", "native",
            ]
            os.execv(command[0], command)
        mode_flag = "--peekaboo" if cfg.get("allow_foreground", True) else "--peekaboo-background"
        # The backend is started lazily (and again after each idle stop) through "desktop-backend",
        # so the bridge check below runs at every start, not once per client session.
        command = python("serialized-mcp.py") + [
            "peekaboo", mode_flag, "--", *python("launch.py"), "desktop-backend",
        ]
    elif kind == "desktop-backend" and not args:
        socket = Path.home() / "Library/Application Support/Peekaboo/bridge.sock"
        if not peekaboo_bridge_running(paths["peekaboo_app"], socket):
            # Missing or stale (the bridge app quit): start it in the background and give it a few
            # seconds. `peekaboo mcp` only uses the bridge (which holds Screen Recording) when pinned.
            subprocess.Popen(["/usr/bin/open", "-g", "-a", str(paths["peekaboo_app"])],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            deadline = time.monotonic() + 5
            while not peekaboo_bridge_running(paths["peekaboo_app"], socket) and time.monotonic() < deadline:
                time.sleep(0.2)
            if peekaboo_bridge_running(paths["peekaboo_app"], socket):
                time.sleep(1.5)  # the freshly started host accepts before it is ready to serve
        pin = ["--bridge-socket", str(socket)] if peekaboo_bridge_running(paths["peekaboo_app"], socket) else []
        command = [str(paths["peekaboo_cli"]), "mcp", *pin]
        if cfg.get("allow_foreground", True):
            command.extend(["--allow-foreground", "--allow-temporary-clipboard"])
    elif kind == "tab-group-host" and list(args) in ([], [f"chrome-extension://{TAB_GROUP_EXT_ID}/"]):
        modules = DEPS / "node_modules"
        core = modules / "patchright-core/lib"
        os.environ["AGENT_CHROME_CORE_LIB"] = str(core if core.is_dir() else modules / "playwright-core/lib")
        node = json.loads((DATA / "runtime.json").read_text())["node"]
        command = [node, str(SRC / "tab-group-host.cjs")]
    elif kind == "chrome" and len(args) == 2 and args[0] == "--worker":
        key = args[1]
        profile, output = worker_paths(cfg, key, create=True)
        node = json.loads((DATA / "runtime.json").read_text())["node"]
        command = [node, str(DEPS / "node_modules/patchright-core/lib/entry/mcp.js"),
                   "--browser", "chrome", "--headless", "--user-data-dir", str(profile),
                   "--viewport-size", cfg["workers"][key].get("viewport", "1440x900"),
                   "--output-dir", str(output), "--output-max-size", "209715200", "--sandbox"]
        env = {name: value for name, value in os.environ.items()
               if name in {"HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "TZ"} or name.startswith("LC_")}
        ensure_short_sockets_dir(env)
        run_pruner("chrome")
        return os.execve(node, command, env)
    elif kind == "chrome" and args == ["--headless"]:
        # Invisible Chrome with a fresh in-memory profile per session: no logins, nothing saved.
        env = os.environ
        ensure_short_sockets_dir(env)
        lock_name = "chrome-headless"
        output_root = DATA / "browser-output"
        output_root.mkdir(mode=0o700, parents=True, exist_ok=True)
        output = output_root / lock_name
        output.mkdir(mode=0o700, exist_ok=True)
        run_pruner("chrome")
        modules = DEPS / "node_modules"
        if cfg.get("engine", "patchright") == "patchright":
            entry, extra = modules / "patchright-core/lib/entry/mcp.js", ["--output-max-size", "209715200"]
        else:
            entry, extra = modules / "@playwright/mcp/cli.js", []
        node = json.loads((DATA / "runtime.json").read_text())["node"]
        command = python("serialized-mcp.py") + [
            lock_name, "--headless", "--",
            node, str(entry), "--browser", "chrome", "--headless", "--isolated",
            "--caps", "vision,pdf,devtools", "--output-dir", str(output), *extra,
        ]
    elif kind == "chrome" and len(args) == 1:
        profile = cfg["profiles"][args[0]]
        directory = profile["directory"]
        if not (CHROME / directory).is_dir():
            raise ValueError(f"Chrome profile directory does not exist: {directory}")
        env = os.environ
        engine = cfg.get("engine", "patchright")
        transport = chrome_transport(cfg)
        ensure_short_sockets_dir(env)
        env.update(
            AGENT_CHROME_TRANSPORT=transport,
            AGENT_CHROME_PROFILE_DIR=directory,
            AGENT_CHROME_PROFILE_LABEL=profile.get("label", args[0]),
            AGENT_CHROME_PROFILE_ACCOUNT=profile.get("account", ""),
            AGENT_CHROME_PROFILE_USE_HINT=profile.get("use", ""),
        )
        env.pop("PLAYWRIGHT_MCP_EXTENSION_TOKEN", None)
        token = paths["tokens_dir"] / directory
        saved = None
        if transport != "cdp" and token.exists():
            st = token.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or stat.S_IMODE(st.st_mode) != 0o600:
                raise ValueError("Pairing token must be an owned regular file with mode 0600")
            saved = token.read_text().strip()
        live = current_extension_token(CHROME / directory) if transport != "cdp" else None
        if live and live != saved:
            # Extension installed after setup, or its token was rotated: pair automatically.
            try:
                atomic_write(token, live.encode("ascii"), 0o600)
            except OSError:
                pass
            saved = live
        if saved:
            env["PLAYWRIGHT_MCP_EXTENSION_TOKEN"] = saved
        lock_name = "chrome-" + directory.replace(" ", "-")
        output_root = DATA / "browser-output"
        output_root.mkdir(mode=0o700, parents=True, exist_ok=True)
        output = output_root / lock_name
        output.mkdir(mode=0o700, exist_ok=True)
        run_pruner("chrome")
        modules = DEPS / "node_modules"
        if engine == "patchright":
            core = modules / "patchright-core/lib"
            entry = core / "entry/mcp.js"
            extra = ["--output-max-size", "209715200"]
            env["PWTEST_EXTENSION_BACKGROUND"] = "true"
        else:
            core = modules / "playwright-core/lib"
            entry = modules / "@playwright/mcp/cli.js"
            extra = ["--background", "--no-tab-group"]  # saved groups would pile up in the profile
        env["AGENT_CHROME_CORE_LIB"] = str(core)
        node = json.loads((DATA / "runtime.json").read_text())["node"]
        env["AGENT_CHROME_NODE"] = node
        command = python("serialized-mcp.py") + [
            lock_name, "--chrome", "--",
            node, "--require", str(SRC / "chrome-tab-janitor.cjs"), str(entry),
            "--extension", "--profile-dir-name", directory, "--caps", "vision,pdf,devtools",
            "--output-dir", str(output), *extra,
        ]
    else:
        raise ValueError("Unknown launcher or incorrect arguments")
    os.execv(command[0], command)


if __name__ == "__main__":
    try:
        run(sys.argv[1], sys.argv[2:])
    except (KeyError, OSError, IndexError, ValueError) as exc:
        raise SystemExit(str(exc))
