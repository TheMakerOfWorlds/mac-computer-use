"""Paths and the per-Mac lane registry. No browser discovery or GUI access."""
import os
import re
import stat
import sys
import tempfile
import tomllib
import unicodedata
from pathlib import Path

HOME = Path.home()
DATA = Path(os.environ.get("MCL_DATA_DIR") or (HOME / ".local/share/mac-control-lanes"))
CONF = Path(os.environ.get("MCL_CONFIG_DIR") or (HOME / ".config/mac-control-lanes"))
CONFIG = CONF / "config.toml"
RELEASES = DATA / "releases"
CURRENT = DATA / "current"
SRC = Path(__file__).resolve().parent
BIN = DATA / "bin"
TOKENS = CONF / "chrome-tokens"
CHROME = HOME / "Library/Application Support/Google/Chrome"
TAB_GROUP_EXT_ID = "pgphdhhfjbhnejoolakoajndccakmdbe"
TAB_GROUP_EXT_DIR = DATA / "tab-groups-extension"
TAB_GROUP_HOST_NAME = "com.mac_control_lanes.tab_groups"
NATIVE_MESSAGING_DIR = CHROME / "NativeMessagingHosts"
PEEK_VERSION = "4.9.10"
PEEK = DATA / f"peekaboo-{PEEK_VERSION}"
APP = PEEK / "Peekaboo.app"
NATIVE_APP = HOME / "Applications/MacControlLanes.app"
DESKTOP_ENGINES = ("peekaboo", "native")
NATIVE_APP_SOURCES = ("auto", "release", "local")
DEPS = DATA / "deps"
DEFAULT_REPO = "TheMakerOfWorlds/mac-computer-use"
RENAMED_REPOS = {"themakerofworlds/mac-control-lanes": DEFAULT_REPO}  # old name -> new; GitHub also redirects


def current_repo(value):
    """The repo's current name, for a config that still names it by an old one."""
    return RENAMED_REPOS.get(value.lower(), value) if isinstance(value, str) else value
LAUNCHD_LABEL = "com.mac-control-lanes.autoupdate"
LAUNCHD_PLIST = HOME / "Library/LaunchAgents" / f"{LAUNCHD_LABEL}.plist"
HELPER_APP = DATA / "Lanes Helper.app"
HELPER_LAUNCHD_LABEL = "com.mac-control-lanes.helper"
HELPER_LAUNCHD_PLIST = HOME / "Library/LaunchAgents" / f"{HELPER_LAUNCHD_LABEL}.plist"
HELPER_SOCKET = CONF / "helper.sock"
ID = re.compile(r"[a-z][a-z0-9-]{0,31}")
HOST = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")
REPO = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
TEAM_ID = re.compile(r"[A-Z0-9]{10}")


PATH_KEYS = {
    "peekaboo_cli",
    "peekaboo_app",
    "native_app",
    "tokens_dir",
    "workers_dir",
    "locks_dir",
    "mcp_cache_dir",
    "remote_cache_dir",
}


def _check_abs_path(value, key):
    if not isinstance(value, str) or not value or not Path(value).expanduser().is_absolute():
        raise ValueError(f"paths.{key} must be an absolute path or start with ~/")


def resolved_paths(cfg=None):
    overrides = (cfg or {}).get("paths", {})
    defaults = {
        "peekaboo_cli": PEEK / "peekaboo",
        "peekaboo_app": APP,
        "native_app": NATIVE_APP,
        "tokens_dir": TOKENS,
        "workers_dir": DATA / "workers",
        "locks_dir": CONF / "locks",
        "mcp_cache_dir": CONF / "mcp-cache",
        "remote_cache_dir": HOME / ".cache/mac-control-lanes/remote-mcp",
    }
    out = {}
    for key, default in defaults.items():
        raw = overrides.get(key)
        out[key] = Path(raw).expanduser() if raw else default
    return out


def desktop_lane(cfg):
    prefix = cfg.get("local_prefix", "")
    return f"peekaboo-{prefix}" if prefix else "peekaboo"


def chrome_lane(cfg, key, profile):
    custom = profile.get("lane", "")
    if custom:
        return custom
    prefix = cfg.get("local_prefix", "")
    return f"chrome-{prefix}-{key}" if prefix else f"chrome-{key}"


def chrome_transport(cfg):
    """Playwright Extension unless the config opts into Chrome's consent-based CDP ("auto" or "cdp")."""
    if cfg.get("engine", "patchright") != "patchright":
        return "extension"
    return cfg.get("chrome_transport", "extension")


def worker_lane(cfg, key):
    prefix = cfg.get("local_prefix", "")
    return (prefix + "-" if prefix else "") + f"chrome-headless-{key}"


def worker_paths(cfg, key, *, create=False):
    if not ID.fullmatch(key) or key not in cfg.get("workers", {}):
        raise ValueError("Unknown headless worker")
    if not DATA.is_absolute() or DATA.is_symlink():
        raise ValueError(f"Unsafe data root: {DATA}")
    root = DATA.resolve()
    workers = resolved_paths(cfg)["workers_dir"]
    if not workers.is_relative_to(DATA) or workers == DATA or ".." in workers.parts:
        raise ValueError(f"Workers directory must be beneath {DATA}")
    workers = root / workers.relative_to(DATA)
    profile = workers / key / "profile"
    output_root = root / "browser-output"
    output = output_root / f"chrome-headless-{key}"

    def folded(path):
        return Path(unicodedata.normalize("NFD", str(path)).casefold())

    chrome = folded(CHROME.resolve())
    if folded(root).is_relative_to(chrome) or any(
        chrome.is_relative_to(folded(path)) or folded(path).is_relative_to(chrome)
        for path in (workers, output_root)
    ):
        raise ValueError("Worker path overlaps Chrome")
    if folded(workers).is_relative_to(folded(output_root)):
        raise ValueError("Worker profiles must not overlap pruned output")
    dirs = [path for path in reversed(profile.parents) if path != root and path.is_relative_to(root)]
    dirs.extend((profile, output_root, output))

    def validate(path):
        try:
            info = path.lstat()
        except FileNotFoundError:
            return
        mode = stat.S_IMODE(info.st_mode)
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                or (mode & 0o022 if path == root else mode != 0o700)):
            raise ValueError(f"Unsafe worker directory (ownership, mode or symlink): {path}")

    for path in (root, *dirs):
        validate(path)
    if create:
        for path in (root, *dirs):
            path.mkdir(mode=0o700, exist_ok=True, parents=path == root)
            validate(path)
    return profile, output


def load(path=CONFIG, strict=True):
    """Load and validate config.toml.

    strict=False (lane launchers) drops invalid [profiles.*] / [remotes.*] entries with a warning
    instead of failing, so one bad entry can't stop every other lane from starting.
    """
    try:
        with path.open("rb") as stream:
            cfg = tomllib.load(stream)
    except tomllib.TOMLDecodeError as error:
        raise ValueError(f"{path}: {error}") from None
    for key in ("repo", "native_app_repo"):
        if key in cfg:
            cfg[key] = current_repo(cfg[key])
    try:
        return _validate(cfg, strict)
    except ValueError as error:
        raise ValueError(f"{path}: {error}") from None


def _drop_invalid(cfg, table, check, strict):
    for key in list(cfg.get(table, {})):
        try:
            check(key, cfg[table][key])
        except (ValueError, KeyError, TypeError) as error:
            if strict:
                raise ValueError(f"[{table}.{key}] {error}") from None
            print(f"mac-control-lanes: ignoring invalid [{table}.{key}]: {error}", file=sys.stderr)
            del cfg[table][key]


def _validate(cfg, strict):
    engine = cfg.get("engine", "patchright")
    if engine not in ("patchright", "playwright"):
        raise ValueError("engine must be patchright or playwright")
    transport = cfg.get("chrome_transport", "extension")
    if transport not in ("auto", "cdp", "extension"):
        raise ValueError("chrome_transport must be auto, cdp, or extension")
    if transport == "cdp" and engine == "playwright":
        raise ValueError("chrome_transport = 'cdp' requires engine = 'patchright'")
    if cfg.get("desktop_engine", "peekaboo") not in DESKTOP_ENGINES:
        raise ValueError("desktop_engine must be peekaboo or native")
    native_source = cfg.get("native_app_source", "auto")
    if native_source not in NATIVE_APP_SOURCES:
        raise ValueError("native_app_source must be auto, release, or local")
    native_repo = cfg.get("native_app_repo", DEFAULT_REPO)
    if not isinstance(native_repo, str) or not REPO.fullmatch(native_repo):
        raise ValueError("native_app_repo must be in owner/name format")
    native_team = cfg.get("native_app_team", "")
    if not isinstance(native_team, str) or (native_team and not TEAM_ID.fullmatch(native_team)):
        raise ValueError("native_app_team must be a 10-character uppercase alphanumeric Apple Team ID")
    for key, default in (("desktop", True), ("allow_foreground", True)):
        if not isinstance(cfg.get(key, default), bool):
            raise ValueError(f"{key} must be true or false")
    repo = cfg.get("repo", DEFAULT_REPO)
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        raise ValueError("repo must be in owner/name format")
    if not isinstance(cfg.get("headless", True), bool):
        raise ValueError("headless must be true or false")
    local_prefix = cfg.get("local_prefix", "")
    if not isinstance(local_prefix, str) or (local_prefix and not ID.fullmatch(local_prefix)):
        raise ValueError("local_prefix must be a lowercase identifier")
    paths_cfg = cfg.get("paths", {})
    if not isinstance(paths_cfg, dict):
        raise ValueError("paths must be a table")
    for pkey, pval in paths_cfg.items():
        if pkey not in PATH_KEYS:
            raise ValueError(f"Unknown paths key: {pkey}")
        _check_abs_path(pval, pkey)
    skip = cfg.get("skip_profiles", [])
    if not isinstance(skip, list) or not all(isinstance(s, str) for s in skip):
        raise ValueError("skip_profiles must be a list of lane IDs or Chrome directories")
    seen = set()

    def check_profile(key, profile):
        folder = profile["directory"]
        if not ID.fullmatch(key) or not isinstance(folder, str) or not re.fullmatch(r"Default|Profile [0-9]+", folder):
            raise ValueError("Use a lowercase lane ID and a Chrome Default or Profile N directory")
        if folder in seen:
            raise ValueError(f"Duplicate Chrome directory: {folder}")
        seen.add(folder)
        for field in ("label", "account", "use", "summary"):
            if not isinstance(profile.get(field, ""), str):
                raise ValueError(f"{key}.{field} must be a string")
        lane = profile.get("lane", "")
        if not isinstance(lane, str) or (lane and not ID.fullmatch(lane)):
            raise ValueError(f"{key}.lane must be a lowercase identifier")

    _drop_invalid(cfg, "profiles", check_profile, strict)

    def check_worker(key, worker):
        if not ID.fullmatch(key) or not isinstance(worker, dict):
            raise ValueError("Use a lowercase worker ID and a [workers.<id>] table")
        if worker.keys() - {"label", "use", "viewport"}:
            raise ValueError("Only label, use and viewport can be set for a worker")
        for field in ("label", "use"):
            if not isinstance(worker.get(field, ""), str):
                raise ValueError(f"{field} must be a string")
        viewport = worker.get("viewport", "1440x900")
        if not isinstance(viewport, str) or not re.fullmatch(r"[1-9][0-9]*x[1-9][0-9]*", viewport):
            raise ValueError("viewport must be a positive WIDTHxHEIGHT")

    if not isinstance(cfg.get("workers", {}), dict):
        raise ValueError("workers must be a table")
    _drop_invalid(cfg, "workers", check_worker, strict)

    def check_remote(key, remote):
        if not ID.fullmatch(key) or not HOST.fullmatch(remote["ssh_host"]):
            raise ValueError("Remote host must be a valid SSH config alias")
        if not isinstance(remote.get("desktop", True), bool):
            raise ValueError("Remote desktop must be true or false")
        profiles = remote.get("profiles", [])
        if not isinstance(profiles, list) or not all(ID.fullmatch(p) for p in profiles):
            raise ValueError("Remote profiles must be a list of lane IDs")
        details = remote.get("profile_details", {})
        if not isinstance(details, dict):
            raise ValueError("Remote profile_details must be a table")
        for pkey, info in details.items():
            if not ID.fullmatch(pkey) or not isinstance(info, dict):
                raise ValueError("Invalid remote profile_details entry")
            pdir = info.get("directory", "")
            if pdir and (not isinstance(pdir, str) or not re.fullmatch(r"Default|Profile [0-9]+", pdir)):
                raise ValueError(f"Invalid remote profile directory for {pkey}")
            for field in ("label", "use", "summary"):
                if not isinstance(info.get(field, ""), str):
                    raise ValueError(f"remotes.{key}.profile_details.{pkey}.{field} must be a string")
        timeout = remote.get("timeout", 10)
        if type(timeout) is not int or not 1 <= timeout <= 60:
            raise ValueError("SSH timeout must be 1 through 60 seconds")

    _drop_invalid(cfg, "remotes", check_remote, strict)
    return cfg


def headless_lane(cfg):
    prefix = cfg.get("local_prefix", "")
    return f"chrome-{prefix}-headless" if prefix else "chrome-headless"


def lanes(cfg):
    result = {}

    def add(name, program, *args):
        if name in result:
            raise ValueError(f"Duplicate server name: {name}")
        result[name] = {"command": str(BIN / program), "args": list(args)}

    if cfg.get("desktop", True):
        add(desktop_lane(cfg), "agent-desktop-mcp")
    for key, profile in cfg.get("profiles", {}).items():
        add(chrome_lane(cfg, key, profile), "agent-chrome-mcp", key)
    for key in cfg.get("workers", {}):
        add(worker_lane(cfg, key), "agent-chrome-mcp", "--worker", key)
    if cfg.get("headless", True) and headless_lane(cfg) not in result:
        add(headless_lane(cfg), "agent-chrome-mcp", "--headless")
    for key, remote in cfg.get("remotes", {}).items():
        if remote.get("desktop", True):
            add(f"peekaboo-{key}", "agent-remote-mcp", key, "desktop")
        for profile in remote.get("profiles", []):
            add(f"chrome-{key}-{profile}", "agent-remote-mcp", key, "chrome", profile)
    return result


def atomic_write(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as target:
            os.fchmod(target.fileno(), mode)
            target.write(data)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


BRIDGE_SOCKET = HOME / "Library/Application Support/Peekaboo/bridge.sock"


def peekaboo_installed(paths):
    """True when both the configured Peekaboo CLI and bridge app exist."""
    if not isinstance(paths, dict):
        return False
    cli = paths.get("peekaboo_cli")
    app = paths.get("peekaboo_app")
    return bool(cli and app and os.access(cli, os.X_OK) and (Path(app) / "Contents/Info.plist").exists())


def peekaboo_bridge_running(peekaboo_app, socket=BRIDGE_SOCKET):
    """True when the Peekaboo bridge app is running and its socket exists.

    Never connects to the socket: Peekaboo 4.9.10's bridge quits on a connection that closes
    without a handshake, so a "does it accept?" probe would kill the bridge it checks.
    """
    if not Path(socket).is_socket():
        return False
    import subprocess

    exe = str(Path(peekaboo_app) / "Contents/MacOS/")
    try:
        res = subprocess.run(["/usr/bin/pgrep", "-f", exe], capture_output=True, text=True, timeout=3, check=False)
    except (OSError, subprocess.SubprocessError):
        return False
    return res.returncode == 0 and bool(res.stdout.strip())

