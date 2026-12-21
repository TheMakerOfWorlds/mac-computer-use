"""Private, profile-scoped receipts for attached Chrome actions."""
import hashlib
import os
import re
import sqlite3
import stat
import threading
import time
import uuid
from pathlib import Path


STATUS_TOOL = "browser_action_status"
TRACKED = frozenset({
    "browser_click", "browser_type", "browser_fill_form", "browser_select_option",
    "browser_press_key", "browser_mouse_click_xy", "browser_drag", "browser_mouse_drag_xy",
    "browser_file_upload", "browser_drop", "browser_handle_dialog", "browser_run_code_unsafe",
    "browser_check", "browser_uncheck", "browser_press_sequentially", "browser_webmcp_call",
    "browser_evaluate",
})
UUID_PATTERN = re.compile(r"(?:[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})")
ACTION_ID = {
    "type": "string",
    "description": "Action UUID. Repeats blocked for 30 days.",
}
EXPECT_TEXT = {
    "type": "string", "minLength": 1, "maxLength": 256,
    "description": "Check visible text afterward (5s).",
}
STATUS_SCHEMA = {
    "name": STATUS_TOOL,
    "description": "Check an action receipt on this profile without opening Chrome or repeating the action.",
    "inputSchema": {
        "type": "object", "properties": {"actionId": ACTION_ID},
        "required": ["actionId"], "additionalProperties": False,
    },
    "annotations": {"readOnlyHint": True, "openWorldHint": False},
}
RETENTION = 30 * 86400
NOTES = {
    "unconfirmed": "May be running or may have taken effect. Inspect before repeating.",
    "returned": "Tool returned successfully; site outcome not independently checked.",
    "text_observed": "Requested text was visible after the action; this does not prove a transaction.",
    "text_unconfirmed": "Tool returned but requested text was not confirmed. Inspect before repeating.",
}


def normalize_id(value):
    if not isinstance(value, str) or not UUID_PATTERN.fullmatch(value):
        raise ValueError("actionId must be a UUID, not a label or secret")
    return uuid.UUID(value).hex


def prepare(message):
    params = message["params"]
    arguments = dict(params.get("arguments") or {})
    if params["name"] not in TRACKED:
        if "actionId" in arguments or "expectText" in arguments:
            raise ValueError("This tool does not support action receipts or text checks")
        return None, None, message
    key = normalize_id(arguments.pop("actionId")) if "actionId" in arguments else uuid.uuid4().hex
    expected = arguments.pop("expectText", None)
    if "expectText" in (params.get("arguments") or {}) and (
        not isinstance(expected, str) or not expected.strip() or len(expected) > EXPECT_TEXT["maxLength"]
    ):
        raise ValueError("expectText must be 1–256 characters of nonblank text")
    return key, expected, {**message, "params": {**params, "arguments": arguments}}


class Journal:
    def __init__(self, lane):
        base = Path(os.environ.get("MCL_CONFIG_DIR") or Path.home() / ".config/mac-control-lanes")
        self.directory = base.absolute() / "browser-receipts"
        self.lane = lane
        self.lock = threading.Lock()
        self.database = None
        self.identity = None

    def close(self):
        with self.lock:
            if self.database is not None:
                self.database.close()
                self.database = None

    @staticmethod
    def _identity(info):
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_nlink != 1:
            raise ValueError("Unsafe browser receipt file")
        return info.st_dev, info.st_ino

    def _open(self):
        if self.database is None:
            self.directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        info = self.directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("Unsafe browser receipt directory")
        path = self.directory / "actions.sqlite3"
        if self.database is not None:
            if self.identity != self._identity(path.lstat()):
                raise ValueError("Browser receipt file replaced. Inspect the site before continuing.")
            return self.database
        descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            self.identity = self._identity(os.fstat(descriptor))
        finally:
            os.close(descriptor)
        database = sqlite3.connect(path.as_uri() + "?mode=rw", uri=True, timeout=3, check_same_thread=False)
        try:
            if self._identity(path.lstat()) != self.identity:
                raise ValueError("Browser receipt file changed while opening")
            for delay in (0.01, 0.05, None):
                try:
                    database.execute("PRAGMA journal_mode=WAL").fetchone()
                    break
                except sqlite3.OperationalError as error:
                    if delay is None or getattr(error, "sqlite_errorcode", None) != sqlite3.SQLITE_BUSY:
                        raise
                    time.sleep(delay)
            database.execute("PRAGMA synchronous=FULL")
            database.execute("CREATE TABLE IF NOT EXISTS actions (key TEXT PRIMARY KEY, tool TEXT NOT NULL, "
                             "state TEXT NOT NULL, created INTEGER NOT NULL)")
            database.execute("CREATE INDEX IF NOT EXISTS by_age ON actions(created)")
        except Exception:
            database.close()
            raise
        self.database = database
        return database

    def _key(self, action_id):
        return hashlib.sha256(f"{self.lane}\0{normalize_id(action_id)}".encode()).hexdigest()

    def lookup(self, action_id):
        key = self._key(action_id)
        with self.lock, self._open() as database:
            row = database.execute("SELECT tool, state, created FROM actions WHERE key = ? AND created >= ?",
                                   (key, int(time.time()) - RETENTION)).fetchone()
        if not row:
            return None
        tool, state, created = row
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(created))
        return f"{tool} at {stamp}: {state}. {NOTES[state]}"

    def reserve(self, action_id, tool):
        if tool not in TRACKED:
            raise ValueError("Unsupported browser action")
        now = int(time.time())
        with self.lock, self._open() as database:
            database.execute("DELETE FROM actions WHERE created < ?", (now - RETENTION,))
            cursor = database.execute("INSERT OR IGNORE INTO actions VALUES (?, ?, 'unconfirmed', ?)",
                                      (self._key(action_id), tool, now))
            return cursor.rowcount == 1

    def finish(self, action_id, state):
        with self.lock, self._open() as database:
            cursor = database.execute("UPDATE actions SET state = ? WHERE key = ? AND state = 'unconfirmed'",
                                      (state, self._key(action_id)))
            if cursor.rowcount != 1:
                raise RuntimeError("Action receipt no longer available")


def annotate(reply, action_id, state):
    text = f"[action {action_id}] {state}."
    if state != "returned":
        text += " " + NOTES[state]
    error = reply.get("error")
    if isinstance(error, dict):
        error["message"] = f"{error.get('message', 'Backend error')} {text}"
        return reply
    result = reply.get("result")
    if not isinstance(result, dict):
        result = {"isError": True}
        reply = {"jsonrpc": "2.0", "id": reply["id"], "result": result}
    result.setdefault("content", []).append({"type": "text", "text": text})
    result.setdefault("_meta", {})["mac-control-lanes/action"] = {"actionId": action_id, "state": state}
    if state in ("unconfirmed", "text_unconfirmed"):
        result["isError"] = True
    return reply
