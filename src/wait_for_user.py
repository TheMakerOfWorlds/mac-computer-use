"""Lock-free wait_for_user helper for Peekaboo MCP lanes.

Polls cheap local signals (~1 Hz, zero screenshots, no peekaboo.lock):
- HID idle time from `ioreg -c IOHIDSystem -d 4` (no permissions required)
- Frontmost application from `lsappinfo`
- Optional window presence via Peekaboo CLI `window list` (read-only)
- Optional conditions: window_closed, app_frontmost, helper_trusted,
  peekaboo_trusted, file_exists:<path>

Caps a single call at 300s (~5 min) and returns status="still_waiting" if not
yet satisfied so MCP clients do not time out. Emits progress callbacks every
~15s so serialized-mcp.py can send MCP notifications/progress.
"""
import json
import os
import re
import subprocess
import time
from pathlib import Path

import helper_client
from settings import HOME, PEEK, resolved_paths, load, CONFIG

HID_IDLE_RE = re.compile(r'"HIDIdleTime"\s*=\s*(\d+)')
LSAPP_NAME_RE = re.compile(r'"LSDisplayName"\s*=\s*"([^"]+)"')
MAX_SINGLE_CALL_SECONDS = 300.0
PROGRESS_INTERVAL_SECONDS = 15.0
POLL_INTERVAL_SECONDS = 1.0


def read_hid_idle_seconds():
    """Return macOS HID idle time in seconds via ioreg (requires no TCC grants)."""
    try:
        out = subprocess.check_output(
            ["/usr/sbin/ioreg", "-c", "IOHIDSystem", "-d", "4"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        )
        m = HID_IDLE_RE.search(out)
        if m:
            return int(m.group(1)) / 1_000_000_000.0
    except Exception:
        pass
    return None


def read_frontmost_app():
    """Return the display name of the frontmost macOS application."""
    try:
        asn = subprocess.check_output(
            ["/usr/bin/lsappinfo", "front"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        ).strip()
        if not asn:
            return ""
        info = subprocess.check_output(
            ["/usr/bin/lsappinfo", "info", "-only", "name", asn],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
        )
        m = LSAPP_NAME_RE.search(info)
        if m:
            return m.group(1)
    except Exception:
        pass
    return ""


def _peekaboo_cli_path():
    try:
        cfg = load() if CONFIG.is_file() else {}
        return resolved_paths(cfg)["peekaboo_cli"]
    except Exception:
        return PEEK / "peekaboo"


def check_peekaboo_trusted():
    """Return True if Peekaboo reports both Accessibility and Screen Recording granted."""
    cli = _peekaboo_cli_path()
    try:
        if not cli or not os.access(cli, os.X_OK):
            return False
    except OSError:
        return False
    cmd = [str(cli), "permissions", "status", "--json"]
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=3.0, check=False)
        if res.returncode != 0 or not res.stdout.strip():
            return False
        payload = json.loads(res.stdout)
        perms = payload.get("data", {}).get("permissions", [])
        by_name = {p.get("name", "").lower(): bool(p.get("isGranted")) for p in perms if isinstance(p, dict)}
        return by_name.get("accessibility", False) and by_name.get("screen recording", False)
    except Exception:
        return False


NO_WINDOWS_RE = re.compile(r"\bno windows\b|\b0 windows\b|windows\s*\(0\)", re.I)


def check_window_present(app, window_title=None):
    """Return True if a matching window is present, False if positively absent, or None if unknown."""
    cli = _peekaboo_cli_path()
    if not os.access(cli, os.X_OK):
        return None
    cmd = [str(cli), "window", "list"]
    if app:
        cmd.extend(["--app", str(app)])
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=3.0, check=False)
        if res.returncode != 0:
            return None
        out = res.stdout or ""
        lines = out.splitlines()
        has_window_entries = any("[ID:" in line for line in lines)
        if has_window_entries:
            if window_title:
                needle = window_title.lower()
                return any(needle in line.lower() and "[ID:" in line for line in lines)
            return True
        if NO_WINDOWS_RE.search(out):
            return False
        # Unparseable or empty output without a clear empty-inventory marker is unknown.
        return None
    except Exception:
        return None


def check_condition(until, *, app=None, window_title=None, frontmost="", helper_trusted_fn=None,
                    peekaboo_trusted_fn=None, window_present_fn=None, file_exists_fn=None):
    if not until:
        return False, None
    u = str(until).strip()
    if u == "helper_trusted":
        ok = (helper_trusted_fn or helper_client.is_trusted)()
        return bool(ok), "Lanes Helper now trusted"
    if u == "peekaboo_trusted":
        if peekaboo_trusted_fn is None or peekaboo_trusted_fn is check_peekaboo_trusted:
            cli = _peekaboo_cli_path()
            try:
                cli_ok = bool(cli and os.access(cli, os.X_OK))
            except OSError:
                cli_ok = False
            if not cli_ok:
                return False, f"Peekaboo CLI not installed at {cli} (native lanes use MacControlLanes.app's own wait_for_user)"
        ok = (peekaboo_trusted_fn or check_peekaboo_trusted)()
        return bool(ok), "Peekaboo permissions granted"
    if u == "app_frontmost":
        if not app:
            return False, None
        ok = frontmost.lower() == app.lower()
        return ok, f"{app} is now frontmost"
    if u == "window_closed":
        present = (window_present_fn or check_window_present)(app, window_title)
        label = window_title or app or "target window"
        if present is None:
            return False, f"window state unknown for {label}"
        return (present is False), f"{label} closed"
    if u.startswith("file_exists:"):
        target = u[len("file_exists:"):].strip()
        if not target:
            return False, None
        ok = (file_exists_fn or (lambda p: Path(p).expanduser().exists()))(target)
        return bool(ok), f"file exists: {target}"
    raise ValueError(f"Unsupported 'until' condition: {until}")


def run_wait(
    *,
    idle_seconds=8.0,
    timeout_seconds=600.0,
    app=None,
    window_title=None,
    until=None,
    max_call_seconds=MAX_SINGLE_CALL_SECONDS,
    poll_interval=POLL_INTERVAL_SECONDS,
    progress_interval=PROGRESS_INTERVAL_SECONDS,
    on_progress=None,
    clock=time.monotonic,
    sleep_fn=time.sleep,
    hid_idle_fn=read_hid_idle_seconds,
    frontmost_fn=read_frontmost_app,
    helper_trusted_fn=helper_client.is_trusted,
    peekaboo_trusted_fn=check_peekaboo_trusted,
    window_present_fn=check_window_present,
    file_exists_fn=None,
):
    """Wait until user interacts and goes idle, or `until` condition is met, or call cap/timeout expires."""
    idle_req = max(1.0, float(idle_seconds))
    total_timeout = max(1.0, float(timeout_seconds))
    cap = min(total_timeout, float(max_call_seconds))

    # Validate `until` upfront.
    if until is not None and str(until).strip():
        valid_exact = {"window_closed", "app_frontmost", "helper_trusted", "peekaboo_trusted"}
        u = str(until).strip()
        if u not in valid_exact and not u.startswith("file_exists:"):
            raise ValueError(
                "until must be one of: window_closed, app_frontmost, helper_trusted, "
                "peekaboo_trusted, or file_exists:<path>"
            )

    start = clock()
    last_progress = start
    initial_front = frontmost_fn() or ""
    last_front = initial_front
    interacted = False
    interacted_app = None
    app_seen_frontmost = bool(app and initial_front.lower() == app.lower())
    app_switched_away = False
    interaction_start = None
    interaction_end = None

    while True:
        now = clock()
        elapsed = now - start
        front = frontmost_fn() or ""
        idle = hid_idle_fn()

        if front and front != last_front:
            interacted = True
            interacted_app = front
            if interaction_start is None:
                interaction_start = now
            interaction_end = now
            if app and front.lower() == app.lower():
                app_seen_frontmost = True
            elif app and app_seen_frontmost and front.lower() != app.lower():
                app_switched_away = True
            last_front = front

        if idle is not None and idle < min(2.0, idle_req):
            interacted = True
            if interacted_app is None and front:
                interacted_app = front
            if interaction_start is None:
                interaction_start = now
            interaction_end = now

        if until:
            met, detail = check_condition(
                until,
                app=app,
                window_title=window_title,
                frontmost=front,
                helper_trusted_fn=helper_trusted_fn,
                peekaboo_trusted_fn=peekaboo_trusted_fn,
                window_present_fn=window_present_fn,
                file_exists_fn=file_exists_fn,
            )
            if met:
                parts = []
                if interacted and interacted_app:
                    dur = max(1, int(round((interaction_end or now) - (interaction_start or start))))
                    parts.append(f"interacted with {interacted_app} {dur} s")
                if idle is not None and idle >= 1.0:
                    parts.append(f"idle {int(round(idle))} s")
                if detail:
                    parts.append(detail)
                return {
                    "status": "completed",
                    "condition_met": True,
                    "interacted": interacted,
                    "elapsed_seconds": round(elapsed, 1),
                    "idle_seconds": round(idle, 1) if idle is not None else None,
                    "frontmost_app": front,
                    "summary": ", ".join(parts) if parts else (detail or "condition met"),
                }

        # Non-`until` completion: user interacted and then went idle (or interacted with `app` and switched away).
        if not until:
            if app and app_switched_away and (idle is None or idle >= min(2.0, idle_req)):
                dur = max(1, int(round((interaction_end or now) - (interaction_start or start))))
                return {
                    "status": "completed",
                    "condition_met": True,
                    "interacted": True,
                    "elapsed_seconds": round(elapsed, 1),
                    "idle_seconds": round(idle, 1) if idle is not None else None,
                    "frontmost_app": front,
                    "summary": f"interacted with {app} {dur} s, switched to {front}",
                }
            if interacted and idle is not None and idle >= idle_req:
                dur = max(1, int(round((interaction_end or now) - (interaction_start or start))))
                who = interacted_app or front or "macOS"
                return {
                    "status": "completed",
                    "condition_met": True,
                    "interacted": True,
                    "elapsed_seconds": round(elapsed, 1),
                    "idle_seconds": round(idle, 1),
                    "frontmost_app": front,
                    "summary": f"interacted with {who} {dur} s, idle {int(round(idle))} s",
                }

        if elapsed >= cap:
            status = "still_waiting" if cap < total_timeout else "timeout"
            reason = (
                f"still waiting after {int(round(elapsed))} s (call wait_for_user again to keep waiting)"
                if status == "still_waiting"
                else f"timed out after {int(round(elapsed))} s"
            )
            return {
                "status": status,
                "condition_met": False,
                "interacted": interacted,
                "elapsed_seconds": round(elapsed, 1),
                "idle_seconds": round(idle, 1) if idle is not None else None,
                "frontmost_app": front,
                "summary": reason,
            }

        if on_progress and (now - last_progress) >= progress_interval:
            last_progress = now
            on_progress(elapsed, f"Waiting for user ({int(round(elapsed))}s elapsed, frontmost: {front or 'unknown'})")

        sleep_fn(min(poll_interval, max(0.05, cap - elapsed)))
