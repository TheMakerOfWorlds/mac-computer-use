"""Blank-tab regressions against a disposable headless Chrome and the real Playwright Extension.

Opt-in, because it launches Chrome and depends on timing: MCL_LIVE_CHROME_TESTS=1.
It never touches a real profile. The extension is copied from an installed Chrome profile.
"""
import http.server
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import urllib.request

from test_runtime_robustness import RpcClient

ROOT = Path(__file__).resolve().parents[1]
SRC = Path(os.environ.get("MCL_TEST_SRC") or ROOT / "src")
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
EXTENSION_ID = "mmlmfjhmonkocbjadbfplnigmagldckm"
INSTALLED_CORE = Path.home() / ".local/share/mac-control-lanes/deps/node_modules/patchright-core"
PROFILES = Path.home() / "Library/Application Support/Google/Chrome"
SLOW_SECONDS = 5

LOAD_EXTENSION = """
const { ws: WebSocket } = require(process.env.UTILS);
const ws = new WebSocket(process.env.CHROME_WS);
let id = 0; const waiting = new Map();
const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
  waiting.set(++id, m => m.error ? reject(new Error(JSON.stringify(m.error))) : resolve(m.result));
  ws.send(JSON.stringify({ id, method, params, sessionId }));
});
ws.on('message', d => { const m = JSON.parse(String(d)); waiting.get(m.id)?.(m); });
ws.once('open', async () => {
  try {
    const loaded = await send('Extensions.loadUnpacked', { path: process.env.EXT });
    if (loaded.id !== process.env.EXT_ID) throw new Error('unexpected extension id ' + loaded.id);
    const { targetId } = await send('Target.createTarget', { url: `chrome-extension://${loaded.id}/manage.html` });
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    for (let i = 0; i < 100; i++) {
      const { result } = await send('Runtime.evaluate', { returnByValue: true, expression:
        "location.protocol === 'chrome-extension:' && document.readyState === 'complete' && (localStorage.setItem('auth-token', 'fixture'), true)" }, sessionId);
      if (result.value) break;
      await new Promise(r => setTimeout(r, 100));
    }
    await send('Target.closeTarget', { targetId });
    process.exit(0);
  } catch (e) { console.error(e); process.exit(1); }
});
"""

# Stands in for the Chrome binary: opens the connect page in the disposable browser, optionally late.
OPENER = """#!{python} -IB
import pathlib, sys, time, urllib.parse, urllib.request
time.sleep(float(pathlib.Path({delay!r}).read_text()))
urllib.request.urlopen(urllib.request.Request(
    "http://127.0.0.1:{port}/json/new?" + urllib.parse.quote(sys.argv[-1], safe=""), method="PUT"), timeout=20).read()
"""

# Every way a site opens a popup. Some never produce a Page.frameNavigated event for the debugger.
POPUPS = {
    "direct": "window.open('/popup-direct', '_blank', 'popup')",
    "assigned": "const w = window.open('', '_blank', 'popup'); w.location = '/popup-assigned'",
    "fetched": "const w = window.open('', '_blank', 'popup'); fetch('/token').then(() => { w.location = '/popup-fetched' })",
    "slow": "window.open('/slow-popup', '_blank', 'popup')",
    "written": "const w = window.open('', '_blank', 'popup'); w.document.body.innerHTML = 'Receipt'",
    "empty": "window.open('', '_blank', 'popup')",
}
OPENER_PAGE = ("<title>Opener</title><a id=link target=_blank rel=opener href=/popup-link>link</a>" + "".join(
    f'<button id={name} onclick="{code}">{name}</button>' for name, code in POPUPS.items())).encode()


@unittest.skipUnless(os.environ.get("MCL_LIVE_CHROME_TESTS") == "1", "set MCL_LIVE_CHROME_TESTS=1 to run")
class BlankTabsLiveTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        installed = sorted(PROFILES.glob(f"*/Extensions/{EXTENSION_ID}/*/manifest.json"))
        cls.node = shutil.which("node")
        if not (Path(CHROME).is_file() and installed and cls.node and INSTALLED_CORE.is_dir()):
            raise unittest.SkipTest("Chrome, the Playwright Extension, node and the engine are required")
        cls.tmp = Path(tempfile.mkdtemp(prefix="mcl-blank-", dir="/tmp"))
        cls.addClassCleanup(shutil.rmtree, cls.tmp, True)
        core = cls.tmp / "patchright-core"
        shutil.copytree(INSTALLED_CORE, core)
        subprocess.run([sys.executable, "-IB", str(SRC / "ensure-patchright-background.py"),
                        str(core / "lib/coreBundle.js")], check=True)
        cls.core = core / "lib"
        cls.site = cls.start_site()
        cls.fast = cls.start_chrome("fast", installed[-1].parent, slow=False)
        cls.slow = cls.start_chrome("slow", installed[-1].parent, slow=True)

    @classmethod
    def start_site(cls):
        cls.requests = requests = []

        class Site(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                if self.path.startswith("/slow"):
                    time.sleep(3)
                self.send_response(200)
                if self.path == "/download":
                    self.send_header("Content-Disposition", "attachment; filename=report.bin")
                self.send_header("Content-Type", "application/octet-stream" if self.path == "/download" else "text/html")
                self.end_headers()
                self.wfile.write(OPENER_PAGE if self.path == "/opener" else b"<title>Work</title>work")

            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    @classmethod
    def start_chrome(cls, name, extension, slow):
        home = cls.tmp / name
        ext = home / "ext"
        shutil.copytree(extension, ext, ignore=shutil.ignore_patterns("_metadata"))
        if slow:
            # The tab is already about:blank, but the handshake has not finished: what a busy Mac does.
            worker = ext / "lib/background.mjs"
            source = worker.read_text()
            stock = "return await navigated;"
            assert source.count(stock) == 1
            worker.write_text(source.replace(
                stock, f"const tab = await navigated; await new Promise(r => setTimeout(r, {SLOW_SECONDS * 1000})); return tab;"))
        profile = home / "profile"
        child = subprocess.Popen(
            [CHROME, f"--user-data-dir={profile}", "--headless=new", "--remote-debugging-port=0",
             "--enable-unsafe-extension-debugging", "--no-first-run", "--no-default-browser-check", "--disable-gpu",
             "--disable-background-networking", "--use-mock-keychain", "--disable-renderer-backgrounding",
             "--disable-backgrounding-occluded-windows", "--disable-background-timer-throttling", "data:text/html,base"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def stop():
            child.terminate()
            try:
                child.wait(5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        cls.addClassCleanup(stop)
        active = profile / "DevToolsActivePort"
        deadline = time.monotonic() + 40
        while True:
            try:
                port, path = active.read_text().splitlines()[:2]
                break
            except (FileNotFoundError, ValueError):
                if time.monotonic() > deadline:
                    raise RuntimeError("headless Chrome did not start")
                time.sleep(.1)
        subprocess.run([cls.node, "-e", LOAD_EXTENSION], check=True, timeout=60, env={
            "PATH": os.environ["PATH"], "UTILS": str(cls.core / "utilsBundle.js"), "EXT": str(ext),
            "EXT_ID": EXTENSION_ID, "CHROME_WS": f"ws://127.0.0.1:{port}{path}"})
        delay = home / "delay"
        delay.write_text("0")
        opener = home / "chrome"
        opener.write_text(OPENER.format(python=sys.executable, delay=str(delay), port=port))
        opener.chmod(0o700)
        return {"port": port, "opener": opener, "delay": delay}

    def urls(self, chrome):
        with urllib.request.urlopen(f"http://127.0.0.1:{chrome['port']}/json/list", timeout=10) as reply:
            return [t["url"] for t in json.load(reply) if t["type"] == "page" and t["url"] != "data:text/html,base"]

    def leftovers(self, chrome):
        return [u.split("?")[0] for u in self.urls(chrome)]

    def assert_settles(self, chrome, expected, seconds):
        """The leftovers must reach `expected` and stay there."""
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and self.leftovers(chrome) != expected:
            time.sleep(.2)
        time.sleep(1)
        self.assertEqual(self.leftovers(chrome), expected)

    def session(self, chrome, **env):
        home = Path(tempfile.mkdtemp(prefix="s-", dir=self.tmp))
        chrome["delay"].write_text("0")
        client = RpcClient(
            [sys.executable, "-IB", str(SRC / "serialized-mcp.py"), "fixture", "--chrome", "--",
             self.node, "--require", str(SRC / "chrome-tab-janitor.cjs"), str(self.core / "entry/mcp.js"),
             "--extension", "--profile-dir-name", "Default", "--output-dir", str(home / "out")],
            {"HOME": str(home), "PATH": os.environ["PATH"], "TMPDIR": "/tmp",
             "MCL_CONFIG_DIR": str(home / "config"), "MCL_LOCK_DIR": str(home / "locks"),
             "MCL_MCP_CACHE_DIR": str(home / "cache"), "AGENT_CHALLENGE_NO_NOTIFY": "1",
             "AGENT_CHROME_TRANSPORT": "extension", "AGENT_CHROME_CORE_LIB": str(self.core),
             "PLAYWRIGHT_MCP_EXTENSION_TOKEN": "fixture", "PWTEST_EXTENSION_BACKGROUND": "true",
             "PLAYWRIGHT_MCP_EXECUTABLE_PATH": str(chrome["opener"]), **env})
        self.addCleanup(client.close)
        client.send({"jsonrpc": "2.0", "method": "initialize", "id": 1, "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "fixture", "version": "1"}}})
        self.assertIn("result", client.wait_id(1, timeout=60))
        client.number = 1
        return client

    def call(self, client, tool, **arguments):
        client.number += 1
        client.send({"jsonrpc": "2.0", "id": client.number, "method": "tools/call",
                     "params": {"name": tool, "arguments": arguments}})
        reply = client.wait_id(client.number, timeout=90)
        self.assertIsNotNone(reply, f"no reply to {tool}")
        return reply["result"]["content"][0]["text"], bool(reply["result"].get("isError"))

    def end(self, client):
        client.proc.stdin.close()
        client.proc.wait(30)

    def tearDown(self):
        self.close_all()

    def close_all(self):
        for chrome in (self.fast, self.slow):
            with urllib.request.urlopen(f"http://127.0.0.1:{chrome['port']}/json/list", timeout=10) as reply:
                for target in json.load(reply):
                    if target["type"] == "page" and target["url"] != "data:text/html,base":
                        urllib.request.urlopen(f"http://127.0.0.1:{chrome['port']}/json/close/{target['id']}", timeout=10).read()

    # -- leaks ---------------------------------------------------------------------------------------

    def test_session_that_never_opened_a_page_leaves_nothing(self):
        client = self.session(self.fast)
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertFalse(error, text)
        self.assertEqual(self.leftovers(self.fast), ["about:blank"])
        self.end(client)
        self.assert_settles(self.fast, [], 5)

    def test_killed_session_leaves_no_blank_tab(self):
        client = self.session(self.fast)
        self.call(client, "browser_tabs", action="list")
        client.proc.send_signal(signal.SIGKILL)
        self.assert_settles(self.fast, [], 8)

    def test_connect_timeout_after_the_tab_went_blank(self):
        client = self.session(self.slow, PWTEST_EXTENSION_CONNECT_TIMEOUT="2000")
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertTrue(error, text)
        self.assert_settles(self.slow, [], SLOW_SECONDS + 10)

    def test_connect_page_that_opens_after_the_timeout(self):
        client = self.session(self.fast, PWTEST_EXTENSION_CONNECT_TIMEOUT="2000")
        self.fast["delay"].write_text("5")
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertTrue(error, text)
        time.sleep(6)
        self.assert_settles(self.fast, [], 10)

    def test_backend_recycled_while_connecting(self):
        client = self.session(self.slow, AGENT_CHROME_CALL_TIMEOUT="2")
        # The timed-out call must not open its page once Chrome catches up, either.
        text, error = self.call(client, "browser_tabs", action="new", url=self.site + "/late")
        self.assertTrue(error and "recycled" in text, text)
        self.assert_settles(self.slow, [], SLOW_SECONDS + 10)
        time.sleep(2)
        self.assertEqual(self.leftovers(self.slow), [])
        self.assertNotIn("/late", self.requests)

    def test_listing_tabs_after_closing_the_last_one_opens_nothing(self):
        client = self.session(self.fast)
        text, error = self.call(client, "browser_navigate", url=self.site + "/work")
        self.assertFalse(error, text)
        self.call(client, "browser_tabs", action="close")
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertFalse(error, text)
        self.assertIn("No open tabs", text)
        self.assertEqual(self.leftovers(self.fast), [])
        text, error = self.call(client, "browser_navigate", url=self.site + "/more")
        self.assertFalse(error, text)

    def test_killed_session_that_was_still_connecting(self):
        client = self.session(self.slow)
        client.number += 1
        client.send({"jsonrpc": "2.0", "id": client.number, "method": "tools/call",
                     "params": {"name": "browser_tabs", "arguments": {"action": "list"}}})
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and self.leftovers(self.slow) != ["about:blank"]:
            time.sleep(.1)
        client.proc.send_signal(signal.SIGKILL)
        self.assert_settles(self.slow, [], SLOW_SECONDS + 10)

    def test_browser_close_while_a_timed_out_connection_is_still_pending(self):
        client = self.session(self.slow, PWTEST_EXTENSION_CONNECT_TIMEOUT="2000")
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertTrue(error, text)
        text, error = self.call(client, "browser_close")
        self.assertFalse(error, text)
        self.assertIn("has not finished", text)
        self.assert_settles(self.slow, [], SLOW_SECONDS + 10)

    def test_shutdown_stays_quick_after_a_failed_connection(self):
        client = self.session(self.fast, PWTEST_EXTENSION_CONNECT_TIMEOUT="1000")
        self.fast["delay"].write_text("9")
        text, error = self.call(client, "browser_tabs", action="list")
        self.assertTrue(error, text)
        started = time.monotonic()
        self.end(client)
        self.assertLess(time.monotonic() - started, 5)
        time.sleep(10)  # let the late page open so tearDown can remove it

    # -- pages that must survive ---------------------------------------------------------------------

    def test_real_page_survives_the_end_of_the_session(self):
        page = self.site + "/keep"
        client = self.session(self.fast)
        text, error = self.call(client, "browser_navigate", url=page)
        self.assertFalse(error, text)
        self.end(client)
        time.sleep(1)
        self.assertEqual(self.urls(self.fast), [page])

    def test_popups_survive_the_end_of_the_session(self):
        expected = sorted([self.site + path for path in (
            "/opener", "/popup-direct", "/popup-assigned", "/popup-fetched", "/slow-popup", "/popup-link")] + ["about:blank"] * 2)
        clicks = "".join(f"await page.click('#{name}');" for name in (*POPUPS, "link"))
        for round_number in range(8):
            client = self.session(self.fast)
            text, error = self.call(client, "browser_navigate", url=self.site + "/opener")
            self.assertFalse(error, text)
            text, error = self.call(client, "browser_run_code_unsafe", code=f"async page => {{ {clicks} }}")
            self.assertFalse(error, text)
            time.sleep((0, .5)[round_number % 2])  # end while popups load, and after most have
            self.end(client)
            time.sleep(4)
            self.assertEqual(sorted(self.urls(self.fast)), expected, f"round {round_number}")
            self.close_all()

    def test_document_built_by_script_survives(self):
        client = self.session(self.fast)
        self.call(client, "browser_evaluate", function="() => { document.body.innerHTML = '<h1>Draft</h1>'; }")
        self.end(client)
        time.sleep(1)
        self.assertEqual(self.leftovers(self.fast), ["about:blank"])

    def test_blank_tab_with_script_still_at_work_survives(self):
        client = self.session(self.fast)
        self.call(client, "browser_evaluate", function="() => { document.body.attachShadow({mode: 'closed'}).innerHTML = 'Draft'; }")
        self.end(client)
        time.sleep(1)
        self.assertEqual(self.leftovers(self.fast), ["about:blank"])
        self.close_all()
        client = self.session(self.fast)
        self.call(client, "browser_evaluate", function=f"() => {{ setTimeout(() => location.href = '{self.site}/later', 2500); }}")
        self.end(client)
        time.sleep(5)
        self.assertEqual(self.urls(self.fast), [self.site + "/later"])

    def test_page_still_loading_from_script_survives(self):
        client = self.session(self.fast)
        self.call(client, "browser_evaluate", function=f"() => {{ setTimeout(() => location.href = '{self.site}/slow', 0); }}")
        time.sleep(.3)
        self.end(client)
        time.sleep(4)
        self.assertEqual(self.urls(self.fast), [self.site + "/slow"])

    def test_generated_document_survives_the_end_of_the_session(self):
        client = self.session(self.fast)
        text, error = self.call(client, "browser_run_code_unsafe",
                                code="async page => { await page.setContent('<h1>Draft</h1>'); }")
        self.assertFalse(error, text)
        self.end(client)
        time.sleep(1)
        self.assertEqual(self.leftovers(self.fast), ["about:blank"])


if __name__ == "__main__":
    unittest.main()
