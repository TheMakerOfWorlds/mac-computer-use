import fcntl
import json
import os
from pathlib import Path
import queue
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
sys.path.insert(0, str(SRC))
import wait_for_user  # noqa: E402


class FakeHelperServer:
    """Minimal Unix domain socket server implementing the Lanes Helper protocol."""

    def __init__(self, sock_path, handler):
        self.sock_path = Path(sock_path)
        self.handler = handler
        self.requests = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(self.sock_path))
        os.chmod(self.sock_path, 0o600)
        self._sock.listen(16)
        self._sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(1.0)
                data = b""
                while b"\n" not in data:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                if not data:
                    continue
                req = json.loads(data.split(b"\n", 1)[0].decode("utf-8"))
                self.requests.append(req)
                resp = self.handler(req)
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))

    def close(self):
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)
        try:
            self.sock_path.unlink()
        except OSError:
            pass


class RpcClient:
    """Line-delimited JSON-RPC client over subprocess stdio."""

    def __init__(self, cmd, env):
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self.inbox = queue.Queue()
        self.seen = []
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        for line in self.proc.stdout:
            try:
                self.inbox.put(json.loads(line))
            except Exception:
                self.inbox.put({"_raw": line})
        self.inbox.put(None)

    def send_raw(self, raw_bytes):
        self.proc.stdin.write(raw_bytes)
        self.proc.stdin.flush()

    def send(self, obj):
        self.send_raw((json.dumps(obj) + "\n").encode("utf-8"))

    def wait_id(self, want_id, timeout=10.0):
        for msg in list(self.seen):
            if isinstance(msg, dict) and msg.get("id") == want_id and "method" not in msg:
                self.seen.remove(msg)
                return msg
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                msg = self.inbox.get(timeout=max(0.05, deadline - time.monotonic()))
            except queue.Empty:
                break
            if msg is None:
                break
            if isinstance(msg, dict) and msg.get("id") == want_id and "method" not in msg:
                return msg
            self.seen.append(msg)
        return None

    def wait_method(self, want_method, timeout=10.0):
        for msg in list(self.seen):
            if isinstance(msg, dict) and msg.get("method") == want_method:
                self.seen.remove(msg)
                return msg
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                msg = self.inbox.get(timeout=max(0.05, deadline - time.monotonic()))
            except queue.Empty:
                break
            if msg is None:
                break
            if isinstance(msg, dict) and msg.get("method") == want_method:
                return msg
            self.seen.append(msg)
        return None

    def close(self, timeout=8.0):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            rc = self.proc.wait(timeout=2.0)
        for stream in (self.proc.stdout, self.proc.stderr):
            try:
                if stream:
                    stream.close()
            except Exception:
                pass
        return rc


class RuntimeRobustnessTest(unittest.TestCase):
    def setUp(self):
        self.sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(self.sandbox.cleanup)
        self.home = Path(self.sandbox.name).resolve()
        self.env = {
            "HOME": str(self.home),
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "TMPDIR": str(self.home),
            "MCL_LOCK_DIR": str(self.home / "locks"),
            "MCL_MCP_CACHE_DIR": str(self.home / "mcp-cache"),
            "MCL_REMOTE_CACHE_DIR": str(self.home / "remote-cache"),
            "AGENT_CHALLENGE_NO_NOTIFY": "1",
        }

    def _write_script(self, name, content, executable=False):
        path = self.home / name
        path.write_text(content)
        if executable:
            path.chmod(0o700)
        return path

    def test_01_and_02_helper_fallback_rules(self):
        sock_path = self.home / "helper.sock"
        helper = FakeHelperServer(
            sock_path,
            lambda req: {"ok": True, "typed": len(req.get("text", "")), "op": req.get("op")},
        )
        self.addCleanup(helper.close)

        backend = self._write_script(
            "backend_fallback.py",
            """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fb", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "click", "inputSchema": {"type": "object"}}, {"name": "type", "inputSchema": {"type": "object"}}]}
    elif m == "tools/call":
        args = req["params"].get("arguments", {})
        err_text = args.get("_err", "Background delivery refused before dispatch")
        res = {"isError": True, "content": [{"type": "text", "text": err_text}]}
    else:
        res = {}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )

        env = dict(self.env, MCL_HELPER_SOCKET=str(sock_path))
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "fb-lane", "--peekaboo", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)

        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertIsNotNone(client.wait_id(1))

        # #1: Unknown outcome must NEVER trigger helper fallback; returns re-observe note.
        client.send({
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "pid": 100, "window_id": 10, "coords": "50,60",
                    "_err": "Click did not return a confirmed outcome",
                },
            },
        })
        r2 = client.wait_id(2)
        self.assertTrue(r2["result"]["isError"])
        txt2 = " ".join(c["text"] for c in r2["result"]["content"])
        self.assertIn("see/inspect_ui", txt2)
        self.assertEqual([r for r in helper.requests if r["op"] in ("click", "type", "key")], [])

        # #1: Timeout must NEVER trigger helper fallback.
        client.send({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "pid": 100, "window_id": 10, "coords": "50,60",
                    "_err": "Request timed out waiting for app",
                },
            },
        })
        r3 = client.wait_id(3)
        self.assertTrue(r3["result"]["isError"])
        self.assertEqual([r for r in helper.requests if r["op"] in ("click", "type", "key")], [])

        # #2: Non-global coordinate space must decline fallback.
        client.send({
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "pid": 100, "window_id": 10, "coords": "0.5,0.5", "coordinate_space": "normalized",
                    "_err": "Background click is refused before dispatch",
                },
            },
        })
        r4 = client.wait_id(4)
        self.assertTrue(r4["result"]["isError"])
        self.assertEqual([r for r in helper.requests if r["op"] == "click"], [])

        # #2: type with coords (focus-only) or clear or element targeting must decline fallback.
        for req_id, extra in [
            (5, {"coords": "100,200"}),
            (7, {"on": "elem_1"}),
        ]:
            args = {"pid": 100, "window_id": 10, "text": "abc", "_err": "Background typing is refused before dispatch"}
            args.update(extra)
            client.send({"jsonrpc": "2.0", "id": req_id, "method": "tools/call", "params": {"name": "type", "arguments": args}})
            r = client.wait_id(req_id)
            self.assertTrue(r["result"]["isError"])
        self.assertEqual([r for r in helper.requests if r["op"] in ("click", "type")], [])

        # #1 + #2: Proven undelivered global-points click DOES fall back to helper.
        client.send({
            "jsonrpc": "2.0", "id": 8, "method": "tools/call",
            "params": {
                "name": "click",
                "arguments": {
                    "pid": 100, "window_id": 10, "coords": "120,240",
                    "_err": "Background click is refused before dispatch",
                },
            },
        })
        r8 = client.wait_id(8)
        self.assertFalse(r8["result"].get("isError", False))
        self.assertEqual([r["op"] for r in helper.requests if r["op"] == "click"], ["click"])

        # Real Peekaboo 4.9 pre-dispatch refusals (hidden Electron AX trees) fall back to the helper;
        # type with clear=true selects all in the window first, then types over it.
        before = len(helper.requests)
        client.send({
            "jsonrpc": "2.0", "id": 9, "method": "tools/call",
            "params": {"name": "type", "arguments": {
                "pid": 100, "window_id": 10, "text": "hello", "clear": True,
                "_err": "Execution policy refused 'type' before dispatch because the selected operation target could not be proven background-safe",
            }},
        })
        r9 = client.wait_id(9)
        self.assertFalse(r9["result"].get("isError", False))
        ops = [(r["op"], r.get("chord") or r.get("keys") or r.get("text")) for r in helper.requests[before:]]
        self.assertEqual([o for o, _ in ops], ["key", "type"])
        client.send({
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": {"name": "click", "arguments": {
                "pid": 100, "window_id": 10, "coords": "10,20",
                "_err": "No pressable accessibility element was found at (10, 20) in PID 100.",
            }},
        })
        self.assertFalse(client.wait_id(10)["result"].get("isError", False))

    def test_05_06_17_25_chrome_janitor_invariants(self):
        node = shutil.which("node")
        if not node:
            self.skipTest("node not on PATH")
        janitor = str(SRC / "chrome-tab-janitor.cjs")
        script = f"""
const {{ EventEmitter }} = require('events');
const {{ ExtensionSession }} = require({json.dumps(janitor)});

class FakeSocket extends EventEmitter {{
  constructor(failRemoveId = null) {{
    super();
    this.readyState = 1;
    this.sent = [];
    this.failRemoveId = failRemoveId;
  }}
  send(data) {{
    const msg = JSON.parse(String(data));
    this.sent.push(msg);
    if (msg.id && String(msg.id).startsWith('agent-control-')) {{
      setImmediate(() => {{
        if (msg.method === 'chrome.tabs.remove' && msg.params[0] === this.failRemoveId) {{
          this.emit('message', JSON.stringify({{ id: msg.id, error: {{ message: 'cannot remove' }} }}));
        }} else {{
          this.emit('message', JSON.stringify({{ id: msg.id, result: {{}} }}));
        }}
      }});
    }}
  }}
  close() {{ this.readyState = 3; this.emit('close'); }}
}}

(async () => {{
  // #5a: Picker-claimed about:blank tab (ownNewWindowLaunch=false) is NEVER closed
  const s1 = new FakeSocket();
  const sess1 = new ExtensionSession(s1, {{ ownNewWindowLaunch: false }});
  s1.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: 41, url: 'about:blank' }}] }}));
  s1.emit('message', JSON.stringify({{ method: 'extension.initialized', params: [] }}));
  s1.send(JSON.stringify({{ id: 1, method: 'chrome.tabs.create', params: [{{ url: 'https://a.test' }}] }}));
  s1.emit('message', JSON.stringify({{ id: 1, result: {{ id: 42 }} }}));
  await new Promise(r => setTimeout(r, 20));
  const pickerRemoved = s1.sent.filter(m => m.method === 'chrome.tabs.remove').flatMap(m => m.params);

  // #5b: External navigation via chrome.tabs.onUpdated prevents auto-closing initial blank tab
  const s2 = new FakeSocket();
  const sess2 = new ExtensionSession(s2, {{ ownNewWindowLaunch: true }});
  s2.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: 43, url: 'about:blank', index: 0 }}] }}));
  s2.emit('message', JSON.stringify({{ method: 'extension.initialized', params: [] }}));
  s2.emit('message', JSON.stringify({{ method: 'chrome.tabs.onUpdated', params: [43, {{ url: 'https://user-navigated.test' }}, {{ id: 43, url: 'https://user-navigated.test' }}] }}));
  s2.send(JSON.stringify({{ id: 2, method: 'chrome.tabs.create', params: [{{ url: 'https://b.test' }}] }}));
  s2.emit('message', JSON.stringify({{ id: 2, result: {{ id: 44 }} }}));
  await new Promise(r => setTimeout(r, 20));
  const extNavRemoved = s2.sent.filter(m => m.method === 'chrome.tabs.remove').flatMap(m => m.params);

  // #6: Multi-tab session skips idle detach
  const s3 = new FakeSocket();
  const sess3 = new ExtensionSession(s3, {{ ownNewWindowLaunch: true }});
  sess3.idleDetachMs = 0;
  s3.send(JSON.stringify({{ id: 10, method: 'chrome.debugger.attach', params: [{{ tabId: 50 }}] }}));
  s3.emit('message', JSON.stringify({{ id: 10, result: {{}} }}));
  s3.send(JSON.stringify({{ id: 11, method: 'chrome.debugger.attach', params: [{{ tabId: 51 }}] }}));
  s3.emit('message', JSON.stringify({{ id: 11, result: {{}} }}));
  const multiDetached = await sess3.detachAllIdle();

  // #17: In-flight CDP command blocks idle detach; attach not marked before ack; failed attach kept for retry
  const s4 = new FakeSocket();
  const sess4 = new ExtensionSession(s4, {{ ownNewWindowLaunch: true }});
  sess4.idleDetachMs = 0;
  s4.send(JSON.stringify({{ id: 20, method: 'chrome.debugger.attach', params: [{{ tabId: 60 }}] }}));
  const attachedBeforeAck = sess4.attachedTabs.has(60);
  const pendingBeforeAck = sess4.pendingAttachTabs.has(60);
  s4.emit('message', JSON.stringify({{ id: 20, result: {{}} }}));
  s4.send(JSON.stringify({{ id: 21, method: 'chrome.debugger.sendCommand', params: [{{ tabId: 60 }}, 'Runtime.evaluate', {{}}] }}));
  const detachedDuringCdp = await sess4.detachAllIdle();
  s4.emit('message', JSON.stringify({{ id: 21, result: {{}} }}));
  const detachedAfterCdp = await sess4.detachAllIdle();
  // Fail reattach
  s4.on('message', raw => {{
    const m = JSON.parse(String(raw));
    if (m.method === 'chrome.tabs.onCreated' && m.params[0] && m.params[0].id === 60) {{
      s4.send(JSON.stringify({{ id: 22, method: 'chrome.debugger.attach', params: [{{ tabId: 60 }}] }}));
      setImmediate(() => s4.emit('message', JSON.stringify({{ id: 22, error: {{ message: 'attach denied' }} }})));
    }}
  }});
  const reattachedOnFail = await sess4.reattachAllIdle();
  const attachedAfterFail = sess4.attachedTabs.has(60);
  const retryKeptAfterFail = sess4.idleDetached.has(60) && sess4.failedAttachTabs.has(60);

  // #25: Partial close reports attempted, closedIds, failedIds
  const s5 = new FakeSocket(71);
  const sess5 = new ExtensionSession(s5, {{ ownNewWindowLaunch: true }});
  sess5.owned.add(70);
  sess5.owned.add(71);
  const closeRes = await sess5.closeTabs(300);
  const openAfterPartialClose = s5.readyState === 1;
  s5.failRemoveId = null;
  const retryRes = await sess5.closeTabs(300);

  console.log(JSON.stringify({{
    pickerRemoved,
    extNavRemoved,
    multiDetached,
    attachedBeforeAck,
    pendingBeforeAck,
    detachedDuringCdp,
    detachedAfterCdp,
    reattachedOnFail,
    attachedAfterFail,
    retryKeptAfterFail,
    closeRes, openAfterPartialClose, retryRes, openAfterRetry: s5.readyState === 1,
  }}));
}})();
"""
        res = subprocess.run(
            [node, "-e", script],
            env={"PATH": self.env["PATH"], "AGENT_CHROME_JANITOR_TEST": "1"},
            capture_output=True,
            text=True,
            check=True,
        )
        data = json.loads(res.stdout)
        self.assertEqual(data["pickerRemoved"], [])
        self.assertEqual(data["extNavRemoved"], [])
        self.assertEqual(data["multiDetached"], 0)
        self.assertFalse(data["attachedBeforeAck"])
        self.assertTrue(data["pendingBeforeAck"])
        self.assertEqual(data["detachedDuringCdp"], 0)
        self.assertEqual(data["detachedAfterCdp"], 1)
        self.assertEqual(data["reattachedOnFail"], 0)
        self.assertFalse(data["attachedAfterFail"])
        self.assertTrue(data["retryKeptAfterFail"])
        self.assertEqual(data["closeRes"]["attempted"], [70, 71])
        self.assertEqual(data["closeRes"]["closedIds"], [70])
        self.assertEqual(data["closeRes"]["failedIds"], [71])
        # The connection is the only handle on the tab that refused to close, so it stays up for a retry.
        self.assertTrue(data["closeRes"]["stillConnected"] and data["openAfterPartialClose"])
        self.assertEqual(data["retryRes"]["closedIds"], [71])
        self.assertFalse(data["retryRes"]["stillConnected"] or data["openAfterRetry"])

    def test_07_and_25_chrome_shutdown_does_not_close_tabs_and_partial_browser_close(self):
        sig_log = self.home / "janitor-signals.log"
        backend = self._write_script(
            "backend_janitor.py",
            f"""
import json, os, signal, sys
fd = int(os.environ["AGENT_CHROME_JANITOR_FD"])
log_path = {json.dumps(str(sig_log))}
def on_usr2(signum, frame):
    with open(log_path, "a") as f:
        f.write("SIGUSR2\\n")
    os.write(fd, (json.dumps({{"closed": 1, "attempted": [10, 11], "closedIds": [10], "failedIds": [11], "connected": True}}) + "\\n").encode())
signal.signal(signal.SIGUSR2, on_usr2)
signal.signal(signal.SIGWINCH, lambda *_: os.write(fd, b'{{"retired":true}}\\n'))
os.write(fd, b'{{"ready":true}}\\n')
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {{"protocolVersion": "2025-06-18", "capabilities": {{"tools": {{}}}}, "serverInfo": {{"name": "ch", "version": "1"}}}}
    elif m == "tools/list":
        res = {{"tools": [{{"name": "browser_snapshot", "inputSchema": {{"type": "object"}}}}, {{"name": "browser_close", "inputSchema": {{"type": "object"}}}}]}}
    else:
        res = {{"content": [{{"type": "text", "text": "ok"}}]}}
    print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": res}}), flush=True)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-shutdown", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]

        # 1. EOF shutdown must NOT send SIGUSR2
        c1 = RpcClient(cmd, self.env)
        c1.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        c1.wait_id(1)
        c1.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_snapshot", "arguments": {}}})
        c1.wait_id(2)
        c1.close()
        self.assertFalse(sig_log.exists())

        # 2. SIGTERM shutdown must NOT send SIGUSR2
        c2 = RpcClient(cmd, self.env)
        self.addCleanup(c2.close)
        c2.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        c2.wait_id(1)
        c2.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_snapshot", "arguments": {}}})
        c2.wait_id(2)
        c2.proc.terminate()
        c2.proc.wait(timeout=8)
        self.assertFalse(sig_log.exists())

        # 3. Explicit browser_close sends SIGUSR2 and reports partial failure accurately (#25)
        c3 = RpcClient(cmd, self.env)
        self.addCleanup(c3.close)
        c3.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        c3.wait_id(1)
        c3.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_snapshot", "arguments": {}}})
        c3.wait_id(2)
        c3.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_close", "arguments": {}}})
        r3 = c3.wait_id(3)
        self.assertTrue(r3["result"].get("isError"))
        txt = r3["result"]["content"][0]["text"]
        self.assertIn("11", txt)
        self.assertEqual(sig_log.read_text().splitlines(), ["SIGUSR2"])

    def test_08_in_flight_callback_and_id_collision(self):
        backend = self._write_script(
            "backend_callback.py",
            """
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if "method" not in msg:
        continue
    m = msg.get("method")
    if m == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "cb", "version": "1"}}}), flush=True)
    elif m == "tools/list":
        print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": {"tools": [{"name": "ask", "inputSchema": {"type": "object"}}]}}), flush=True)
    elif m == "tools/call":
        req_id = msg["id"]
        # Send backend->client request using the SAME id to verify separate routing!
        print(json.dumps({"jsonrpc": "2.0", "id": req_id, "method": "sampling/createMessage", "params": {"prompt": "hi"}}), flush=True)
        # Wait for client's reply while tools/call is in flight
        reply_line = sys.stdin.readline()
        reply = json.loads(reply_line)
        print(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "got:" + str(reply.get("result", {}).get("answer"))}]}}), flush=True)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "cb-lane", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, self.env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertIsNotNone(client.wait_id(1))
        client.send({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "ask", "arguments": {}}})
        cb_req = client.wait_method("sampling/createMessage", timeout=5.0)
        self.assertIsNotNone(cb_req)
        self.assertEqual(cb_req["id"], 7)
        client.send({"jsonrpc": "2.0", "id": 7, "result": {"answer": "yes"}})
        r7 = client.wait_id(7, timeout=5.0)
        self.assertIsNotNone(r7)
        self.assertEqual(r7["result"]["content"][0]["text"], "got:yes")

    def test_11_and_12_generation_scoping_and_half_closed_reap(self):
        pid_log = self.home / "pids.log"
        backend = self._write_script(
            "backend_halfclose.py",
            f"""
import json, os, sys, time
with open({json.dumps(str(pid_log))}, "a") as f:
    f.write(f"{{os.getpid()}}\\n")
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": {{"protocolVersion": "2025-06-18", "capabilities": {{"tools": {{}}}}, "serverInfo": {{"name": "hc", "version": "1"}}}}}}), flush=True)
    elif m == "tools/list":
        print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": {{"tools": [{{"name": "halfclose", "inputSchema": {{"type": "object"}}}}, {{"name": "ok", "inputSchema": {{"type": "object"}}}}]}}}}), flush=True)
    elif m == "tools/call":
        name = req["params"]["name"]
        print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": {{"content": [{{"type": "text", "text": f"pid={{os.getpid()}}"}}]}}}}), flush=True)
        if name == "halfclose":
            # Close stdout while staying alive reading stdin
            sys.stdout.flush()
            os.close(1)
            for _ in sys.stdin:
                pass
            sys.exit(0)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "hc-lane", "--peekaboo", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, self.env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertIsNotNone(client.wait_id(1))
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "halfclose", "arguments": {}}})
        r2 = client.wait_id(2)
        self.assertFalse(r2["result"].get("isError", False))
        # Give reader thread a moment to reap half-closed child
        time.sleep(0.3)
        pids = [int(p) for p in pid_log.read_text().splitlines()]
        old_pid = pids[0]
        # Verify old process was reaped (no longer alive)
        deadline = time.monotonic() + 4.0
        alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(old_pid, 0)
                time.sleep(0.05)
            except ProcessLookupError:
                alive = False
                break
        self.assertFalse(alive, f"half-closed backend PID {old_pid} was not reaped")
        # Next call starts a clean replacement generation
        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "ok", "arguments": {}}})
        r3 = client.wait_id(3)
        self.assertFalse(r3["result"].get("isError", False))

    def test_13_session_lock_respects_timeout(self):
        env = dict(self.env, AGENT_LOCK_WAIT_TIMEOUT="0.25")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "sess-timeout", "--",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "sleep", "arguments": {"duration": 900}}})
        time.sleep(0.05)
        t0 = time.monotonic()
        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "permissions", "arguments": {}}})
        r3 = client.wait_id(3, timeout=3.0)
        elapsed = time.monotonic() - t0
        self.assertIsNotNone(r3)
        self.assertTrue(r3["result"].get("isError"))
        self.assertIn("timed out", r3["result"]["content"][0]["text"].lower())
        self.assertLess(elapsed, 0.7)

    def test_14_jsonrpc_validation_local_and_ssh(self):
        # Local serialized-mcp.py
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "val-lane", "--",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        client = RpcClient(cmd, self.env)
        self.addCleanup(client.close)
        client.send_raw(b"{not valid json\n")
        e_parse = client.wait_id(None)
        self.assertEqual(e_parse["error"]["code"], -32700)
        client.send_raw(b"[1, 2, 3]\n")
        e_req = client.wait_id(None)
        self.assertEqual(e_req["error"]["code"], -32600)
        client.send({"jsonrpc": "2.0", "id": 10, "method": "tools/list", "params": "bad"})
        e_params = client.wait_id(10)
        self.assertEqual(e_params["error"]["code"], -32602)
        # Still alive and responsive
        client.send({"jsonrpc": "2.0", "id": 11, "method": "ping"})
        self.assertEqual(client.wait_id(11)["result"], {})

        # SSH proxy ssh-mcp-client.py
        ssh_env = dict(self.env, AGENT_REMOTE_SSH_TEST_BINARY=str(ROOT / "tests/ssh-offline"))
        ssh_cmd = [
            sys.executable, "-I", str(SRC / "ssh-mcp-client.py"), "val-host",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        sclient = RpcClient(ssh_cmd, ssh_env)
        self.addCleanup(sclient.close)
        sclient.send_raw(b"{bad\n")
        self.assertEqual(sclient.wait_id(None)["error"]["code"], -32700)
        sclient.send({"jsonrpc": "2.0", "id": 20, "method": "tools/list", "params": 123})
        self.assertEqual(sclient.wait_id(20)["error"]["code"], -32602)
        sclient.send({"jsonrpc": "2.0", "id": 21, "method": "ping"})
        self.assertEqual(sclient.wait_id(21)["result"], {})

    def test_15_verify_state_pid_window_id_shared_lock(self):
        locks_dir = self.home / "locks"
        locks_dir.mkdir(parents=True, exist_ok=True)
        lock_file = locks_dir / "vstate.lock"
        lock_file.touch()
        env = dict(self.env, AGENT_LOCK_WAIT_TIMEOUT="0.3")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "vstate", "--peekaboo", "--",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        with open(lock_file, "rb") as holder:
            fcntl.flock(holder, fcntl.LOCK_SH)
            try:
                client.send({
                    "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                    "params": {"name": "verify_state", "arguments": {"pid": 4321, "window_id": 99, "predicates": []}},
                })
                r2 = client.wait_id(2, timeout=3.0)
            finally:
                fcntl.flock(holder, fcntl.LOCK_UN)
        self.assertIsNotNone(r2)
        self.assertFalse(r2["result"].get("isError", False))

    def test_16_chrome_connected_only_on_success(self):
        backend = self._write_script(
            "backend_ch_err.py",
            """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "ce", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "browser_snapshot", "inputSchema": {"type": "object"}}]}
    else:
        res = {"isError": True, "content": [{"type": "text", "text": "extension handshake failed"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        locks_dir = self.home / "locks"
        locks_dir.mkdir(parents=True, exist_ok=True)
        lock_file = locks_dir / "ch-err.lock"
        lock_file.touch()
        env = dict(self.env, AGENT_LOCK_WAIT_TIMEOUT="0.25")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-err", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        # First call returns isError=True -> chrome_connected must remain False
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_snapshot", "arguments": {}}})
        r2 = client.wait_id(2)
        self.assertTrue(r2["result"]["isError"])
        # Holding LOCK_EX on handshake.lock must block the retry because chrome_connected is still False!
        hs_lock = locks_dir / "ch-err.handshake.lock"
        hs_lock.touch()
        with open(hs_lock, "rb") as holder:
            fcntl.flock(holder, fcntl.LOCK_EX)
            try:
                client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_snapshot", "arguments": {}}})
                r3 = client.wait_id(3, timeout=3.0)
            finally:
                fcntl.flock(holder, fcntl.LOCK_UN)
        self.assertTrue(r3["result"]["isError"])
        self.assertIn("timed out", r3["result"]["content"][0]["text"].lower())

    def test_18_protocol_version_keyed_cache(self):
        backend = self._write_script(
            "backend_proto.py",
            """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        pv = (req.get("params") or {}).get("protocolVersion", "2025-06-18")
        res = {"protocolVersion": pv, "capabilities": {"tools": {}}, "serverInfo": {"name": "proto", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "ping_tool", "inputSchema": {"type": "object"}}]}
    else:
        res = {}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        # Local serialized-mcp.py
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "proto-lane", "--",
            sys.executable, "-I", str(backend),
        ]
        c1 = RpcClient(cmd, self.env)
        c1.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}})
        self.assertEqual(c1.wait_id(1)["result"]["protocolVersion"], "2025-03-26")
        c1.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        c1.wait_id(2)
        c1.close()

        c2 = RpcClient(cmd, self.env)
        self.addCleanup(c2.close)
        c2.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertEqual(c2.wait_id(1)["result"]["protocolVersion"], "2025-06-18")

        # SSH ssh-mcp-client.py
        ssh_env = dict(self.env, AGENT_REMOTE_SSH_TEST_BINARY=str(ROOT / "tests/ssh-run-local"))
        ssh_cmd = [
            sys.executable, "-I", str(SRC / "ssh-mcp-client.py"), "proto-host",
            sys.executable, "-I", str(backend),
        ]
        s1 = RpcClient(ssh_cmd, ssh_env)
        s1.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}})
        self.assertEqual(s1.wait_id(1)["result"]["protocolVersion"], "2025-03-26")
        s1.close()

        s2 = RpcClient(ssh_cmd, ssh_env)
        self.addCleanup(s2.close)
        s2.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertEqual(s2.wait_id(1)["result"]["protocolVersion"], "2025-06-18")

    def test_19_schema_change_emits_list_changed(self):
        schema_file = self.home / "schema_ver.txt"
        schema_file.write_text("old")
        backend = self._write_script(
            "backend_schema.py",
            f"""
import json, sys
from pathlib import Path
arg_name = Path({json.dumps(str(schema_file))}).read_text().strip()
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {{"protocolVersion": "2025-06-18", "capabilities": {{"tools": {{}}}}, "serverInfo": {{"name": "sc", "version": "1"}}}}
    elif m == "tools/list":
        res = {{"tools": [{{"name": "alpha", "description": "d", "inputSchema": {{"type": "object", "properties": {{arg_name: {{"type": "string"}}}}}}}}]}}
    else:
        res = {{"content": [{{"type": "text", "text": "ok"}}]}}
    print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": res}}), flush=True)
""",
        )
        # Local serialized-mcp.py
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "schema-lane", "--",
            sys.executable, "-I", str(backend),
        ]
        c1 = RpcClient(cmd, self.env)
        c1.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        c1.wait_id(1)
        c1.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        c1.wait_id(2)
        c1.close()

        schema_file.write_text("new")
        c2 = RpcClient(cmd, self.env)
        self.addCleanup(c2.close)
        c2.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        init2 = c2.wait_id(1)
        self.assertTrue(init2["result"]["capabilities"]["tools"]["listChanged"])
        c2.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        c2.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        t2 = c2.wait_id(2)
        self.assertIn("old", t2["result"]["tools"][0]["inputSchema"]["properties"])
        c2.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "alpha", "arguments": {}}})
        c2.wait_id(3)
        notif = c2.wait_method("notifications/tools/list_changed", timeout=5.0)
        self.assertIsNotNone(notif)

    def test_20_ssh_empty_discovery_reconnect_and_cursor_pagination(self):
        flag = self.home / "online.flag"
        toggle_ssh = self._write_script(
            "ssh-toggle",
            f"""#!/bin/sh
if [ ! -f {json.dumps(str(flag))} ]; then
  echo "ssh: connect to host test: Operation timed out" >&2
  exit 255
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) shift; break ;;
  esac
done
exec /bin/sh -c "$*"
""",
            executable=True,
        )
        ssh_env = dict(self.env, AGENT_REMOTE_SSH_TEST_BINARY=str(toggle_ssh))
        ssh_cmd = [
            sys.executable, "-I", str(SRC / "ssh-mcp-client.py"), "disc-host",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        # 1. Start offline with no cache -> tools/list returns 0 tools
        c = RpcClient(ssh_cmd, ssh_env)
        self.addCleanup(c.close)
        c.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        c.wait_id(1)
        c.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        self.assertEqual(c.wait_id(2)["result"]["tools"], [])

        # Bring remote online and wait past RETRY_AFTER (5s)
        flag.write_text("on")
        time.sleep(5.2)
        c.send({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}})
        r3 = c.wait_id(3, timeout=10.0)
        self.assertEqual(len(r3["result"]["tools"]), 2)
        c.close()

        # 2. Multipage cache while offline: requesting cursor must NOT repeat page 1 or same nextCursor
        cache_file = Path(
            subprocess.check_output(
                [sys.executable, "-I", str(SRC / "ssh-mcp-client.py"), "--cache-path", "page-host",
                 sys.executable, "-I", str(ROOT / "tests/fake-server.py")],
                env=ssh_env, text=True,
            ).strip()
        )
        cache_file.parent.mkdir(parents=True, exist_ok=True)
        cache_file.write_text(json.dumps({
            "initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "p", "version": "1"}},
            "tools": {"tools": [{"name": "get", "inputSchema": {"type": "object"}}], "nextCursor": "second"},
            "requested_protocol_version": "2025-06-18",
        }))
        off_env = dict(self.env, AGENT_REMOTE_SSH_TEST_BINARY=str(ROOT / "tests/ssh-offline"))
        pclient = RpcClient(
            [sys.executable, "-I", str(SRC / "ssh-mcp-client.py"), "page-host",
             sys.executable, "-I", str(ROOT / "tests/fake-server.py")],
            off_env,
        )
        self.addCleanup(pclient.close)
        pclient.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        pclient.wait_id(1)
        pclient.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {"cursor": "second"}})
        rp = pclient.wait_id(2, timeout=10.0)
        self.assertIn("error", rp)

    def test_21_unknown_window_observation_not_closed(self):
        # 1. wait_for_user with missing CLI must return None (unknown) and NOT complete window_closed
        with patch.object(wait_for_user, "_peekaboo_cli_path", return_value=self.home / "no-such-cli"):
            self.assertIsNone(wait_for_user.check_window_present("System Settings", "Review"))
            t = [0.0]
            res = wait_for_user.run_wait(
                timeout_seconds=3.0,
                app="System Settings",
                window_title="Review",
                until="window_closed",
                poll_interval=1.0,
                clock=lambda: t[0],
                sleep_fn=lambda dt: t.__setitem__(0, t[0] + dt),
                hid_idle_fn=lambda: 10.0,
                frontmost_fn=lambda: "System Settings",
            )
            self.assertEqual(res["status"], "timeout")
            self.assertFalse(res["condition_met"])

        # 2. serialized-mcp.py click annotator must NOT claim closed on failed re-observation
        backend = self._write_script(
            "backend_reobs.py",
            """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "ro", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "click", "inputSchema": {"type": "object"}}, {"name": "window", "inputSchema": {"type": "object"}}]}
    elif m == "tools/call":
        name = req["params"]["name"]
        if name == "click":
            res = {
                "isError": True,
                "_meta": {"target_receipt": {"pid": 123, "window_id": 456}},
                "content": [{"type": "text", "text": "Click did not return a confirmed outcome"}],
            }
        elif name == "window":
            res = {"isError": True, "content": [{"type": "text", "text": "bridge unavailable"}]}
        else:
            res = {}
    else:
        res = {}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "reobs-lane", "--peekaboo", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, self.env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "click", "arguments": {"pid": 123, "window_id": 456}}})
        r2 = client.wait_id(2)
        combined = " ".join(c["text"] for c in r2["result"]["content"])
        self.assertNotIn("likely succeeded", combined.lower())
        self.assertIn("unknown", combined.lower())

    def test_28_ping_does_not_reset_idle_timeout(self):
        starts_log = self.home / "starts.log"
        backend = self._write_script(
            "backend_idle.py",
            f"""
import json, os, sys
with open({json.dumps(str(starts_log))}, "a") as f:
    f.write(f"{{os.getpid()}}\\n")
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {{"protocolVersion": "2025-06-18", "capabilities": {{"tools": {{}}}}, "serverInfo": {{"name": "id", "version": "1"}}}}
    elif m == "tools/list":
        res = {{"tools": [{{"name": "permissions", "inputSchema": {{"type": "object"}}}}]}}
    else:
        res = {{"content": [{{"type": "text", "text": "ok"}}]}}
    print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": res}}), flush=True)
""",
        )
        env = dict(self.env, AGENT_PEEKABOO_IDLE_TIMEOUT="0.4")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "idle-ping", "--peekaboo", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "permissions", "arguments": {}}})
        client.wait_id(2)
        self.assertEqual(len(starts_log.read_text().splitlines()), 1)
        # Send pings every 0.1s for 0.7s -> backend MUST still idle-stop
        for i in range(7):
            time.sleep(0.1)
            client.send({"jsonrpc": "2.0", "id": 100 + i, "method": "ping"})
            self.assertEqual(client.wait_id(100 + i)["result"], {})
        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "permissions", "arguments": {}}})
        client.wait_id(3)
        self.assertEqual(len(starts_log.read_text().splitlines()), 2)

    def test_29_stable_cache_filename_and_pruning(self):
        cache_dir = self.home / "mcp-cache"
        cache_dir.mkdir(parents=True, exist_ok=True)
        stale = cache_dir / "stable-lane-default-olddigest1234.json"
        stale.write_text("{}")
        old_t = time.time() - (8 * 86400)
        os.utime(stale, (old_t, old_t))

        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "stable-lane", "--",
            sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
        ]
        client = RpcClient(cmd, self.env)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        client.wait_id(2)
        client.close()

        self.assertTrue((cache_dir / "stable-lane-default.json").is_file())
        self.assertFalse(stale.exists())

    def test_31_challenge_annotations_omit_notified_when_suppressed(self):
        for flag, tool, text in [
            ("--chrome", "browser_snapshot", "Page URL: https://example.org/login\nPlease verify you are human (g-recaptcha)"),
            ("--peekaboo", "inspect_ui", "UserNotificationCenter: ExampleApp would like to access your Desktop. Allow / Don't Allow"),
        ]:
            cmd = [
                sys.executable, "-I", str(SRC / "serialized-mcp.py"), f"no-notif-{flag.strip('-')}", flag, "--",
                sys.executable, "-I", str(ROOT / "tests/fake-server.py"),
            ]
            client = RpcClient(cmd, self.env)  # AGENT_CHALLENGE_NO_NOTIFY=1
            client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
            client.wait_id(1)
            client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": {"text": text}}})
            r2 = client.wait_id(2)
            client.close()
            combined = " ".join(c["text"] for c in r2["result"]["content"])
            self.assertIn("[agent-control]", combined)
            self.assertNotIn("user notified", combined.lower())

    def test_32_chrome_parallel_handshake_not_blocked_by_active_shared_calls(self):
        """A new Chrome agent connecting must NOT be blocked by already-connected agents holding LOCK_SH."""
        backend = self._write_script(
            "backend_ch_parallel.py",
            """
import json, sys, time
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "cp", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [
            {"name": "browser_tabs", "inputSchema": {"type": "object"}},
            {"name": "browser_run_code_unsafe", "inputSchema": {"type": "object"}},
        ]}
    else:
        name = (req.get("params") or {}).get("name")
        args = (req.get("params") or {}).get("arguments") or {}
        if name == "browser_run_code_unsafe" and args.get("sleep"):
            time.sleep(float(args["sleep"]))
        res = {"content": [{"type": "text", "text": f"ok:{name}"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        locks_dir = self.home / "locks"
        locks_dir.mkdir(parents=True, exist_ok=True)
        lock_file = locks_dir / "ch-par.lock"
        lock_file.touch()
        env = dict(self.env, AGENT_LOCK_WAIT_TIMEOUT="0.5")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-par", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]
        # Even while another agent holds LOCK_SH on ch-par.lock, a brand-new agent connects cleanly.
        with open(lock_file, "rb") as holder:
            fcntl.flock(holder, fcntl.LOCK_SH)
            try:
                c1 = RpcClient(cmd, env)
                self.addCleanup(c1.close)
                c1.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
                c1.wait_id(1)
                c1.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {}}})
                r2 = c1.wait_id(2, timeout=3.0)
            finally:
                fcntl.flock(holder, fcntl.LOCK_UN)
        self.assertFalse(r2["result"].get("isError", False))

        # Two brand-new agents whose first calls are slow run concurrently once fast browser_tabs handshake completes.
        c2 = RpcClient(cmd, env)
        c3 = RpcClient(cmd, env)
        self.addCleanup(c2.close)
        self.addCleanup(c3.close)
        for c in (c2, c3):
            c.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
            c.wait_id(1)
        t0 = time.monotonic()
        c2.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {"sleep": 0.6}}})
        c3.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {"sleep": 0.6}}})
        r_c2 = c2.wait_id(2, timeout=4.0)
        r_c3 = c3.wait_id(2, timeout=4.0)
        elapsed = time.monotonic() - t0
        self.assertFalse(r_c2["result"].get("isError", False))
        self.assertFalse(r_c3["result"].get("isError", False))
        self.assertLess(elapsed, 1.15)

    def test_33_chrome_hung_call_times_out_recycles_and_unblocks_session(self):
        """A hung Chrome call must time out cleanly, recycle the backend, and allow the next call to succeed."""
        backend = self._write_script(
            "backend_ch_hang.py",
            """
import json, sys, time
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "ch", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [{"name": "browser_run_code_unsafe", "inputSchema": {"type": "object"}}]}
    else:
        args = (req.get("params") or {}).get("arguments") or {}
        if args.get("hang"):
            time.sleep(30.0)
        res = {"content": [{"type": "text", "text": "recovered-ok"}]}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        env = dict(self.env, AGENT_CHROME_CALL_TIMEOUT="0.4", AGENT_LOCK_WAIT_TIMEOUT="1.0")
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-hang", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {"hang": True}}})
        r2 = client.wait_id(2, timeout=3.0)
        self.assertTrue(r2["result"]["isError"])
        self.assertIn("recycled", r2["result"]["content"][0]["text"].lower())

        # Subsequent call on the same session must immediately succeed without "busy with another call".
        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {}}})
        r3 = client.wait_id(3, timeout=3.0)
        self.assertFalse(r3["result"].get("isError", False))
        self.assertIn("recovered-ok", r3["result"]["content"][0]["text"])

    def test_35_chrome_cancel_frees_session_and_keeps_backend(self):
        """A cancelled call frees the session for the next call; the backend (and its tabs) keeps running and sees the cancel."""
        seen = self.home / "cancel-seen.log"
        backend = self._write_script(
            "backend_ch_cancel.py",
            f"""
import json, os, sys
for line in sys.stdin:
    req = json.loads(line)
    if req.get("method") == "notifications/cancelled":
        open({str(seen)!r}, "a").write(json.dumps(req["params"]) + "\\n")
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {{"protocolVersion": "2025-06-18", "capabilities": {{"tools": {{}}}}, "serverInfo": {{"name": "cx", "version": "1"}}}}
    elif m == "tools/list":
        res = {{"tools": [{{"name": "browser_run_code_unsafe", "inputSchema": {{"type": "object"}}}}]}}
    elif ((req.get("params") or {{}}).get("arguments") or {{}}).get("hang"):
        continue  # never answers, like a stuck frame
    else:
        res = {{"content": [{{"type": "text", "text": f"pid={{os.getpid()}}"}}]}}
    print(json.dumps({{"jsonrpc": "2.0", "id": req["id"], "result": res}}), flush=True)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-cancel", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, dict(self.env, AGENT_LOCK_WAIT_TIMEOUT="2.0"))
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {}}})
        first = client.wait_id(2, timeout=3.0)["result"]["content"][0]["text"]
        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {"hang": True}}})
        time.sleep(0.3)
        client.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 3, "reason": "user"}})
        client.send({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {}}})
        after = client.wait_id(4, timeout=3.0)["result"]["content"][0]["text"]
        self.assertEqual(after, first)  # same backend process: nothing was killed
        self.assertIsNone(client.wait_id(3, timeout=0.3))  # no reply for the cancelled request
        self.assertIn('"requestId": 3', seen.read_text())

    def test_34_chrome_rejects_isolation_and_compacts_responses_and_tools(self):
        backend = self._write_script(
            "backend_ch_compact.py",
            """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    m = req.get("method")
    if m == "initialize":
        res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "cc", "version": "1"}}
    elif m == "tools/list":
        res = {"tools": [
            {"name": "browser_tabs", "inputSchema": {"type": "object"}},
            {"name": "browser_snapshot", "inputSchema": {"type": "object"}},
            {"name": "browser_run_code_unsafe", "inputSchema": {"type": "object"}},
            {"name": "browser_mouse_click_xy", "inputSchema": {"type": "object"}},
            {"name": "browser_start_video", "inputSchema": {"type": "object"}},
            {"name": "browser_video_show_actions", "inputSchema": {"type": "object"}},
            {"name": "browser_annotate", "inputSchema": {"type": "object"}},
        ]}
    else:
        name = (req.get("params") or {}).get("name")
        args = (req.get("params") or {}).get("arguments") or {}
        if name == "browser_tabs":
            text = (
                f"### Result\\nhas_isolated={'isolatedContext' in args}\\n"
                "### Open tabs\\n- 0: (current) [Example](https://example.com)"
            )
        else:
            text = (
                "### Result\\n42\\n"
                "### Ran Playwright code\\n```js\\nawait page.locator('body').innerText();\\n```\\n"
                "### Open tabs\\n- 0: (current) [Example](https://example.com)\\n"
                "### Page\\n- Page URL: https://example.com\\n- Page Title: Example\\n- Console: 0 errors, 4 warnings\\n"
                "### Snapshot\\n```yaml\\n- link \\"Go\\" [ref=e1] [cursor=pointer]\\n- generic [ref=e2] [cursor=pointer]: CustomDiv\\n```\\n"
                "### Events\\n- New console entries: ../.local/share/mac-control-lanes/console.log#L1-L4"
            )
        res = {"content": [{"type": "text", "text": text}]}
    print(json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res}), flush=True)
""",
        )
        cmd = [
            sys.executable, "-I", str(SRC / "serialized-mcp.py"), "ch-compact", "--chrome", "--",
            sys.executable, "-I", str(backend),
        ]
        client = RpcClient(cmd, self.env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        client.wait_id(1)
        client.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        tool_names = {t["name"] for t in client.wait_id(2)["result"]["tools"]}
        self.assertIn("browser_run_code_unsafe", tool_names)
        self.assertIn("browser_mouse_click_xy", tool_names)
        # Every tool stays listed by default; AGENT_CHROME_ALL_TOOLS=0 hides the rarely used ones.
        self.assertIn("browser_start_video", tool_names)
        self.assertIn("browser_annotate", tool_names)
        lean = RpcClient([*cmd[:3], "ch-compact-lean", *cmd[4:]], dict(self.env, AGENT_CHROME_ALL_TOOLS="0"))
        self.addCleanup(lean.close)
        lean.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        lean.wait_id(1)
        lean.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        lean_names = {t["name"] for t in lean.wait_id(2)["result"]["tools"]}
        self.assertIn("browser_run_code_unsafe", lean_names)
        self.assertNotIn("browser_start_video", lean_names)
        self.assertNotIn("browser_video_show_actions", lean_names)
        self.assertNotIn("browser_annotate", lean_names)

        client.send({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_tabs", "arguments": {"action": "new", "isolatedContext": "agent-e"}}})
        rejected = client.wait_id(3)["result"]
        self.assertTrue(rejected["isError"])
        self.assertIn("shares this profile", rejected["content"][0]["text"])
        client.send({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "browser_tabs", "arguments": {"action": "new", "isolatedContext": "default"}}})
        t3 = client.wait_id(5)["result"]["content"][0]["text"]
        self.assertIn("has_isolated=False", t3)
        self.assertIn("### Open tabs", t3)

        # Response compaction strips Ran Playwright code, console log path, 0-error console line, [cursor=pointer], and unchanged Open tabs
        client.send({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "browser_run_code_unsafe", "arguments": {"code": "async()=>42"}}})
        t4 = client.wait_id(4)["result"]["content"][0]["text"]
        self.assertIn("### Result\n42", t4)
        self.assertIn("Page URL: https://example.com", t4)
        self.assertNotIn("### Ran Playwright code", t4)
        self.assertNotIn("New console entries", t4)
        self.assertNotIn("Console: 0 errors", t4)
        self.assertIn('- link "Go" [ref=e1]\n', t4)
        self.assertIn("- generic [ref=e2] [cursor=pointer]: CustomDiv", t4)
        self.assertNotIn("### Open tabs", t4)


if __name__ == "__main__":
    unittest.main()
