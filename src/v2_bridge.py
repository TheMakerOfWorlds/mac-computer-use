"""Read-only v1/v2 configuration, session admission and diagnostic planning."""

import json
import os
import stat
import sys
import unicodedata
from pathlib import Path

import doctor
import settings


REPO = settings.SRC.parent
SYSTEM_APP = Path("/Applications/MacControlLanes.app")
HELPER = Path("Contents/Helpers/lanesctl")
ROLLBACK_MARKER = "rollback-to-v1"
V2_DEFAULTS = {"engine": "compat", "surface": "compat", "rollback_to_v1": False}
VM_DEFAULTS = {
    "backend": "embedded", "cpu_count": 4, "memory_mib": 8192, "disk_gib": 64,
    "auto_start": False, "idle_suspend_minutes": 15,
}
SESSION_ENV = frozenset("""
    HOME USER LOGNAME PATH TMPDIR LANG TZ SSH_AUTH_SOCK
    AGENT_CDP_BROKER_STATE AGENT_CDP_FORCE_RETRY AGENT_CHALLENGE_NOTIFY_COOLDOWN
    AGENT_CHALLENGE_NO_NOTIFY AGENT_CHALLENGE_STUCK_SECONDS AGENT_CHROME_ALL_TOOLS AGENT_CHROME_CALL_TIMEOUT
    AGENT_CHROME_EXECUTABLE AGENT_CHROME_IDLE_DETACH_TIMEOUT
    AGENT_CHROME_LOCK_TIMEOUT AGENT_CHROME_SERIALIZE_ALL AGENT_CHROME_SERIALIZE_HANDSHAKE
    AGENT_CHROME_TRANSPORT AGENT_CHROME_USER_DATA_DIR AGENT_CHROME_VERBOSE_RESPONSE
    AGENT_HEADLESS_IDLE_TIMEOUT AGENT_LOCK_WAIT_TIMEOUT AGENT_MCP_LOCK_TIMEOUT
    AGENT_PEEKABOO_IDLE_TIMEOUT AGENT_PEEKABOO_LOCK_TIMEOUT AGENT_PEEKABOO_SERIALIZE_ALL
    MCL_HELPER_NO_PROMPT MCL_HELPER_SOCKET MCL_REMOTE_CACHE_REFRESH_AFTER
    PWTEST_EXTENSION_NEW_WINDOW PWTEST_SOCKETS_DIR
""".split())
NATIVE_ENV = frozenset({"MCL_CLIENT_ID", "MCL_STATE_DIR", "MCL_TOKEN_FILE"})
V1_KINDS = {"agent-desktop-mcp": "desktop", "agent-chrome-mcp": "chrome", "agent-remote-mcp": "remote"}


def _absolute_path(value, key, home):
    if isinstance(value, str) and value and "\0" not in value:
        path = home / value[2:] if value.startswith("~/") else Path(value)
        if path.is_absolute() and ".." not in path.parts:
            return path
    raise ValueError(f"{key} must be an absolute path or start with ~/, without '..'")


def _roots(env):
    home = _absolute_path(env.get("HOME") or str(settings.HOME), "HOME", settings.HOME)
    conf = _absolute_path(env.get("MCL_CONFIG_DIR") or str(home / ".config/mac-control-lanes"), "MCL_CONFIG_DIR", home)
    data = _absolute_path(env.get("MCL_DATA_DIR") or str(home / ".local/share/mac-control-lanes"), "MCL_DATA_DIR", home)
    return home, conf, data


def _path(config, key, default, home):
    raw = config.get("paths", {}).get(key)
    if raw is None:
        return default
    return home / raw[2:] if raw.startswith("~/") else Path(raw).expanduser()


def _table(value, name, allowed=None):
    if not isinstance(value, dict):
        raise ValueError(f"[{name}] must be a table")
    if allowed is not None and (unknown := value.keys() - allowed):
        raise ValueError(f"[{name}] unknown key: {', '.join(sorted(unknown))}")
    return value


def _v2(config, home):
    options = V2_DEFAULTS | _table(config.get("v2", {}), "v2", V2_DEFAULTS.keys() | {"app_path"})
    if options["engine"] not in ("compat", "native"):
        raise ValueError("v2.engine must be compat or native")
    if options["surface"] not in ("compact", "compat"):
        raise ValueError("v2.surface must be compact or compat")
    if type(options["rollback_to_v1"]) is not bool:
        raise ValueError("v2.rollback_to_v1 must be true or false")
    if "app_path" in options:
        _absolute_path(options["app_path"], "v2.app_path", home)
    return options


def _vms(config):
    result = {}
    for key, raw in _table(config.get("vms", {}), "vms").items():
        section = f"vms.{key}"
        if not isinstance(key, str) or not settings.ID.fullmatch(key):
            raise ValueError(f"[{section}] use a lowercase VM ID")
        vm = VM_DEFAULTS | {"label": key} | _table(raw, section, VM_DEFAULTS.keys() | {"label", "transport"})
        if not isinstance(vm["label"], str):
            raise ValueError(f"{section}.label must be a string")
        if vm["backend"] not in ("embedded", "tart", "lume"):
            raise ValueError(f"{section}.backend must be embedded, tart, or lume")
        vm.setdefault("transport", "vsock" if vm["backend"] == "embedded" else "ssh")
        if vm["transport"] not in ("vsock", "ssh") or (vm["backend"] != "embedded" and vm["transport"] != "ssh"):
            raise ValueError(f"{section}.transport must be vsock or ssh; Tart and Lume require ssh")
        for field, minimum in (("cpu_count", 1), ("memory_mib", 1), ("disk_gib", 1), ("idle_suspend_minutes", 0)):
            if type(vm[field]) is not int or vm[field] < minimum:
                raise ValueError(f"{section}.{field} must be an integer >= {minimum}")
        if type(vm["auto_start"]) is not bool:
            raise ValueError(f"{section}.auto_start must be true or false")
        result[key] = vm
    return result


def _registry(config, vms):
    lanes = settings.lanes(config)
    for key in vms:
        name = f"vm-{key}"
        if name in lanes:
            raise ValueError(f"Duplicate server name: {name}")
    return lanes


def _profile_isolation(config, vms, home, data):
    if not vms:
        return

    def folded(path):
        return Path(unicodedata.normalize("NFD", str(path)).casefold())

    vm_root = data / "vms"
    chrome = home / "Library/Application Support/Google/Chrome"
    workers = _path(config, "workers_dir", data / "workers", home)
    protected = (chrome, workers, data / "browser-output")
    for root in (vm_root, *(vm_root / key for key in vms)):
        for candidate in protected:
            for vm_path, profile_path in ((root, candidate), (root.resolve(), candidate.resolve())):
                left, right = folded(vm_path), folded(profile_path)
                if left.is_relative_to(right) or right.is_relative_to(left):
                    raise ValueError("VM storage overlaps a worker or Chrome profile/output path")
        if root.is_symlink():
            raise ValueError("VM storage paths must not be symlinks")
        if root.exists() and not root.is_dir():
            raise ValueError("VM storage paths must be directories")


def load_config(path=None, *, env=None, strict=True):
    """Load a single TOML snapshot, with v1 validation and additive v2 defaults."""
    home, conf, data = _roots(os.environ if env is None else env)
    path = conf / "config.toml" if path is None else Path(path)
    config = settings.load(path, strict=strict)
    try:
        options = _v2(config, home)
        vms = _vms(config)
        _registry(config, vms)
        _profile_isolation(config, vms, home, data)
    except (ValueError, OSError, RuntimeError) as error:
        raise ValueError(f"{path}: {error}") from None
    return config | {"v2": options, "vms": vms}


def _trusted_binary(path, root):
    try:
        real_root = root.resolve(strict=True)
        if real_root != root:
            for alias in (Path("/var"), Path("/tmp")):
                if root.is_relative_to(alias) and real_root == Path("/private") / root.relative_to("/"):
                    if alias.lstat().st_uid == 0:
                        break
            else:
                return None
        target = path.resolve(strict=True)
        if not target.is_relative_to(real_root) or target == real_root:
            return None
        for directory in target.parents:
            info = directory.stat()
            sticky_parent = directory in real_root.parents and info.st_uid == 0 and info.st_mode & stat.S_ISVTX
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.getuid())
                    or (info.st_mode & 0o022 and not sticky_parent)):
                return None
        info = target.stat()
        if (stat.S_ISREG(info.st_mode) and info.st_uid in (0, os.getuid()) and info.st_mode & 0o111
                and not info.st_mode & (0o022 | stat.S_ISUID | stat.S_ISGID) and os.access(target, os.X_OK)):
            return target
    except (OSError, RuntimeError, ValueError):
        pass
    return None


def resolve_lanesctl_binary(config, env):
    """Return a verified executable path or None; explicit pins never substitute another app."""
    home, _, _ = _roots(env)
    options = _v2(config, home)
    if override := env.get("MCL_LANESCTL_BIN"):
        try:
            path = _absolute_path(override, "MCL_LANESCTL_BIN", home)
        except ValueError:
            return None
        root = next((parent for parent in path.parents if parent.suffix == ".app"), path.parent)
        return _trusted_binary(path, root)
    if configured := options.get("app_path"):
        app = _absolute_path(configured, "v2.app_path", home)
        return _trusted_binary(app / HELPER, app)
    return _trusted_binary(SYSTEM_APP / HELPER, SYSTEM_APP) or _trusted_binary(REPO / "out/dev/bin/lanesctl", REPO)


def _rollback(options, conf):
    if options["rollback_to_v1"]:
        return "config"
    try:
        (conf / ROLLBACK_MARKER).lstat()
    except FileNotFoundError:
        return None
    except OSError:
        return "marker_unreadable"
    return "marker"


def _v1_source(data):
    current = data / "current"
    try:
        current.lstat()
    except FileNotFoundError:
        return settings.SRC
    return current.resolve(strict=True) / "src"


def _launch_env(config, env, home, conf, data):
    clean = {key: value for key, value in env.items()
             if (key in SESSION_ENV or (key.startswith("LC_") and key[3:].replace("_", "").isalnum()))
             and isinstance(value, str) and "\0" not in value}
    locks = _path(config, "locks_dir", conf / "locks", home)
    clean.update(HOME=str(home), MCL_DATA_DIR=str(data), MCL_CONFIG_DIR=str(conf), MCL_LOCK_DIR=str(locks))
    return clean, locks


def plan_lane_command(lane_id, config, env):
    """Select one engine before stdio handoff. Never executes or retries a command."""
    home, conf, data = _roots(env)
    options, vms = _v2(config, home), _vms(config)
    registry = _registry(config, vms)
    _profile_isolation(config, vms, home, data)
    row = registry.get(lane_id)
    vm_lane = lane_id in {f"vm-{key}" for key in vms}
    if row is None and not vm_lane:
        raise ValueError(f"Unknown lane: {lane_id}")

    clean, locks = _launch_env(config, env, home, conf, data)
    kind = V1_KINDS[Path(row["command"]).name] if row else None
    args = row["args"] if row else []
    lock_name = None
    if kind == "desktop":
        lock_name = "peekaboo.lock"
    elif kind == "chrome" and args == ["--headless"]:
        lock_name = "chrome-headless.lock"
    elif kind == "chrome" and len(args) == 1:
        folder = config["profiles"][args[0]]["directory"]
        lock_name = "chrome-" + folder.replace(" ", "-") + ".lock"
    lock_path = str(locks / lock_name) if lock_name else None

    rollback = _rollback(options, conf)
    if not rollback and options["engine"] == "native":
        binary = resolve_lanesctl_binary(config, env)
        if binary is not None:
            clean.update({key: value for key in NATIVE_ENV if isinstance(value := env.get(key), str)
                          and "\0" not in value})
            return {"argv": [str(binary), "mcp", "--lane", lane_id, "--surface", options["surface"], "--engine", "native"],
                    "env": clean, "engine": "native", "surface": options["surface"], "reason": "opt_in",
                    "lock_path": lock_path}
    reason = rollback or ("native_unavailable" if options["engine"] == "native" else "compat")
    if vm_lane:
        raise ValueError(f"{lane_id} has no v1 fallback (native admission unavailable: {reason})")
    try:
        source = _v1_source(data)
    except (OSError, RuntimeError):
        raise ValueError("v1 release is unavailable; no session was started") from None
    launcher = source / "launch.py"
    if not launcher.is_file():
        raise ValueError("v1 launcher is unavailable; no session was started")
    return {"argv": [sys.executable, "-E", "-s", "-B", str(launcher), kind, *args], "env": clean,
            "engine": "compat", "surface": "compat", "reason": reason, "lock_path": lock_path}


def _status(status, **details):
    return {"status": status, **details}


def _checked(check):
    try:
        check()
    except (ValueError, OSError, RuntimeError) as error:
        return _status("invalid", detail=str(error))
    return _status("ok")


def check_parity_invariants(config, env=None):
    """Report the parity invariants that can be assessed without starting a lane."""
    home, conf, data = _roots(os.environ if env is None else env)
    foreground = config.get("allow_foreground", True)

    try:
        reason = _rollback(_v2(config, home), conf)
        rollback = _status("ok", active=reason is not None, source=reason)
    except ValueError as error:
        rollback = _status("invalid", detail=str(error))
    return {
        "lane_names": _checked(lambda: _registry(config, _vms(config))),
        "allow_foreground": (_status("ok", policy="background_first" if foreground else "background_only",
                                      defaulted="allow_foreground" not in config)
                             if type(foreground) is bool else _status("invalid", detail="allow_foreground must be true or false")),
        "profile_isolation": _checked(lambda: _profile_isolation(config, _vms(config), home, data)),
        "rollback": rollback,
    }


def _tab_groups(config, home, data):
    chrome = home / "Library/Application Support/Google/Chrome"
    host = chrome / "NativeMessagingHosts" / f"{settings.TAB_GROUP_HOST_NAME}.json"
    launcher = data / "bin/agent-tab-group-host"
    try:
        with os.fdopen(os.open(host, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("Invalid native messaging manifest")
            manifest = json.loads(stream.read(65537))
        origin = f"chrome-extension://{settings.TAB_GROUP_EXT_ID}/"
        host_status = "present" if (manifest.get("allowed_origins") == [origin]
                                    and manifest.get("name") == settings.TAB_GROUP_HOST_NAME
                                    and manifest.get("type") == "stdio" and manifest.get("path") == str(launcher)
                                    and launcher.is_file() and os.access(launcher, os.X_OK)) else "mismatch"
    except FileNotFoundError:
        host_status = "absent"
    except (OSError, ValueError, AttributeError):
        host_status = "unchecked"

    def profile_status(profile):
        try:
            present = doctor._tab_group_extension_present(chrome / profile["directory"])
        except OSError:
            return "unchecked"
        return {True: "present", False: "absent", None: "unchecked"}[present]

    return _status("optional", extension_id=settings.TAB_GROUP_EXT_ID, native_host=host_status,
                   profiles={key: profile_status(row) for key, row in config.get("profiles", {}).items()})


def _rollback_readiness(config, home, conf, data):
    missing = []
    try:
        source = _v1_source(data)
    except (OSError, RuntimeError):
        return _status("not_ready", missing=["v1 release"])
    if not (source / "launch.py").is_file():
        missing.append("v1 launch.py")
    if not (conf / "config.toml").is_file():
        missing.append("config.toml")
    if config.get("desktop", True):
        peek = _path(config, "peekaboo_cli", data / f"peekaboo-{settings.PEEK_VERSION}/peekaboo", home)
        if not (source / "serialized-mcp.py").is_file() or not (peek.is_file() and os.access(peek, os.X_OK)):
            missing.append("desktop runtime")
    if config.get("remotes") and not (source / "ssh-mcp-client.py").is_file():
        missing.append("remote runtime")
    if config.get("profiles") or config.get("workers"):
        try:
            with os.fdopen(os.open(data / "runtime.json", os.O_RDONLY | os.O_NONBLOCK), "rb") as stream:
                if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                    raise ValueError("Invalid runtime manifest")
                node = Path(json.loads(stream.read(65537))["node"])
            if not node.is_absolute() or not node.is_file() or not os.access(node, os.X_OK):
                raise ValueError("Node executable unavailable")
        except (OSError, ValueError, KeyError, TypeError):
            missing.append("Node runtime")
        modules = data / "deps/node_modules"
        if config.get("workers") or config.get("engine", "patchright") == "patchright":
            if not (modules / "patchright-core/lib/entry/mcp.js").is_file():
                missing.append("Patchright runtime")
        if config.get("profiles") and config.get("engine") == "playwright":
            if not (modules / "@playwright/mcp/cli.js").is_file():
                missing.append("Playwright runtime")
    return _status("not_ready" if missing else "ready", missing=missing, scope="files only")


def doctor_v2_checks(config, env):
    """Inspect local files only. Do not run --self-test, open an app, or connect to a service."""
    home, conf, data = _roots(env)
    options = _v2(config, home)
    app = _absolute_path(options["app_path"], "v2.app_path", home) if options.get("app_path") else SYSTEM_APP
    binary = resolve_lanesctl_binary(config, env)
    return {
        "app": _status("present" if (app / "Contents/Info.plist").is_file() else "absent", path=str(app)),
        "binary_self_test": _status("ready" if binary else "unavailable", executed=False,
                                    argv=[str(binary), "--self-test"] if binary else None),
        "vms": _checked(lambda: _profile_isolation(config, _vms(config), home, data)),
        "tab_groups": _tab_groups(config, home, data),
        "rollback": _rollback_readiness(config, home, conf, data),
        "parity": check_parity_invariants(config, env),
    }
