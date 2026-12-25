import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import time
import unittest
import uuid
from unittest.mock import patch

from test_runtime_robustness import RpcClient, SRC

import chrome_actions


BACKEND = r"""
import json
import os
from pathlib import Path
import signal
import sys
import time

home = Path.home()
fd = int(os.environ['AGENT_CHROME_JANITOR_FD'])

def signal_status(**status):
    os.write(fd, (json.dumps(status) + '\n').encode())

def reattach(signum, frame):
    if (home / 'deny').exists():
        signal_status(connected=True, reattached=0, failed=[12], pending=[12])
    else:
        signal_status(connected=True, reattached=1, failed=[], pending=[])

def cleanup(signum, frame):
    signal_status(connected=True, reattached=1, failed=[], pending=[])
    if (home / 'cleanup-error').exists():
        signal_status(connected=False, closed=0, error='fixture failure')
    elif (home / 'partial').exists():
        signal_status(connected=True, closed=1, attempted=[11, 12], closedIds=[11], failedIds=[12], stillConnected=True)
    else:
        signal_status(disconnected=True)
        if (home / 'release').exists():
            signal_status(connected=True, closed=0, attempted=[12], releasedIds=[12])
        else:
            signal_status(connected=True, closed=1, closedIds=[12])

signal.signal(signal.SIGHUP, reattach)
signal.signal(signal.SIGUSR2, cleanup)
signal.signal(signal.SIGWINCH, lambda *_: signal_status(retired=True))
with (home / 'starts').open('a') as log:
    print(os.getpid(), file=log)
signal_status(ready=True)
for line in sys.stdin:
    request = json.loads(line)
    if 'id' not in request:
        if request.get('method') == 'notifications/cancelled':
            (home / 'cancelled').write_text(str(request['params']['requestId']))
        continue
    method = request.get('method')
    if method == 'initialize':
        result = {'protocolVersion':'2025-06-18','capabilities':{'tools':{}},'serverInfo':{'name':'fixture','version':'1'}}
        if (home / 'supports-resources').exists():
            result['capabilities']['resources'] = {}
    elif method == 'resources/list':
        result = {'resources': [{'uri': 'fixture://example'}]}
    elif method == 'tools/list':
        names = ['browser_tabs','browser_click','browser_snapshot']
        if not (home / 'no-wait-tool').exists():
            names.append('browser_wait_for')
        result = {'tools':[{'name':name,'inputSchema':{'type':'object','properties':
                   {'isolatedContext':{'type':'string'}} if name == 'browser_tabs' else {}}}
                   for name in names]}
    elif method == 'tools/call':
        params = request['params']
        args = params.get('arguments', {})
        name = params['name']
        with (home / 'log').open('a') as log:
            print(json.dumps(params),file=log)
        if (home / ('hang-' + name)).exists():
            continue
        if name == 'browser_tabs' and (home / 'fail-probe').exists():
            result = {'isError':True,'content':[]}
        elif name == 'browser_wait_for':
            if args['text'] == 'Order confirmed':
                result = {'content':[{'type':'text','text':'### Result\nWaited for Order confirmed\n### Page\n- Page URL: https://example.test'}]}
            elif args['text'] == 'empty':
                result = {'content':[]}
            elif args['text'] == 'verification interrupted':
                sys.exit(0)
            elif args['text'] == 'disconnected':
                result = {'content':[{'type':'text','text':'### Result\nWaited for disconnected\n### Page\n- No page attached: detached'}]}
            else:
                result = {'isError':True,'content':[{'type':'text','text':'Timeout'}]}
        elif args.get('target') == 'exit':
            sys.exit(0)
        else:
            if args.get('target') == 'detach':
                signal_status(idleDetached=True, forced=True)
            if args.get('target') == 'delay':
                deadline = time.monotonic() + 5
                while not (home / 'resume').exists() and time.monotonic() < deadline:
                    time.sleep(.01)
            result = {'content':[{'type':'text','text': 'ok'}]}
    else:
        result = {}
    print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}),flush=True)
"""


class ChromeRecoveryTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name).resolve()
        self.env = {
            "HOME": str(self.home), "PATH": os.environ["PATH"],
            "MCL_CONFIG_DIR": str(self.home / "config"),
            "MCL_LOCK_DIR": str(self.home / "locks"),
            "MCL_MCP_CACHE_DIR": str(self.home / "cache"),
            "AGENT_CHALLENGE_NO_NOTIFY": "1",
        }

    def connect(self, lane="fixture"):
        client = RpcClient([sys.executable, "-IB", str(SRC / "serialized-mcp.py"), lane,
                            "--chrome", "--", sys.executable, "-IB", "-c", BACKEND], self.env)
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "method": "initialize", "id": 1, "params": {"protocolVersion": "2025-06-18"}})
        self.assertIn("result", client.wait_id(1))
        client.send({"jsonrpc": "2.0", "method": "tools/list", "id": 2, "params": {}})
        tools = {tool["name"]: tool["inputSchema"]["properties"] for tool in client.wait_id(2)["result"]["tools"]}
        self.assertNotIn("isolatedContext", tools["browser_tabs"])
        self.assertIn("actionId", tools["browser_click"])
        self.assertEqual("expectText" in tools["browser_click"], "browser_wait_for" in tools)
        self.assertIn("browser_action_status", tools)
        return client

    def send(self, client, number, tool="browser_click", **arguments):
        client.send({"jsonrpc": "2.0", "id": number, "method": "tools/call",
                     "params": {"name": tool, "arguments": arguments}})

    def call(self, client, number, tool="browser_click", **arguments):
        self.send(client, number, tool, **arguments)
        return client.wait_id(number, timeout=4)["result"]

    def log(self):
        path = self.home / "log"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def cancel(self, client, number):
        client.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": number}})
        client.send({"jsonrpc": "2.0", "id": 900 + number, "method": "ping"})
        self.assertIn("result", client.wait_id(900 + number))

    def test_discovery_only_worker_stops_and_real_session_survives(self):
        self.env["AGENT_CHROME_DISCOVERY_IDLE_TIMEOUT"] = ".35"
        client = self.connect()
        starts = self.home / "starts"
        pid = int(starts.read_text().strip())
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(.05)
        else:
            self.fail("discovery backend did not retire")
        for c in [client, self.connect()]:
            for idx, (method, key) in enumerate([("resources/list", "resources"),
                    ("resources/templates/list", "resourceTemplates"), ("prompts/list", "prompts")], 3):
                c.send({"jsonrpc": "2.0", "id": idx, "method": method})
                self.assertEqual(c.wait_id(idx)["result"], {key: []})
        self.assertEqual(len(starts.read_text().splitlines()), 1)
        self.send(client, 6, target="delay")
        deadline = time.monotonic() + 5
        while len(self.log()) < 2 and time.monotonic() < deadline:
            time.sleep(.02)
        time.sleep(.55)
        (self.home / "resume").touch()
        self.assertFalse(client.wait_id(6)["result"].get("isError"))
        time.sleep(.55)
        self.call(client, 7, "browser_snapshot")
        self.assertEqual(len(starts.read_text().splitlines()), 2)

    def test_only_confirmed_close_releases_a_used_worker(self):
        self.env["AGENT_CHROME_DISCOVERY_IDLE_TIMEOUT"] = ".35"
        client = self.connect()
        self.call(client, 3, "browser_snapshot")
        release = self.home / "release"
        release.touch()
        self.assertTrue(self.call(client, 4, "browser_close")["isError"])
        time.sleep(.55)
        self.call(client, 5, "browser_snapshot")
        release.unlink()
        self.assertFalse(self.call(client, 6, "browser_close").get("isError"))
        pid = int((self.home / "starts").read_text().strip())
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(.05)
        self.fail("explicitly closed backend was not released")

    def test_forwards_advertised_or_paged_discovery(self):
        (self.home / "supports-resources").touch()
        c = self.connect()
        for idx, params in [(3, {}), (4, {"cursor": "next"})]:
            c.send({"jsonrpc": "2.0", "id": idx, "method": "resources/list", "params": params})
            self.assertEqual(c.wait_id(idx)["result"]["resources"][0]["uri"], "fixture://example")

    def test_cancel_internal_wait_releases_session_and_forwards_child_id(self):
        for name, prefix in [("browser_tabs", "__ser_connect_"), ("browser_wait_for", "__ser_verify_")]:
            blocked = self.home / ("hang-" + name)
            blocked.touch()
            c = self.connect(name)
            self.send(c, 3, expectText="Order confirmed")
            deadline = time.monotonic() + 6
            while not any(x["name"] == name for x in self.log()) and time.monotonic() < deadline:
                time.sleep(.02)
            self.assertTrue(any(x["name"] == name for x in self.log()))
            self.cancel(c, 3)
            blocked.unlink()
            self.assertFalse(self.call(c, 4, "browser_snapshot").get("isError"))
            self.assertTrue((self.home / "cancelled").read_text().startswith(prefix))
            self.assertIsNone(c.wait_id(3, timeout=.1))
            c.close()
            (self.home / "log").unlink()

    def test_burst_has_bounded_admission_and_ping_remains_responsive(self):
        client = self.connect()
        for idx in range(3, 43):
            self.send(client, idx, target="delay")
        client.send({"jsonrpc": "2.0", "id": 50, "method": "ping"})
        self.assertIn("result", client.wait_id(50))
        for idx in range(35, 43):
            self.assertIn("not dispatched", client.wait_id(idx)["error"]["message"])
        for idx in range(3, 35):
            self.cancel(client, idx)
        (self.home / "resume").touch()
        # A ping confirms cancellation was accepted, not that every worker has exited.
        for idx in range(51, 61):
            self.send(client, idx, "browser_snapshot")
            reply = client.wait_id(idx, timeout=4)
            if "result" in reply:
                self.assertFalse(reply["result"].get("isError"))
                break
            self.assertIn("not dispatched", reply["error"]["message"])
            time.sleep(.05)
        else:
            self.fail("no worker slot released after cancellation")

    def test_cancel_while_queued_and_ignore_late_response(self):
        client = self.connect()
        self.send(client, 3, target="delay")
        deadline = time.monotonic() + 3
        while len(self.log()) < 2 and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertEqual(len(self.log()), 2)
        self.send(client, 4, target="queued")
        self.cancel(client, 4)
        self.cancel(client, 3)
        (self.home / 'resume').touch()
        self.call(client, 5, "browser_snapshot")
        self.assertIsNone(client.wait_id(3, timeout=.1))
        self.assertIsNone(client.wait_id(4, timeout=.1))
        self.assertEqual([item["name"] for item in self.log()], ["browser_tabs", "browser_click", "browser_snapshot"])

    def test_cancel_before_profile_lock_and_before_close(self):
        client = self.connect()
        self.call(client, 3, "browser_snapshot")
        with (self.home / "locks/fixture.lock").open("rb") as holder:
            fcntl.flock(holder, fcntl.LOCK_EX)
            self.send(client, 4, target="queued")
            self.send(client, 5, "browser_close")
            self.cancel(client, 4)
            self.cancel(client, 5)
        self.call(client, 6, "browser_snapshot")
        self.assertEqual([item["name"] for item in self.log()], ["browser_tabs", "browser_snapshot", "browser_snapshot"])
        self.assertIsNone(client.wait_id(4, timeout=.1))
        self.assertIsNone(client.wait_id(5, timeout=.1))

    def test_connection_failure_and_forced_recovery_require_inspection(self):
        client = self.connect()
        fail = self.home / "fail-probe"
        fail.touch()
        self.assertTrue(self.call(client, 3, target="not sent")["isError"])
        fail.unlink()
        deny = self.home / "deny"
        deny.touch()
        self.call(client, 4, target="detach")
        time.sleep(.05)
        self.assertIn("reattach", self.call(client, 5, target="not sent")["content"][0]["text"])
        deny.unlink()
        self.assertIn("attachment changed", self.call(client, 6, target="not sent")["content"][0]["text"])
        self.call(client, 7, "browser_snapshot")
        self.assertFalse(self.call(client, 8, target="confirmed").get("isError"))
        self.assertEqual([item["arguments"]["target"] for item in self.log() if item["name"] == "browser_click"],
                         ["detach", "confirmed"])

    def test_cleanup_ignores_stale_reattach_and_never_automatically_repeats_close(self):
        client = self.connect()
        self.call(client, 3, "browser_snapshot")
        error = self.home / "cleanup-error"
        error.touch()
        failed = self.call(client, 4, "browser_close")
        self.assertTrue(failed.get("isError"))
        self.assertIn("outcome unknown", failed["content"][0]["text"])
        error.unlink()
        closed = self.call(client, 5, "browser_close")
        self.assertIn("Closed 1 tab", closed["content"][0]["text"])
        self.assertFalse(self.call(client, 6, target="after close").get("isError"))
        (self.home / "release").touch()
        released = self.call(client, 7, "browser_close")
        self.assertTrue(released.get("isError"))
        self.assertIn("released without confirming closure: [12]", released["content"][0]["text"])
        self.assertNotIn("browser_close", [item["name"] for item in self.log()])

    def test_partial_close_requires_inspection_before_the_next_action(self):
        client = self.connect()
        self.call(client, 3, "browser_snapshot")
        partial = self.home / "partial"
        partial.touch()
        reply = self.call(client, 4, "browser_close")
        self.assertTrue(reply.get("isError"))
        self.assertIn("Still connected to the rest", reply["content"][0]["text"])
        self.assertIn("tab attachment changed", self.call(client, 5, target="wrong tab")["content"][0]["text"])
        self.assertNotIn("browser_click", [item["name"] for item in self.log()])
        self.call(client, 6, "browser_snapshot")
        self.assertFalse(self.call(client, 7, target="inspected").get("isError"))
        partial.unlink()
        self.assertFalse(self.call(client, 8, "browser_close").get("isError"))
        self.assertFalse(self.call(client, 9, target="reconnected").get("isError"))

    def test_verification_requires_positive_evidence_on_an_attached_page(self):
        client = self.connect()
        for number, expected in enumerate(["empty", "disconnected", "verification interrupted"], 3):
            result = self.call(client, number, target="submit", expectText=expected)
            self.assertTrue(result.get("isError"))
            self.assertEqual(result["_meta"]["mac-control-lanes/action"]["state"], "text_unconfirmed")

    def test_unavailable_verification_stops_before_acting(self):
        (self.home / "no-wait-tool").touch()
        client = self.connect()
        key = str(uuid.uuid4())
        result = self.call(client, 3, target="submit", expectText="success", actionId=key)
        self.assertTrue(result.get("isError"))
        self.assertIn("Text verification unavailable", result["content"][0]["text"])
        self.assertFalse(self.call(client, 4, target="submit", actionId=key).get("isError"))
        self.assertEqual(sum(item["name"] == "browser_click" for item in self.log()), 1)

    def test_relative_config_path_opens_the_same_journal(self):
        key = uuid.uuid4().hex
        relative = os.path.relpath(self.env["MCL_CONFIG_DIR"])
        with patch.dict(os.environ, {"MCL_CONFIG_DIR": relative}):
            journal = chrome_actions.Journal("fixture")
        self.addCleanup(journal.close)
        self.assertTrue(journal.reserve(key, "browser_click"))
        journal.close()
        with patch.dict(os.environ, self.env):
            reopened = chrome_actions.Journal("fixture")
        self.addCleanup(reopened.close)
        self.assertIn("unconfirmed", reopened.lookup(key))

    def test_receipts_expire_after_thirty_days(self):
        key = uuid.uuid4().hex
        with patch.dict(os.environ, self.env):
            journal = chrome_actions.Journal("fixture")
        self.addCleanup(journal.close)
        with patch.object(chrome_actions.time, "time", return_value=1000):
            self.assertTrue(journal.reserve(key, "browser_click"))
            journal.finish(key, "returned")
        with patch.object(chrome_actions.time, "time", return_value=1000 + 30 * 86400):
            self.assertIn("returned", journal.lookup(key))
            self.assertFalse(journal.reserve(key, "browser_type"))
        with patch.object(chrome_actions.time, "time", return_value=1001 + 30 * 86400):
            self.assertIsNone(journal.lookup(key))
            self.assertTrue(journal.reserve(key, "browser_type"))
            self.assertIn("browser_type", journal.lookup(key))

    def test_verified_receipt_survives_restart_without_storing_payload(self):
        client = self.connect()
        key = str(uuid.uuid4())
        result = self.call(client, 3, target="private fixture", actionId=key, expectText="Order confirmed")
        receipt = result["_meta"]["mac-control-lanes/action"]
        self.assertEqual(receipt["state"], "text_observed")
        self.assertEqual(self.log()[1]["arguments"], {"target": "private fixture"})
        self.assertEqual(self.log()[2]["arguments"], {"text": "Order confirmed", "time": 5})
        self.assertEqual(client.close(), 0)
        next_client = self.connect()
        status = self.call(next_client, 3, "browser_action_status", actionId=key)
        self.assertIn("text_observed", status["content"][0]["text"])
        duplicate = self.call(next_client, 4, target="different", actionId=receipt["actionId"])
        self.assertTrue(duplicate["isError"])
        self.assertIn("Duplicate", duplicate["content"][0]["text"])
        self.assertEqual(len(self.log()), 3)
        path = self.home / "config/browser-receipts/actions.sqlite3"
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        for database in path.parent.glob("actions.sqlite3*"):
            self.assertEqual(stat.S_IMODE(database.stat().st_mode), 0o600)
            for private in (key, receipt["actionId"], "private fixture", "Order confirmed"):
                self.assertNotIn(private.encode(), database.read_bytes())
        other = self.connect("other-lane")
        self.assertTrue(self.call(other, 3, "browser_action_status", actionId=key)["isError"])

    def test_uncertain_action_survives_crash_and_failed_text_check_never_repeats(self):
        client = self.connect()
        key = uuid.uuid4().hex
        result = self.call(client, 3, target="exit", actionId=key)
        self.assertTrue(result["isError"])
        self.assertIn("unconfirmed", result["content"][0]["text"])
        other = self.connect()
        self.assertIn("unconfirmed", self.call(other, 3, "browser_action_status", actionId=key)["content"][0]["text"])
        self.assertTrue(self.call(other, 4, target="exit", actionId=key)["isError"])
        result = self.call(other, 5, target="submit", expectText="not visible")
        receipt = result["_meta"]["mac-control-lanes/action"]
        self.assertEqual(receipt["state"], "text_unconfirmed")
        self.assertTrue(result["isError"])
        self.assertTrue(self.call(other, 6, target="submit", actionId=receipt["actionId"])["isError"])
        self.assertEqual(sum(item["name"] == "browser_click" for item in self.log()), 2)

    def test_simultaneous_requests_reserve_one_dispatch(self):
        first, second = self.connect(), self.connect()
        key = uuid.uuid4().hex
        with concurrent.futures.ThreadPoolExecutor(2) as workers:
            replies = list(workers.map(lambda client: self.call(client, 3, target="submit", actionId=key), [first, second]))
        self.assertEqual(sum(bool(reply.get("isError")) for reply in replies), 1)
        self.assertTrue(any("Duplicate" in reply["content"][0]["text"] for reply in replies))
        self.assertEqual(sum(item["name"] == "browser_click" for item in self.log()), 1)

    def test_bad_inputs_and_unsafe_receipt_path_fail_before_dispatch(self):
        client = self.connect()
        for number, args in enumerate(({"actionId": "bad"}, {"expectText": " "}, {"expectText": 123}), 3):
            self.assertTrue(self.call(client, number, target="submit", **args)["isError"])
        self.assertTrue(self.call(client, 6, "browser_tabs", action="new", isolatedContext="private")["isError"])
        folder = self.home / "config/browser-receipts"
        folder.mkdir(parents=True, mode=0o700)
        path = self.home / "protected"
        path.write_text("untouched")
        (folder / "actions.sqlite3").symlink_to(path)
        self.assertTrue(self.call(client, 7, target="submit", actionId=uuid.uuid4().hex)["isError"])
        self.assertEqual(path.read_text(), "untouched")
        self.assertEqual(self.log(), [])

    def test_open_journal_rejects_a_replaced_or_exposed_file(self):
        client = self.connect()
        self.assertFalse(self.call(client, 3, target="first").get("isError"))
        path = self.home / "config/browser-receipts/actions.sqlite3"
        path.chmod(0o644)
        self.assertTrue(self.call(client, 4, target="blocked")["isError"])
        path.chmod(0o600)
        path.rename(path.with_suffix(".original"))
        path.touch(mode=0o600)
        self.assertTrue(self.call(client, 5, target="blocked")["isError"])
        self.assertEqual(sum(item["name"] == "browser_click" for item in self.log()), 1)
