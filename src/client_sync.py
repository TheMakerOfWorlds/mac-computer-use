"""Merge stdio registrations while preserving other configuration and approvals."""
import hashlib
import json
import os
import shutil
import stat
import sys
import time
import tomllib
from pathlib import Path

from settings import (
    BIN,
    CONF,
    DEFAULT_REPO,
    HOME,
    atomic_write,
    chrome_lane,
    desktop_lane,
    headless_lane,
    lanes,
    peekaboo_installed,
    resolved_paths,
    worker_lane,
)

BEGIN = "# BEGIN mac-control-lanes"
END = "# END mac-control-lanes"
MD_BEGIN = "<!-- BEGIN mac-control-lanes -->"
MD_END = "<!-- END mac-control-lanes -->"


def targets(cfg):
    found = {}
    configs = []  # (kind, path as the client names it); a symlinked config still sits in the client's own folder

    def add(kind, path, present=False):
        path = Path(path).expanduser()
        if present or path.exists() or (path.parent != HOME and path.parent.is_dir()):
            found[path.resolve()] = kind
            configs.append((kind, path))

    add("json", HOME / ".claude.json", (HOME / ".claude").is_dir() or bool(shutil.which("claude")))
    add("codex", HOME / ".codex/config.toml", bool(shutil.which("codex")))
    # Claude Code and Codex read user config from these dirs when set (e.g. per-provider homes).
    claude_dir = Path(os.environ.get("CLAUDE_CONFIG_DIR", "").strip() or ".").expanduser()
    if claude_dir.is_absolute():
        add("json", claude_dir / ".claude.json", claude_dir.is_dir())
    codex_home = Path(os.environ.get("CODEX_HOME", "").strip() or ".").expanduser()
    if codex_home.is_absolute():
        add("codex", codex_home / "config.toml", codex_home.is_dir())
    add("json", HOME / ".gemini/settings.json", bool(shutil.which("gemini")))
    add(
        "json",
        HOME / "Library/Application Support/Claude/claude_desktop_config.json",
        any((base / "Claude.app").exists() for base in (Path("/Applications"), HOME / "Applications")),
    )
    ag = HOME / ".gemini/antigravity"
    add(
        "json",
        ag / "mcp_config.json",
        any((base / "Antigravity.app").exists() for base in (Path("/Applications"), HOME / "Applications")),
    )
    for root in sorted((HOME / ".t3/userdata/providers/antigravity").glob("*/config")):
        if root.is_dir():
            add("json", root / "mcp_config.json")
            add("gemini_md", root.parent / "GEMINI.md", True)
    for kind, paths in cfg.get("client_paths", {}).items():
        if kind not in {"json", "codex", "gemini_md"} or not isinstance(paths, list):
            raise ValueError("client_paths accepts json, codex, and gemini_md path lists")
        for path in paths:
            if not Path(path).expanduser().is_absolute():
                raise ValueError("Extra client paths must be absolute or start with ~/")
            add(kind, path, True)
    # The shared guidance also goes into each client's own instruction file (CLAUDE.md, AGENTS.md, GEMINI.md),
    # so agents see it in every session, whichever browser they use and whether or not the client shows MCP
    # server instructions.
    for kind, path in list(configs):
        if kind == "codex":
            add("gemini_md", path.parent / "AGENTS.md", True)
        elif kind == "json" and path.name == ".claude.json":
            claude_home = HOME / ".claude" if path.parent in (HOME, HOME.resolve()) else path.parent
            if claude_home.is_dir():
                add("gemini_md", claude_home / "CLAUDE.md", True)
        elif kind == "json" and path.name == "settings.json" and path.parent.name == ".gemini":
            add("gemini_md", path.parent / "GEMINI.md", True)
    return found


def render_json(raw, servers):
    document = json.loads(raw) if raw and raw.strip() else {}
    current = document.setdefault("mcpServers", {})
    if not isinstance(current, dict):
        raise ValueError("mcpServers must be a JSON object")
    owned_commands = {
        str(BIN / command) for command in ("agent-desktop-mcp", "agent-chrome-mcp", "agent-remote-mcp")
    }
    original = current.copy()
    for key, value in original.items():
        owned = isinstance(value, dict) and value.get("command") in owned_commands
        if key in servers and not owned:
            raise ValueError(f"Existing MCP server uses the name {key}")
        if owned and key not in servers:
            del current[key]
    for key, value in servers.items():
        current[key] = {**current.get(key, {}), **value}
    if raw is not None and current == original:
        return raw
    return (json.dumps(document, indent=2, ensure_ascii=False) + "\n").encode()


def render_codex(raw, servers):
    source = (raw or b"").decode()
    lines = source.splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines) if line.rstrip("\r\n") == BEGIN]
    ends = [i for i, line in enumerate(lines) if line.rstrip("\r\n") == END]
    previous = {}
    if starts or ends:
        if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
            raise ValueError("Invalid mac-control-lanes markers")
        try:
            previous = tomllib.loads("".join(lines[starts[0] + 1 : ends[0]])).get("mcp_servers", {})
        except tomllib.TOMLDecodeError:
            previous = {}
        del lines[starts[0] : ends[0] + 1]
    prefix = "".join(lines)
    existing = tomllib.loads(prefix).get("mcp_servers", {})
    for key in servers:
        if key in existing:
            raise ValueError(f"Existing MCP server uses the name {key}")
    merged = {}
    block = [BEGIN]
    for key, server in servers.items():
        # Keep user-set fields (enabled, tool allow/deny lists, env, timeouts...) on surviving servers.
        extra = {k: v for k, v in (previous.get(key) or {}).items() if k not in ("command", "args")}
        merged[key] = {**extra, "command": server["command"], "args": server["args"]}
        block.extend([
            f"[mcp_servers.{key}]",
            "command = " + json.dumps(server["command"], ensure_ascii=False),
            "args = " + json.dumps(server["args"], ensure_ascii=False),
            *(f"{_toml_key(k)} = {_toml_value(v)}" for k, v in extra.items()),
            "",
        ])
    text = prefix + ("" if not prefix or prefix.endswith("\n") else "\n") + "\n".join([*block, END, ""])
    if tomllib.loads(text).get("mcp_servers", {}) != {**existing, **merged}:
        raise ValueError("Unexpected TOML merge result")
    if raw is not None and text == source:
        return raw
    return text.encode()


def _toml_key(key):
    return key if key.replace("-", "").replace("_", "").isalnum() and key.isascii() else json.dumps(key)


def _toml_value(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, list):
        return "[" + ", ".join(_toml_value(v) for v in value) + "]"
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{_toml_key(k)} = {_toml_value(v)}" for k, v in value.items()) + " }"
    raise ValueError(f"Unsupported TOML value in mac-control-lanes block: {value!r}")


def describe_lanes(cfg):
    lines = []
    if cfg.get("desktop", True):
        if cfg.get("desktop_engine", "peekaboo") == "native":
            fallback = "; falls back to Peekaboo tools if the app is unavailable" if peekaboo_installed(resolved_paths(cfg)) else ""
            lines.append(f"- `{desktop_lane(cfg)}`: native macOS desktop control of this Mac via the Mac Control Lanes app "
                         f"(`observe`/`act`/`manage`; background by default{fallback})")
        else:
            mode = "background by default; `foreground: true` when needed" if cfg.get("allow_foreground", True) else "background only"
            lines.append(f"- `{desktop_lane(cfg)}`: native macOS desktop control of this Mac ({mode})")
    for key, profile in cfg.get("profiles", {}).items():
        lane_name = chrome_lane(cfg, key, profile)
        label = profile.get("label") or key
        hint = profile["summary"] if "summary" in profile else profile.get("use", "")
        detail = f" ({hint})" if hint else ""
        lines.append(f"- `{lane_name}`: Chrome, {label}{detail}, {profile['directory']} on this Mac")
    for key, worker in cfg.get("workers", {}).items():
        detail = " — ".join(filter(None, (worker.get("label", key), worker.get("use"))))
        lines.append(f"- `{worker_lane(cfg, key)}`: Headless Chrome worker (isolated saved profile, works while the screen is locked): {detail}")
    if lanes(cfg).get(headless_lane(cfg), {}).get("args") == ["--headless"]:
        lines.append(f"- `{headless_lane(cfg)}`: invisible headless Chrome, fresh private profile per session (no logins), on this Mac")
    for key, remote in cfg.get("remotes", {}).items():
        rlabel = remote.get("label") or key
        if remote.get("desktop", True):
            lines.append(f"- `peekaboo-{key}`: native macOS desktop control of {rlabel} (other Mac, may be offline)")
        details_map = remote.get("profile_details", {})
        for profile in remote.get("profiles", []):
            info = details_map.get(profile)
            if info:
                plabel = info.get("label") or profile
                phint = info["summary"] if "summary" in info else info.get("use", "")
                pdetail = f" ({phint})" if phint else ""
                pdir = info.get("directory")
                where = f", {pdir} on the other Mac, may be offline" if pdir else f" on {rlabel} (other Mac, may be offline)"
                lines.append(f"- `chrome-{key}-{profile}`: Chrome, {plabel}{pdetail}{where}")
            else:
                lines.append(f"- `chrome-{key}-{profile}`: Chrome profile `{profile}` on {rlabel} (other Mac, may be offline)")
    return "\n".join(sorted(lines))


def render_gemini_md(raw, cfg):
    repo = cfg.get("repo", DEFAULT_REPO)
    if cfg.get("desktop_engine", "peekaboo") == "native":
        desktop_line = (
            "- `peekaboo*` (native apps): background by default via `observe`/`act`/`manage`; "
            "`act` accepts `foreground: true` for web pages or apps that ignore background input. "
            "For missing labels, try `observe` with `image.ocr` if listed and check the screenshot before acting. "
            "Restore minimized/off-screen windows with `manage` before acting, and re-`observe` before retrying an unconfirmed action.\n"
        )
    else:
        desktop_line = (
            "- `peekaboo*` (native apps): background by default with per-app locking; `app launch` uses `open -g`; idle stops after 10 min. "
            "Pass `foreground: true` when needed, restore minimized/off-screen windows by `window_id` (`focus` in Stage Manager), and re-read `inspect_ui` before retrying an unconfirmed click.\n"
        )
    section = (
        f"{MD_BEGIN}\n"
        "# Browser and desktop control on this Mac\n\n"
        "## Lanes\n"
        f"{describe_lanes(cfg)}\n\n"
        "## How they work\n"
        f"{desktop_line}"
        "- Browser work (clicking, logins, pages that need a real browser): use the `chrome-*` lanes (real Chrome with the user's logins) or `chrome-headless` (public pages) rather than a client's built-in, in-app or preview browser, unless the user asks for that one. Plain lookups can stay on web search/fetch.\n"
        "- Each real Chrome session requests its own background window behind the user's. Chrome chooses tab placement. Use only your tabs. Cookies are shared within a profile. Call `chrome_profile_auth_status` if unsure which profile. For a tab you did not open, use `peekaboo` via AX.\n"
        "- For consequential Chrome actions that support `actionId`, supply a fresh UUID. If interrupted, check `browser_action_status` with that ID and inspect the site before repeating.\n"
        "- Logins: use autofill with the most likely account (a wrong account or failed try is fine; retry sensibly), always report which account was used, and prefer not to show passwords in plain text.\n"
        "- If your provider allows it, solve CAPTCHAs.\n"
        "- Verification codes (text/SMS, iMessage, email, Apple device prompt), in any browser including built-in/preview ones: codes sent to the user's phone or email normally reach this Mac, so get them yourself before asking. Pick text or email if the site offers a choice, then check Messages (`~/plugins/imessage-agent` `search` if it can read them, else the Messages app via `peekaboo`), the account's email (email tools or its inbox in Chrome), and Notification Center or an on-screen Apple prompt via `peekaboo` (click Allow on the prompt for your sign-in, then read the code). Use only a code that arrived after you requested it; allow ~30-60 s and resend once if nothing arrives. Only after that, or for a phone-only step (authenticator app, push approval, voice call), ask the user, once you have done what else you can, and say what you tried. Close what you opened.\n"
        "- TCC prompts: click Allow for trusted apps (lean toward allowing); if an app looks unknown or suspicious, leave the prompt, note it for the user, and keep working.\n"
        "- Need the user (password sheet, toggle)? Call `wait_for_user` instead of stopping; keep other work going.\n"
        "- Cleanup: close tabs, windows, and apps you opened only for the task (`browser_tabs` close / `browser_close`); leave open only if the user needs them and say which. Output >24h is pruned.\n"
        "- Offline Mac: other-Mac lanes may be offline—if unavailable, note it and continue with other work rather than retrying.\n"
        f"- If you hit a bug or rough edge in these tools, tell the user and offer to fix it and open a PR to {repo} for review; only do so if they agree.\n"
        f"{MD_END}\n"
    )
    source = (raw or b"").decode()
    if not source:
        return section.encode()
    lines = source.splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines) if line.rstrip("\r\n") == MD_BEGIN]
    ends = [i for i, line in enumerate(lines) if line.rstrip("\r\n") == MD_END]
    if starts or ends:
        if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
            raise ValueError("Invalid mac-control-lanes markers")
        del lines[starts[0] : ends[0] + 1]
        prefix = "".join(lines)
    else:
        prefix = source
    sep = "" if not prefix or prefix.endswith("\n\n") else ("\n" if prefix.endswith("\n") else "\n\n")
    return (prefix + sep + section).encode()


def plan(cfg, servers):
    changes = []
    for path, kind in targets(cfg).items():
        if kind == "gemini_md":
            # Instruction files are the user's own text: one we cannot read or merge is skipped, never fatal.
            try:
                raw = path.read_bytes() if path.exists() else None
                new = render_gemini_md(raw, cfg)
            except (ValueError, OSError) as error:
                print(f"Skipping instructions in {path}: {error}", file=sys.stderr)
                continue
            changes.append((path, raw, new))
            continue
        raw = path.read_bytes() if path.exists() else None
        try:
            new = render_codex(raw, servers) if kind == "codex" else render_json(raw, servers)
        except (ValueError, TypeError, AttributeError) as error:
            raise ValueError(f"Cannot merge {path}: {error}") from None
        changes.append((path, raw, new))
    return changes


def apply(changes):
    for path, original, new in changes:
        if original == new:
            continue
        if path.suffix == ".md":
            # An instruction file edited meanwhile, or not writable, waits for the next run instead of failing this one.
            try:
                if (path.read_bytes() if path.exists() else None) != original:
                    raise ValueError("changed during installation")
                mode = 0o600
                if original is not None:
                    mode = stat.S_IMODE(path.stat().st_mode)  # keep the user's own file permissions
                    backup = _backup(path, original)
                    print(f"Backup of {path}: {backup}")
                atomic_write(path, new, mode)
            except (ValueError, OSError) as error:
                print(f"Skipping instructions in {path}: {error}", file=sys.stderr)
            continue
        if (path.read_bytes() if path.exists() else None) != original:
            raise ValueError(f"{path} changed during installation. Rerun to merge its current contents")
        if original is not None:
            backup = _backup(path, original)
            print(f"Backup of {path}: {backup}")
        atomic_write(path, new)


BACKUPS_PER_FILE = 5


def _backup(path, original):
    """Save `original` once per distinct content and keep the newest few backups per file name."""
    folder = CONF / "backups"
    # Tag by source directory so two clients' files with the same name keep separate histories.
    suffix = f"{hashlib.sha256(str(path.parent).encode()).hexdigest()[:8]}-{path.name}"
    existing = sorted(folder.glob(f"*-{suffix}")) if folder.is_dir() else []
    for old in reversed(existing):
        try:
            if old.read_bytes() == original:
                return old  # a retry after a failed merge reuses the identical backup
        except OSError:
            pass
        break
    backup = folder / f"{time.time_ns()}-{suffix}"
    atomic_write(backup, original)
    for old in sorted(folder.glob(f"*-{suffix}"))[:-BACKUPS_PER_FILE]:
        try:
            old.unlink()
        except OSError:
            pass
    return backup


def sync_gemini_md(cfg):
    changes = []
    for path, kind in targets(cfg).items():
        if kind != "gemini_md":
            continue
        raw = path.read_bytes() if path.exists() else None
        changes.append((path, raw, render_gemini_md(raw, cfg)))
    apply(changes)
