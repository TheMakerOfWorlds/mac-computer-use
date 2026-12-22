#!/usr/bin/env python3
"""MCP stdio lane on another Mac, reached over SSH, that tolerates that Mac being offline.

usage: ssh-mcp-client.py HOST COMMAND [ARGS...]
       ssh-mcp-client.py --cache-path HOST COMMAND [ARGS...]

The other Mac is not always online. This
proxy answers the MCP handshake itself, so the server never shows as "failed"
when the Mac is offline:
  - initialize and tools/list are answered from a cache of the last real
    connection (~/.cache/mac-control-lanes/remote-mcp/), with a note in the
    server instructions that the Mac may be offline;
  - SSH connects lazily, on the first tool call (or in the background when the
    cache is only a seed or missing);
  - when the Mac is unreachable, a tool call returns a normal tool error that
    says the Mac is offline, so the model can tell the user; a later call
    reconnects automatically;
  - after each connection the cache is refreshed, and tools/list_changed is
    sent if the tool list differs from what the client was given.
Once connected, messages pass through unchanged in both directions, except
tools/list: the proxy asks for the tool list itself as part of connecting and
answers the client from that. It never has a request of its own in flight
alongside the client's, because Peekaboo MCP 4.9.9 mixes two replies written at
the same time into unreadable output, which would leave the client waiting.
"""
import collections
import copy
import hashlib
import json
import os
import re
import shlex
import sys
import threading
import time

CACHE_REFRESH_AFTER = float(os.environ.get("MCL_REMOTE_CACHE_REFRESH_AFTER", "600"))  # seconds
INIT_WAIT = 5.0           # no cache: how long initialize waits for a live handshake
RETRY_AFTER = 5.0         # after a failure, calls this soon fail immediately
CACHE_DIR = os.path.expanduser(os.environ.get("MCL_REMOTE_CACHE_DIR") or "~/.cache/mac-control-lanes/remote-mcp")
SSH = os.environ.get("AGENT_REMOTE_SSH_TEST_BINARY") or "/usr/bin/ssh"   # test hook only
NETWORK_ERRORS = (
    "timed out", "no route to host", "could not resolve", "connection refused",
    "network is unreachable", "host is down", "connection closed by",
    "connection reset", "broken pipe", "nodename nor servname",
)


def cache_path_for(host, remote_command):
    digest = hashlib.sha256(f"{host}\0{remote_command}".encode()).hexdigest()[:12]
    words = re.sub(r"[^A-Za-z0-9]+", "-", remote_command.rsplit("/", 1)[-1]).strip("-")
    return os.path.join(CACHE_DIR, f"{host}-{words}-{digest}.json"[:150])


args = sys.argv[1:]
print_cache_path = bool(args) and args[0] == "--cache-path"
if print_cache_path:
    args = args[1:]
if len(args) < 2:
    raise SystemExit(__doc__.split("\n\n")[1])
host = args[0]
remote_command = " ".join(shlex.quote(value) for value in args[1:])
cache_path = cache_path_for(host, remote_command)
if print_cache_path:
    print(cache_path)
    raise SystemExit(0)
label = os.environ.get("AGENT_REMOTE_LABEL") or host
try:
    SSH_CONNECT_TIMEOUT = max(1, min(60, int(os.environ.get("AGENT_REMOTE_TIMEOUT") or "10")))
except ValueError:
    SSH_CONNECT_TIMEOUT = 10
CONNECT_WAIT = SSH_CONNECT_TIMEOUT + 20.0   # a tool call waits this long for SSH plus the lane's server to start

LANE_NOTE = (
    f"Remote lane on {label} over SSH (not always online). "
    "If offline, note it and continue with other work rather than retrying; a later call reconnects automatically."
)


def log(message):
    try:
        sys.stderr.write(f"[ssh-mcp-client {host}] {message}\n")
        sys.stderr.flush()
    except Exception:
        pass


def encode(message):
    return (json.dumps(message, separators=(",", ":")) + "\n").encode()


out_lock = threading.Lock()


def to_client(data):
    if isinstance(data, dict):
        data = encode(data)
    with out_lock:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()


def load_cache():
    try:
        with open(cache_path) as handle:
            data = json.load(handle)
        if isinstance(data.get("initialize"), dict) and isinstance(data.get("tools"), dict):
            return data
    except Exception:
        pass
    return None


live_results = {}   # initialize / tools results seen from a real connection


def save_cache(**updates):
    """Record live results; write the cache once both halves are real."""
    global cache
    live_results.update(updates)
    if "initialize" not in live_results or "tools" not in live_results:
        return
    req_proto = (client_init_params or {}).get("protocolVersion")
    if not isinstance(req_proto, str) or not req_proto:
        req_proto = live_results["initialize"].get("protocolVersion")
    by_proto = copy.deepcopy((cache or {}).get("by_protocol_version") or {})
    if isinstance(req_proto, str) and req_proto:
        by_proto[req_proto] = {
            "initialize": copy.deepcopy(live_results["initialize"]),
            "tools": copy.deepcopy(live_results["tools"]),
        }
    data = {
        "initialize": copy.deepcopy(live_results["initialize"]),
        "tools": copy.deepcopy(live_results["tools"]),
        "requested_protocol_version": req_proto,
        "by_protocol_version": by_proto,
        "updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    try:
        os.makedirs(CACHE_DIR, mode=0o700, exist_ok=True)
        temp = f"{cache_path}.{os.getpid()}.{threading.get_ident()}.tmp"
        with open(temp, "w") as handle:
            json.dump(data, handle)
        os.replace(temp, cache_path)
    except Exception as error:
        try:
            os.unlink(temp)
        except Exception:
            pass
        log(f"could not save cache: {error}")
    cache = data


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
    # Legacy cache files without requested_protocol_version match only if negotiated version equals req_proto.
    if cached_req is None and isinstance(top_init, dict) and isinstance(top_tools, dict):
        if top_init.get("protocolVersion") == req_proto:
            return top_init, top_tools
    return None, None


def cache_age():
    try:
        return time.time() - os.path.getmtime(cache_path)
    except OSError:
        return float("inf")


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
    return {"jsonrpc": "2.0", "id": message_id, "error": {"code": code, "message": message}}


def validate_incoming_message(raw_line):
    """Validate incoming client JSON-RPC line. Returns (message_dict, error_dict)."""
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
    message_id = message.get("id")
    if has_id and not is_valid_jsonrpc_id(message_id):
        return None, jsonrpc_error(None, -32600, "Invalid Request: id must be a string, integer, or null")
    if "method" in message:
        method = message.get("method")
        if not isinstance(method, str) or not method:
            return None, jsonrpc_error(message_id if has_id else None, -32600, "Invalid Request: method must be a non-empty string")
        params = message.get("params")
        if "params" in message and params is not None and not isinstance(params, (dict, list)):
            return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: expected object or array")
        if method == "initialize":
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: initialize params must be an object")
        elif method == "tools/list":
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: tools/list params must be an object")
            if isinstance(params, dict) and "cursor" in params and params["cursor"] is not None and not isinstance(params["cursor"], str):
                return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: cursor must be a string")
        elif method == "tools/call":
            if not isinstance(params, dict) or not isinstance(params.get("name"), str) or not params.get("name"):
                return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: tools/call requires a string name")
            if "arguments" in params and params["arguments"] is not None and not isinstance(params["arguments"], dict):
                return None, jsonrpc_error(message_id if has_id else None, -32602, "Invalid params: tools/call arguments must be an object")
        elif method in ("ping", "resources/list", "resources/templates/list", "prompts/list"):
            if params is not None and not isinstance(params, dict):
                return None, jsonrpc_error(message_id if has_id else None, -32602, f"Invalid params: {method} params must be an object")
    else:
        if not has_id or ("result" not in message and "error" not in message):
            return None, jsonrpc_error(message_id if has_id else None, -32600, "Invalid Request: missing method or response fields")
    return message, None


lock = threading.RLock()
changed = threading.Condition(lock)
state = "offline"          # offline | connecting | online
conn = None
last_failure = float("-inf")   # no failure yet; time.monotonic() starts near 0 in this Python
last_reason = ""
client_init_params = None
client_initialized = False
served_signature = None    # tool names the client was given while not online
pending = {}               # client request id -> (method, tool name), forwarded to the remote
MAX_CALLS = 32
queued_calls = {}  # Ordered by arrival, drained by one worker even on a slow SSH handshake.
dispatching = False
shutting_down = False
cache = load_cache()
next_id = 0


class Connection:
    def __init__(self):
        global next_id
        import subprocess  # Cached sessions can start without loading the SSH launcher.

        next_id += 1
        self.init_id = f"ssh-mcp-client-init-{next_id}"
        self.tools_id = f"ssh-mcp-client-tools-{next_id}"
        self.init_result = None
        self.timed_out = False
        self.tools_result = None   # live tool list; None until known, or once the remote says it changed
        self.refresh_only = False  # started only to refresh the cache; closed once that is done
        self.stderr_tail = collections.deque(maxlen=12)
        self.write_lock = threading.Lock()
        self.proc = subprocess.Popen(
            [
                SSH, "-T",
                "-o", "BatchMode=yes",
                "-o", "ControlMaster=no",
                "-o", "ControlPath=none",
                "-o", "ControlPersist=no",
                "-o", f"ConnectTimeout={SSH_CONNECT_TIMEOUT}",
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3",
                host, remote_command,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.stderr_thread = threading.Thread(target=self.read_stderr, daemon=True)
        try:
            self.stderr_thread.start()
            threading.Thread(target=self.read_stdout, daemon=True).start()
            threading.Thread(target=self.watchdog, daemon=True).start()
        except RuntimeError:
            self.kill()
            self.proc.wait()
            raise
        params = copy.deepcopy(client_init_params) if client_init_params else {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "ssh-mcp-client", "version": "2"},
        }
        self.send({"jsonrpc": "2.0", "id": self.init_id, "method": "initialize", "params": params})

    def send(self, data):
        if isinstance(data, dict):
            data = encode(data)
        try:
            with self.write_lock:
                self.proc.stdin.write(data)
                self.proc.stdin.flush()
            return True
        except Exception:
            return False

    def close(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass

    def kill(self):
        try:
            self.proc.kill()
        except Exception:
            pass

    def watchdog(self):
        time.sleep(CONNECT_WAIT)
        with lock:
            stuck = conn is self and state == "connecting"
        if stuck:
            self.timed_out = True
            self.kill()

    def read_stderr(self):
        for raw in self.proc.stderr:
            line = raw.decode(errors="replace").rstrip()
            if line:
                self.stderr_tail.append(line)
                log(line)

    def read_stdout(self):
        try:
            for line in self.proc.stdout:
                try:
                    message = json.loads(line)
                except Exception:
                    if line.strip():
                        log(f"ignored {len(line)} bytes of output that is not JSON")
                    continue
                if not isinstance(message, dict):
                    continue
                message_id = message.get("id")
                valid_id = isinstance(message_id, (str, int)) and not isinstance(message_id, bool)
                if valid_id and "method" not in message and message_id == self.init_id:
                    on_remote_initialized(self, message)
                    continue
                if valid_id and "method" not in message and message_id == self.tools_id:
                    on_remote_tools(self, message)
                    continue
                with lock:
                    if conn is not self:
                        continue
                    if message.get("method") == "notifications/tools/list_changed":
                        self.tools_result = None   # the client's next tools/list is forwarded
                    elif "method" not in message and valid_id:
                        entry = pending.pop(message_id, None)
                        if entry is None:
                            continue
                        method = entry[0]
                        if method == "tools/list" and isinstance(message.get("result"), dict):
                            self.tools_result = message["result"]
                            save_cache(tools=message["result"])
                to_client(line)
        except Exception as exc:
            log(f"stdout reader error: {exc}")
        finally:
            try:
                self.proc.wait(timeout=5)
            except Exception:
                pass
            try:
                self.stderr_thread.join(timeout=1)
            except Exception:
                pass
            on_remote_lost(self)

    def failure_reason(self):
        lines = [line for line in self.stderr_tail if not line.startswith("[ssh-mcp-client")]
        code = self.proc.returncode
        text = " ".join(lines[-3:]).strip()
        lowered = text.lower()
        if self.timed_out:
            return "offline", f"no answer within {int(CONNECT_WAIT)} seconds"
        if code == 255 or any(word in lowered for word in NETWORK_ERRORS) or not text:
            detail = next((line for line in reversed(lines) if line.lower().startswith("ssh:")), text)
            return "offline", detail or "SSH could not reach it"
        return "server", f"the lane's server there exited (code {code}): {lines[-1][:300]}"


def on_remote_initialized(connection, message):
    with lock:
        if conn is not connection:
            return
        if not isinstance(message.get("result"), dict):
            connection.stderr_tail.append(f"initialize failed: {json.dumps(message.get('error'))[:300]}")
            connection.kill()
            return
        connection.init_result = message["result"]
        save_cache(initialize=message["result"])
        connection.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        connection.send({"jsonrpc": "2.0", "id": connection.tools_id, "method": "tools/list", "params": {}})
        # Still "connecting": nothing from the client is forwarded until this
        # tools/list is answered, so the two replies cannot be written together.


def on_remote_tools(connection, message):
    """The reply to the proxy's own tools/list completes the connection."""
    global state, served_signature, conn
    with lock:
        if conn is not connection:
            return
        notify = False
        if isinstance(message.get("result"), dict):
            connection.tools_result = message["result"]
            save_cache(tools=message["result"])
            stale = served_signature is not None and served_signature != tools_signature(message["result"])
            served_signature = None
            notify = stale and client_initialized
        state = "online"
        changed.notify_all()
        close_unused_refresh()
        if conn is not connection:
            return
    log("connected")
    if notify:
        to_client({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})


def offline_text(tool_name=None):
    what = f"`{tool_name}`" if tool_name else "this request"
    if last_reason.startswith("server:"):
        return (
            f"The {label} is reachable, but {what} could not run because "
            f"{last_reason[len('server:'):].strip()}. Tell the user this lane is unavailable "
            "right now; do not keep retrying."
        )
    reason = last_reason[len("offline:"):].strip() if last_reason.startswith("offline:") else last_reason
    return (
        f"The {label} is offline or unreachable right now, so {what} is unavailable"
        f"{f' ({reason})' if reason else ''}. Tell the user this lane is unavailable "
        f"because the {label} is offline; do not keep retrying. It reconnects "
        "automatically on a later call once that Mac is back online."
    )


def offline_reply(message_id, method, tool_name=None, *, uncertain=False):
    if method == "tools/call":
        text = offline_text(tool_name)
        if uncertain:
            text = (f"Lost contact with {label} during `{tool_name}`. Outcome unknown: the action may have "
                    "taken effect. Inspect the target before repeating it. Do not automatically retry.")
        return {
            "jsonrpc": "2.0",
            "id": message_id,
            "result": {"content": [{"type": "text", "text": text}], "isError": True},
        }
    return {"jsonrpc": "2.0", "id": message_id, "error": {"code": -32000, "message": offline_text()}}


def on_remote_lost(connection):
    global state, conn, last_failure, last_reason
    with lock:
        if conn is not connection:
            return
        kind, reason = connection.failure_reason()
        was_online = state == "online"
        conn = None
        state = "offline"
        last_failure = time.monotonic()
        last_reason = f"{kind}: {reason}"
        lost = list(pending.items())
        pending.clear()
        changed.notify_all()
    if not shutting_down:
        log(("disconnected: " if was_online else "unavailable: ") + reason)
    for message_id, (method, tool_name) in lost:
        if method == "tools/list":
            with lock:
                result = cached_tools()
            to_client({"jsonrpc": "2.0", "id": message_id, "result": result})
        else:
            to_client(offline_reply(message_id, method, tool_name, uncertain=True))


def start_connect():
    """Start a connection attempt; call with the lock held."""
    global state, conn, last_failure, last_reason
    if state != "offline":
        return
    try:
        conn = Connection()
    except (OSError, RuntimeError) as exc:
        last_failure = time.monotonic()
        last_reason = f"offline: SSH launcher unavailable ({type(exc).__name__})"
        changed.notify_all()
        return
    state = "connecting"
    changed.notify_all()


def wait_online(timeout, retry=True, for_calls=False):
    deadline = time.monotonic() + timeout
    with lock:
        if for_calls and (shutting_down or not queued_calls):
            return False
        if not for_calls and conn is not None:
            conn.refresh_only = False
        if state == "offline":
            if retry and time.monotonic() - last_failure >= RETRY_AFTER:
                start_connect()
                if conn is not None and for_calls:
                    conn.refresh_only = True  # Keep the connection only after dispatch.
            else:
                return False
        while state == "connecting":
            if for_calls and (shutting_down or not queued_calls):
                return False
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            changed.wait(remaining)
        return state == "online"


def forward(message, line, method=None):
    """Send a client request to the remote; call with the lock held while online."""
    conn.refresh_only = False   # a real request: keep this connection
    message_id = message.get("id")
    if message_id is not None and "method" in message:
        pending[message_id] = (method or message["method"], (message.get("params") or {}).get("name"))
    if not conn.send(line) and message_id is not None:
        pending.pop(message_id, None)
        return False
    return True


def with_note(result):
    result = copy.deepcopy(result)
    # The lane's own text is written on the other Mac, where "this Mac" means that one.
    existing = (result.get("instructions") or "").replace(" on this Mac", f" on {label}")
    result["instructions"] = f"{existing}\n\n{LANE_NOTE}" if existing else LANE_NOTE
    tools = result.setdefault("capabilities", {}).setdefault("tools", {})
    tools["listChanged"] = True
    return result


def handle_initialize(message):
    global client_init_params
    with lock:
        client_init_params = message.get("params") or {}
        req_proto = client_init_params.get("protocolVersion") if isinstance(client_init_params.get("protocolVersion"), str) else None
        cached_init, _ = cached_entry_for_protocol(cache, req_proto)
        if cached_init is not None:
            # Send the handshake before any work to launch a background refresh.
            to_client({"jsonrpc": "2.0", "id": message["id"], "result": with_note(cached_init)})
        have_real_cache = cached_init is not None and not (cache or {}).get("seed")
        if not have_real_cache:
            start_connect()   # seed, protocol mismatch, or no cache: connect/refresh
        elif cache_age() > CACHE_REFRESH_AFTER and state == "offline":
            # Serve the cache now; refresh it in the background so instructions and tools
            # changed on the other Mac reach the next session even if this one never calls the lane.
            start_connect()
            if conn is not None:
                conn.refresh_only = True
    if cached_init is not None:
        return
    wait_online(INIT_WAIT, retry=False)
    with lock:
        result = conn.init_result if conn else None
    if result is None:
        result = {
            "protocolVersion": req_proto or "2025-06-18",
            "capabilities": {"tools": {"listChanged": True}},
            "serverInfo": {"name": f"ssh-mcp-client ({label})", "version": "2"},
        }
    to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": with_note(result)})


def cached_tools():
    """The cached tool list, remembered so a different live list is announced. Lock held."""
    global served_signature
    req_proto = (client_init_params or {}).get("protocolVersion")
    _, entry_tools = cached_entry_for_protocol(cache, req_proto)
    if entry_tools is not None:
        result = copy.deepcopy(entry_tools)
    elif cache is not None and isinstance(cache.get("tools"), dict):
        result = copy.deepcopy(cache["tools"])
    else:
        result = {"tools": []}
    served_signature = tools_signature(result)
    return result


def handle_tools_list(message, line):
    cursor = (message.get("params") or {}).get("cursor")
    paged = bool(cursor)
    with lock:
        online = state == "online" and conn is not None
        live = conn.tools_result if online else None
        if online and (paged or live is None):
            # A later page, or the remote said its list changed: ask the remote.
            if forward(message, line, method="tools/list-page" if paged else None):
                return
        if live is not None:
            result = live
            to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": result})
            return
        if not paged:
            req_proto = (client_init_params or {}).get("protocolVersion")
            _, entry_tools = cached_entry_for_protocol(cache, req_proto)
            raw_cached = entry_tools if entry_tools is not None else ((cache or {}).get("tools") if isinstance(cache, dict) else None)
            if isinstance(raw_cached, dict) and raw_cached.get("tools"):
                result = cached_tools()
                to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": result})
                return

    # Cache has no tools or a cursor page was requested while offline: try connecting (respecting cooldown).
    if wait_online(INIT_WAIT, retry=True):
        with lock:
            if state == "online" and conn is not None:
                if paged:
                    if forward(message, line, method="tools/list-page"):
                        return
                elif conn.tools_result is not None:
                    result = conn.tools_result
                    to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": result})
                    return
                elif forward(message, line):
                    return

    if paged:
        # Never return the first page or a nextCursor pointing back to the same page.
        to_client(offline_reply(message.get("id"), "tools/list"))
        return
    with lock:
        result = cached_tools()
        # Strip nextCursor if offline and empty, so a client cannot loop.
        if not result.get("tools"):
            result.pop("nextCursor", None)
    to_client({"jsonrpc": "2.0", "id": message.get("id"), "result": result})


def close_unused_refresh():
    """Cancellation can race the last handshake reply. Called with the lock held."""
    global conn, state
    if state == "online" and conn and conn.refresh_only and not pending and not queued_calls:
        finished, conn = conn, None
        state = "offline"
        changed.notify_all()
        finished.close()
        finished.kill()


def dispatch_calls():
    global dispatching
    while True:
        with lock:
            if not queued_calls or shutting_down:
                dispatching = False
                return
            message_id = next(iter(queued_calls))
            message, line = queued_calls[message_id]
            online = wait_online(CONNECT_WAIT + 2, for_calls=True)
            # The condition wait releases the lock. An ID can be cancelled and reused.
            if shutting_down or queued_calls.get(message_id, (None,))[0] is not message:
                continue
            del queued_calls[message_id]
            attempted = online and state == "online" and conn is not None
            if attempted and forward(message, line):
                continue
        to_client(offline_reply(message_id, "tools/call", message["params"]["name"], uncertain=attempted))


EMPTY_LISTS = {
    "resources/list": {"resources": []},
    "resources/templates/list": {"resourceTemplates": []},
    "prompts/list": {"prompts": []},
    "ping": {},
}

try:
    for line in sys.stdin.buffer:
        message, validation_error = validate_incoming_message(line)
        if validation_error is not None:
            to_client(validation_error)
            continue
        if message is None:
            continue
        method = message.get("method")
        message_id = message.get("id")
        if method == "initialize" and "id" in message:
            handle_initialize(message)
        elif method == "notifications/initialized":
            client_initialized = True   # the proxy initializes the remote itself
        elif method == "tools/list" and "id" in message:
            handle_tools_list(message, line)
        elif method == "tools/call" and message_id is not None:
            with lock:
                if message_id in queued_calls or message_id in pending:
                    to_client(jsonrpc_error(message_id, -32600, "Duplicate active tool request ID"))
                    continue
                if len(queued_calls) + len(pending) >= MAX_CALLS:
                    to_client(jsonrpc_error(message_id, -32000, "Lane busy. Request not dispatched."))
                    continue
                queued_calls[message_id] = (message, line)
                if not dispatching:
                    try:
                        threading.Thread(target=dispatch_calls, daemon=True).start()
                        dispatching = True
                    except RuntimeError:
                        del queued_calls[message_id]
                        to_client(jsonrpc_error(message_id, -32000, "Lane busy. Request not dispatched."))
        else:
            with lock:
                if method == "notifications/cancelled":
                    params = message.get("params")
                    cancel_id = params.get("requestId") if isinstance(params, dict) else None
                    if not isinstance(cancel_id, (str, int)) or isinstance(cancel_id, bool):
                        continue
                    if queued_calls.pop(cancel_id, None) is not None:
                        changed.notify_all()
                        close_unused_refresh()
                        continue
                    if pending.pop(cancel_id, None) is None:
                        continue
                online = state == "online" and conn is not None
                if online and (method is None or message_id is None):
                    conn.send(line)          # notifications and replies to server requests
                    continue
                if online and forward(message, line):
                    continue
            if message_id is None or method is None:
                continue
            if method in EMPTY_LISTS:
                to_client({"jsonrpc": "2.0", "id": message_id, "result": EMPTY_LISTS[method]})
            else:
                to_client(offline_reply(message_id, method))
except KeyboardInterrupt:
    pass
finally:
    with lock:
        shutting_down = True
        queued_calls.clear()
        changed.notify_all()
        current = conn
        was_online = state == "online"
    if current is not None:
        current.close()
        try:
            # A live lane gets a moment to exit cleanly; a pending attempt is dropped.
            current.proc.wait(timeout=5 if was_online else 0.2)
        except Exception:
            current.kill()
