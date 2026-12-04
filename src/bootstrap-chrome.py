"""Automated Playwright Extension installation (Peekaboo) and pairing (token read from Chrome LevelDB)."""
import argparse
import os
import re
import stat
import subprocess
import sys
import time
from pathlib import Path

from chrome_leveldb import EXT_ID, read_extension_auth_token
from native_client import NativeMCPClient, NativeMCPError, click_chrome_button
from settings import BIN, CHROME, CONFIG, HOME, atomic_write, load, peekaboo_bridge_running, resolved_paths

STORE_URL = f"https://chromewebstore.google.com/detail/{EXT_ID}"
MANAGE_URL = f"chrome-extension://{EXT_ID}/manage.html"
TOKEN_PREFIX = "PLAYWRIGHT_MCP_EXTENSION_TOKEN="
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
COPY_BUTTON_QUERIES = ("Copy", "Copy token", "Copy to clipboard")


def parse_extension_token(raw):
    """Validate and normalize a Playwright Extension pairing token.

    Accepts either the bare 43-character token or
    `PLAYWRIGHT_MCP_EXTENSION_TOKEN=<43-char-token>`.
    Never raises with or prints the raw clipboard text.
    """
    if isinstance(raw, bytes):
        text = raw.decode("utf-8", errors="ignore")
    elif isinstance(raw, str):
        text = raw
    else:
        return None
    for line in (text.strip(), *(part.strip() for part in text.splitlines())):
        if not line:
            continue
        candidate = line
        if candidate.startswith(TOKEN_PREFIX):
            candidate = candidate[len(TOKEN_PREFIX) :].strip()
            if len(candidate) >= 2 and candidate[0] == candidate[-1] and candidate[0] in ("'", '"'):
                candidate = candidate[1:-1].strip()
        if TOKEN_RE.fullmatch(candidate):
            return candidate
    return None


def _default_read_clipboard():
    res = subprocess.run(["/usr/bin/pbpaste"], capture_output=True, check=False)
    return res.stdout if res.returncode == 0 else b""


def _default_write_clipboard(data):
    subprocess.run(["/usr/bin/pbcopy"], input=data, check=False)


class ClipboardGuard:
    """Back up the user's clipboard on enter, clear it, and always restore on exit."""

    def __init__(self, read_fn=_default_read_clipboard, write_fn=_default_write_clipboard):
        self._read_fn = read_fn
        self._write_fn = write_fn
        self._backup = b""

    def __enter__(self):
        self._backup = self._read_fn()
        self._write_fn(b"")
        return self

    def read(self):
        return self._read_fn()

    def __exit__(self, exc_type, exc, tb):
        self._write_fn(self._backup)
        return False


def extension_installed(directory, chrome_dir=CHROME):
    ext_root = chrome_dir / directory / "Extensions" / EXT_ID
    return any(ext_root.glob("*/manifest.json"))


def token_file_valid(token_path):
    """Check whether a mode-0600 owned non-empty token file exists without reading it."""
    if not token_path.exists() or token_path.is_symlink():
        return False
    info = token_path.lstat()
    return (
        stat.S_ISREG(info.st_mode)
        and stat.S_IMODE(info.st_mode) == 0o600
        and info.st_uid == os.getuid()
        and info.st_size > 0
    )


class StepFailure(RuntimeError):
    def __init__(self, step, detail):
        super().__init__(detail)
        self.step = step
        self.detail = detail


def _peekaboo_cmd(paths, *args):
    """Build a Peekaboo argv; runtime flags such as --bridge-socket must follow the leaf command."""
    cmd = [str(paths["peekaboo_cli"]), *args]
    sock = HOME / "Library/Application Support/Peekaboo/bridge.sock"
    if peekaboo_bridge_running(paths.get("peekaboo_app", Path("/Applications/Peekaboo.app")), sock):  # never pin a dead bridge
        cmd.extend(["--bridge-socket", str(sock)])
    return cmd


def _run_step(step, cmd, runner=subprocess.run, timeout=30):
    try:
        res = runner(cmd, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise StepFailure(step, str(exc)) from None
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or f"exit status {res.returncode}").strip().splitlines()
        raise StepFailure(step, detail[-1] if detail else f"exit status {res.returncode}")
    return res


def _open_chrome_tab(directory, url, runner=subprocess.run, background=False):
    cmd = ["/usr/bin/open", *(["-g"] if background else []), "-na", "Google Chrome"]
    _run_step(
        "open-chrome-tab",
        [*cmd, "--args", f"--profile-directory={directory}", url],
        runner=runner,
        timeout=15,
    )


def _chrome_app_target(chrome_dir=CHROME, runner=subprocess.run):
    """Peekaboo app target for the Chrome process that owns `chrome_dir`.

    Other Chrome instances started with their own --user-data-dir make "Google Chrome" ambiguous.
    """
    try:
        res = runner(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=5, check=False)
    except (OSError, subprocess.SubprocessError):
        return "Google Chrome"
    main_bin = "Google Chrome.app/Contents/MacOS/Google Chrome"
    for line in (res.stdout or "").splitlines():
        pid, _, command = line.strip().partition(" ")
        if not pid.isdigit() or main_bin not in command or "Helper" in command:
            continue
        match = re.search(r"--user-data-dir=(.+?)(?= --|$)", command)
        if match is None or Path(match.group(1)).expanduser() == Path(chrome_dir):
            return f"PID:{pid}"
    return "Google Chrome"


def saved_token_current(token_path, profile_dir, read_token_fn=read_extension_auth_token):
    """True when the saved pairing file matches the extension's current token (compared in memory only)."""
    if not token_file_valid(token_path):
        return False
    try:
        live = read_token_fn(profile_dir)
    except OSError:
        live = None
    if live is None:
        return True  # cannot read the live value; trust the saved file
    try:
        return token_path.read_text(encoding="ascii").strip() == live
    except (OSError, UnicodeDecodeError):
        return False


def _fallback_pair(key, profile, step, detail):
    directory = profile["directory"]
    label = profile.get("label") or key
    print(f"WARN {key} ({directory}): automated step '{step}' failed ({detail}).")
    print(f"     Manual fallback: install the Playwright Extension in \"{label}\" ({directory}) from {STORE_URL},")
    print(f"     then run pair-chrome {key} (it reads the pairing token from Chrome automatically).")
    if sys.stdin.isatty():
        pair_bin = BIN / "pair-chrome"
        if pair_bin.is_file() and os.access(pair_bin, os.X_OK):
            return subprocess.run([str(pair_bin), key], check=False).returncode == 0
        save_script = Path(__file__).resolve().parent / "save-chrome-token.py"
        return subprocess.run([sys.executable, "-E", "-s", "-B", str(save_script), key], check=False).returncode == 0
    print(f"     Run manually: {BIN / 'pair-chrome'} {key}")
    return False


def bootstrap_profile(
    key,
    profile,
    paths,
    *,
    chrome_dir=CHROME,
    runner=subprocess.run,
    sleep_fn=time.sleep,
    read_clipboard=_default_read_clipboard,
    write_clipboard=_default_write_clipboard,
    fallback_fn=_fallback_pair,
    read_token_fn=read_extension_auth_token,
    desktop_engine="peekaboo",
    native_client_factory=NativeMCPClient,
    clock=time.monotonic,
):
    directory = profile["directory"]
    token_path = paths["tokens_dir"] / directory
    has_ext = extension_installed(directory, chrome_dir)
    if has_ext and saved_token_current(token_path, chrome_dir / directory, read_token_fn):
        print(f"SKIP {key} ({directory}): extension and pairing token already present.")
        return "skipped"

    # Tabs this run opens are left open and reported: a keystroke close can't prove which tab it hits.
    opened = []
    try:
        if not has_ext:
            _open_chrome_tab(directory, STORE_URL, runner=runner)
            opened.append("Chrome Web Store")
            sleep_fn(3.0)
            if desktop_engine == "native":
                ctl = Path(paths["native_app"]) / "Contents/Helpers/lanesctl"
                step = "native-mcp-connect"
                try:
                    with native_client_factory(ctl) as client:
                        step = "click-add-to-chrome"
                        click_chrome_button(client, "Add to Chrome", timeout=10.0, clock=clock, sleep_fn=sleep_fn)
                        sleep_fn(1.5)
                        step = "click-add-extension"
                        click_chrome_button(client, "Add extension", timeout=10.0, clock=clock, sleep_fn=sleep_fn)
                except (OSError, NativeMCPError) as exc:
                    raise StepFailure(step, str(exc)) from None
            else:
                target = _chrome_app_target(chrome_dir, runner=runner)
                _run_step(
                    "click-add-to-chrome",
                    _peekaboo_cmd(paths, "click", "Add to Chrome", "--app", target, "--foreground", "--wait-for", "10s"),
                    runner=runner,
                    timeout=20,
                )
                sleep_fn(1.5)
                _run_step(
                    "click-add-extension",
                    _peekaboo_cmd(paths, "click", "Add extension", "--app", target, "--foreground", "--wait-for", "10s"),
                    runner=runner,
                    timeout=20,
                )
            deadline = clock() + 25.0
            while not extension_installed(directory, chrome_dir):
                if clock() >= deadline:
                    raise StepFailure("wait-extension-install", "extension files did not appear in Chrome profile")
                sleep_fn(1.0)

        # The extension keeps its pairing token in localStorage ("auth-token"), generated on the first load
        # of manage.html. Read it from the profile's LevelDB instead of clicking Copy and reading the clipboard.
        token = read_token_fn(chrome_dir / directory)
        if not token:
            _open_chrome_tab(directory, MANAGE_URL, runner=runner, background=True)
            opened.append("Playwright Extension")
            deadline = time.monotonic() + 12.0
            while not token:
                if time.monotonic() >= deadline:
                    raise StepFailure("read-token", "no valid 43-character auth-token in the profile's Local Storage")
                sleep_fn(0.5)
                token = read_token_fn(chrome_dir / directory)
        atomic_write(token_path, token.encode("ascii"), 0o600)

        print(f"OK   {key} ({directory}): extension paired and token saved with mode 0600.")
        return "ok"
    except StepFailure as err:
        if fallback_fn(key, profile, err.step, err.detail) is True and token_file_valid(token_path):
            return "ok"
        return "fallback"
    finally:
        if opened:
            label = profile.get("label") or key
            print(f"     Left open in \"{label}\": {', '.join(opened)} tab(s); close them when done.")


def bootstrap_all(cfg=None, profile_keys=None, dry_run=False, chrome_dir=CHROME):
    cfg = cfg if cfg is not None else load(CONFIG)
    paths = resolved_paths(cfg)
    profiles = cfg.get("profiles", {})
    if not profiles:
        print("No Chrome profiles configured in config.toml.")
        return 0

    skip = set(cfg.get("skip_profiles", []))
    selected = list(profile_keys) if profile_keys else [
        k for k, p in profiles.items() if k not in skip and p["directory"] not in skip
    ]
    for key in selected:
        if key not in profiles:
            raise ValueError(f"Unknown Chrome profile ID: {key}")

    pending = []
    for key in selected:
        directory = profiles[key]["directory"]
        if extension_installed(directory, chrome_dir) and saved_token_current(
            paths["tokens_dir"] / directory, chrome_dir / directory
        ):
            print(f"SKIP {key} ({directory}): extension and pairing token already present.")
        else:
            pending.append(key)

    if not pending:
        print("All configured Chrome profiles already have the extension and pairing token.")
        return 0

    if dry_run:
        print(f"Would bootstrap {len(pending)} Chrome profile(s): {', '.join(pending)}")
        return 0

    engine = cfg.get("desktop_engine", "peekaboo")
    if engine == "native":
        ctl = paths["native_app"] / "Contents/Helpers/lanesctl"
        if not os.access(ctl, os.X_OK):
            raise ValueError(f"MacControlLanes.app not installed at {paths['native_app']}. Run ./install.sh first.")
    elif not os.access(paths["peekaboo_cli"], os.X_OK):
        raise ValueError(f"Peekaboo CLI not executable at {paths['peekaboo_cli']}. Run ./install.sh first.")

    print(
        f"Bootstrapping Chrome extension for {len(pending)} profile(s) "
        f"— this takes over the screen for ~1 min per profile."
    )
    failures = 0
    for key in pending:
        status = bootstrap_profile(key, profiles[key], paths, chrome_dir=chrome_dir, desktop_engine=engine)
        if status != "ok":
            failures += 1
    return 0 if failures == 0 else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description="Automate Playwright Extension install and pairing via Peekaboo")
    parser.add_argument("--dry-run", action="store_true", help="Show which profiles need bootstrapping without acting")
    parser.add_argument("profiles", nargs="*", help="Specific profile IDs to bootstrap (defaults to all)")
    args = parser.parse_args(argv)
    os.umask(0o077)
    return bootstrap_all(profile_keys=args.profiles or None, dry_run=args.dry_run)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, KeyError, ValueError) as error:
        raise SystemExit(str(error))
