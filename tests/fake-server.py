"""A deterministic stdio MCP server for lock and reconnect tests."""
import json
import os
import sys
import time
from pathlib import Path

for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request.get("method")
    if method == "initialize":
        gate = os.environ.get("FAKE_SERVER_INIT_GATE")
        if gate:
            deadline = time.monotonic() + 5
            while not Path(gate).exists() and time.monotonic() < deadline:
                time.sleep(0.01)
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                  "serverInfo": {"name": "fixture", "version": "1"}}
        if os.environ.get("FAKE_SERVER_INSTRUCTIONS"):
            result["instructions"] = os.environ["FAKE_SERVER_INSTRUCTIONS"]
    elif method == "tools/list":
        result = {"tools": [{"name": name, "inputSchema": {"type": "object"}} for name in ("permissions", "sleep")]}
    elif method == "tools/call":
        args = request["params"].get("arguments", {})
        if args.get("record"):
            with Path(args["record"]).open("a") as stream:
                stream.write("start\n")
        time.sleep(args.get("duration", 0) / 1000)
        if args.get("record"):
            with Path(args["record"]).open("a") as stream:
                stream.write("end\n")
        result = {"content": [{"type": "text", "text": args.get("text", "fixture complete")}]}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
