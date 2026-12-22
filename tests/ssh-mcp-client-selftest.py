"""Scenario tests for ssh-mcp-client.py.

usage: python3 -I ssh-mcp-client-selftest.py [path to a client to test]

Runs six scenarios with a fixture MCP server, disposable cache and fake SSH.
"""
import json, os, queue, shutil, signal, subprocess, sys, tempfile, threading, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
CLIENT = sys.argv[1] if len(sys.argv) > 1 else str(HERE.parent / "src/ssh-mcp-client.py")
COMMAND = [sys.executable, "-I", str(HERE / "fake-server.py")]
fixture_home = tempfile.TemporaryDirectory()
os.environ["HOME"] = fixture_home.name
os.environ["FAKE_SERVER_INSTRUCTIONS"] = "Fixture control on this Mac."
failures = []

def check(label, ok, detail=""):
    print("   %s %s %s" % ("ok  " if ok else "FAIL", label, detail), flush=True)
    if not ok:
        failures.append(label)

def cache_path(host):
    return subprocess.check_output([sys.executable, "-I", CLIENT, "--cache-path", host] + COMMAND, text=True).strip()

class Lane:
    def __init__(self, host, ssh, extra_env=None):
        env = dict(os.environ, AGENT_REMOTE_SSH_TEST_BINARY=os.path.join(HERE, ssh), AGENT_REMOTE_LABEL="Test Mac")
        env.update(extra_env or {})
        self.proc = subprocess.Popen([sys.executable, "-I", CLIENT, host] + COMMAND, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
        self.inbox = queue.Queue()
        self.seen = []
        threading.Thread(target=self.pump, daemon=True).start()
    def pump(self):
        for line in self.proc.stdout:
            self.inbox.put(json.loads(line))
        self.inbox.put(None)
    def send(self, method, params=None, id=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        if id is not None:
            message["id"] = id
        self.proc.stdin.write((json.dumps(message) + "\n").encode())
        self.proc.stdin.flush()
    def wait(self, want, timeout=40):
        """Return the first message with this id (or this method), remembering the others."""
        for message in list(self.seen):
            if message.get("id") == want or message.get("method") == want:
                self.seen.remove(message)
                return message
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                message = self.inbox.get(timeout=max(0.05, deadline - time.time()))
            except queue.Empty:
                break
            if message is None:
                break
            if message.get("id") == want or message.get("method") == want:
                return message
            self.seen.append(message)
        return None
    def start(self):
        began = time.time()
        self.send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "selftest", "version": "1"}}, 1)
        reply = self.wait(1)
        self.send("notifications/initialized")
        return (reply or {}).get("result", {}), time.time() - began
    def call(self, name, arguments, id):
        began = time.time()
        self.send("tools/call", {"name": name, "arguments": arguments}, id)
        reply = self.wait(id, 60) or {}
        result = reply.get("result", {})
        text = " ".join(part.get("text", "") for part in result.get("content", []) if isinstance(part, dict))
        return result, text, time.time() - began
    def tools(self, id):
        began = time.time()
        self.send("tools/list", {}, id)
        reply = self.wait(id) or {}
        return len(reply.get("result", {}).get("tools", [])) if "result" in reply else -1, time.time() - began
    def close(self):
        began = time.time()
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=15)
        except Exception:
            self.proc.kill()
        return time.time() - began

hosts = ["selftest-live", "selftest-offline", "selftest-none", "selftest-seed"]
for host in hosts:
    try: os.unlink(cache_path(host))
    except FileNotFoundError: pass

print("1. First start with no saved tool list, other Mac reachable")
lane = Lane("selftest-live", "ssh-run-local")
init, took = lane.start()
check("initialize is the live server", init.get("serverInfo", {}).get("name") == "fixture", "(%.2fs)" % took)
check("offline note in instructions", "not always online" in init.get("instructions", ""))
check("lane text names the other Mac", "Fixture control on Test Mac." in init.get("instructions", "") and "on this Mac" not in init.get("instructions", ""))
lane.send("tools/list", {}, 2); lane.send("tools/list", {}, 3)
first, second = lane.wait(2), lane.wait(3)
check("two tool-list requests at once both answered", bool(first and second) and len(first["result"]["tools"]) == 2 and len(second["result"]["tools"]) == 2)
lane.send("prompts/list", {}, 4); lane.send("resources/list", {}, 5)
check("prompts/list and resources/list answered", lane.wait(4) is not None and lane.wait(5) is not None)
result, text, took = lane.call("permissions", {}, 6)
check("tool call works", bool(result) and not result.get("isError"), "(%.2fs) %s" % (took, text[:60].replace("\n", " ")))
check("clean exit", lane.close() < 6)
saved = json.load(open(cache_path("selftest-live")))
check("tool list saved from the real connection", len(saved["tools"]["tools"]) == 2 and not saved.get("seed"))

print("2. Normal start with a saved tool list; connect on first use")
lane = Lane("selftest-live", "ssh-run-local")
init, took = lane.start()
check("initialize answered from the saved copy", took < 1.0, "(%.2fs)" % took)
count, took = lane.tools(2)
check("tool list instant", count == 2 and took < 0.5, "(%.2fs)" % took)
lane.send("tools/call", {"name": "permissions", "arguments": {}}, 7)   # first use: connects now
lane.send("tools/list", {}, 8)                                         # and a tool-list request right behind it
call_reply, list_reply = lane.wait(7, 60), lane.wait(8)
check("first call connects and works", bool(call_reply) and not call_reply.get("result", {}).get("isError"))
check("tool list asked during the call answered", bool(list_reply) and len(list_reply["result"]["tools"]) == 2)
result, text, took = lane.call("permissions", {}, 9)
check("second call reuses the connection", not result.get("isError") and took < 5, "(%.2fs)" % took)
lane.close()

print("2b. Stale saved copy: served instantly, refreshed in the background, then disconnected")
path = cache_path("selftest-live")
data = json.load(open(path)); data["initialize"]["instructions"] = "OLD INSTRUCTIONS"; json.dump(data, open(path, "w"))
os.utime(path, (time.time() - 3600, time.time() - 3600))
lane = Lane("selftest-live", "ssh-run-local")
init, took = lane.start()
check("initialize still instant from the stale copy", took < 1.0 and "OLD INSTRUCTIONS" in init.get("instructions", ""), "(%.2fs)" % took)
deadline = time.time() + 20
while time.time() < deadline and "OLD INSTRUCTIONS" in open(path).read():
    time.sleep(0.2)
check("saved copy refreshed without any tool call", "OLD INSTRUCTIONS" not in open(path).read())
time.sleep(1.0)
children = subprocess.run(["pgrep", "-P", str(lane.proc.pid)], capture_output=True, text=True).stdout.split()
check("refresh connection closed afterwards", not children, str(children))
result, text, took = lane.call("permissions", {}, 2)
check("a later call reconnects and works", bool(result) and not result.get("isError"), "(%.2fs)" % took)
lane.close()

print("2c. Cancellation while the remote server is connecting")
gate = Path(fixture_home.name, "init-gate")
record = Path(fixture_home.name, "cancelled-call")
lane = Lane("selftest-live", "ssh-run-local", {"FAKE_SERVER_INIT_GATE": str(gate)})
lane.start()
lane.send("tools/call", {"name": "sleep", "arguments": {"record": str(record)}}, 2)
lane.send("notifications/cancelled", {"requestId": 2})
lane.send("ping", {}, 3)
check("ping answered before remote is ready", "result" in (lane.wait(3, 1) or {}))
gate.touch()
result, text, took = lane.call("permissions", {}, 4)
check("next call works", bool(result) and not result.get("isError"))
check("cancelled call never sent or answered", lane.wait(2, .2) is None and not record.exists())
lane.close()

print("2d. Cancel a full queue during connection and verify the unused worker disconnects")
gate = Path(fixture_home.name, "burst-gate")
lane = Lane("selftest-live", "ssh-run-local", {"FAKE_SERVER_INIT_GATE": str(gate)})
lane.start()
for idx in range(2, 35):
    lane.send("tools/call", {"name": "sleep", "arguments": {"record": str(record)}}, idx)
check("bounded admission", "not dispatched" in (lane.wait(34, 3) or {}).get("error", {}).get("message", ""))
for idx in range(2, 34):
    lane.send("notifications/cancelled", {"requestId": idx})
lane.send("ping", {}, 35)
check("queue cleared before handshake", "result" in (lane.wait(35, 2) or {}))
gate.touch()
deadline = time.monotonic() + 5
while time.monotonic() < deadline and subprocess.run(["pgrep", "-P", str(lane.proc.pid)], capture_output=True).returncode == 0:
    time.sleep(.05)
check("no connection or dispatched calls left", time.monotonic() < deadline and not record.exists())
result, text, took = lane.call("permissions", {}, 2)
check("reused ID works after cancellation", bool(result) and not result.get("isError"))
lane.close()

print("2e. SSH launch failure releases the request ID")
lane = Lane("selftest-live", str(Path(fixture_home.name, "missing-ssh")))
lane.start()
for attempt in range(2):
    lane.send("tools/call", {"name": "permissions", "arguments": {}}, 2)
    check("launch failure returns offline", (lane.wait(2, 3) or {}).get("result", {}).get("isError"))
lane.close()

print("3. Saved tool list, other Mac offline")
shutil.copy(cache_path("selftest-live"), cache_path("selftest-offline"))
lane = Lane("selftest-offline", "ssh-offline")
init, took = lane.start()
count, took2 = lane.tools(2)
check("start is instant with all tools", took < 1.0 and count == 2, "(%.2fs, %d tools)" % (took, count))
result, text, took = lane.call("see", {}, 3)
check("call reports the Mac is offline", result.get("isError") is True and "Test Mac is offline or unreachable" in text and "`see`" in text, "(%.2fs)" % took)
print("      message: " + text[:200])
result, text, took = lane.call("see", {}, 4)
check("repeat call fails at once", result.get("isError") is True and took < 0.5, "(%.2fs)" % took)
lane.send("ping", {}, 5)
check("ping answered", lane.wait(5) is not None)
took = lane.close()
check("exit is quick", took < 1.0, "(%.2fs)" % took)

print("4. No saved tool list, other Mac offline")
lane = Lane("selftest-none", "ssh-offline")
init, took = lane.start()
check("initialize still answers", "ssh-mcp-client" in init.get("serverInfo", {}).get("name", ""), "(%.2fs)" % took)
count, _ = lane.tools(2)
check("empty tool list, no failure", count == 0)
lane.close()
check("nothing saved", not os.path.exists(cache_path("selftest-none")))

print("5. Out-of-date saved tool list, other Mac reachable")
seed = json.load(open(cache_path("selftest-live")))
seed["tools"]["tools"] = seed["tools"]["tools"][:-1]
seed["seed"] = True
json.dump(seed, open(cache_path("selftest-seed"), "w"))
lane = Lane("selftest-seed", "ssh-run-local")
init, took = lane.start()
count, _ = lane.tools(2)
check("starts from the saved list", count == 1 and took < 1.0, "(%.2fs, %d tools)" % (took, count))
check("client told the list changed", lane.wait("notifications/tools/list_changed", 30) is not None)
count, _ = lane.tools(3)
check("fresh list after that", count == 2)
lane.close()
saved = json.load(open(cache_path("selftest-seed")))
check("saved list refreshed", len(saved["tools"]["tools"]) == 2 and not saved.get("seed"))

print("6. Connection lost during a call, then back")
pidfile = os.path.join(fixture_home.name, "server.pid")
lane = Lane("selftest-live", "ssh-run-local", {"LANE_TEST_PIDFILE": pidfile})
lane.start()
result, text, took = lane.call("permissions", {}, 2)
check("connected", not result.get("isError"))
lane.send("tools/call", {"name": "sleep", "arguments": {"duration": 4000}}, 3)
time.sleep(1.0)
os.kill(int(open(pidfile).read()), signal.SIGKILL)
reply = lane.wait(3, 20) or {}
text = " ".join(part.get("text", "") for part in reply.get("result", {}).get("content", []))
check("in-flight call gets an error naming the tool", reply.get("result", {}).get("isError") is True and "`sleep`" in text)
check("lost connection leaves the outcome unknown", "Outcome unknown" in text and "Do not automatically retry" in text)
result, text, took = lane.call("permissions", {}, 4)
check("call right after fails at once", result.get("isError") is True and took < 0.5, "(%.2fs)" % took)
time.sleep(5.2)
result, text, took = lane.call("permissions", {}, 5)
check("later call reconnects by itself", bool(result) and not result.get("isError"), "(%.2fs)" % took)
lane.close()

for host in hosts:
    try: os.unlink(cache_path(host))
    except FileNotFoundError: pass
try: os.unlink(pidfile)
except FileNotFoundError: pass
print("RESULT: %s" % ("all passed" if not failures else "FAILED: " + "; ".join(failures)))
fixture_home.cleanup()
sys.exit(1 if failures else 0)
