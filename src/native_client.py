"""Minimal MCP stdio client for MacControlLanes.app (`lanesctl mcp`)."""
import io
import json
import re
import select
import subprocess
import time

REF_LINE_RE = re.compile(r"^\s*(e\d+)\s+(.*)$")


class NativeMCPError(RuntimeError):
    """Raised when a native MCP session or tool call fails."""


class NativeMCPClient:
    """Line-delimited JSON-RPC 2.0 MCP client over stdio for `lanesctl mcp`."""

    def __init__(self, lanesctl_path, *, popen=subprocess.Popen, timeout=15.0, clock=time.monotonic):
        self.lanesctl_path = lanesctl_path
        self._popen = popen
        self._timeout = float(timeout)
        self._clock = clock
        self._proc = None
        self._next_id = 0

    @property
    def command(self):
        return [
            str(self.lanesctl_path),
            "mcp",
            "--lane",
            "desktop",
            "--surface",
            "compact",
            "--engine",
            "native",
        ]

    def __enter__(self):
        try:
            self._proc = self._popen(
                self.command,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        except OSError as exc:
            raise NativeMCPError(str(exc)) from None
        try:
            init_id = self._send_request(
                "initialize",
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "mac-control-lanes-bootstrap", "version": "1"},
                },
            )
            self._read_response(init_id, self._timeout)
            self._send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
        except Exception:
            self.close()
            raise
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False

    def close(self):
        proc = self._proc
        self._proc = None
        if proc is None:
            return
        for stream in (getattr(proc, "stdin", None),):
            if stream is not None:
                try:
                    stream.close()
                except Exception:
                    pass
        try:
            proc.wait(timeout=3)
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=2)
            except Exception:
                pass
        for stream in (getattr(proc, "stdout", None), getattr(proc, "stderr", None)):
            if stream is not None:
                try:
                    stream.close()
                except Exception:
                    pass

    def _send(self, payload):
        if self._proc is None or self._proc.stdin is None:
            raise NativeMCPError("native MCP process is not running")
        try:
            self._proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
            self._proc.stdin.flush()
        except OSError as exc:
            raise NativeMCPError(f"failed writing to native MCP server: {exc}") from None

    def _send_request(self, method, params):
        self._next_id += 1
        req_id = self._next_id
        self._send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        return req_id

    def _readline_with_timeout(self, deadline):
        stdout = self._proc.stdout
        if stdout is None:
            raise NativeMCPError("native MCP stdout closed")
        fd = None
        try:
            fd = stdout.fileno()
        except (AttributeError, io.UnsupportedOperation, OSError, ValueError):
            fd = None
        if fd is not None:
            remaining = deadline - self._clock()
            if remaining <= 0:
                raise NativeMCPError("timed out waiting for native MCP response")
            ready, _, _ = select.select([fd], [], [], remaining)
            if not ready:
                raise NativeMCPError("timed out waiting for native MCP response")
        line = stdout.readline()
        if not line:
            stderr_text = ""
            if self._proc.stderr is not None:
                try:
                    stderr_text = (self._proc.stderr.read() or "").strip()
                except Exception:
                    stderr_text = ""
            detail = stderr_text.splitlines()[-1] if stderr_text else "native MCP server closed stdout"
            raise NativeMCPError(detail)
        return line

    def _read_response(self, req_id, timeout):
        deadline = self._clock() + timeout
        while True:
            line = self._readline_with_timeout(deadline)
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(msg, dict) or msg.get("id") != req_id:
                continue
            if "error" in msg:
                err = msg["error"]
                if isinstance(err, dict):
                    raise NativeMCPError(err.get("message") or str(err))
                raise NativeMCPError(str(err))
            return msg.get("result") or {}

    def call_tool(self, name, arguments=None, *, timeout=None):
        req_id = self._send_request("tools/call", {"name": name, "arguments": arguments or {}})
        result = self._read_response(req_id, self._timeout if timeout is None else float(timeout))
        if isinstance(result, dict) and result.get("isError"):
            texts = [
                item.get("text", "")
                for item in (result.get("content") or [])
                if isinstance(item, dict) and item.get("type") == "text"
            ]
            detail = " ".join(t.strip() for t in texts if t.strip()) or f"tool '{name}' returned error"
            raise NativeMCPError(detail)
        return result


def find_button_ref(observe_result, label):
    """Extract (ref, receipt) for a button matching `label` from an `observe` tool result."""
    if not isinstance(observe_result, dict):
        return None, None
    structured = observe_result.get("structuredContent")
    receipt = structured.get("receipt") if isinstance(structured, dict) else None
    if not receipt:
        return None, None
    text = "\n".join(
        item.get("text", "")
        for item in (observe_result.get("content") or [])
        if isinstance(item, dict) and item.get("type") == "text"
    )
    needle = label.lower()
    fallback_ref = None
    for line in text.splitlines():
        match = REF_LINE_RE.match(line)
        if not match:
            continue
        ref, rest = match.group(1), match.group(2)
        if needle not in rest.lower():
            continue
        role = rest.split(None, 1)[0].lower() if rest.strip() else ""
        if role in ("btn", "button"):
            return ref, receipt
        if fallback_ref is None:
            fallback_ref = ref
    if fallback_ref:
        return fallback_ref, receipt
    return None, None


def _ordered_chrome_windows(manage_result):
    structured = manage_result.get("structuredContent") if isinstance(manage_result, dict) else None
    rows = structured.get("result") if isinstance(structured, dict) else None
    if not isinstance(rows, list):
        return []
    preferred, others = [], []
    for row in rows:
        if not isinstance(row, dict) or not row.get("window"):
            continue
        title = str(row.get("title") or "").lower()
        if "chrome web store" in title or "playwright" in title:
            preferred.append(row["window"])
        else:
            others.append(row["window"])
    return preferred + others


def click_chrome_button(client, label, *, timeout=10.0, poll_interval=0.5, clock=time.monotonic, sleep_fn=time.sleep):
    """Poll Chrome windows via `manage` + `observe` up to `timeout` s, then `act` click `label`."""
    deadline = clock() + float(timeout)
    while True:
        listing = client.call_tool("manage", {"op": "window.list", "app": "com.google.Chrome"})
        for win in _ordered_chrome_windows(listing):
            obs = client.call_tool("observe", {"window": win, "find": {"text": label}})
            ref, receipt = find_button_ref(obs, label)
            if ref and receipt:
                client.call_tool("act", {"receipt": receipt, "steps": [{"op": "click", "ref": ref}], "foreground": True})
                return True
        if clock() >= deadline:
            raise NativeMCPError(f"button '{label}' not found in Chrome within {timeout:.0f}s")
        sleep_fn(poll_interval)
