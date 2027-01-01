#!/usr/bin/env python3
"""Run an MCP stdio server with lazy backend startup, per-lane inventory caching,
Peekaboo idle stop, Chrome challenge handoff, and tools/call serialization.

usage: serialized-mcp.py LOCK_NAME [--chrome|--headless|--native|--peekaboo|--peekaboo-background|--peekaboo-foreground] -- COMMAND [ARGS...]

Each tools/call holds ~/.config/mac-control-lanes/locks/LOCK_NAME.lock (shared by
every agent using the lane) until its response arrives. MCP initialization and
tools/list are answered from a per-lane cache under ~/.config/mac-control-lanes/mcp-cache/
without spawning the real backend until the first tools/call (or another request
the cache cannot answer).

--chrome is for agent-chrome-mcp, whose server preloads chrome-tab-janitor.cjs.
--headless is the invisible Chrome lane: every session runs its own isolated browser, so
calls never wait on other sessions, and an idle browser stops like Peekaboo's backend.
--peekaboo is the unified native Peekaboo lane (background by default, full
foreground/clipboard capability when explicitly requested).

Chrome workers used only for discovery stop after AGENT_CHROME_DISCOVERY_IDLE_TIMEOUT
seconds (default 30). Chrome tabs are never closed automatically. Chrome lanes:
  - tell agents to close tabs they no longer use;
  - make browser_close close every tab the agent's session opened (and its
    now-empty window), then disconnect;
  - detect CAPTCHA and 2FA challenges on navigate/snapshot results, notify the
    user in the background, and annotate the result without blocking.

Peekaboo lanes stop their idle backend after AGENT_PEEKABOO_IDLE_TIMEOUT seconds
(default 600s = 10 minutes) with no calls, cleanly closing stdin so Peekaboo
releases its Bridge session, and restart lazily on the next call.
"""
import copy
import fcntl
import hashlib
import json
import os
import plistlib
import queue
import re
import signal
import stat
import subprocess
import sys
import threading
import time
import urllib.parse

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

PROFILE_AUTH_TOOL_NAME = "chrome_profile_auth_status"
WAIT_FOR_USER_TOOL_NAME = "wait_for_user"
PROFILE_AUTH_HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "chrome-profile-auth.py")
DEFAULT_REPO = "TheMakerOfWorlds/mac-computer-use"
CACHE_VERSION = 2
DEFAULT_PEEKABOO_IDLE_TIMEOUT = 600.0
MAX_WORKERS = 32
DISCOVERY_LISTS = {
    "resources/list": ("resources", "resources"),
    "resources/templates/list": ("resources", "resourceTemplates"),
    "prompts/list": ("prompts", "prompts"),
}
DEFAULT_LOCK_WAIT_TIMEOUT = 30.0
DEFAULT_CHROME_CALL_TIMEOUT = 0.0  # no cap unless AGENT_CHROME_CALL_TIMEOUT is set
CHROME_HIDDEN_TOOLS = frozenset((
    "browser_start_video",
    "browser_stop_video",
    "browser_video_chapter",
    "browser_video_show_actions",
    "browser_video_hide_actions",
    "browser_start_recording",
    "browser_stop_recording",
    "browser_start_tracing",
    "browser_stop_tracing",
    "browser_highlight",
    "browser_hide_highlight",
    "browser_annotate",
    "browser_resume",
))
CHROME_EXCLUSIVE_TOOLS = frozenset((
    "browser_resize",
    "browser_emulate_media",
    "browser_start_tracing",
    "browser_stop_tracing",
    "browser_start_recording",
    "browser_stop_recording",
    "browser_start_video",
    "browser_stop_video",
    "browser_video_chapter",
    "browser_video_hide_actions",
    "browser_video_show_actions",
    "browser_cookie_clear",
    "browser_cookie_delete",
    "browser_cookie_set",
    "browser_set_storage_state",
))
SNAP_TEXT_RE = re.compile(r"Snapshot ID:\s*(\S+)")
PAGE_URL_RE = re.compile(r"(?:Page URL|URL):\s*(https?://\S+)", re.I)
CHALLENGE_TOOLS = frozenset(("browser_navigate", "browser_navigate_back", "browser_snapshot"))
CHALLENGE_PATTERNS = (
    ("Cloudflare verification", re.compile(
        r"challenges\.cloudflare\.com|cf-turnstile|checking your browser before accessing"
        r"|attention required!\s*\|\s*cloudflare|checking if the site connection is secure"
        r"|page title:\s*just a moment\.\.\.",
        re.I,
    )),
    ("reCAPTCHA", re.compile(
        r"google\.com/recaptcha|recaptcha/api2|g-recaptcha|i['\u2019]m not a robot",
        re.I,
    )),
    ("hCaptcha", re.compile(r"hcaptcha\.com|h-captcha", re.I)),
    ("CAPTCHA / human verification", re.compile(
        r"verify (?:that )?you are human|confirm you are human|prove you are human"
        r"|human verification|px-captcha|perimeterx|arkoselabs|funcaptcha|datadome"
        r"|press\s*(?:&|and)\s*hold(?:\s+to\s+confirm)?",
        re.I,
    )),
    ("2FA / verification code", re.compile(
        r"enter (?:the )?(?:6-digit |one-time )?(?:verification |security )?code"
        r"|enter the code we sent|two-factor authentication|2-step verification"
        r"|two-step verification|one-time passcode|one-time verification code",
        re.I,
    )),
)
challenge_notify_lock = threading.Lock()
challenge_notify_times = {}


def bug_to_pr_line():
    repo = os.environ.get("MCL_REPO") or DEFAULT_REPO
    return (
        f"If you hit a bug or rough edge in these tools, tell the user and offer to fix it "
        f"and open a PR to {repo} for review; only do so if they agree."
    )


CODE_STEPS = (
    "Pick text or email if the site offers a choice, then check Messages (`~/plugins/imessage-agent` `search` if it can read them, "
    "else the Messages app via `peekaboo`), the account's email (email tools or its inbox in Chrome), and Notification Center or "
    "an on-screen Apple prompt via `peekaboo` (click Allow on the prompt for your sign-in, then read the code). Use only a code "
    "that arrived after you requested it; allow ~30-60 s and resend once if nothing arrives."
)
CODE_ASK = "once you have done what else you can, and say what you tried. Close what you opened."

# Full steps for the desktop lanes; Chrome lanes carry a short pointer and get the steps with the code page itself.
CODES_LINE = (
    "Verification codes (text/SMS, iMessage, email, Apple device prompt): get them yourself before asking. "
    f"{CODE_STEPS} Only after that, or for a phone-only step (authenticator app, push approval, voice call), ask the user, {CODE_ASK}"
)
CODES_SHORT_LINE = (
    "Verification codes: get them yourself before asking the user (Messages via `~/plugins/imessage-agent` or `peekaboo`, "
    "the account's email, Apple prompts via `peekaboo`); the note added to a code page lists the steps."
)

PREFER_LANES_LINE = (
    "Browser work: use this lane rather than a client's built-in, in-app or preview browser, unless the user asks "
    "for that one. Plain lookups can stay on web search/fetch."
)


def navigate_description():
    if headless:
        return "Navigate to a URL in invisible headless Chrome (fresh private profile, no login). Preferred over in-app/preview browsers for public pages."
    label = os.environ.get("AGENT_CHROME_PROFILE_LABEL") or "this Chrome profile"
    account = os.environ.get("AGENT_CHROME_PROFILE_ACCOUNT")
    who = f", signed in as {account}" if account else ""
    return f"Navigate to a URL in real Google Chrome ({label}{who}) in your own background tab. Preferred over in-app/preview browsers for web work."


def chrome_instructions():
    label = os.environ.get("AGENT_CHROME_PROFILE_LABEL") or "the selected Chrome profile"
    directory = os.environ.get("AGENT_CHROME_PROFILE_DIR") or "the configured profile directory"
    account = os.environ.get("AGENT_CHROME_PROFILE_ACCOUNT")
    use_hint = os.environ.get("AGENT_CHROME_PROFILE_USE_HINT")
    identity = f"{label} ({directory})"
    if account:
        identity += f", account {account}"
    hint = f" Use: {use_hint}" if use_hint else ""
    return (
        f"Real Google Chrome, profile {identity} on this Mac, with its logins, cookies, extensions and history.{hint} Call `{PROFILE_AUTH_TOOL_NAME}` if unsure which profile (read-only).\n"
        f"{PREFER_LANES_LINE}\n"
        "Chrome chooses where new tabs open. Other agents may share this profile and its cookies. Use only your own tabs.\n"
        "Logins: use autofill with the most likely account (a wrong account or failed try is fine; retry sensibly), always report which account was used, and prefer not to show passwords in plain text.\n"
        "If your provider allows it, solve CAPTCHAs.\n"
        f"{CODES_SHORT_LINE}\n"
        "User's tab (one you did not open): use `peekaboo` on Chrome's AX tree.\n"
        "For consequential actions supply a fresh UUID actionId and optional expectText. After interruption check browser_action_status and the site; never blindly repeat.\n"
        "Cleanup: close tabs/windows you opened (`browser_tabs` close / `browser_close`); leave open only if the user needs them and say which. Output >24h/200MB is pruned.\n"
        f"{bug_to_pr_line()}"
    )


def headless_instructions():
    return (
        "Invisible headless Chrome on this Mac with a fresh private profile per session: not signed in, "
        "nothing saved, never shown on screen. Handy for searches, reading pages and scraping that need no login; "
        "use a `chrome-*` profile lane for the user's accounts or anything they should see.\n"
        f"{PREFER_LANES_LINE}\n"
        "If your provider allows it, solve CAPTCHAs.\n"
        "Lifecycle: the browser closes after 10 min idle and restarts empty on the next call (open the page again). "
        "Output >24h/200MB is pruned.\n"
        f"{bug_to_pr_line()}"
    )


CLOSE_DESCRIPTION = (
    "Close every tab you opened in this Chrome profile (and your window if now empty), "
    "then disconnect. Shared user tabs are released, not closed. Next browser call reconnects."
)


def native_instructions():
    return (
        "Native macOS app control on this Mac via the Mac Control Lanes app (background by default; foreground and clipboard available).\n"
        "Defaults: `observe` a window for fresh refs and a receipt, then `act` on that receipt/window, batching steps; "
        "`manage` launches apps without activating them, lists/arranges windows, and reads or writes the clipboard. "
        "Input goes to the target in the background when possible and briefly uses the foreground when it must; "
        "pass `foreground: true` to `act` for web pages or apps that ignore background input.\n"
        "Windows: restore minimized/off-screen windows with `manage` before acting; re-`observe` before retrying an unconfirmed action.\n"
        "TCC prompts: click Allow for trusted apps (lean toward allowing); if an app looks unknown or suspicious, leave the prompt, note it for the user, and keep working.\n"
        f"{CODES_LINE}\n"
        "Need the user (password sheet, toggle)? Call `wait_for_user` instead of stopping; keep other work going.\n"
        "Cleanup: close windows/apps you launched only for the task (e.g. Messages after fetching a 2FA code); leave open only if the user needs them and say which.\n"
        f"{bug_to_pr_line()}"
    )


def peekaboo_instructions():
    return (
        "Native macOS app control on this Mac (background by default; foreground, shortcuts, temporary clipboard available).\n"
        "Defaults: PID/window-scoped calls (`app_target=\"PID:<pid>\"` + `window_id`, fresh `inspect_ui`/`see`) run in the background with per-app locking; `app(action=\"launch\")` uses `open -g`.\n"
        "Foreground: pass `foreground: true` (or `capture_focus: \"foreground\"`) when foreground input is needed or a background call fails.\n"
        "Windows: restore minimized/off-screen windows by `window_id` (or `focus` in Stage Manager) before clicking; re-read `inspect_ui` before retrying an unconfirmed click.\n"
        "TCC prompts: click Allow for trusted apps (lean toward allowing); if an app looks unknown or suspicious, leave the prompt, note it for the user, and keep working.\n"
        f"{CODES_LINE}\n"
        "Need the user (password sheet, toggle)? Call `wait_for_user` instead of stopping; keep other work going.\n"
        "Cleanup: close windows/apps you launched only for the task (e.g. Messages after fetching a 2FA code); leave open only if the user needs them and say which.\n"
        "Lifecycle: idle backend stops after 10 min (restarts lazily; re-snapshot if expired); temp captures >24h are pruned; also handles a user's unattached Chrome tab via AX.\n"
        f"{bug_to_pr_line()}"
    )

PID_TARGET_RE = re.compile(r"^PID:([1-9][0-9]*)$")
TCC_OBSERVE_TOOLS = frozenset(("inspect_ui", "see", "dialog", "verify_state"))
TCC_PHRASE_RE = re.compile(
    r"would like to (?:access|control|a[d]minister|receive keystrokes|record)|wants to make changes",
    re.I,
)
TCC_CONTEXT_RE = re.compile(
    r"UserNotificationCenter|SecurityAgent|universalAccessAuthWarn|Don[\u2019']t Allow|Open System Settings|\bAllow\b",
    re.I,
)
WINDOW_CLOSED_ERROR_MARKERS = (
    "trustworthy exact target receipt",
    "final target identity validation failed",
    "exact window changed before completion validation",
    "Click did not return a confirmed outcome",
)
NO_WINDOWS_RE = re.compile(r"\bno windows\b|\b0 windows\b|windows\s*\(0\)", re.I)
HELPER_FALLBACK_NOT_DELIVERED_RE = re.compile(
    r"element not found|could not find element|target element not found|no matching element"
    r"|window not found|no matching window|no ax tree|no accessibility tree|app has no ax"
    r"|accessibility tree is empty|ax tree unavailable|accessibility unavailable|no ui elements found"
    r"|background delivery refused|refused before dispatch|background input (?:is )?refused"
    r"|background (?:click|type|typing|key|press) (?:is )?refused|requires foreground"
    r"|not supported in background|cannot deliver in background|background mode refused"
    # Peekaboo 4.9.x pre-dispatch refusals (the Electron/hidden-AX-tree cases the helper exists for):
    r"|no pressable accessibility element was found"
    r"|execution policy refused '?[a-z_]+'? before dispatch"
    r"|require[sd]? explicit foreground consent",
    re.I,
)
HELPER_FALLBACK_UNCERTAIN_RE = re.compile(
    r"did not return a confirmed outcome|trustworthy exact target receipt"
    r"|final target identity validation failed|exact window changed before completion validation"
    r"|timed?\s*out|timeout|uncertain outcome|outcome_unknown|may have been delivered|do not retry",
    re.I,
)
ALLOWED_GLOBAL_COORD_SPACES = frozenset((
    "screen",
    "global",
    "screen_points",
    "global_points",
    "points",
    "display",
    "display_points",
))
TYPE_FALLBACK_ALLOWED_KEYS = frozenset((
    "text",
    "pid",
    "window_id",
    "app",
    "app_target",
    "snapshot",
    "snapshot_id",
    "foreground",
    "background",
))
HELPER_AX_CACHE_TTL = 600.0
MAX_TRACKED_SNAPSHOTS = 256
session_snapshots = {}    # snapshot_id -> pid (int), background per-app lock tracking
snapshot_windows = {}     # snapshot_id -> (pid, window_id) for post-click re-observation
current_snapshots = {}    # ordered dict of snapshot_ids issued by current Peekaboo generation (capped at 256)
expired_snapshots = {}    # ordered dict of snapshot_ids from before a Peekaboo idle stop / restart (capped at 256)
helper_ax_pids = {}       # pid -> (process_start_time, cached_at_monotonic)
had_idle_stop = False
headless_restart_note = False  # headless browser was idle-stopped; tell the agent once it restarts empty
HEADLESS_RESTART_NOTE = (
    "[headless] The browser had closed after 10 idle minutes and restarted empty; open the page again."
)
ELEMENTS_FOUND_RE = re.compile(r"Elements found:\s*(\d+)")


def extract_site_from_text(text):
    m = PAGE_URL_RE.search(text or "")
    if not m:
        return "this page"
    url = m.group(1).rstrip(").,;]>\"'")
    try:
        parsed = urllib.parse.urlparse(url)
        if parsed.hostname:
            return parsed.hostname
    except Exception:
        pass
    return url[:80]


def detect_human_challenge(text):
    if not text:
        return None
    for kind, pattern in CHALLENGE_PATTERNS:
        if pattern.search(text):
            return (kind, extract_site_from_text(text))
    low = text.lower()
    if "just a moment..." in low and ("cloudflare" in low or "ray id" in low or "verify" in low):
        return ("Cloudflare verification", extract_site_from_text(text))
    if "authenticator app" in low and "code" in low:
        return ("2FA / verification code", extract_site_from_text(text))
    if "sms" in low and "verification code" in low:
        return ("2FA / verification code", extract_site_from_text(text))
    return None


CHALLENGE_STUCK_SIGHTINGS = 3
CHALLENGE_FORGET_SECONDS = 900.0
challenge_seen = {}  # site -> the challenge the agent is currently facing there


def challenge_is_stuck(kind, site):
    """True once per challenge: it is still on `site` after the agent has had time and several looks to clear it."""
    try:
        stuck_after = max(0.0, float(os.environ.get("AGENT_CHALLENGE_STUCK_SECONDS", "180")))
    except ValueError:
        stuck_after = 180.0
    now = time.monotonic()
    with challenge_notify_lock:
        seen = challenge_seen.get(site)
        if seen is None or seen["kind"] != kind or (now - seen["last"]) > CHALLENGE_FORGET_SECONDS:
            challenge_seen[site] = {"kind": kind, "first": now, "last": now, "count": 1, "notified": False}
            return False
        seen["last"] = now
        seen["count"] += 1
        if seen["notified"] or seen["count"] < CHALLENGE_STUCK_SIGHTINGS or (now - seen["first"]) < stuck_after:
            return False
        seen["notified"] = True
        return True


def challenge_cleared(site):
    with challenge_notify_lock:
        challenge_seen.pop(site, None)


def notify_human_challenge(kind, site):
    """Tell the user about a challenge the agent could not get past; never on first sight."""
    if os.environ.get("AGENT_CHALLENGE_NO_NOTIFY", "").strip().lower() in ("1", "true", "yes"):
        return False
    label = os.environ.get("AGENT_CHROME_PROFILE_LABEL") or os.environ.get("AGENT_CHROME_PROFILE_DIR") or "Chrome"
    title = f"Agent is stuck ({label})"
    body = f"{kind} on {site} is still there after the agent's own tries, in its Chrome window."
    test_cmd = os.environ.get("AGENT_CHALLENGE_NOTIFY_CMD")
    try:
        if test_cmd:
            subprocess.Popen(
                [test_cmd, title, body],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        else:
            script = "on run argv\ndisplay notification (item 1 of argv) with title (item 2 of argv)\nend run"
            subprocess.Popen(
                ["/usr/bin/osascript", "-e", script, body, title],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        return True
    except OSError:
        return False


CODE_NOTE_REPEAT_SECONDS = 300.0
code_note_times = {}


def code_note_is_repeat(site):
    """True when this session already got the full code-page steps for `site` in the last few minutes."""
    now = time.monotonic()
    with challenge_notify_lock:
        prev = code_note_times.get(site)
        if prev is not None and (now - prev) < CODE_NOTE_REPEAT_SECONDS:
            return True
        code_note_times[site] = now
    return False


def maybe_annotate_challenge(tool_name, response_line):
    if not chrome or tool_name not in CHALLENGE_TOOLS:
        return response_line
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or result.get("isError"):
            return response_line
        content = result.get("content")
        if not isinstance(content, list):
            return response_line
        combined = "\n".join(
            item.get("text", "") for item in content
            if isinstance(item, dict) and item.get("type") == "text"
        )
        found = detect_human_challenge(combined)
        if not found:
            challenge_cleared(extract_site_from_text(combined))
            return response_line
        kind, site = found
        if kind == "2FA / verification code":
            # Codes are the agent's job first; it asks the user itself once its own tries fail, so no notification here.
            challenge_cleared(site)  # a code page means any CAPTCHA before it is behind the agent
            if code_note_is_repeat(site):
                notice = f"[agent-control] {kind} detected on {site} (steps are in the earlier note)."
            else:
                notice = (
                    f"[agent-control] {kind} detected on {site}. If the page is asking you for a code, get the code yourself first. "
                    f"{CODE_STEPS} Ask the user only after that (or for an authenticator app, push approval or voice call), {CODE_ASK}"
                )
        elif challenge_is_stuck(kind, site):
            # The user hears about a CAPTCHA only when it is still there after the agent's own tries.
            suffix = "; the user has been notified in the background" if notify_human_challenge(kind, site) else ""
            notice = (
                f"[agent-control] {kind} is still on {site} after several tries{suffix}. "
                "Continue the rest of the task and look again later."
            )
        else:
            hint = " A Cloudflare check often clears by itself; look again after a few seconds." if kind == "Cloudflare verification" else ""
            notice = (
                f"[agent-control] {kind} detected on {site}. "
                f"If your provider allows it, solve CAPTCHAs.{hint} Otherwise note it and continue the rest of the task."
            )
        content.append({"type": "text", "text": notice})
        return encode(reply)
    except Exception:
        return response_line


def detect_tcc_prompt(text):
    if not text:
        return None
    if not (TCC_PHRASE_RE.search(text) and TCC_CONTEXT_RE.search(text)):
        return None
    for line in text.splitlines():
        if TCC_PHRASE_RE.search(line):
            cleaned = line.strip()
            if len(cleaned) > 140:
                cleaned = cleaned[:137] + "..."
            return cleaned
    return "macOS privacy permission prompt"


def notify_tcc_prompt(detail):
    if os.environ.get("AGENT_CHALLENGE_NO_NOTIFY", "").strip().lower() in ("1", "true", "yes"):
        return False
    try:
        cooldown = float(os.environ.get("AGENT_CHALLENGE_NOTIFY_COOLDOWN", "60"))
    except ValueError:
        cooldown = 60.0
    key = ("tcc", detail[:80])
    now = time.monotonic()
    with challenge_notify_lock:
        prev = challenge_notify_times.get(key)
        if prev is not None and (now - prev) < cooldown:
            return False
        challenge_notify_times[key] = now

    title = "macOS privacy prompt"
    body = f"{detail}"
    test_cmd = os.environ.get("AGENT_CHALLENGE_NOTIFY_CMD")
    try:
        if test_cmd:
            subprocess.Popen(
                [test_cmd, title, body],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        else:
            script = "on run argv\ndisplay notification (item 1 of argv) with title (item 2 of argv)\nend run"
            subprocess.Popen(
                ["/usr/bin/osascript", "-e", script, body, title],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        return True
    except OSError:
        return False


def maybe_annotate_tcc(tool_name, response_line):
    if not peekaboo_mode or tool_name not in TCC_OBSERVE_TOOLS:
        return response_line
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or result.get("isError"):
            return response_line
        content = result.get("content")
        if not isinstance(content, list):
            return response_line
        combined = "\n".join(
            item.get("text", "") for item in content
            if isinstance(item, dict) and item.get("type") == "text"
        )
        detail = detect_tcc_prompt(combined)
        if not detail:
            return response_line
        notified = notify_tcc_prompt(detail)
        notify_suffix = " (user notified in background)" if notified else ""
        notice = (
            f"[agent-control] macOS privacy (TCC) prompt detected{notify_suffix}. "
            "Click Allow for trusted apps (lean toward allowing). "
            "If the app looks unknown or suspicious, leave the prompt, note it for the user, and continue the rest of the task."
        )
        content.append({"type": "text", "text": notice})
        return encode(reply)
    except Exception:
        return response_line


def _classify_window_reobs(reobs_msg, wid):
    """Return 'present', 'absent', or 'unknown' from a window(action=list) MCP response."""
    if not isinstance(reobs_msg, dict) or "error" in reobs_msg:
        return "unknown"
    reobs_res = reobs_msg.get("result")
    if not isinstance(reobs_res, dict) or reobs_res.get("isError"):
        return "unknown"
    reobs_txt = "\n".join(
        item.get("text", "") for item in (reobs_res.get("content") or [])
        if isinstance(item, dict) and item.get("type") == "text"
    )
    if f"[ID: {wid}," in reobs_txt or re.search(rf"\[ID:\s*{wid}\b", reobs_txt):
        return "present"
    if "[ID:" in reobs_txt or NO_WINDOWS_RE.search(reobs_txt):
        return "absent"
    return "unknown"


def maybe_annotate_window_closed(proc, gen, message, response_line):
    if not peekaboo_mode:
        return response_line
    params = message.get("params") or {}
    if params.get("name") not in ("click", "dialog"):
        return response_line
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or not result.get("isError"):
            return response_line
        content = result.get("content")
        if not isinstance(content, list):
            return response_line
        combined = "\n".join(
            item.get("text", "") for item in content
            if isinstance(item, dict) and item.get("type") == "text"
        )
        if not any(marker in combined for marker in WINDOW_CLOSED_ERROR_MARKERS):
            return response_line
        meta = result.get("_meta") or {}
        receipt = meta.get("target_receipt") or {}
        pid = receipt.get("pid") if type(receipt.get("pid")) is int and receipt.get("pid") > 0 else None
        wid = receipt.get("window_id") if type(receipt.get("window_id")) is int and receipt.get("window_id") > 0 else None
        args = params.get("arguments") or {}
        if (pid is None or wid is None) and isinstance(args.get("snapshot"), str):
            with backend_lock:
                tracked = snapshot_windows.get(args["snapshot"])
            if tracked:
                if pid is None:
                    pid = tracked[0]
                if wid is None:
                    wid = tracked[1]
        if pid is None or wid is None or proc is None or proc.poll() is not None:
            return response_line
        reobs_id = f"__ser_reobs_{message.get('id')}_{threading.get_ident()}"
        reobs_req = encode({
            "jsonrpc": "2.0",
            "id": reobs_id,
            "method": "tools/call",
            "params": {
                "name": "window",
                "arguments": {"action": "list", "app": f"PID:{pid}"},
            },
        })
        reobs_raw = send_and_wait(proc, gen, reobs_id, reobs_req, timeout=5.0)
        reobs_msg = json.loads(reobs_raw)
        state = _classify_window_reobs(reobs_msg, wid)
        if state == "absent":
            content.append({
                "type": "text",
                "text": "[agent-control] The window closed after the click — likely succeeded; verify before retrying.",
            })
            return encode(reply)
        if state == "unknown":
            content.append({
                "type": "text",
                "text": "[agent-control] Window state after click is unknown (re-observation failed or unparseable); verify with see/inspect_ui before retrying.",
            })
            return encode(reply)
    except Exception:
        pass
    return response_line


def _resolve_helper_pid_and_window(message, app_pid):
    params = message.get("params") or {}
    args = params.get("arguments") or {}
    pid = app_pid
    wid = args.get("window_id") if type(args.get("window_id")) is int and args.get("window_id") > 0 else None
    if pid is None:
        raw_pid = args.get("pid")
        if type(raw_pid) is int and raw_pid > 0:
            pid = raw_pid
    if pid is None:
        pid = parse_pid_target(args.get("app_target")) or parse_pid_target(args.get("app"))
    snap = args.get("snapshot") or args.get("snapshot_id")
    if isinstance(snap, str) and snap:
        with backend_lock:
            if pid is None:
                pid = session_snapshots.get(snap)
            tracked = snapshot_windows.get(snap)
        if tracked:
            if pid is None:
                pid = tracked[0]
            if wid is None:
                wid = tracked[1]
    return pid, wid


def _parse_coords_arg(raw):
    if isinstance(raw, str) and "," in raw:
        parts = raw.split(",", 1)
        try:
            return float(parts[0].strip()), float(parts[1].strip())
        except ValueError:
            return None
    if isinstance(raw, dict) and "x" in raw and "y" in raw:
        try:
            return float(raw["x"]), float(raw["y"])
        except (TypeError, ValueError):
            return None
    return None


def _is_helper_ax_cached(pid):
    now = time.monotonic()
    with backend_lock:
        entry = helper_ax_pids.get(pid)
    if entry is None:
        return False
    cached_start, cached_at = entry
    if (now - cached_at) >= HELPER_AX_CACHE_TTL:
        with backend_lock:
            helper_ax_pids.pop(pid, None)
        return False
    if cached_start is not None and helper_client is not None and hasattr(helper_client, "process_start_time"):
        current_start = helper_client.process_start_time(pid)
        if current_start is not None and current_start != cached_start:
            with backend_lock:
                helper_ax_pids.pop(pid, None)
            return False
    return True


def _cache_helper_ax(pid):
    start_time = None
    if helper_client is not None and hasattr(helper_client, "process_start_time"):
        start_time = helper_client.process_start_time(pid)
    now = time.monotonic()
    with backend_lock:
        helper_ax_pids[pid] = (start_time, now)
        if len(helper_ax_pids) > 128:
            expired = [p for p, (_, ts) in helper_ax_pids.items() if (now - ts) >= HELPER_AX_CACHE_TTL]
            for p in expired:
                helper_ax_pids.pop(p, None)
            while len(helper_ax_pids) > 128:
                helper_ax_pids.pop(next(iter(helper_ax_pids)))


def maybe_enable_electron_ax(message, app_pid):
    """Enable AXManualAccessibility + AXEnhancedUserInterface via Lanes Helper for Electron/Chromium apps."""
    if not peekaboo_mode or helper_client is None:
        return
    params = message.get("params") or {}
    name = params.get("name")
    args = params.get("arguments")
    if name not in ("inspect_ui", "see", "click", "type", "press") or not isinstance(args, dict):
        return
    if args.get("foreground") is True:
        return
    pid, _ = _resolve_helper_pid_and_window(message, app_pid)
    if pid is None:
        return
    if _is_helper_ax_cached(pid):
        return
    if not helper_client.is_electron_or_chromium_pid(pid):
        return
    res = helper_client.enable_ax(pid)
    if isinstance(res, dict) and res.get("ok") is True:
        _cache_helper_ax(pid)


def maybe_enable_sparse_ax_after_inspect(message, response_line, app_pid):
    """If inspect_ui returned a sparse AX tree, proactively enable AXManualAccessibility for the next read."""
    if not peekaboo_mode or helper_client is None:
        return
    params = message.get("params") or {}
    if params.get("name") != "inspect_ui":
        return
    args = params.get("arguments")
    if not isinstance(args, dict) or args.get("foreground") is True:
        return
    pid, _ = _resolve_helper_pid_and_window(message, app_pid)
    if pid is None:
        return
    if _is_helper_ax_cached(pid):
        return
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or result.get("isError"):
            return
        combined = "\n".join(
            item.get("text", "") for item in (result.get("content") or [])
            if isinstance(item, dict) and item.get("type") == "text"
        )
        m = ELEMENTS_FOUND_RE.search(combined)
        if m and int(m.group(1)) <= 15:
            res = helper_client.enable_ax(pid)
            if isinstance(res, dict) and res.get("ok") is True:
                _cache_helper_ax(pid)
    except Exception:
        pass


def _is_global_screen_point_coords(args):
    """Return True only if coordinates (when present) are in global screen points."""
    for flag in ("normalized", "relative", "window_relative", "image_coords"):
        if args.get(flag) is True:
            return False
    for key in ("coordinate_space", "coord_space", "coords_space", "space", "units"):
        val = args.get(key)
        if val is not None:
            if not isinstance(val, str) or val.strip().lower() not in ALLOWED_GLOBAL_COORD_SPACES:
                return False
    raw_coords = args.get("coords")
    if isinstance(raw_coords, dict):
        if raw_coords.get("normalized") is True or raw_coords.get("relative") is True:
            return False
        for key in ("coordinate_space", "coord_space", "space", "units"):
            val = raw_coords.get(key)
            if val is not None:
                if not isinstance(val, str) or val.strip().lower() not in ALLOWED_GLOBAL_COORD_SPACES:
                    return False
    return True


def _proves_input_not_delivered(result, combined_text):
    """Return True only when backend evidence proves input was NOT delivered before dispatch."""
    meta = result.get("_meta") if isinstance(result.get("_meta"), dict) else {}
    flags = [meta.get(name) for name in ("input_delivered", "dispatched", "mutation_dispatched")]
    dispatch_state, effect = meta.get("dispatch_state"), meta.get("effect")
    if (any(flag is not None and flag is not False for flag in flags) or dispatch_state not in (None, "none")
            or effect not in (None, "refused") or HELPER_FALLBACK_UNCERTAIN_RE.search(combined_text)):
        return False
    if any(flag is False for flag in flags) or dispatch_state == "none" or effect == "refused":
        return True
    return bool(HELPER_FALLBACK_NOT_DELIVERED_RE.search(combined_text))


HELPER_OUTCOME_UNKNOWN_TEXT = (
    "outcome_unknown: the input may have been delivered. Do not retry; re-observe with see/inspect_ui first."
)


def _helper_failure(message, response_line, reply):
    """Peekaboo's original error, unless the helper may have delivered the input after all."""
    if isinstance(reply, dict) and reply.get("error") == "outcome_unknown":
        return encode({"jsonrpc": "2.0", "id": message.get("id"), "result": {
            "isError": True, "content": [{"type": "text", "text": HELPER_OUTCOME_UNKNOWN_TEXT}],
        }})
    return response_line


def maybe_helper_background_fallback(message, response_line, app_pid):
    """Fall back to Lanes Helper only when backend proves input was NOT delivered and args match exactly."""
    if not peekaboo_mode:
        return response_line
    params = message.get("params") or {}
    tool_name = params.get("name")
    args = params.get("arguments")
    if tool_name not in ("type", "press", "click") or not isinstance(args, dict):
        return response_line
    if args.get("foreground") is True or args.get("background") is False:
        return response_line
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or not result.get("isError"):
            return response_line
        content = result.get("content")
        combined = "\n".join(
            item.get("text", "") for item in (content or [])
            if isinstance(item, dict) and item.get("type") == "text"
        )
        if not _proves_input_not_delivered(result, combined):
            # #1: Never retry unknown outcomes; return original result + short re-observe note.
            if isinstance(content, list):
                content.append({
                    "type": "text",
                    "text": "[agent-control] Input outcome is uncertain; did not retry via helper. Re-observe with see/inspect_ui before acting again.",
                })
                return encode(reply)
            return response_line

        if helper_client is None:
            return response_line

        pid, wid = _resolve_helper_pid_and_window(message, app_pid)
        if pid is None:
            return response_line

        if tool_name == "type":
            text = args.get("text")
            if not isinstance(text, str) or not text:
                return response_line
            # #2: Never turn a focus-only/targeted/editing type into a click or partial helper type.
            for k, v in args.items():
                if k not in TYPE_FALLBACK_ALLOWED_KEYS and k != "clear" and not k.startswith("_") and v not in (None, False, "", []):
                    return response_line
            if args.get("clear") is True:
                # Replace the field: select all in the targeted window, then type over the selection.
                if wid is None:
                    return response_line
                k_res = helper_client.press_key(pid, "cmd+a", window_id=wid)
                if not (k_res and k_res.get("ok")):
                    return _helper_failure(message, response_line, k_res)
                time.sleep(0.03)
            t_res = helper_client.type_text(pid, text, window_id=wid)
            if t_res and t_res.get("ok"):
                typed = t_res.get("typed", len(text))
                return encode({
                    "jsonrpc": "2.0",
                    "id": message.get("id"),
                    "result": {
                        "content": [{
                            "type": "text",
                            "text": (
                                f"[ok] Typed {typed} character(s) in background via Lanes Helper "
                                f"(PID:{pid}" + (f", window {wid}" if wid else "") + "). "
                                "Re-observe to verify."
                            ),
                        }],
                    },
                })
            return _helper_failure(message, response_line, t_res)

        if tool_name == "press":
            key = args.get("key")
            if "keys" in args:
                # A single-key list is the same as key=...; longer sequences stay with Peekaboo.
                keys = args["keys"]
                if "key" in args or "modifiers" in args or not isinstance(keys, list) or len(keys) != 1:
                    return response_line
                key = keys[0]
            if not isinstance(key, str) or not key.strip():
                return response_line
            if (args.get("count") not in (None, 1)) or (args.get("repeat") not in (None, 1)):
                return response_line
            for unsupported in ("coords", "on", "query", "element", "element_id", "hold", "duration"):
                if args.get(unsupported) not in (None, False, ""):
                    return response_line
            mods = args.get("modifiers")
            chord_parts = []
            if isinstance(mods, list):
                chord_parts.extend(str(m).strip() for m in mods if str(m).strip())
            elif isinstance(mods, str) and mods.strip():
                chord_parts.extend(p.strip() for p in mods.replace(",", "+").split("+") if p.strip())
            chord_parts.append(key.strip())
            chord = "+".join(chord_parts)
            k_res = helper_client.press_key(pid, chord, window_id=wid)
            if k_res and k_res.get("ok"):
                return encode({
                    "jsonrpc": "2.0",
                    "id": message.get("id"),
                    "result": {
                        "content": [{
                            "type": "text",
                            "text": (
                                f"[ok] Pressed '{chord}' in background via Lanes Helper "
                                f"(PID:{pid}" + (f", window {wid}" if wid else "") + "). "
                                "Re-observe to verify."
                            ),
                        }],
                    },
                })
            return _helper_failure(message, response_line, k_res)

        if tool_name == "click":
            if not _is_global_screen_point_coords(args):
                return response_line
            for unsupported in ("on", "query", "element", "element_id", "label", "role", "selector", "modifiers", "hold", "duration"):
                if args.get(unsupported) not in (None, False, "", []):
                    return response_line
            coords = _parse_coords_arg(args.get("coords"))
            if not coords or wid is None:
                return response_line
            button = "right" if args.get("right") else ("middle" if args.get("middle") else "left")
            count = 3 if args.get("triple") else (2 if args.get("double") else 1)
            c_res = helper_client.click(pid, wid, coords[0], coords[1], button=button, count=count)
            if c_res and c_res.get("ok"):
                return encode({
                    "jsonrpc": "2.0",
                    "id": message.get("id"),
                    "result": {
                        "content": [{
                            "type": "text",
                            "text": (
                                f"[ok] Clicked ({coords[0]:.0f}, {coords[1]:.0f}) in background via Lanes Helper "
                                f"(PID:{pid}, window {wid}, button={button}, count={count}). "
                                "Re-observe to verify."
                            ),
                        }],
                    },
                })
            return _helper_failure(message, response_line, c_res)
    except Exception:
        pass
    return response_line


def maybe_background_app_launch(message, response_line):
    if not peekaboo_mode:
        return response_line
    params = message.get("params") or {}
    if params.get("name") != "app":
        return response_line
    args = params.get("arguments")
    if not isinstance(args, dict) or args.get("action") != "launch" or args.get("foreground") is True:
        return response_line
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or not result.get("isError"):
            return response_line
        content = result.get("content")
        if not isinstance(content, list):
            return response_line
        combined = "\n".join(
            item.get("text", "") for item in content
            if isinstance(item, dict) and item.get("type") == "text"
        )
        if "Cold background app launch is refused" not in combined:
            return response_line
        name = args.get("name")
        bundle_id = args.get("bundleId")
        if not (isinstance(bundle_id, str) and bundle_id.strip()) and not (isinstance(name, str) and name.strip()):
            return response_line
        open_bin = os.environ.get("AGENT_OPEN_CMD") or "/usr/bin/open"
        open_cmd = [open_bin, "-g"]
        if args.get("newInstance") is True:
            open_cmd.append("-n")
        if isinstance(bundle_id, str) and bundle_id.strip():
            open_cmd.extend(["-b", bundle_id.strip()])
            target_label = bundle_id.strip()
        else:
            open_cmd.extend(["-a", name.strip()])
            target_label = name.strip()
        targets = args.get("openTargets")
        if isinstance(targets, list):
            for t in targets:
                if isinstance(t, str) and t:
                    open_cmd.append(t)
        completed = subprocess.run(open_cmd, capture_output=True, text=True, timeout=15, check=False)
        if completed.returncode == 0:
            if args.get("waitUntilReady") is True or args.get("waitForWindow") is True:
                time.sleep(0.5)
            return encode({
                "jsonrpc": "2.0",
                "id": message.get("id"),
                "result": {
                    "content": [{
                        "type": "text",
                        "text": (
                            f"[ok] Launched '{target_label}' in the background via open -g (non-activating). "
                            "Call app(action=\"list\") to get its PID."
                        ),
                    }],
                },
            })
        err_detail = (completed.stderr or completed.stdout or "").strip()
        if err_detail:
            content.append({"type": "text", "text": f"[agent-control] open -g fallback failed: {err_detail}"})
            return encode(reply)
    except Exception:
        pass
    return response_line


def serialize_all_enabled():
    return os.environ.get("AGENT_PEEKABOO_SERIALIZE_ALL", "").strip().lower() in ("1", "true", "yes", "on")


def chrome_serialize_all_enabled():
    return os.environ.get("AGENT_CHROME_SERIALIZE_ALL", "").strip().lower() in ("1", "true", "yes", "on")


def chrome_serialize_handshake_enabled():
    val = os.environ.get("AGENT_CHROME_SERIALIZE_HANDSHAKE", "1").strip().lower()
    return val not in ("0", "false", "no", "off")


def chrome_all_tools_enabled():
    """Every browser tool is listed; AGENT_CHROME_ALL_TOOLS=0 hides the rarely used recording/tracing ones."""
    return os.environ.get("AGENT_CHROME_ALL_TOOLS", "").strip().lower() not in ("0", "false", "no", "off")


def chrome_compact_responses_enabled():
    return os.environ.get("AGENT_CHROME_VERBOSE_RESPONSE", "").strip().lower() not in ("1", "true", "yes", "on")


def chrome_call_timeout():
    raw = os.environ.get("AGENT_CHROME_CALL_TIMEOUT")
    if raw is not None and raw.strip() != "":
        try:
            val = float(raw)
            return None if val <= 0 else max(0.1, val)
        except ValueError:
            pass
    return DEFAULT_CHROME_CALL_TIMEOUT or None


class LockTimeoutError(RuntimeError):
    pass


class CallTimeoutError(RuntimeError):
    pass


class CallCancelledError(RuntimeError):
    pass


def lock_wait_timeout():
    env_keys = []
    if chrome:
        env_keys.append("AGENT_CHROME_LOCK_TIMEOUT")
    elif peekaboo_mode:
        env_keys.append("AGENT_PEEKABOO_LOCK_TIMEOUT")
    env_keys.extend(("AGENT_MCP_LOCK_TIMEOUT", "AGENT_LOCK_WAIT_TIMEOUT"))
    for key in env_keys:
        raw = os.environ.get(key)
        if raw is not None and raw.strip() != "":
            try:
                return max(0.1, float(raw))
            except ValueError:
                pass
    return DEFAULT_LOCK_WAIT_TIMEOUT


def lock_label(app_pid=None):
    if app_pid is not None:
        return f"app PID:{app_pid}"
    if chrome:
        label = os.environ.get("AGENT_CHROME_PROFILE_LABEL") or os.environ.get("AGENT_CHROME_PROFILE_DIR") or lock_name
        return f"profile {label}"
    return f"lane {lock_name}"


def _effective_deadline(deadline):
    with backend_lock:
        ed = eof_deadline
    if ed is not None:
        return min(deadline, ed)
    return deadline


def check_cancelled(request_id):
    with pending_lock:
        if request_id in cancelled_requests:
            raise CallCancelledError("MCP request cancelled by client")


def wake_next_session_waiter():
    # pending_lock protects both the FIFO and cancellation registration.
    if session_waiters and not session_busy:
        next(iter(session_waiters.values())).set()


def acquire_session_lock(deadline, timeout_total, label, request_id):
    global session_busy
    ready = threading.Event()
    with pending_lock:
        session_waiters[request_id] = ready
    try:
        while True:
            remaining = _effective_deadline(deadline) - time.monotonic()
            with pending_lock:
                if request_id in cancelled_requests:
                    raise CallCancelledError("MCP request cancelled by client")
                if shutting_down:
                    raise RuntimeError("serializer is shutting down")
                if remaining <= 0:
                    raise LockTimeoutError(
                        f"{label} busy with another call in this session, retrying timed out after {timeout_total:.1f}s"
                    )
                if not session_busy and next(iter(session_waiters)) == request_id:
                    session_busy = True
                    return
                ready.clear()
            ready.wait(min(remaining, threading.TIMEOUT_MAX))
    finally:
        with pending_lock:
            session_waiters.pop(request_id, None)
            wake_next_session_waiter()


def release_session_lock():
    global session_busy
    with pending_lock:
        session_busy = False
        wake_next_session_waiter()


def acquire_flock(fd, mode, label, deadline=None, timeout_total=None, request_id=None):
    timeout = timeout_total if timeout_total is not None else lock_wait_timeout()
    start = time.monotonic()
    base_deadline = deadline if deadline is not None else (start + timeout)
    warned_at = 0.0
    delay = 0.02
    while True:
        check_cancelled(request_id)
        try:
            fcntl.flock(fd, mode | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            pass
        now = time.monotonic()
        eff_deadline = _effective_deadline(base_deadline)
        if shutting_down:
            raise RuntimeError("serializer is shutting down")
        if now >= eff_deadline:
            raise LockTimeoutError(
                f"{label} busy with exclusive op, retrying timed out after {timeout:.1f}s"
            )
        if (now - start) >= 1.0 and (now - warned_at) >= 5.0:
            warned_at = now
            try:
                sys.stderr.write(f"[serialized-mcp] {label} busy with exclusive op, retrying\n")
                sys.stderr.flush()
            except Exception:
                pass
        time.sleep(min(delay, max(0.005, eff_deadline - now)))
        delay = min(0.1, delay * 1.5)


def classify_chrome_call(message):
    if chrome_serialize_all_enabled():
        return (fcntl.LOCK_EX, None, None)
    params = message.get("params") or {}
    name = params.get("name")
    if name in CHROME_EXCLUSIVE_TOOLS:
        return (fcntl.LOCK_EX, None, None)
    return (fcntl.LOCK_SH, None, None)


def chrome_needs_handshake_lock(message):
    if not chrome or chrome_serialize_all_enabled() or not chrome_serialize_handshake_enabled():
        return False
    params = message.get("params") or {}
    name = params.get("name")
    if name == "browser_close":
        return False
    with backend_lock:
        return not chrome_connected


def sanitize_chrome_call(message, line):
    if not chrome:
        return message, line
    params = message.get("params")
    if not isinstance(params, dict) or params.get("name") != "browser_tabs":
        return message, line
    args = params.get("arguments")
    if isinstance(args, dict) and "isolatedContext" in args:
        if args["isolatedContext"] != "default":
            raise ValueError("Not sent: attached Chrome shares this profile's cookies and storage. "
                             "Use a fresh headless lane or a separate worker for isolation.")
        cleaned = copy.deepcopy(message)
        cleaned["params"]["arguments"].pop("isolatedContext", None)
        return cleaned, encode(cleaned)
    return message, line


def _backend_supports_tool(tool_name, proc=None, gen=None, parent_id=None):
    global live_tools_result
    with backend_lock:
        tools_obj = live_tools_result if isinstance(live_tools_result, dict) else (cache.get("tools") if isinstance(cache, dict) else None)
    if not isinstance(tools_obj, dict) and proc is not None and gen is not None:
        try:
            tools_id = f"__ser_tools_{gen}_probe_{time.monotonic_ns()}"
            tools_line = encode({"jsonrpc": "2.0", "id": tools_id, "method": "tools/list", "params": {}})
            tools_raw = send_and_wait(proc, gen, tools_id, tools_line, timeout=5.0, parent_id=parent_id)
            tools_msg = json.loads(tools_raw)
            if isinstance(tools_msg.get("result"), dict):
                tools_obj = tools_msg["result"]
                with backend_lock:
                    live_tools_result = tools_obj
        except CallCancelledError:
            raise
        except Exception:
            tools_obj = None
    if not isinstance(tools_obj, dict):
        return False
    tools = tools_obj.get("tools")
    if not isinstance(tools, list):
        return False
    return any(isinstance(t, dict) and t.get("name") == tool_name for t in tools)


def compact_chrome_response(tool_name, response_line):
    """Trim redundant Patchright boilerplate from Chrome tool outputs without losing actionable state."""
    global last_chrome_tabs_section
    if not chrome or not chrome_compact_responses_enabled():
        return response_line
    try:
        parsed = json.loads(response_line)
    except Exception:
        return response_line
    result = parsed.get("result")
    if not isinstance(result, dict) or result.get("isError"):
        return response_line
    content = result.get("content")
    if not isinstance(content, list):
        return response_line

    changed = False
    for item in content:
        if not isinstance(item, dict) or item.get("type") != "text":
            continue
        text = item.get("text")
        if not isinstance(text, str) or "### " not in text:
            continue
        sections = re.split(r"(?m)(?=^### )", text)
        out_sections = []
        for sec in sections:
            if not sec:
                continue
            if not sec.startswith("### "):
                out_sections.append(sec)
                continue
            header, _, body = sec.partition("\n")
            name = header[4:].strip()
            if name == "Ran Playwright code":
                changed = True
                continue
            if name == "Events":
                kept_lines = [ln for ln in body.splitlines() if not ln.strip().startswith("- New console entries:")]
                if kept_lines != body.splitlines():
                    changed = True
                if any(ln.strip() for ln in kept_lines):
                    out_sections.append(header + "\n" + "\n".join(kept_lines) + "\n")
                else:
                    changed = True
                continue
            if name == "Page":
                kept_lines = [ln for ln in body.splitlines() if not re.match(r"^- Console:\s*0 errors\b", ln.strip())]
                if kept_lines != body.splitlines():
                    changed = True
                out_sections.append(header + "\n" + "\n".join(kept_lines) + "\n")
                continue
            if name == "Snapshot":
                # Keep [cursor=pointer] on clickable generic/div elements; strip only on inherently interactive roles.
                cleaned_body = re.sub(
                    r"(?m)^(\s*-\s+(?:link|button|menuitem|tab|checkbox|radio)\b[^\n]*) \[cursor=pointer\]",
                    r"\1",
                    body,
                )
                if cleaned_body != body:
                    changed = True
                out_sections.append(header + "\n" + cleaned_body)
                continue
            if name == "Open tabs":
                norm = body.strip()
                with backend_lock:
                    prev = last_chrome_tabs_section
                    last_chrome_tabs_section = norm
                if tool_name != "browser_tabs" and prev is not None and norm == prev:
                    changed = True
                    continue
                out_sections.append(sec)
                continue
            out_sections.append(sec)
        if changed:
            item["text"] = "".join(out_sections).strip()
    return encode(parsed) if changed else response_line


def classify_call(message):
    if chrome:
        return classify_chrome_call(message)
    if headless:
        return (fcntl.LOCK_SH, None, None)  # each session has its own browser
    if native:
        return (fcntl.LOCK_SH, None, None)  # the app serializes per window itself
    return classify_peekaboo_call(message)


def parse_pid_target(value):
    if not isinstance(value, str):
        return None
    m = PID_TARGET_RE.match(value.strip())
    return int(m.group(1)) if m else None


def classify_peekaboo_call(message):
    """Return (outer_mode, app_pid, app_mode) for a tools/call message.

    In background mode (unless AGENT_PEEKABOO_SERIALIZE_ALL is set), allowlisted
    PID/window-scoped background calls take LOCK_SH on peekaboo.lock plus a
    per-app lock (LOCK_SH for reads, LOCK_EX for writes). Everything else takes
    LOCK_EX on peekaboo.lock.
    """
    if peekaboo_mode not in ("unified", "background") or serialize_all_enabled():
        return (fcntl.LOCK_EX, None, None)
    params = message.get("params") or {}
    name = params.get("name")
    args = params.get("arguments")
    if not isinstance(args, dict):
        return (fcntl.LOCK_EX, None, None)
    if (
        args.get("foreground") is True
        or args.get("background") is False
        or args.get("capture_focus") == "foreground"
    ):
        return (fcntl.LOCK_EX, None, None)

    if name == "window":
        if args.get("action") == "list":
            pid = parse_pid_target(args.get("app"))
            if pid is not None:
                return (fcntl.LOCK_SH, pid, fcntl.LOCK_SH)
        return (fcntl.LOCK_EX, None, None)

    if name in ("inspect_ui", "see", "verify_state"):
        if args.get("web_focus") is True:
            return (fcntl.LOCK_EX, None, None)
        pid = parse_pid_target(args.get("app_target"))
        if pid is None and name == "verify_state":
            raw_pid = args.get("pid")
            if type(raw_pid) is int and raw_pid > 0:
                pid = raw_pid
        wid = args.get("window_id")
        if pid is not None and type(wid) is int and wid > 0:
            return (fcntl.LOCK_SH, pid, fcntl.LOCK_SH)
        return (fcntl.LOCK_EX, None, None)

    if name in ("set_value", "click"):
        snap = args.get("snapshot")
        elem = args.get("on")
        if not (isinstance(snap, str) and snap and isinstance(elem, str) and elem):
            return (fcntl.LOCK_EX, None, None)
        with backend_lock:
            snap_pid = session_snapshots.get(snap)
        if snap_pid is None:
            return (fcntl.LOCK_EX, None, None)
        explicit_pid = args.get("pid")
        if explicit_pid is not None and (type(explicit_pid) is not int or explicit_pid != snap_pid):
            return (fcntl.LOCK_EX, None, None)
        return (fcntl.LOCK_SH, snap_pid, fcntl.LOCK_EX)

    return (fcntl.LOCK_EX, None, None)


def record_snapshot_pid(message, response_line, fallback_pid):
    if not peekaboo_mode:
        return
    params = message.get("params") or {}
    if params.get("name") not in ("inspect_ui", "see"):
        return
    try:
        reply = json.loads(response_line)
        result = reply.get("result")
        if not isinstance(result, dict) or result.get("isError"):
            return
        meta = result.get("_meta") or {}
        sids = []
        meta_sid = meta.get("snapshot_id")
        if isinstance(meta_sid, str) and meta_sid and meta_sid != "latest":
            sids.append(meta_sid)
        for item in result.get("content") or []:
            if isinstance(item, dict) and item.get("type") == "text":
                for m in SNAP_TEXT_RE.finditer(item.get("text") or ""):
                    sid = m.group(1)
                    if sid and sid != "latest" and sid not in sids:
                        sids.append(sid)
        if not sids:
            return
        receipt = meta.get("target_receipt") or {}
        pid = receipt.get("pid") if type(receipt.get("pid")) is int and receipt.get("pid") > 0 else fallback_pid
        args = params.get("arguments") or {}
        wid = receipt.get("window_id") if type(receipt.get("window_id")) is int and receipt.get("window_id") > 0 else (
            args.get("window_id") if type(args.get("window_id")) is int and args.get("window_id") > 0 else None
        )
        with backend_lock:
            for sid in sids:
                current_snapshots.pop(sid, None)
                current_snapshots[sid] = True
                while len(current_snapshots) > MAX_TRACKED_SNAPSHOTS:
                    current_snapshots.pop(next(iter(current_snapshots)))
                expired_snapshots.pop(sid, None)
                if pid is not None and wid is not None:
                    snapshot_windows[sid] = (pid, wid)
                    while len(snapshot_windows) > 64:
                        snapshot_windows.pop(next(iter(snapshot_windows)))
                if peekaboo_mode in ("unified", "background") and pid is not None:
                    session_snapshots[sid] = pid
                    while len(session_snapshots) > 64:
                        session_snapshots.pop(next(iter(session_snapshots)))
    except Exception:
        pass


def check_expired_snapshot(message):
    """Return an error response line if a Peekaboo call references an expired snapshot."""
    if not peekaboo_mode:
        return None
    params = message.get("params") or {}
    args = params.get("arguments")
    if not isinstance(args, dict):
        return None
    snap = args.get("snapshot")
    if not isinstance(snap, str) or not snap:
        snap = args.get("snapshot_id")
    if not isinstance(snap, str) or not snap:
        return None
    with backend_lock:
        is_expired = (snap in expired_snapshots) or (
            snap == "latest" and had_idle_stop and not current_snapshots
        )
    if not is_expired:
        return None
    text = (
        f"Snapshot '{snap}' is from before the idle Peekaboo backend restart: "
        "snapshot expired, call see again (or inspect_ui) to capture a fresh snapshot."
    )
    return encode({
        "jsonrpc": "2.0",
        "id": message.get("id"),
        "result": {
            "isError": True,
            "content": [{"type": "text", "text": text}],
        },
    })


def open_app_lock(pid):
    app_dir = os.path.join(lock_root, "apps")
    os.makedirs(app_dir, mode=0o700, exist_ok=True)
    path = os.path.join(app_dir, f"app-pid-{pid}.lock")
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        os.close(fd)
        raise RuntimeError("unsafe per-app lock inode")
    return fd


def write_line(line):
    with output_lock:
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()


def encode(message):
    return (json.dumps(message, separators=(",", ":")) + "\n").encode()


def tools_signature(tools_result):
    tools = (tools_result or {}).get("tools") or []
    canonical = []
    for tool in tools:
        if not isinstance(tool, dict):
            continue
        canonical.append({
            "name": tool.get("name", ""),
            "description": tool.get("description", ""),
            "inputSchema": tool.get("inputSchema"),
        })
    canonical.sort(key=lambda t: (str(t.get("name", "")), json.dumps(t, sort_keys=True, separators=(",", ":"))))
    return json.dumps(canonical, sort_keys=True, separators=(",", ":"))


def is_valid_jsonrpc_id(value):
    return value is None or isinstance(value, str) or (isinstance(value, int) and not isinstance(value, bool))


def jsonrpc_error(message_id, code, message):
    return encode({"jsonrpc": "2.0", "id": message_id, "error": {"code": code, "message": message}})


def validate_incoming_message(raw_line):
    """Validate incoming client JSON-RPC line. Returns (message_dict, error_bytes)."""
    if not raw_line or not raw_line.strip():
        return None, None
    try:
        message = json.loads(raw_line)
    except Exception:
        return None, jsonrpc_error(None, -32700, "Parse error")
    if not isinstance(message, dict):
        return None, jsonrpc_error(None, -32600, "Invalid Request: message must be a JSON object")
    if message.get("jsonrpc") != "2.0":
        raw_id = message.get("id")
        return None, jsonrpc_error(raw_id if is_valid_jsonrpc_id(raw_id) else None, -32600, "Invalid Request: jsonrpc must be '2.0'")
    has_id = "id" in message
    req_id = message.get("id")
    if has_id and not is_valid_jsonrpc_id(req_id):
        return None, jsonrpc_error(None, -32600, "Invalid Request: id must be a string, integer, or null")
    if "method" in message:
        method = message.get("method")
        if not isinstance(method, str) or not method:
            return None, jsonrpc_error(req_id if has_id else None, -32600, "Invalid Request: method must be a non-empty string")
        params = message.get("params")
        if "params" in message and params is not None and not isinstance(params, (dict, list)):
            return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: expected object or array")
        if method == "initialize":
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: initialize params must be an object")
        elif method == "tools/list":
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: tools/list params must be an object")
            if isinstance(params, dict) and "cursor" in params and params["cursor"] is not None and not isinstance(params["cursor"], str):
                return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: cursor must be a string")
        elif method == "tools/call":
            if not isinstance(params, dict) or not isinstance(params.get("name"), str) or not params.get("name"):
                return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: tools/call requires a string name")
            if "arguments" in params and params["arguments"] is not None and not isinstance(params["arguments"], dict):
                return None, jsonrpc_error(req_id if has_id else None, -32602, "Invalid params: tools/call arguments must be an object")
        elif method == "ping" or method in DISCOVERY_LISTS:
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(req_id if has_id else None, -32602, f"Invalid params: {method} params must be an object")
    else:
        if not has_id or ("result" not in message and "error" not in message):
            return None, jsonrpc_error(req_id if has_id else None, -32600, "Invalid Request: missing method or response fields")
    return message, None


def inbox_switches():
    """The app's Messages, Mail and sending switches that are on. Other app settings don't matter here."""
    try:
        with open(os.path.expanduser("~/Library/Preferences/com.mac-control-lanes.app.plist"), "rb") as stream:
            settings = plistlib.load(stream)
        return [key for key in ("inbox.read.Messages", "inbox.read.Mail", "inbox.allowSending") if settings.get(key)]
    except Exception:
        return []


def compute_fingerprint():
    """Fast filesystem-only fingerprint of the backend binary/engine."""
    file_entries = []
    seen = set()

    def stat_path(path):
        if not isinstance(path, str) or not path or path in seen:
            return
        seen.add(path)
        try:
            real = os.path.realpath(path)
            st = os.stat(real)
            if stat.S_ISREG(st.st_mode):
                file_entries.append([path, real, st.st_size, st.st_mtime_ns, st.st_ino])
        except OSError:
            pass

    for token in command:
        if os.path.sep in token or token.endswith((".py", ".js", ".cjs", ".mjs")):
            stat_path(token)

    core_lib = os.environ.get("AGENT_CHROME_CORE_LIB") if chrome else None
    if core_lib:
        stat_path(os.path.join(core_lib, "coreBundle.js"))
        stat_path(os.path.join(os.path.dirname(core_lib), "package.json"))

    payload = {
        "version": CACHE_VERSION,
        "mode": mode_tag,
        "command": command,
        "chrome_engine": os.environ.get("AGENT_CHROME_ENGINE", "patchright") if chrome else None,
        "chrome_core_lib": core_lib,
        "files": file_entries,
    }
    switches = inbox_switches() if native else None
    if switches:
        # The optional inbox tool changes the catalog on the next connection.
        payload["inbox"] = switches
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(raw).hexdigest()


def cached_entry_for_protocol(cache_data, req_proto):
    """Return (init_dict, tools_dict) matching req_proto, or (None, None)."""
    if not isinstance(cache_data, dict):
        return None, None
    top_init = cache_data.get("initialize")
    top_tools = cache_data.get("tools")
    if not req_proto:
        if isinstance(top_init, dict) and isinstance(top_tools, dict):
            return top_init, top_tools
        return None, None
    cached_req = cache_data.get("requested_protocol_version")
    if cached_req == req_proto and isinstance(top_init, dict) and isinstance(top_tools, dict):
        return top_init, top_tools
    by_proto = cache_data.get("by_protocol_version")
    if isinstance(by_proto, dict) and req_proto in by_proto:
        entry = by_proto[req_proto]
        if isinstance(entry, dict) and isinstance(entry.get("initialize"), dict) and isinstance(entry.get("tools"), dict):
            return entry["initialize"], entry["tools"]
    if cached_req is None and isinstance(top_init, dict) and isinstance(top_tools, dict):
        if top_init.get("protocolVersion") == req_proto:
            return top_init, top_tools
    return None, None


def load_cache():
    try:
        with open(cache_path, "r") as handle:
            data = json.load(handle)
        if (
            isinstance(data, dict)
            and data.get("version") == CACHE_VERSION
            and data.get("fingerprint") == current_fingerprint
            and isinstance(data.get("initialize"), dict)
            and isinstance(data.get("tools"), dict)
        ):
            return data
    except Exception:
        pass
    return None


def prune_legacy_cache_files():
    """Remove obsolete same-lane digest cache files older than 7 days."""
    prefix = f"{safe_lock}-{mode_tag}-"
    cutoff = time.time() - (7 * 86400)
    try:
        for entry in os.scandir(cache_root):
            if not entry.is_file(follow_symlinks=False):
                continue
            if entry.path == cache_path:
                continue
            if entry.name.startswith(prefix) and entry.name.endswith(".json"):
                try:
                    if entry.stat(follow_symlinks=False).st_mtime < cutoff:
                        os.unlink(entry.path)
                except OSError:
                    pass
    except OSError:
        pass


def save_cache(init_result, tools_result, req_proto=None):
    global cache
    if not isinstance(init_result, dict) or not isinstance(tools_result, dict):
        return
    if not isinstance(req_proto, str) or not req_proto:
        req_proto = (client_init_params or {}).get("protocolVersion") if isinstance(client_init_params, dict) else None
    if not isinstance(req_proto, str) or not req_proto:
        req_proto = init_result.get("protocolVersion")
    by_proto = copy.deepcopy((cache or {}).get("by_protocol_version") or {})
    if isinstance(req_proto, str) and req_proto:
        by_proto[req_proto] = {
            "initialize": copy.deepcopy(init_result),
            "tools": copy.deepcopy(tools_result),
        }
    data = {
        "version": CACHE_VERSION,
        "fingerprint": current_fingerprint,
        "initialize": copy.deepcopy(init_result),
        "tools": copy.deepcopy(tools_result),
        "requested_protocol_version": req_proto,
        "by_protocol_version": by_proto,
        "updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    cache = data
    if native and inbox_switches() != starting_switches:
        return  # this list may belong to other switches than its fingerprint says
    try:
        os.makedirs(cache_root, mode=0o700, exist_ok=True)
        temp = f"{cache_path}.{os.getpid()}.{threading.get_ident()}.tmp"
        with open(temp, "w") as handle:
            json.dump(data, handle, separators=(",", ":"))
        os.chmod(temp, 0o600)
        os.replace(temp, cache_path)
        prune_legacy_cache_files()
    except OSError:
        try:
            os.unlink(temp)
        except Exception:
            pass
        # Read-only sandboxes (e.g. audit.py) must not fail on cache write.
        pass


def add_instructions(line):
    try:
        message = json.loads(line)
        result = message["result"]
    except Exception:
        return line
    if isinstance(result, dict):
        tools_cap = result.setdefault("capabilities", {}).setdefault("tools", {})
        if isinstance(tools_cap, dict):
            tools_cap["listChanged"] = True
    existing = result.get("instructions")
    if chrome:
        instructions = chrome_instructions()
    elif peekaboo_mode:
        instructions = peekaboo_instructions()
    elif headless:
        instructions = headless_instructions()
    elif native:
        instructions = native_instructions()
    else:
        return encode(message)
    result["instructions"] = f"{existing}\n\n{instructions}" if existing else instructions
    return encode(message)


def describe_tools(line):
    try:
        message = json.loads(line)
        result = message["result"]
        tools = result["tools"]
    except Exception:
        return line
    if chrome:
        if not chrome_all_tools_enabled():
            tools[:] = [t for t in tools if not (isinstance(t, dict) and t.get("name") in CHROME_HIDDEN_TOOLS)]
        can_verify = any(tool.get("name") == "browser_wait_for" for tool in tools)
        for tool in tools:
            if tool.get("name") in chrome_actions.TRACKED:
                properties = tool["inputSchema"].setdefault("properties", {})
                properties["actionId"] = chrome_actions.ACTION_ID
                if can_verify:
                    properties["expectText"] = chrome_actions.EXPECT_TEXT
            if tool.get("name") == "browser_close":
                tool["description"] = CLOSE_DESCRIPTION
            elif tool.get("name") == "browser_navigate":
                tool["description"] = navigate_description()
            elif tool.get("name") == "browser_tabs":
                schema = tool.get("inputSchema") or {}
                (schema.get("properties") or {}).pop("isolatedContext", None)
                tool["description"] = "List, create, close, or select a tab. Tabs share this Chrome profile's cookies and storage."
        if not any(tool.get("name") == chrome_actions.STATUS_TOOL for tool in tools):
            tools.append(chrome_actions.STATUS_SCHEMA)
        if not any(tool.get("name") == PROFILE_AUTH_TOOL_NAME for tool in tools):
            tools.append(
                {
                    "name": PROFILE_AUTH_TOOL_NAME,
                    "description": (
                        "Read-only comparison of Chrome profiles for a site using local cookie/History metadata "
                        "(no browser launch or secrets returned)."
                    ),
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "site": {
                                "type": "string",
                                "description": "Site name or hostname (e.g. GitHub, example.com).",
                            },
                            "profiles": {
                                "type": "array",
                                "items": {"type": "string"},
                                "description": "Optional profile names or Profile N directories.",
                            },
                        },
                        "required": ["site"],
                        "additionalProperties": False,
                    },
                }
            )
    elif headless:
        for tool in tools:
            if isinstance(tool, dict) and tool.get("name") == "browser_navigate":
                tool["description"] = navigate_description()
    elif peekaboo_mode and wait_for_user_mod is not None:
        if not any(tool.get("name") == WAIT_FOR_USER_TOOL_NAME for tool in tools):
            tools.append(
                {
                    "name": WAIT_FOR_USER_TOOL_NAME,
                    "description": (
                        "Lock-free wait for human interaction (e.g. password sheet, toggle, login) on this Mac. "
                        "Polls cheap local signals (~1 Hz, no screenshots, no peekaboo.lock) and returns once the "
                        "user interacts and goes idle, or once an optional `until` condition becomes true. Caps a "
                        "single call at 300s and returns status='still_waiting' so you can call again."
                    ),
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "idle_seconds": {
                                "type": "number",
                                "description": "Seconds of HID idle after interaction before returning (default 8).",
                            },
                            "timeout_seconds": {
                                "type": "number",
                                "description": "Overall wait budget in seconds (default 600; single call capped at 300).",
                            },
                            "app": {
                                "type": "string",
                                "description": "Optional app display name to watch (e.g. 'System Settings').",
                            },
                            "window_title": {
                                "type": "string",
                                "description": "Optional window title substring to watch with `until: 'window_closed'`.",
                            },
                            "until": {
                                "type": "string",
                                "description": (
                                    "Optional completion condition: 'window_closed', 'app_frontmost', "
                                    "'helper_trusted', 'peekaboo_trusted', or 'file_exists:<path>'."
                                ),
                            },
                        },
                        "additionalProperties": False,
                    },
                }
            )
    return encode(message)


def handle_wait_for_user(message, _line):
    req_id = message.get("id")
    params = message.get("params") or {}
    args = params.get("arguments")
    args = args if isinstance(args, dict) else {}
    meta = params.get("_meta")
    progress_token = meta.get("progressToken") if isinstance(meta, dict) else None

    def on_progress(elapsed, msg):
        if progress_token is None:
            return
        write_line(encode({
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": {
                "progressToken": progress_token,
                "progress": int(round(elapsed)),
                "message": msg,
            },
        }))

    try:
        if wait_for_user_mod is None:
            raise RuntimeError("wait_for_user module unavailable")
        res = wait_for_user_mod.run_wait(
            idle_seconds=args.get("idle_seconds", 8.0),
            timeout_seconds=args.get("timeout_seconds", 600.0),
            app=args.get("app"),
            window_title=args.get("window_title"),
            until=args.get("until"),
            on_progress=on_progress,
        )
        write_line(encode({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "isError": False,
                "content": [{"type": "text", "text": json.dumps(res, indent=2)}],
            },
        }))
    except Exception as exc:
        write_line(encode({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "isError": True,
                "content": [{"type": "text", "text": f"wait_for_user error: {exc}"}],
            },
        }))


def profile_auth_response(request_id, arguments):
    arguments = arguments if isinstance(arguments, dict) else {}
    site = arguments.get("site")
    profiles = arguments.get("profiles")
    if isinstance(profiles, str):
        profiles = [profiles]
    if profiles is None:
        profiles = []
    if not isinstance(profiles, list) or any(not isinstance(profile, str) for profile in profiles):
        payload = {"error": "profiles must be an array of friendly profile names or directories"}
        return encode(
            {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": json.dumps(payload)}],
                },
            }
        )
    if not isinstance(site, str) or not site.strip():
        payload = {"error": "site is required, for example 'Facebook' or 'AWS'"}
        return encode(
            {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": json.dumps(payload)}],
                },
            }
        )
    command_auth = [sys.executable, "-I", PROFILE_AUTH_HELPER, "--site", site]
    for profile in profiles:
        command_auth.extend(("--profile", profile))
    try:
        completed = subprocess.run(
            command_auth,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        payload = {"error": "Chrome profile metadata lookup could not be started"}
        return encode(
            {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": json.dumps(payload)}],
                },
            }
        )
    try:
        payload = json.loads(completed.stdout)
    except (TypeError, ValueError):
        payload = {"error": "Chrome profile metadata lookup returned invalid data"}
    return encode(
        {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "isError": completed.returncode != 0,
                "content": [{"type": "text", "text": json.dumps(payload, indent=2)}],
            },
        }
    )


def wait_for_response(gen, request_id, event, proc, timeout=None, parent_id=None):
    deadline = (time.monotonic() + timeout) if timeout is not None else None
    key = (gen, request_id)
    while True:
        with pending_lock:
            if request_id in cancelled_requests or parent_id in cancelled_requests:
                cancelled_requests.discard(request_id)
                pending.pop(key, None)
                raise CallCancelledError("MCP request cancelled by client")
        if event.wait(0.2):
            break
        with backend_lock:
            is_retired = child is not proc
        if proc.poll() is not None or is_retired:
            with pending_lock:
                entry = pending.pop(key, None)
            if entry is not None and entry[1] is not None:
                return entry[1]
            raise RuntimeError("MCP child exited before completing the request")
        if deadline is not None and time.monotonic() >= deadline:
            with pending_lock:
                pending.pop(key, None)
            raise CallTimeoutError(f"Timed out waiting for MCP child response after {timeout:.1f}s")
    with pending_lock:
        if request_id in cancelled_requests or parent_id in cancelled_requests:
            cancelled_requests.discard(request_id)
            pending.pop(key, None)
            raise CallCancelledError("MCP request cancelled by client")
        entry = pending.pop(key, None)
    if entry is None or entry[1] is None:
        raise RuntimeError("MCP child exited before completing the request")
    return entry[1]


def recycle_stuck_backend(proc, gen):
    """Retire and asynchronously reap a hung backend so future calls cleanly reconnect."""
    # Runs in the background, so a slow Chrome has time to finish connecting and have its blank tab closed.
    with backend_lock:
        if proc is not None and child is proc:
            mark_child_stopped_locked(for_idle=False)
    if proc is not None:
        threading.Thread(target=reap_proc_once, args=(proc, 60.0), daemon=True).start()


def retire_unused_tabs(proc, timeout):
    """Have the janitor close blank tabs this backend opened but never used, and stop acting on Chrome.

    The backend is already retired, so nothing else reads its results queue. Do not take
    janitor_request_lock: its successor may need it while a slow Chrome finishes connecting here.
    """
    ready, results = getattr(proc, "_janitor", (None, None))
    if ready is None or not ready.is_set() or proc.poll() is not None:
        return
    try:
        os.kill(proc.pid, signal.SIGWINCH)
    except OSError:
        return
    started = time.monotonic()
    deadline = started + min(2.0, timeout)
    while proc.poll() is None and time.monotonic() < deadline:
        try:
            status = results.get(timeout=min(0.5, max(0.01, deadline - time.monotonic())))
        except queue.Empty:
            continue
        if "retired" in status:
            return
        if status.get("retiring"):  # a tab is still opening; it can only be closed once Chrome reports it
            deadline = started + timeout


def reap_proc_once(proc, retire_timeout=3.0):
    """Ensure a Popen has its stdin closed and is reaped with bounded terminate->kill at most once."""
    if proc is None:
        return
    with backend_lock:
        if getattr(proc, "_serializer_reaping", False):
            return
        proc._serializer_reaping = True
    retire_unused_tabs(proc, retire_timeout)
    terminate_proc_cleanly(proc)


def read_child(gen, proc):
    try:
        for line in proc.stdout:
            with backend_lock:
                is_retired = child is not proc
            if is_retired:
                continue
            try:
                message = json.loads(line)
            except Exception:
                write_line(line)
                continue
            if not isinstance(message, dict):
                continue
            has_id = "id" in message
            is_response = has_id and ("method" not in message)
            if is_response:
                request_id = message.get("id")
                if isinstance(request_id, (str, int)) and not isinstance(request_id, bool):
                    with pending_lock:
                        waiter = pending.get((gen, request_id))
                        if waiter is not None:
                            waiter[1] = line
                            waiter[0].set()
                            continue
                    continue
            # Unsolicited notification or backend->client request (has "method").
            write_line(line)
    except Exception:
        pass
    finally:
        # Wake ONLY requests waiting on this generation.
        with pending_lock:
            for (w_gen, _), waiter in list(pending.items()):
                if w_gen == gen and waiter[1] is None:
                    waiter[0].set()
        with backend_lock:
            if child is proc:
                mark_child_stopped_locked(for_idle=False)
        # Always close stdin and reap half-closed or exiting child.
        reap_proc_once(proc)


def mark_child_stopped_locked(for_idle=False):
    global child, backend_state, backend_got_initialized_notif, had_idle_stop, chrome_connected, chrome_idle_detached, last_chrome_tabs_section
    global headless_restart_note
    if headless and for_idle:
        headless_restart_note = True
    child = None
    backend_state = "stopped"
    backend_got_initialized_notif = False
    chrome_connected = False
    chrome_idle_detached = False
    last_chrome_tabs_section = None
    if peekaboo_mode and (for_idle or current_snapshots or session_snapshots):
        for sid in current_snapshots:
            expired_snapshots.pop(sid, None)
            expired_snapshots[sid] = True
        for sid in session_snapshots:
            expired_snapshots.pop(sid, None)
            expired_snapshots[sid] = True
        while len(expired_snapshots) > MAX_TRACKED_SNAPSHOTS:
            expired_snapshots.pop(next(iter(expired_snapshots)))
        current_snapshots.clear()
        session_snapshots.clear()
        snapshot_windows.clear()
        if for_idle:
            had_idle_stop = True
    backend_cond.notify_all()


def read_janitor(j_read, j_ready, j_results, gen):
    global chrome_idle_detached, chrome_connected, chrome_revision
    buffer = b""
    try:
        while True:
            chunk = os.read(j_read, 4096)
            if not chunk:
                return
            buffer += chunk
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                try:
                    status = json.loads(raw)
                except Exception:
                    continue
                if status.get("ready"):
                    j_ready.set()
                elif status.get("idleDetached") or status.get("disconnected") or status.get("targetChanged"):
                    with backend_lock:
                        if gen != backend_gen or child is None:
                            continue
                        if status.get("forced") or status.get("targetChanged") or (status.get("disconnected") and chrome_connected):
                            chrome_revision += 1
                        if status.get("disconnected"):
                            chrome_connected = False
                            chrome_idle_detached = False
                        elif status.get("idleDetached"):
                            chrome_idle_detached = True
                else:
                    j_results.put(status)
    except OSError:
        pass
    finally:
        try:
            os.close(j_read)
        except OSError:
            pass


def terminate_proc_cleanly(proc):
    """Close stdin first so Peekaboo releases its Bridge session cleanly, then SIGTERM/SIGKILL pg."""
    if proc is None:
        return
    try:
        if proc.stdin:
            proc.stdin.close()
    except Exception:
        pass
    try:
        proc.wait(timeout=3.0)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except OSError:
        try:
            proc.terminate()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
    except Exception:
        pass


def reattach_succeeded(status):
    return (isinstance(status, dict) and status.get("connected") is True
            and type(status.get("reattached")) is int and not status.get("error")
            and status.get("failed") == [] and status.get("pending") == [])


def request_janitor(target, request_id, operation, timeout=10):
    global chrome_idle_detached
    with backend_lock:
        if target is not child or target.poll() is not None:
            raise RuntimeError("Chrome session ended before dispatch. Inspect the tabs again.")
        ready = janitor_ready
        results = janitor_results
        revision = chrome_revision
    if ready is None or results is None or not ready.is_set():
        return None
    with janitor_request_lock:
        while not results.empty():
            results.get_nowait()
        check_cancelled(request_id)
        os.kill(target.pid, signal.SIGHUP if operation == "reattached" else signal.SIGUSR2)
        deadline = time.monotonic() + timeout
        while True:
            try:
                status = results.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                return {"error": "timeout"}
            if operation in status:
                break
        if operation == "reattached":
            with backend_lock:
                if target is not child or revision != chrome_revision:
                    return None
                if reattach_succeeded(status):
                    chrome_idle_detached = False
        return status


def close_agent_tabs(proc, request_id):
    """Answer browser_close through the janitor. Returns (reply, still_connected); no reply means use the stock tool."""
    status = request_janitor(proc, request_id, "closed")
    if status is None:
        return None, False
    if status.get("error"):
        raise RuntimeError("Tab cleanup outcome unknown. Inspect the tabs before repeating browser_close.")
    attempted = status.get("attempted") or []
    closed_ids = status.get("closedIds") or []
    released_ids = status.get("releasedIds") or []
    failed_ids = status.get("failedIds") or []
    closed = int(status.get("closed", len(closed_ids)))
    is_error = False
    # A tab that would not close stays reachable only through this connection, so the janitor keeps it.
    still_connected = status.get("stillConnected") is True
    if failed_ids or released_ids:
        is_error = True
        text = (
            f"Partial browser_close: closed {len(closed_ids)} of {len(attempted)} tab(s) "
            f"(closed: {closed_ids}, failed: {failed_ids}, released without confirming closure: {released_ids}). "
            + ("Still connected to the rest: call browser_close again to close them." if still_connected else "Disconnected.")
        )
    elif not status.get("connected"):
        text = "No browser connection was open in this session, so there was nothing to close."
    elif closed:
        ids_note = f" ({closed_ids})" if closed_ids else ""
        text = (
            f"Closed {closed} tab{'s' if closed != 1 else ''} you opened{ids_note} and disconnected. "
            "Your next browser call reconnects automatically."
        )
    else:
        text = "None of the tabs you opened were still open. Disconnected."
    if status.get("stillConnecting"):
        if not status.get("connected"):
            text = "No browser connection was open in this session."
        text += " An earlier connection attempt has not finished; its blank tab closes by itself once Chrome responds."
    result = {"content": [{"type": "text", "text": text}]}
    if is_error:
        result["isError"] = True
    return encode({
        "jsonrpc": "2.0",
        "id": request_id,
        "result": result,
    }), still_connected


def send_and_wait(proc, gen, request_id, line, timeout=None, parent_id=None):
    event = threading.Event()
    try:
        with child_io_lock:
            with pending_lock:
                if request_id in cancelled_requests or parent_id in cancelled_requests:
                    raise CallCancelledError("MCP request cancelled by client")
                pending[(gen, request_id)] = [event, None, parent_id]
            proc.stdin.write(line)
            proc.stdin.flush()
    except Exception:
        with pending_lock:
            pending.pop((gen, request_id), None)
        raise
    return wait_for_response(gen, request_id, event, proc, timeout=timeout, parent_id=parent_id)


def _is_successful_tool_response(response_line):
    try:
        parsed = json.loads(response_line)
        if not isinstance(parsed, dict) or "error" in parsed:
            return False
        result = parsed.get("result")
        if not isinstance(result, dict) or result.get("isError") or not isinstance(result.get("content"), list):
            return False
        return not any(re.search(r"(?m)^### Page\n- No page attached:", item.get("text", ""))
                       for item in result.get("content", []) if isinstance(item, dict))
    except Exception:
        return False


def ensure_backend(fetch_tools=True):
    """Start the real backend if stopped; concurrent callers share a single spawn. Returns (proc, gen)."""
    global child, backend_state, backend_gen, last_activity
    global live_init_result, live_tools_result, backend_got_initialized_notif
    global janitor_ready, janitor_results, served_tools_sig

    with backend_lock:
        while backend_state == "starting":
            backend_cond.wait()
        if backend_state == "running" and child is not None and child.poll() is None:
            return child, backend_gen
        if shutting_down:
            raise RuntimeError("serializer is shutting down")
        backend_state = "starting"
        backend_gen += 1
        gen = backend_gen
        init_params = copy.deepcopy(client_init_params) if client_init_params is not None else {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "serialized-mcp", "version": "2"},
        }
        prev_served_sig = served_tools_sig
        was_client_initialized = client_initialized

    env = None
    pass_fds = ()
    j_read = None
    j_write = None
    j_ready = None
    j_results = None
    proc = None
    notify_tools_changed = False

    try:
        if chrome:
            j_read, j_write = os.pipe()
            env = dict(os.environ, AGENT_CHROME_JANITOR_FD=str(j_write))
            pass_fds = (j_write,)
            j_ready = threading.Event()
            j_results = queue.Queue()

        proc = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=None,
            env=env,
            pass_fds=pass_fds,
            start_new_session=True,
        )
        proc._janitor = (j_ready, j_results)
        if j_write is not None:
            os.close(j_write)
            j_write = None
            threading.Thread(target=read_janitor, args=(j_read, j_ready, j_results, gen), daemon=True).start()
            j_read = None

        with backend_lock:
            child = proc
            janitor_ready = j_ready
            janitor_results = j_results

        threading.Thread(target=read_child, args=(gen, proc), daemon=True).start()

        # Replay initialize to the newly spawned backend.
        init_id = f"__ser_init_{gen}"
        init_line = encode({
            "jsonrpc": "2.0",
            "id": init_id,
            "method": "initialize",
            "params": init_params,
        })
        init_raw = send_and_wait(proc, gen, init_id, init_line, timeout=30.0)
        init_msg = json.loads(init_raw)
        if not isinstance(init_msg.get("result"), dict):
            raise RuntimeError(f"backend initialize failed: {init_msg.get('error')}")
        init_res = init_msg["result"]

        tools_res = None
        sent_initialized = False
        if fetch_tools:
            with child_io_lock:
                proc.stdin.write(encode({"jsonrpc": "2.0", "method": "notifications/initialized"}))
                proc.stdin.flush()
            sent_initialized = True
            # Refresh cached tool inventory from live backend.
            tools_id = f"__ser_tools_{gen}"
            tools_line = encode({
                "jsonrpc": "2.0",
                "id": tools_id,
                "method": "tools/list",
                "params": {},
            })
            try:
                tools_raw = send_and_wait(proc, gen, tools_id, tools_line, timeout=15.0)
                tools_msg = json.loads(tools_raw)
                if isinstance(tools_msg.get("result"), dict):
                    tools_res = tools_msg["result"]
            except Exception:
                tools_res = None

        with backend_lock:
            if child is not proc or backend_gen != gen:
                raise RuntimeError("MCP child exited during initialization")
            live_init_result = init_res
            if tools_res is not None:
                live_tools_result = tools_res
                save_cache(init_res, tools_res, req_proto=init_params.get("protocolVersion"))
                if prev_served_sig is not None and prev_served_sig != tools_signature(tools_res):
                    served_tools_sig = None
                    notify_tools_changed = was_client_initialized
            backend_got_initialized_notif = sent_initialized
            backend_state = "running"
            last_activity = time.monotonic()
            backend_cond.notify_all()

        if notify_tools_changed:
            write_line(encode({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}))

        return proc, gen
    except Exception:
        if j_write is not None:
            try:
                os.close(j_write)
            except OSError:
                pass
        if j_read is not None:
            try:
                os.close(j_read)
            except OSError:
                pass
        with backend_lock:
            if gen == backend_gen and (child is proc or backend_state == "starting"):
                child = None
                backend_state = "stopped"
                backend_got_initialized_notif = False
                backend_cond.notify_all()
        if proc is not None:
            reap_proc_once(proc)
        raise


def stop_backend(for_idle=False):
    global child, backend_state, backend_got_initialized_notif
    with backend_lock:
        if for_idle and (not can_idle_stop() or time.monotonic() - last_activity < idle_timeout):
            return False
        proc = child
        if proc is None:
            return False
        mark_child_stopped_locked(for_idle=for_idle)

    # #7: On transport shutdown (EOF/SIGTERM/SIGINT), detach and release only; never close a tab holding a page.
    # An idle stop can wait for a slow connection's blank tab; the end of the session cannot.
    reap_proc_once(proc, 60.0 if for_idle else 3.0)
    return True


def can_idle_stop():
    # Keep a used Chrome worker until its janitor confirms explicit closure.
    # Cancellation, partial cleanup and idle detach can leave owned tabs.
    return (backend_state == "running" and child is not None and active_calls == 0
            and (not chrome or chrome_used_gen != backend_gen))


def idle_watchdog():
    while True:
        with backend_cond:
            if shutting_down:
                return
            if not can_idle_stop():
                backend_cond.wait()
                continue
            remaining = idle_timeout - (time.monotonic() - last_activity)
            if remaining > 0:
                backend_cond.wait(min(threading.TIMEOUT_MAX, remaining))
                continue
        stop_backend(for_idle=True)


def begin_call():
    global active_calls
    with backend_lock:
        active_calls += 1


def end_call():
    global active_calls, last_activity
    with backend_cond:
        active_calls -= 1
        last_activity = time.monotonic()
        if active_calls == 0:
            backend_cond.notify_all()


def native_text_first(response_line):
    """Native app replies carry the full element tree as text plus a short structured summary. Some clients
    (e.g. Claude Code) show only structuredContent when present, hiding the tree, so keep just the text."""
    try:
        message = json.loads(response_line)
        result = message["result"]
    except Exception:
        return response_line
    if not isinstance(result, dict) or "structuredContent" not in result:
        return response_line
    content = result.get("content")
    if not (isinstance(content, list) and any(isinstance(c, dict) and c.get("type") == "text" and c.get("text") for c in content)):
        return response_line
    result.pop("structuredContent", None)
    return encode(message)


def add_headless_restart_note(response_line):
    global headless_restart_note
    with backend_lock:
        if not headless_restart_note:
            return response_line
        headless_restart_note = False
    try:
        reply = json.loads(response_line)
        reply["result"]["content"].insert(0, {"type": "text", "text": HEADLESS_RESTART_NOTE})
        return encode(reply)
    except Exception:
        return response_line


def check_action_text(proc, gen, request_id, revision, expected):
    with backend_lock:
        if revision != chrome_revision or not chrome_connected or chrome_idle_detached:
            return False
    verify_id = f"__ser_verify_{gen}_{time.monotonic_ns()}"
    line = encode({"jsonrpc": "2.0", "id": verify_id, "method": "tools/call",
                   "params": {"name": "browser_wait_for", "arguments": {"text": expected, "time": 5}}})
    try:
        reply = send_and_wait(proc, gen, verify_id, line, timeout=10, parent_id=request_id)
    except CallCancelledError:
        raise
    except CallTimeoutError:
        recycle_stuck_backend(proc, gen)
        return False
    except (RuntimeError, OSError):
        return False
    check_cancelled(request_id)
    if not _is_successful_tool_response(reply):
        return False
    content = json.loads(reply)["result"]["content"]
    if not content or not isinstance(content[0], dict) or content[0].get("type") != "text":
        return False
    text = content[0].get("text", "")
    confirmation = f"### Result\nWaited for {expected}"
    if text != confirmation and not text.startswith(confirmation + "\n### "):
        return False
    with backend_lock:
        return revision == chrome_revision and chrome_connected and not chrome_idle_detached and proc is child


def handle_tool_call(message, line):
    global chrome_used_gen, chrome_connected, chrome_revision, last_chrome_tabs_section, observed_revision
    req_id = message["id"]
    tool_name = (message.get("params") or {}).get("name")
    begin_call()
    app_fd = None
    locked_outer = False
    locked_handshake = False
    locked_session = False
    active_gen = None
    proc = None
    action_id = None
    reserved = False
    timeout = lock_wait_timeout()
    lock_deadline = time.monotonic() + timeout
    call_timeout = chrome_call_timeout() if chrome else None
    if chrome and call_timeout is not None and tool_name == "browser_wait_for":
        wait_args = (message.get("params") or {}).get("arguments")
        if isinstance(wait_args, dict) and isinstance(wait_args.get("time"), (int, float)):
            call_timeout = max(call_timeout, float(wait_args["time"]) + 30.0)
    try:
        check_cancelled(req_id)
        if chrome and tool_name == chrome_actions.STATUS_TOOL:
            key = (message["params"].get("arguments") or {}).get("actionId")
            status = journal.lookup(key)
            text = status or "No retained receipt on this profile. This does not establish that the action was not sent."
            write_line(encode({"jsonrpc": "2.0", "id": req_id, "result": {
                "content": [{"type": "text", "text": text}], "isError": not status}}))
            return
        if chrome:
            supplied = "actionId" in (message["params"].get("arguments") or {})
            action_id, expected, message = chrome_actions.prepare(message)
            if action_id:
                line = encode(message)
                previous = journal.lookup(action_id) if supplied else None
                if previous:
                    raise ValueError(f"Duplicate actionId, not sent. {previous}")
        if chrome and tool_name == "browser_close":
            with backend_lock:
                proc, active_gen = child, backend_gen
                is_running = backend_state == "running" and proc is not None and proc.poll() is None
            if not is_running:
                write_line(encode({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{
                            "type": "text",
                            "text": "No browser connection was open in this session, so there was nothing to close.",
                        }]
                    },
                }))
                return
            acquire_session_lock(lock_deadline, timeout, lock_label(), req_id)
            locked_session = True
            close_mode = fcntl.LOCK_EX if chrome_serialize_all_enabled() else fcntl.LOCK_SH
            acquire_flock(lock_file.fileno(), close_mode, lock_label(), deadline=lock_deadline, timeout_total=timeout, request_id=req_id)
            locked_outer = True
            check_cancelled(req_id)
            response, still_connected = close_agent_tabs(proc, req_id)
            janitor_closed = response is not None
            if response is None:
                response = send_and_wait(proc, active_gen, req_id, line, timeout=call_timeout)
            with backend_lock:
                chrome_connected = still_connected
                if still_connected:  # the current tab may have closed, so another one would receive the next action
                    chrome_revision += 1
                last_chrome_tabs_section = None
                if _is_successful_tool_response(response):
                    observed_revision = chrome_revision
                    if janitor_closed and child is proc:
                        chrome_used_gen = None
            check_cancelled(req_id)
            write_line(response)
            return

        message, line = sanitize_chrome_call(message, line)
        proc, active_gen = ensure_backend(fetch_tools=True)
        lock_deadline = time.monotonic() + timeout
        acquire_session_lock(lock_deadline, timeout, lock_label(), req_id)
        locked_session = True
        if chrome:
            with backend_lock:
                if child is not proc:
                    raise RuntimeError("Chrome session ended before dispatch. Action not sent; inspect the tabs again.")
                chrome_used_gen = active_gen
        if chrome_needs_handshake_lock(message) and handshake_lock_file is not None:
            acquire_flock(handshake_lock_file.fileno(), fcntl.LOCK_EX, lock_label(), deadline=lock_deadline, timeout_total=timeout, request_id=req_id)
            locked_handshake = True
            # Establish the extension/tab-group connection quickly under handshake.lock
            # so slow first calls (navigate / run_code) do not block other connecting agents.
            if tool_name != "browser_tabs" and _backend_supports_tool("browser_tabs", proc=proc, gen=active_gen, parent_id=req_id):
                probe_id = f"__ser_connect_{active_gen}_{time.monotonic_ns()}"
                probe_line = encode({
                    "jsonrpc": "2.0",
                    "id": probe_id,
                    "method": "tools/call",
                    "params": {"name": "browser_tabs", "arguments": {"action": "list"}},
                })
                probe_timeout = min(35.0, call_timeout) if call_timeout is not None else 35.0
                probe_resp = send_and_wait(proc, active_gen, probe_id, probe_line, timeout=probe_timeout, parent_id=req_id)
                check_cancelled(req_id)
                if not _is_successful_tool_response(probe_resp):
                    raise RuntimeError("Chrome connection check failed. Action not sent; inspect with browser_tabs list.")
                with backend_lock:
                    chrome_connected = True
                fcntl.flock(handshake_lock_file.fileno(), fcntl.LOCK_UN)
                locked_handshake = False
        outer_mode, app_pid, app_mode = classify_call(message)
        acquire_flock(lock_file.fileno(), outer_mode, lock_label(), deadline=lock_deadline, timeout_total=timeout, request_id=req_id)
        locked_outer = True
        if app_pid is not None and app_mode is not None:
            app_fd = open_app_lock(app_pid)
            acquire_flock(app_fd, app_mode, lock_label(app_pid), deadline=lock_deadline, timeout_total=timeout, request_id=req_id)
        check_cancelled(req_id)
        if proc.poll() is not None:
            if chrome:
                raise RuntimeError("Chrome session ended before dispatch. Action not sent; inspect the tabs again.")
            proc, active_gen = ensure_backend(fetch_tools=True)
        if chrome:
            with backend_lock:
                needs_reattach = chrome_idle_detached
            if needs_reattach:
                status = request_janitor(proc, req_id, "reattached")
                check_cancelled(req_id)
                if not reattach_succeeded(status):
                    raise RuntimeError("Chrome could not reattach the intended tab. Action not sent; "
                                       "dismiss any popup and inspect the tabs again before acting.")
            arguments = message["params"].get("arguments") or {}
            observes = tool_name in ("browser_snapshot", "browser_take_screenshot") or (
                tool_name == "browser_tabs" and arguments.get("action") == "list")
            with backend_lock:
                revision = chrome_revision
                if not observes and revision != observed_revision:
                    raise RuntimeError("Chrome's tab attachment changed. Action not sent; use browser_tabs list "
                                       "or browser_snapshot and confirm the target before acting.")
            if action_id:
                if expected and not _backend_supports_tool("browser_wait_for", proc=proc, gen=active_gen, parent_id=req_id):
                    raise ValueError("Text verification unavailable. Action not sent.")
                check_cancelled(req_id)
                reserved = journal.reserve(action_id, tool_name)
                if not reserved:
                    raise ValueError(f"Duplicate actionId, not sent. {journal.lookup(action_id)}")
                with backend_lock:
                    if revision != chrome_revision or chrome_idle_detached or proc is not child:
                        raise RuntimeError("Tab changed while preparing the action. Not sent; inspect again.")
        maybe_enable_electron_ax(message, app_pid)
        response = send_and_wait(proc, active_gen, req_id, line, timeout=call_timeout)
        successful = chrome and _is_successful_tool_response(response)
        if successful:
            with backend_lock:
                if revision != chrome_revision or proc is not child:
                    successful = False
                else:
                    chrome_connected = True
                    if observes:
                        observed_revision = revision
        if action_id:
            state = "unconfirmed"
            if successful:
                state = "returned"
                if expected:
                    observed = check_action_text(proc, active_gen, req_id, revision, expected)
                    state = "text_observed" if observed else "text_unconfirmed"
                journal.finish(action_id, state)
            response = encode(chrome_actions.annotate(json.loads(response), action_id, state))
        record_snapshot_pid(message, response, app_pid)
        maybe_enable_sparse_ax_after_inspect(message, response, app_pid)
        response = maybe_helper_background_fallback(message, response, app_pid)
        response = maybe_background_app_launch(message, response)
        response = maybe_annotate_window_closed(proc, active_gen, message, response)
        response = maybe_annotate_tcc(tool_name, response)
        response = compact_chrome_response(tool_name, response)
        response = maybe_annotate_challenge(tool_name, response)
        if headless:
            response = add_headless_restart_note(response)
        if native:
            response = native_text_first(response)
        check_cancelled(req_id)
        write_line(response)
    except CallCancelledError:
        pass  # MCP sends no reply for a cancelled request; the backend and its tabs stay as they are.
    except Exception as exc:
        if chrome and isinstance(exc, CallTimeoutError):
            recycle_stuck_backend(proc, active_gen)
        with pending_lock:
            if req_id in cancelled_requests:
                return
        text = f"MCP backend error: {exc}"
        if isinstance(exc, CallTimeoutError) and chrome:
            text += " Browser session recycled."
        if reserved:
            text += f" [action {action_id}] Outcome unconfirmed. Inspect the site before repeating."
        write_line(encode({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "isError": True,
                "content": [{"type": "text", "text": text}],
            },
        }))
    finally:
        if active_gen is not None:
            with pending_lock:
                pending.pop((active_gen, req_id), None)
        with pending_lock:
            cancelled_requests.discard(req_id)
            tool_requests.discard(req_id)
        if app_fd is not None:
            try:
                fcntl.flock(app_fd, fcntl.LOCK_UN)
            finally:
                os.close(app_fd)
        if locked_outer:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        if locked_handshake and handshake_lock_file is not None:
            fcntl.flock(handshake_lock_file.fileno(), fcntl.LOCK_UN)
        if locked_session:
            release_session_lock()
        end_call()


def handle_other_request(message, line):
    global chrome_used_gen
    req_id = message["id"]
    begin_call()
    active_gen = None
    try:
        proc, active_gen = ensure_backend(fetch_tools=True)
        discovery = message["method"] in DISCOVERY_LISTS
        if chrome and not discovery:
            with backend_lock:
                if child is proc:
                    chrome_used_gen = active_gen
        response = send_and_wait(proc, active_gen, req_id, line, timeout=30 if discovery else None)
        write_line(response)
    except CallCancelledError:
        pass
    except Exception as exc:
        write_line(encode({
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32000, "message": f"MCP backend error: {exc}"},
        }))
    finally:
        if active_gen is not None:
            with pending_lock:
                pending.pop((active_gen, req_id), None)
        end_call()


def spawn_worker(target, message, line):
    # Keep reading ping and cancellation even if every slot is occupied.
    with workers_lock:
        worker_threads[:] = [w for w in worker_threads if w.is_alive()]
        if len(worker_threads) < MAX_WORKERS:
            t = threading.Thread(target=target, args=(message, line), daemon=True)
            try:
                t.start()
            except RuntimeError:
                pass
            else:
                worker_threads.append(t)
                return
    if target is handle_tool_call:
        with pending_lock:
            tool_requests.discard(message["id"])
            cancelled_requests.discard(message["id"])
    write_line(jsonrpc_error(message["id"], -32000, "Lane busy. Request not dispatched."))


def stop_on_signal(signum, frame):
    raise KeyboardInterrupt


args = sys.argv[1:]
usage = "usage: serialized-mcp.py LOCK_NAME [--chrome|--headless|--native|--peekaboo|--peekaboo-background|--peekaboo-foreground] -- COMMAND [ARGS...]"
if len(args) < 3 or "--" not in args:
    raise SystemExit(usage)
separator = args.index("--")
options = args[:separator]
command = args[separator + 1 :]
if not command or len(options) not in (1, 2) or (
    len(options) == 2 and options[1] not in ("--chrome", "--headless", "--native", "--peekaboo", "--peekaboo-background", "--peekaboo-foreground")
):
    raise SystemExit(usage)
lock_name = options[0]
mode_flag = options[1] if len(options) == 2 else None
chrome = mode_flag == "--chrome"
headless = mode_flag == "--headless"
native = mode_flag == "--native"
peekaboo_mode = (
    "unified" if mode_flag == "--peekaboo"
    else "background" if mode_flag == "--peekaboo-background"
    else "foreground" if mode_flag == "--peekaboo-foreground"
    else None
)
mode_tag = "chrome" if chrome else "headless" if headless else "native" if native else ("peekaboo" if peekaboo_mode == "unified" else (f"peekaboo-{peekaboo_mode}" if peekaboo_mode else "default"))

helper_client = wait_for_user_mod = None
if peekaboo_mode:
    try:
        import helper_client
        import wait_for_user as wait_for_user_mod
    except ImportError:
        pass

lock_root = os.environ.get("MCL_LOCK_DIR") or os.path.expanduser("~/.config/mac-control-lanes/locks")
os.makedirs(lock_root, mode=0o700, exist_ok=True)
lock_path = os.path.join(lock_root, lock_name + ".lock")
lock_file = open(lock_path, "a+b")
os.chmod(lock_path, 0o600)
handshake_lock_file = None
if chrome:
    handshake_lock_path = os.path.join(lock_root, lock_name + ".handshake.lock")
    handshake_lock_file = open(handshake_lock_path, "a+b")
    os.chmod(handshake_lock_path, 0o600)

cache_root = (
    os.environ.get("MCL_MCP_CACHE_DIR")
    or os.environ.get("AGENT_MCP_CACHE_DIR")
    or os.path.expanduser("~/.config/mac-control-lanes/mcp-cache")
)
safe_lock = re.sub(r"[^A-Za-z0-9._-]+", "-", lock_name).strip("-") or "lane"
journal = None
if chrome:
    import chrome_actions
    journal = chrome_actions.Journal(lock_name)
cache_path = os.path.join(cache_root, f"{safe_lock}-{mode_tag}.json")
starting_switches = inbox_switches() if native else None
current_fingerprint = compute_fingerprint()
cache = load_cache()

idle_variable = ("AGENT_CHROME_DISCOVERY_IDLE_TIMEOUT" if chrome else
                 "AGENT_HEADLESS_IDLE_TIMEOUT" if headless else "AGENT_PEEKABOO_IDLE_TIMEOUT")
idle_default = 30.0 if chrome else DEFAULT_PEEKABOO_IDLE_TIMEOUT
try:
    idle_timeout = float(os.environ.get(idle_variable, str(idle_default)))
except ValueError:
    idle_timeout = idle_default

child = None
backend_state = "stopped"
backend_gen = 0
chrome_used_gen = None
backend_got_initialized_notif = False
active_calls = 0
last_activity = time.monotonic()
client_init_params = None
client_initialized = False
live_init_result = None
live_tools_result = None
served_tools_sig = None
shutting_down = False
eof_deadline = None
chrome_connected = False
chrome_idle_detached = False
chrome_revision = 0
observed_revision = 0
last_chrome_tabs_section = None

backend_lock = threading.RLock()
backend_cond = threading.Condition(backend_lock)
session_busy = False
session_waiters = {}
child_io_lock = threading.Lock()
pending = {}
tool_requests = set()
cancelled_requests = set()
pending_lock = threading.Lock()
output_lock = threading.Lock()
janitor_request_lock = threading.Lock()
janitor_ready = None
janitor_results = None
workers_lock = threading.Lock()
worker_threads = []

if (peekaboo_mode or headless or native or chrome) and idle_timeout > 0:
    threading.Thread(target=idle_watchdog, daemon=True).start()

signal.signal(signal.SIGINT, stop_on_signal)
signal.signal(signal.SIGTERM, stop_on_signal)

interrupted = False
try:
    for line in sys.stdin.buffer:
        message, validation_error = validate_incoming_message(line)
        if validation_error is not None:
            write_line(validation_error)
            continue
        if message is None:
            continue

        method = message.get("method")
        has_id = "id" in message
        req_id = message.get("id")

        if method == "initialize" and has_id:
            with backend_lock:
                client_init_params = message.get("params") or {}
                req_proto = client_init_params.get("protocolVersion") if isinstance(client_init_params.get("protocolVersion"), str) else None
                cached_init, _ = cached_entry_for_protocol(cache, req_proto)
            if cached_init is not None:
                raw_reply = encode({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": copy.deepcopy(cached_init),
                })
                write_line(add_instructions(raw_reply))
            else:
                try:
                    ensure_backend(fetch_tools=False)
                    with backend_lock:
                        init_res = copy.deepcopy(live_init_result)
                    raw_reply = encode({"jsonrpc": "2.0", "id": req_id, "result": init_res})
                    write_line(add_instructions(raw_reply))
                except Exception as exc:
                    write_line(encode({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32000, "message": f"MCP backend initialize failed: {exc}"},
                    }))
            continue

        if method == "notifications/initialized":
            with backend_lock:
                client_initialized = True
                proc = child if (backend_state == "running" and not backend_got_initialized_notif) else None
                if proc is not None:
                    backend_got_initialized_notif = True
            if proc is not None:
                try:
                    with child_io_lock:
                        proc.stdin.write(line)
                        proc.stdin.flush()
                except Exception:
                    pass
            continue

        if method == "tools/list" and has_id:
            paged = bool((message.get("params") or {}).get("cursor"))
            with backend_lock:
                is_running = backend_state == "running" and child is not None and child.poll() is None
                req_proto = (client_init_params or {}).get("protocolVersion") if isinstance(client_init_params, dict) else None
                _, cached_tools_entry = cached_entry_for_protocol(cache, req_proto)
                if not paged and not is_running and cached_tools_entry is not None:
                    served_tools_sig = tools_signature(cached_tools_entry)
                    cached_tools_copy = copy.deepcopy(cached_tools_entry)
                else:
                    cached_tools_copy = None
            if cached_tools_copy is not None:
                raw_reply = encode({"jsonrpc": "2.0", "id": req_id, "result": cached_tools_copy})
                write_line(describe_tools(raw_reply) if (chrome or headless or peekaboo_mode) else raw_reply)
                continue
            begin_call()
            try:
                proc, active_gen = ensure_backend(fetch_tools=False)
                raw_reply = send_and_wait(proc, active_gen, req_id, line, timeout=30.0)
                if not paged:
                    try:
                        parsed = json.loads(raw_reply)
                        if isinstance(parsed.get("result"), dict):
                            with backend_lock:
                                live_tools_result = parsed["result"]
                                served_tools_sig = None
                                if live_init_result is not None:
                                    save_cache(live_init_result, live_tools_result, req_proto=req_proto)
                    except Exception:
                        pass
                write_line(describe_tools(raw_reply) if (chrome or headless or peekaboo_mode) else raw_reply)
            except Exception as exc:
                write_line(encode({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32000, "message": f"MCP backend tools/list failed: {exc}"},
                }))
            finally:
                end_call()
            continue

        if has_id and method in DISCOVERY_LISTS and "cursor" not in (message.get("params") or {}):
            capability, result_key = DISCOVERY_LISTS[method]
            with backend_lock:
                req_proto = (client_init_params or {}).get("protocolVersion")
                init, _ = cached_entry_for_protocol(cache, req_proto)
                if backend_state == "running":
                    init = live_init_result
                caps = (init or {}).get("capabilities")
            if isinstance(caps, dict) and capability not in caps:
                write_line(encode({"jsonrpc": "2.0", "id": req_id, "result": {result_key: []}}))
                continue

        if method == "ping" and has_id:
            # #28: Answer MCP ping locally without resetting backend idle time.
            write_line(encode({"jsonrpc": "2.0", "id": req_id, "result": {}}))
            continue

        if method == "tools/call" and has_id:
            tool_name = (message.get("params") or {}).get("name")
            if chrome and tool_name == PROFILE_AUTH_TOOL_NAME:
                arguments = (message.get("params") or {}).get("arguments")
                write_line(profile_auth_response(req_id, arguments))
                continue
            if peekaboo_mode and tool_name == WAIT_FOR_USER_TOOL_NAME:
                spawn_worker(handle_wait_for_user, message, line)
                continue
            if peekaboo_mode:
                expired_reply = check_expired_snapshot(message)
                if expired_reply is not None:
                    write_line(expired_reply)
                    continue
            with pending_lock:
                duplicate = req_id in tool_requests
                tool_requests.add(req_id)
            if duplicate:
                write_line(jsonrpc_error(req_id, -32600, "Duplicate active tool request ID"))
                continue
            spawn_worker(handle_tool_call, message, line)
            continue

        if has_id and method is not None:
            spawn_worker(handle_other_request, message, line)
            continue

        if method == "notifications/cancelled":
            cancel_params = message.get("params") or {}
            cancel_id = cancel_params.get("requestId") if isinstance(cancel_params, dict) else None
            if not isinstance(cancel_id, (str, int)) or isinstance(cancel_id, bool):
                continue
            with pending_lock:
                if cancel_id in tool_requests:
                    cancelled_requests.add(cancel_id)
                    if cancel_id in session_waiters:
                        session_waiters[cancel_id].set()
                for (p_gen, p_id), waiter in pending.items():
                    if p_id == cancel_id or waiter[2] == cancel_id:
                        cancelled_requests.add(cancel_id)
                        waiter[0].set()
                        if p_id != cancel_id:
                            cancel_params["requestId"] = p_id
                            line = encode(message)
                        break
                else:
                    continue

        # Never send a cancellation for a retired worker to its replacement.
        with backend_lock:
            if method == "notifications/cancelled" and p_gen != backend_gen:
                continue
            proc = child if backend_state == "running" else None
        if proc is not None:
            try:
                with child_io_lock:
                    proc.stdin.write(line)
                    proc.stdin.flush()
            except Exception:
                pass
except KeyboardInterrupt:
    interrupted = True
finally:
    if interrupted:
        with backend_lock:
            shutting_down = True
            backend_cond.notify_all()
    else:
        # #13: On EOF, stop accepting work and finish within one overall shutdown deadline.
        shutdown_budget = min(5.0, max(0.5, lock_wait_timeout()))
        shutdown_deadline = time.monotonic() + shutdown_budget
        with backend_lock:
            eof_deadline = shutdown_deadline
            backend_cond.notify_all()
        with pending_lock:
            for ready in session_waiters.values():
                ready.set()
        with workers_lock:
            pending_workers = list(worker_threads)
        for w in pending_workers:
            rem = shutdown_deadline - time.monotonic()
            if rem <= 0:
                break
            w.join(timeout=rem)
        with backend_lock:
            shutting_down = True
            backend_cond.notify_all()
    stop_backend(for_idle=False)
    if journal is not None:
        journal.close()
    if handshake_lock_file is not None:
        handshake_lock_file.close()
    lock_file.close()
