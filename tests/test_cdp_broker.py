import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BROKER = ROOT / "src" / "cdp-broker.cjs"
CLIENT = ROOT / "src" / "cdp-broker-client.cjs"
JANITOR = ROOT / "src" / "chrome-tab-janitor.cjs"
HOST = ROOT / "src" / "tab-group-host.cjs"
EXTENSION = ROOT / "extension" / "tab-groups"

NODE_TEST = """
const assert = require('node:assert/strict');
const { once } = require('node:events');
const { ws: WebSocket, wsServer: WebSocketServer } = require(require('node:path').join(process.env.AGENT_CHROME_CORE_LIB, 'utilsBundle.js'));
const until = async check => {
  for (let attempt = 0; attempt < 400; attempt++) {
    const result = await check();
    if (result) return result;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  throw new Error(`Timed out waiting for ${check}`);
};
"""

RELAY_CLIENT = """
function connectClient(wsUrl) {
  const ws = new WebSocket(wsUrl);
  const events = [];
  const pending = new Map();
  let cid = 1;
  ws.on('message', raw => {
    const msg = JSON.parse(String(raw));
    if (msg.id === undefined) return events.push(msg);
    const waiter = pending.get(msg.id);
    if (!waiter) return;
    pending.delete(msg.id);
    if (msg.error) waiter.reject(Object.assign(new Error(msg.error.message), { code: msg.error.code }));
    else waiter.resolve(msg.result);
  });
  const rpc = (method, params, sessionId) => new Promise((resolve, reject) => {
    const id = cid++;
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params, sessionId }));
  });
  return new Promise((resolve, reject) => {
    ws.once('open', () => resolve({ ws, events, rpc }));
    ws.once('error', reject);
  });
}
"""


def find_core_lib():
    candidates = [
        Path.home() / ".local/share/mac-control-lanes/deps/node_modules/patchright-core/lib",
        ROOT / "deps/node_modules/patchright-core/lib",
    ]
    for path in candidates:
        if (path / "utilsBundle.js").is_file():
            return path
    return None


class CDPBrokerTest(unittest.TestCase):
    def setUp(self):
        self.node = shutil.which("node")
        self.core_lib = find_core_lib()
        if not self.node or not self.core_lib:
            self.skipTest("node or patchright-core utilsBundle not available")
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)

    def _run_node(self, script, extra_env=None):
        env = {
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "AGENT_CHROME_CORE_LIB": str(self.core_lib),
            "AGENT_CHROME_JANITOR_TEST": "1",
            "AGENT_CHALLENGE_NO_NOTIFY": "1",
            **(extra_env or {}),
        }
        res = subprocess.run(
            [self.node, "-e", script],
            env=env,
            cwd=str(ROOT),  # the scripts require('./src/...'); the updater runs tests from elsewhere
            capture_output=True,
            text=True,
            check=False,
            timeout=45,
        )
        if res.returncode != 0:
            self.fail(f"node failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        return json.loads(res.stdout)

    def test_concurrent_isolation_security_boundary_cookies_and_oopif(self):
        state_file = self.tmp / "cdp-broker.json"
        script = (
            """
const http = require('http');
const path = require('path');
const { ws: WebSocket, wsServer: WebSocketServer } = require(path.join(process.env.AGENT_CHROME_CORE_LIB, 'utilsBundle.js'));
const { CDPBroker } = require(__BROKER__);

(async () => {
  const fakeChromeLog = [];
  const targets = new Map([
    ['user-tab-default', { targetId: 'user-tab-default', type: 'page', title: 'User Mail', url: 'https://mail.example/', browserContextId: 'ctx-default' }],
    ['user-tab-p41', { targetId: 'user-tab-p41', type: 'page', title: 'User Tax', url: 'https://user.example/', browserContextId: 'ctx-p41' }],
  ]);
  let nextTargetSeq = 1;
  let nextSessionSeq = 1;
  let upstreamWs = null;
  let upstreamConnections = 0;

  const chromeHttp = http.createServer((req, res) => { res.writeHead(404); res.end(); });
  const chromeWss = new WebSocketServer({ server: chromeHttp });
  chromeWss.on('connection', (ws) => {
    upstreamConnections++;
    upstreamWs = ws;
    ws.on('message', (raw) => {
      const msg = JSON.parse(String(raw));
      fakeChromeLog.push(msg);
      const reply = (result) => ws.send(JSON.stringify({ id: msg.id, result }));
      if (msg.method === 'Browser.getVersion') {
        reply({ product: 'Chrome/158.0.0.0', protocolVersion: '1.3', userAgent: 'Chrome/158' });
      } else if (msg.method === 'Target.setDiscoverTargets') {
        reply({});
        for (const info of targets.values())
          ws.send(JSON.stringify({ method: 'Target.targetCreated', params: { targetInfo: info } }));
      } else if (msg.method === 'Target.getTargets') {
        reply({ targetInfos: [...targets.values()] });
      } else if (msg.method === 'Target.attachToTarget') {
        const sid = 'chrome-sess-' + (nextSessionSeq++);
        reply({ sessionId: sid });
      } else if (msg.method === 'Target.getTargetInfo') {
        reply({ targetInfo: targets.get(msg.params.targetId) || null });
      } else if (msg.method === 'Target.closeTarget') {
        const existed = targets.delete(msg.params.targetId);
        reply({ success: existed });
        if (existed)
          ws.send(JSON.stringify({ method: 'Target.targetDestroyed', params: { targetId: msg.params.targetId } }));
      } else if (msg.method === 'Page.navigate') {
        reply({ frameId: 'main' });
      } else if (msg.method === 'Network.getAllCookies') {
        reply({ cookies: [{ name: 'net_cookie_' + (msg.sessionId || 'root'), value: 'ok' }] });
      } else if (msg.method === 'Runtime.runIfWaitingForDebugger') {
        reply({});
      } else {
        reply({ echoedMethod: msg.method, echoedSession: msg.sessionId || null });
      }
    });
  });

  await new Promise(r => chromeHttp.listen(0, '127.0.0.1', r));
  const chromePort = chromeHttp.address().port;

  const openedArgs = [];
  const broker = new CDPBroker({
    stateFile: __STATE_FILE__,
    wsUrlOverride: `ws://127.0.0.1:${chromePort}/devtools/browser/test`,
    exitOnChromeClose: false,
    unclaimedLeaseMs: 5000,
    openTabFn: async (opts) => {
      openedArgs.push(opts);
      const tid = 'agent-tab-' + (nextTargetSeq++);
      const ctx = opts.profileDir === 'Profile 41' ? 'ctx-p41' : 'ctx-p37';
      const info = { targetId: tid, type: 'page', title: 'Mac Control Lanes', url: opts.url, browserContextId: ctx };
      targets.set(tid, info);
      setTimeout(() => {
        upstreamWs.send(JSON.stringify({ method: 'Target.targetCreated', params: { targetInfo: info } }));
      }, 15);
    },
  });
  const { port, token } = await broker.start();

  const post = (pathname, body, authToken = token) => new Promise((resolve, reject) => {
    const data = Buffer.from(JSON.stringify(body || {}));
    const req = http.request({
      host: '127.0.0.1', port, method: 'POST', path: pathname,
      headers: { Authorization: `Bearer ${authToken}`, 'Content-Type': 'application/json', 'Content-Length': data.length },
    }, (res) => {
      const chunks = [];
      res.on('data', c => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, body: JSON.parse(Buffer.concat(chunks).toString()) }));
    });
    req.on('error', reject);
    req.write(data);
    req.end();
  });

  // Truly concurrent session creation across two profiles over ONE Chrome WS.
  const [s1Res, s2Res] = await Promise.all([
    post('/sessions', { profileDir: 'Profile 41', background: true }),
    post('/sessions', { profileDir: 'Profile 37', background: true }),
  ]);
  const s1 = s1Res.body;
  const s2 = s2Res.body;

  // Verify credential separation:
  // 1) per-session relayToken cannot call /sessions control endpoint
  const s1RelayToken = new URL(s1.wsUrl).searchParams.get('token');
  const relayCannotCallControl = (await post('/sessions', { profileDir: 'Profile 41' }, s1RelayToken)).status;
  // 2) daemon controlToken cannot connect to /cdp/<session>
  const controlWsRejected = await new Promise((resolve) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/cdp/${encodeURIComponent(s1.sessionId)}?token=${encodeURIComponent(token)}`);
    ws.once('unexpected-response', (_req, res) => resolve(res.statusCode));
    ws.once('error', () => {});
    ws.once('open', () => { ws.close(); resolve(200); });
  });

  __RELAY_CLIENT__

  const c1 = await connectClient(s1.wsUrl);
  const c2 = await connectClient(s2.wsUrl);
  const assert = require('assert/strict');
  assert.equal((await post('/sessions', { profileDir: {} })).status, 400);
  assert.equal((await fetch(`http://127.0.0.1:${port}/sessions/%zz/close`, {
    method: 'POST', headers: { Authorization: `Bearer ${token}` },
  })).status, 400);
  await new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/cdp/%zz`);
    ws.once('unexpected-response', (_req, res) => { assert.equal(res.statusCode, 400); resolve(); });
    ws.once('error', reject);
  });

  await c1.rpc('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });
  await c2.rpc('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true });

  const c1Attached = c1.events.filter(e => e.method === 'Target.attachedToTarget');
  const c2Attached = c2.events.filter(e => e.method === 'Target.attachedToTarget');
  const c1TabSession = c1Attached[0].params.sessionId;
  const c2TabSession = c2Attached[0].params.sessionId;

  // Verify Target.attachToBrowserTarget virtualizes browser session for newCDPSession()
  const vBrowser = await c1.rpc('Target.attachToBrowserTarget', {});
  const vBrowserVer = await c1.rpc('Browser.getVersion', {}, vBrowser.sessionId);

  // Verify strict allowlist rejects arbitrary root & session escape hatches
  const expectRejected = async (fn) => {
    try { await fn(); return false; } catch { return true; }
  };
  const rootTargetsBlocked = await expectRejected(() => c1.rpc('Target.getTargets', {}));
  const vBrowserTargetsBlocked = await expectRejected(() => c1.rpc('Target.getTargets', {}, vBrowser.sessionId));
  const sessionEscapeBlocked = await expectRejected(() => c1.rpc('Target.attachToTarget', { targetId: 'user-tab-p41' }, c1TabSession));
  const sessionExtBlocked = await expectRejected(() => c1.rpc('Extensions.loadUnpacked', { path: '/tmp' }, c1TabSession));
  const crossTabBlocked = await expectRejected(() => c1.rpc('Page.navigate', { url: 'https://evil.example' }, c2TabSession));

  // Verify bringToFront and Browser.setDownloadBehavior never mutate Chrome
  await c1.rpc('Page.bringToFront', {}, c1TabSession);
  await c1.rpc('Target.activateTarget', { targetId: s1.targetId });
  await c1.rpc('Browser.setDownloadBehavior', { behavior: 'deny' });

  // Verify Storage.getCookies translates to page-scoped Network.getAllCookies on each owned tab
  const cookies1 = await c1.rpc('Storage.getCookies', {});
  const cookies2 = await c2.rpc('Storage.getCookies', {});
  const sawRawStorageGetCookies = fakeChromeLog.some(m => m.method === 'Storage.getCookies');
  for (const method of ['Storage.getCookies', 'Storage.setCookies', 'Storage.clearCookies']) {
    for (const sid of [undefined, vBrowser.sessionId, c1TabSession]) {
      await assert.rejects(c1.rpc(method, { browserContextId: 'ctx-p37' }, sid), { code: -32602 });
    }
  }

  // Simulate iCloud Passwords OOPIF child session
  upstreamWs.send(JSON.stringify({
    sessionId: c1TabSession,
    method: 'Target.attachedToTarget',
    params: {
      sessionId: 'child-icloud-oopif',
      targetInfo: { targetId: 'iframe-icloud', type: 'iframe', url: 'chrome-extension://pejdijmoenmkgeppbflobdenhhabjlaj/completion_list.html' },
      waitingForDebugger: true,
    },
  }));
  await new Promise(r => setTimeout(r, 30));
  const childBlocked = await expectRejected(() => c1.rpc('Runtime.getIsolateId', {}, 'child-icloud-oopif'));
  const postOopifNav = await c1.rpc('Page.navigate', { url: 'https://app.x.tax/login' }, c1TabSession);
  const childHidden = !c1.events.some(event => event.params?.sessionId === 'child-icloud-oopif');
  const childCommands = fakeChromeLog.filter(msg => msg.sessionId === 'child-icloud-oopif').map(msg => msg.method);
  const childDetached = fakeChromeLog.some(msg => msg.method === 'Target.detachFromTarget' &&
    msg.sessionId === c1TabSession && msg.params.sessionId === 'child-icloud-oopif');

  // Verify Target.closeTarget cannot close user's tab
  const closeUserRes = await c1.rpc('Target.closeTarget', { targetId: 'user-tab-p41' });

  // Verify Target.createTarget in c2 closes its unused initial blank tab
  await c2.rpc('Target.createTarget', { url: 'https://example.com' });
  await c1.rpc('Target.setAutoAttach', { autoAttach: false });
  assert.ok(c1.events.some(e => e.method === 'Target.detachedFromTarget' && e.params.sessionId === c1TabSession));
  await assert.rejects(c1.rpc('Runtime.getIsolateId', {}, c1TabSession), /not owned/);
  await c1.rpc('Target.setAutoAttach', { autoAttach: true });
  const reattached = c1.events.filter(e => e.method === 'Target.attachedToTarget').at(-1).params.sessionId;
  assert.notEqual(reattached, c1TabSession);
  assert.equal((await c1.rpc('Runtime.getIsolateId', {}, reattached)).echoedSession, reattached);

  const invalidRelay = await post('/sessions', { profileDir: 'Profile 37' });
  const bad = await connectClient(invalidRelay.body.wsUrl);
  const badClosed = new Promise(resolve => bad.ws.once('close', resolve));
  bad.ws.send('null');
  assert.equal(await badClosed, 1007);
  assert.equal((await c1.rpc('Browser.getVersion', {})).product, 'Chrome/158.0.0.0');

  const close1 = (await post(`/sessions/${encodeURIComponent(s1.sessionId)}/close`)).body;
  const close2 = (await post(`/sessions/${encodeURIComponent(s2.sessionId)}/close`)).body;

  const sawRootAutoAttach = fakeChromeLog.some(m => m.method === 'Target.setAutoAttach' && !m.sessionId);
  const sawBringToFront = fakeChromeLog.some(m => m.method === 'Page.bringToFront' || m.method === 'Target.activateTarget');
  const sawSetDownload = fakeChromeLog.some(m => m.method === 'Browser.setDownloadBehavior');

  await broker.stop();
  chromeWss.close();
  chromeHttp.close();

  console.log(JSON.stringify({
    upstreamConnections,
    relayCannotCallControl,
    controlWsRejected,
    vBrowserProduct: vBrowserVer.product,
    rootTargetsBlocked,
    vBrowserTargetsBlocked,
    sessionEscapeBlocked,
    sessionExtBlocked,
    crossTabBlocked,
    c1Cookie: cookies1.cookies[0].name,
    c2Cookie: cookies2.cookies[0].name,
    c1TabSession,
    c2TabSession,
    sawRawStorageGetCookies,
    childHidden, childBlocked, childCommands, childDetached,
    postOopifNav,
    closeUserRes,
    close1,
    close2,
    remainingTargets: [...targets.keys()].sort(),
    sawRootAutoAttach,
    sawBringToFront,
    sawSetDownload,
    stateFileGone: !require('fs').existsSync(__STATE_FILE__),
  }));
})();
"""
            .replace("__BROKER__", json.dumps(str(BROKER)))
            .replace("__RELAY_CLIENT__", RELAY_CLIENT)
            .replace("__STATE_FILE__", json.dumps(str(state_file)))
        )
        data = self._run_node(script)
        self.assertEqual(data["upstreamConnections"], 1)
        self.assertEqual(data["relayCannotCallControl"], 401)
        self.assertEqual(data["controlWsRejected"], 401)
        self.assertEqual(data["vBrowserProduct"], "Chrome/158.0.0.0")
        self.assertTrue(data["rootTargetsBlocked"])
        self.assertTrue(data["vBrowserTargetsBlocked"])
        self.assertTrue(data["sessionEscapeBlocked"])
        self.assertTrue(data["sessionExtBlocked"])
        self.assertTrue(data["crossTabBlocked"])
        self.assertEqual(data["c1Cookie"], "net_cookie_" + data["c1TabSession"])
        self.assertEqual(data["c2Cookie"], "net_cookie_" + data["c2TabSession"])
        self.assertFalse(data["sawRawStorageGetCookies"])
        self.assertTrue(data["childHidden"])
        self.assertTrue(data["childBlocked"])
        self.assertEqual(data["childCommands"], ["Runtime.runIfWaitingForDebugger"])
        self.assertTrue(data["childDetached"])
        self.assertEqual(data["postOopifNav"], {"frameId": "main"})
        self.assertEqual(data["closeUserRes"], {"success": False})
        self.assertEqual(data["close1"], {"closed": 1, "connected": True})
        self.assertEqual(data["close2"], {"closed": 1, "connected": True})
        self.assertEqual(data["remainingTargets"], ["user-tab-default", "user-tab-p41"])
        self.assertFalse(data["sawRootAutoAttach"])
        self.assertFalse(data["sawBringToFront"])
        self.assertFalse(data["sawSetDownload"])
        self.assertTrue(data["stateFileGone"])

    def test_approval_timeout_no_crash_deny_remembered_and_unclaimed_lease(self):
        script = (
            """
const http = require('http');
const path = require('path');
const { wsServer: WebSocketServer } = require(path.join(process.env.AGENT_CHROME_CORE_LIB, 'utilsBundle.js'));
const { CDPBroker } = require(__BROKER__);

(async () => {
  // 1) Hanging handshake (simulates approval timeout): second caller must reuse the
  //    same single pending WS (no stacked Chrome approval dialogs) and broker must NOT crash.
  let hangHits = 0;
  const health = async b => (await (await fetch(`http://127.0.0.1:${b.port}/health`, {
    headers: { Authorization: `Bearer ${b.controlToken}` },
  })).json()).approvalState;
  const assert = require('assert/strict');
  const hangServer = http.createServer();
  hangServer.on('upgrade', () => { hangHits++; /* intentionally never reply */ });
  await new Promise(r => hangServer.listen(0, '127.0.0.1', r));
  const hangPort = hangServer.address().port;

  const hangBroker = new CDPBroker({
    wsUrlOverride: `ws://127.0.0.1:${hangPort}/devtools/browser/hang`,
    upstreamTimeoutMs: 120,
    approvalTtlMs: 500,
    exitOnChromeClose: true,
  });
  await hangBroker.start();
  assert.equal(await health(hangBroker), 'disconnected');
  let hangErr = '';
  try {
    await hangBroker.createSession({ profileDir: 'Default', connectTimeoutMs: 80 });
  } catch (e) {
    hangErr = e.message;
  }
  try {
    await hangBroker.createSession({ profileDir: 'Default', connectTimeoutMs: 80 });
  } catch {}
  const hitsDuringPendingApproval = hangHits;
  assert.equal(await health(hangBroker), 'pending');
  await assert.rejects(hangBroker.upstream.connectingPromise, /Timed out/);
  assert.equal(await health(hangBroker), 'disconnected');
  assert.ok(hangBroker.idleExitTimer);
  await hangBroker.stop();
  await assert.rejects(hangBroker.createSession({}), /stopping/);
  assert.equal(hangBroker.idleExitTimer, null);
  hangServer.close();

  // 2) Denied handshake (HTTP 403): remembered so second auto call does NOT re-hit Chrome.
  let denyHits = 0;
  const denyServer = http.createServer();
  denyServer.on('upgrade', (_req, socket) => {
    denyHits++;
    socket.write('HTTP/1.1 403 Forbidden\\r\\n\\r\\n');
    socket.destroy();
  });
  await new Promise(r => denyServer.listen(0, '127.0.0.1', r));
  const denyPort = denyServer.address().port;

  const denyBroker = new CDPBroker({
    wsUrlOverride: `ws://127.0.0.1:${denyPort}/devtools/browser/deny`,
    exitOnChromeClose: false,
  });
  await denyBroker.start();
  let err1Denied = false;
  let err2Denied = false;
  try { await denyBroker.createSession({ profileDir: 'Default' }); } catch (e) { err1Denied = Boolean(e.denied); }
  try { await denyBroker.createSession({ profileDir: 'Default' }); } catch (e) { err2Denied = Boolean(e.denied); }
  const hitsAfterSecondAuto = denyHits;
  assert.equal(await health(denyBroker), 'rejected');
  try { await denyBroker.createSession({ profileDir: 'Default', forceRetry: true }); } catch {}
  const hitsAfterForceRetry = denyHits;
  await denyBroker.stop();
  denyServer.close();

  // 3) Unclaimed session lease closes orphaned tab if HTTP caller never connects WS.
  const closedByLease = [];
  const chromeHttp = http.createServer();
  const chromeWss = new WebSocketServer({ server: chromeHttp });
  let upstreamWs = null;
  let sawDiscovery, finishDiscovery;
  const discovering = new Promise(r => { sawDiscovery = r; });
  chromeWss.on('connection', (ws) => {
    upstreamWs = ws;
    ws.on('message', (raw) => {
      const m = JSON.parse(String(raw));
      const reply = (r) => ws.send(JSON.stringify({ id: m.id, result: r }));
      if (m.method === 'Browser.getVersion') reply({ product: 'Chrome/158' });
      else if (m.method === 'Target.setDiscoverTargets') { finishDiscovery = () => reply({}); sawDiscovery(); }
      else if (m.method === 'Target.attachToTarget') reply({ sessionId: 's-lease' });
      else if (m.method === 'Target.getTargetInfo') reply({ targetInfo: { targetId: 't-lease', type: 'page', url: 'about:blank', browserContextId: 'ctx' } });
      else if (m.method === 'Target.closeTarget') { closedByLease.push(m.params.targetId); reply({ success: true }); }
      else reply({});
    });
  });
  await new Promise(r => chromeHttp.listen(0, '127.0.0.1', r));
  const leaseBroker = new CDPBroker({
    wsUrlOverride: `ws://127.0.0.1:${chromeHttp.address().port}/devtools/browser/lease`,
    unclaimedLeaseMs: 120,
    exitOnChromeClose: false,
    openTabFn: async (opts) => {
      setTimeout(() => {
        upstreamWs.send(JSON.stringify({
          method: 'Target.targetCreated',
          params: { targetInfo: { targetId: 't-lease', type: 'page', url: opts.url, browserContextId: 'ctx' } },
        }));
      }, 10);
    },
  });
  await leaseBroker.start();
  const connecting = leaseBroker.upstream.ensureConnected();
  await discovering;
  assert.equal(await health(leaseBroker), 'pending');
  await assert.rejects(leaseBroker.upstream.ensureConnected(30), /Timed out/);
  finishDiscovery();
  await connecting;
  await leaseBroker.createSession({ profileDir: 'Profile 41' });
  assert.equal(await health(leaseBroker), 'connected');
  await new Promise(r => setTimeout(r, 260));
  const sessionsLeftAfterLease = leaseBroker.sessions.size;
  leaseBroker.openTabFn = null;
  await assert.rejects(leaseBroker.createSession({ executablePath: '/nonexistent-mcl-test/chrome' }), /ENOENT/);
  assert.equal(leaseBroker.pendingNonces.size, 0);
  assert.equal(await health(leaseBroker), 'connected');
  await leaseBroker.stop();
  chromeWss.close();
  chromeHttp.close();

  console.log(JSON.stringify({
    hangErr,
    hitsDuringPendingApproval,
    err1Denied,
    err2Denied,
    hitsAfterSecondAuto,
    hitsAfterForceRetry,
    closedByLease,
    sessionsLeftAfterLease,
  }));
})();
"""
            .replace("__BROKER__", json.dumps(str(BROKER)))
        )
        data = self._run_node(script)
        self.assertIn("Timed out", data["hangErr"])
        self.assertEqual(data["hitsDuringPendingApproval"], 1)
        self.assertTrue(data["err1Denied"])
        self.assertTrue(data["err2Denied"])
        self.assertEqual(data["hitsAfterSecondAuto"], 1)
        self.assertEqual(data["hitsAfterForceRetry"], 2)
        self.assertEqual(data["closedByLease"], ["t-lease"])
        self.assertEqual(data["sessionsLeftAfterLease"], 0)

    def test_single_flight_claim_attach_and_late_opener(self):
        script = """
const assert = require('assert/strict');
const { BrokerSession, CDPBroker } = require(__BROKER__);
(async () => {
  const markers = [];
  const broker = new CDPBroker({ openTabFn: ({ url }) => markers.push(url), exitOnChromeClose: false });
  const page = (targetId, extra = {}) => ({ targetId, type: 'page', url: 'about:blank', ...extra });
  const event = (name, info) => broker._onUpstreamEvent({ method: 'Target.' + name, params: { targetInfo: info } });
  event('targetCreated', page('preexisting'));
  const lanes = [new BrokerSession(broker, {}), new BrokerSession(broker, {})];
  for (const lane of lanes) broker.sessions.set(lane.id, lane);
  const [first, second] = lanes;
  let releasePoll, releaseInfo, polls = 0, attaches = 0, detaches = 0;
  broker.upstream.send = async method => {
    if (method === 'Target.getTargets') { polls++; return new Promise(r => { releasePoll = r; }); }
    if (method === 'Target.attachToTarget') { attaches++; return { sessionId: 'attaching' }; }
    if (method === 'Target.getTargetInfo') return new Promise(r => { releaseInfo = r; });
    if (method === 'Target.detachFromTarget') detaches++;
    return {};
  };
  const pending = Promise.all(lanes.map(lane => broker.openProfileTab(lane, { isInitialBlank: true })));
  await new Promise(r => setTimeout(r, 620));
  assert.equal(polls, 1);
  event('targetCreated', page('wrong', { url: markers[0] + '?suffix' }));
  assert.equal(broker.pendingNonces.size, 2);
  event('targetCreated', page('trailing-slash', { url: markers[0] + '/' }));
  assert.equal(broker.pendingNonces.size, 2);
  releasePoll({ targetInfos: markers.map((url, idx) => page('tab' + idx, { url })) });
  await pending;
  assert.equal(broker.pollTimer, null);
  assert.equal(second.claimTarget(page('tab0')), false);
  assert.equal(broker.targetToSession.get('tab0'), first);
  await first._executeRootCommand('Target.setAutoAttach', { autoAttach: false });
  event('targetInfoChanged', page('preexisting', { openerId: 'tab0' }));
  event('targetCreated', page('popup'));
  event('targetInfoChanged', page('popup', { openerId: 'tab0' }));
  assert.equal(broker.targetToSession.has('preexisting'), false);
  assert.equal(broker.targetToSession.get('popup'), first);
  assert.equal(first.initialBlankTargetId, null);
  assert.equal(attaches, 0);
  const racing = Promise.allSettled([first.attachTarget('popup'), first.attachTarget('popup')]);
  await new Promise(setImmediate);
  assert.equal(attaches, 1);
  first.handleTargetDestroyed('popup');
  releaseInfo({});
  assert.ok((await racing).every(result => result.status === 'rejected'));
  assert.equal(detaches, 1);
  assert.equal(broker.chromeSessionToSession.size, 0);
  await broker.stop();
  console.log('{}');
})();
"""
        self._run_node(script.replace("__BROKER__", json.dumps(str(BROKER))))

    def test_tab_groups_protocol_and_disconnect_ownership(self):
        script = NODE_TEST + RELAY_CLIENT + """
const { CDPBroker } = require('./src/cdp-broker.cjs');
(async () => {
  const pages = new Map(), detached = [], closed = [], messages = [];
  const publish = (targetId, url, context = 'profile', openerId) => {
    const info = { targetId, url, browserContextId: context, type: 'page', openerId };
    const method = pages.has(targetId) ? 'Target.targetInfoChanged' : 'Target.targetCreated';
    pages.set(targetId, info);
    broker._onUpstreamEvent({ method, params: { targetInfo: info } });
    return info;
  };
  let seq = 0, enumerations = 0;
  const broker = new CDPBroker({ exitOnChromeClose: false, openTabFn: ({ url }) => publish(`agent-${++seq}`, url) });
  broker.upstream.ensureConnected = async () => {};
  broker.upstream.isConnected = () => true;
  broker.upstream.send = async (method, args, sid) => {
    if (method === 'Target.getTargets') { enumerations++; return { targetInfos: [...pages.values()] }; }
    if (method === 'Target.getTargetInfo') return { targetInfo: pages.get(args.targetId) };
    if (method === 'Target.attachToTarget') return { sessionId: 'cdp:' + args.targetId };
    if (method === 'Target.detachFromTarget') detached.push(args.sessionId);
    if (method === 'Target.closeTarget') { closed.push(args.targetId); return { success: pages.delete(args.targetId) }; }
    if (method === 'Page.navigate') publish(sid.slice(4), args.url);
    return {};
  };
  const { port, token } = await broker.start();
  const groupUrl = `ws://127.0.0.1:${port}/tab-groups`;
  try {
    const first = await broker.createSession({ clientName: 'My very long agent client name' });
    const relay = await connectClient(first.wsUrl);
    const unauthorized = new WebSocket(groupUrl + new URL(first.wsUrl).search);
    unauthorized.on('error', () => {});
    const [, denied] = await once(unauthorized, 'unexpected-response');
    assert.equal(denied.statusCode, 401);
    denied.resume(); unauthorized.terminate();
    const host = new WebSocket(groupUrl, { headers: { Authorization: `Bearer ${token}` } });
    host.on('message', raw => messages.push(JSON.parse(raw)));
    await once(host, 'open');
    const group = await until(() => messages.find(m => m.type === 'groupByNonce'));
    assert.equal(group.sessionId, first.sessionId);
    assert.match(group.nonce, /^[a-f0-9]{24}$/);
    assert.equal(group.title, 'My very long agent c');
    assert.equal(group.color, 'blue');
    const send = msg => host.send(JSON.stringify({ sessionId: first.sessionId, ...msg }));
    send({ type: 'grouped', nonce: group.nonce, tabId: 4, windowId: 1, groupId: 8 });
    await relay.rpc('Target.setAutoAttach', { autoAttach: true });
    const url = 'https://shared.example.test/';
    publish('other-profile', url, 'unrelated'); publish('user', url); publish('duplicate', url);
    send({ type: 'userTabJoined', tabId: 7, url });
    await until(() => enumerations > 0);
    assert.ok(!broker.targetToSession.has('user') && !broker.targetToSession.has('other-profile'));
    pages.delete('duplicate');
    send({ type: 'userTabJoined', tabId: 7, url });
    await until(() => relay.events.some(e => e.params?.targetInfo?.targetId === 'user'));
    const session = broker.sessions.get(first.sessionId);
    assert.ok(session.userSharedTargets.has('user'));
    assert.deepEqual(await relay.rpc('Target.closeTarget', { targetId: 'user' }), { success: false });
    await assert.rejects(relay.rpc('Page.close', {}, 'cdp:user'), /user-shared/);
    send({ type: 'userTabLeft', tabId: 7 });
    await until(() => !session.ownedTargets.has('user'));
    await assert.rejects(relay.rpc('Runtime.evaluate', {}, 'cdp:user'), /not owned/);
    send({ type: 'userTabJoined', tabId: 7, url });
    await until(() => session.tabSessions.has('user'));
    publish('popup', 'https://popup.example.test/', 'profile', first.targetId);
    assert.equal((await until(() => messages.find(m => m.type === 'groupByUrl'))).url, pages.get('popup').url);
    const res = await fetch(`http://127.0.0.1:${port}/sessions/${first.sessionId}/close`, {
      method: 'POST', headers: { Authorization: `Bearer ${token}` },
    });
    assert.deepEqual(await res.json(), { closed: 2, connected: true });
    assert.deepEqual(closed.sort(), [first.targetId, 'popup'].sort());
    assert.ok(pages.has('user') && pages.has('other-profile') && detached.includes('cdp:user'));
    assert.equal((await until(() => messages.find(m => m.type === 'releaseSession'))).sessionId, first.sessionId);
    for (const navigate of [true, false]) {
      const next = await broker.createSession({});
      const client = await connectClient(next.wsUrl);
      if (navigate) publish(next.targetId, 'https://keep.example.test/');
      client.ws.close();
      await until(() => !broker.sessions.has(next.sessionId));
      assert.equal(pages.has(next.targetId), navigate);
      if (navigate) assert.ok(detached.includes('cdp:' + next.targetId));
    }
    host.close();
  } finally { await broker.stop(); }
  console.log('{}');
})().catch(err => { console.error(err); process.exit(1); });
"""
        self._run_node(script)

    def test_native_host_framing_trust_and_broker_restart(self):
        script = NODE_TEST + """
const fs = require('node:fs');
const { spawn } = require('node:child_process');
(async () => {
  const state = process.env.AGENT_CDP_BROKER_STATE, token = 'local-test-token-not-secret';
  const listen = async () => {
    const server = new WebSocketServer({ host: '127.0.0.1', port: 0 });
    await once(server, 'listening');
    server.on('connection', (ws, req) => {
      assert.equal(req.url, '/tab-groups'); assert.equal(req.headers.authorization, `Bearer ${token}`);
      ws.on('message', raw => ws.send(JSON.stringify({ reply: JSON.parse(raw) })));
    });
    return server;
  };
  const frame = msg => {
    const body = Buffer.from(JSON.stringify(msg)), header = Buffer.alloc(4);
    header.writeUInt32LE(body.length); return Buffer.concat([header, body]);
  };
  const server = await listen();
  const save = server => fs.writeFileSync(state, JSON.stringify({ port: server.address().port, token }));
  const real = state + '.actual';
  save(server); fs.renameSync(state, real); fs.chmodSync(real, 0o600); fs.symlinkSync(real, state);
  const { readTrustedState } = require('./src/cdp-broker-client.cjs');
  assert.equal(readTrustedState(state), null);
  fs.unlinkSync(state); fs.renameSync(real, state); fs.chmodSync(state, 0o644);
  assert.equal(readTrustedState(state), null);
  const child = spawn(process.execPath, [process.env.HOST_FILE]);
  const replies = []; let bytes = Buffer.alloc(0), errors = '';
  child.stderr.on('data', chunk => errors += chunk);
  child.stdout.on('data', chunk => {
    bytes = Buffer.concat([bytes, chunk]);
    while (bytes.length >= 4 && bytes.length >= 4 + bytes.readUInt32LE()) {
      const end = 4 + bytes.readUInt32LE(); replies.push(JSON.parse(bytes.subarray(4, end))); bytes = bytes.subarray(end);
    }
  });
  const first = { type: 'nonceSeen', nonce: 'test', text: '🥝' };
  const packet = frame(first);
  child.stdin.write(packet.subarray(0, 2));
  await new Promise(resolve => setTimeout(resolve, 100));
  assert.equal(server.clients.size, 0);
  fs.chmodSync(state, 0o600);
  child.stdin.write(Buffer.concat([packet.subarray(2), frame({ type: 'grouped' })]));
  await until(() => replies.length === 2);
  assert.deepEqual(replies, [{ reply: first }, { reply: { type: 'grouped' } }]);
  const replacement = await listen(); save(replacement);
  for (const ws of server.clients) ws.terminate();
  await new Promise(resolve => server.close(resolve));
  await until(() => replacement.clients.size);
  child.stdin.write(frame({ type: 'userTabJoined' }));
  await until(() => replies.length === 3);
  const exited = once(child, 'close'); child.stdin.end(); assert.deepEqual(await exited, [0, null]);
  assert.deepEqual(replies[2], { reply: { type: 'userTabJoined' } });
  assert.equal(bytes.length, 0); assert.equal(errors, '');
  await new Promise(resolve => replacement.close(resolve));
  console.log('{}');
})().catch(err => { console.error(err); process.exit(1); });
"""
        self._run_node(script, {"AGENT_CDP_BROKER_STATE": str(self.tmp / "broker.json"), "HOST_FILE": str(HOST)})

    def test_spawn_lock_released_by_kernel_on_exit(self):
        import fcntl
        import signal
        import time

        state = self.tmp / 'test-broker.json'
        env = {'AGENT_CDP_BROKER_STATE': str(state), 'AGENT_CHROME_USER_DATA_DIR': str(self.tmp)}
        script = f"""
const cp = require('node:child_process');
const spawn = cp.spawn;
let launches = 0;
cp.spawn = (...args) => {{ launches++; return spawn(...args); }};
const {{ ensureBrokerRunning }} = require({json.dumps(str(CLIENT))});
Promise.all(Array.from({{ length: 4 }}, () => ensureBrokerRunning()))
  .then(states => console.log(JSON.stringify({{ pids: [...new Set(states.map(state => state.pid))], launches }})));
"""
        for sig in (signal.SIGKILL, signal.SIGTERM):
            result = self._run_node(script, env)
            pids = result["pids"]
            try:
                self.assertEqual(result["launches"], 1)
                self.assertEqual(len(pids), 1)
                with Path(str(state) + '.lock').open('rb') as lock:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                for pid in pids:
                    os.kill(pid, sig)
            deadline = time.monotonic() + 5
            with Path(str(state) + '.lock').open('rb') as lock:
                while True:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        self.assertLess(time.monotonic(), deadline, 'daemon retained lock after exit')
                        time.sleep(0.02)

    def test_client_fallback_and_per_user_data_dir_state_keying(self):
        dir_a = self.tmp / "chrome-a"
        dir_b = self.tmp / "chrome-b"
        dir_a.mkdir()
        dir_b.mkdir()
        script = f"""
const {{ createBrokerBrowser }} = require({json.dumps(str(JANITOR))});
const client = require({json.dumps(str(CLIENT))});
const {{ getBrokerStatePath }} = client;
const assert = require('assert/strict');
(async () => {{
  delete process.env.AGENT_CDP_BROKER_STATE;
  process.env.AGENT_CHROME_USER_DATA_DIR = {json.dumps(str(dir_a))};
  const pathA = getBrokerStatePath();
  process.env.AGENT_CHROME_USER_DATA_DIR = {json.dumps(str(dir_b))};
  const pathB = getBrokerStatePath();
  assert.equal(getBrokerStatePath({json.dumps(str(dir_a))}), pathA);
  delete process.env.AGENT_CHROME_TRANSPORT;
  assert.equal(client.getTransportMode(), 'extension');  // CDP only when a lane opts in
  process.env.AGENT_CHROME_TRANSPORT = 'auto';
  const rAuto = await createBrokerBrowser({{
    playwright: {{}},
    customUserDataDir: {json.dumps(str(dir_a))},
    profileDirectory: 'Profile 41',
  }});
  process.env.AGENT_CHROME_TRANSPORT = 'extension';
  const rExt = await createBrokerBrowser({{
    playwright: {{}},
    customUserDataDir: {json.dumps(str(dir_a))},
    profileDirectory: 'Profile 41',
  }});
  process.env.AGENT_CHROME_TRANSPORT = 'cdp';
  let cdpErr = null;
  try {{
    await createBrokerBrowser({{
      playwright: {{}},
      customUserDataDir: {json.dumps(str(dir_a))},
      profileDirectory: 'Profile 41',
    }});
  }} catch (e) {{
    cdpErr = e.message;
  }}
  const expectedDir = client.canonicalUserDataDir({json.dumps(str(dir_a))});
  client.isChromeRemoteDebuggingAvailable = async dir => {{ assert.equal(dir, expectedDir); return true; }};
  const flags = [], handle = {{ wsUrl: 'mock' }};
  let closed = 0;
  client.openBrokerSession = async opts => {{ assert.equal(opts.customUserDataDir, expectedDir); flags.push(!!opts.forceRetry); return handle; }};
  client.closeBrokerSession = async value => {{ assert.equal(value, handle); closed++; }};
  const playwright = {{ chromium: {{ connectOverCDP: async () => {{ throw new Error('bind failed'); }} }} }};
  for (const retry of ['0', '1']) {{
    process.env.AGENT_CDP_FORCE_RETRY = retry;
    await assert.rejects(createBrokerBrowser({{ playwright, userDataDir: {json.dumps(str(dir_a))} }}), /bind failed/);
  }}
  assert.deepEqual(flags, [false, true]);
  assert.equal(closed, 2);
  console.log(JSON.stringify({{ pathA, pathB, rAuto, rExt, cdpErr }}));
}})();
"""
        data = self._run_node(script)
        self.assertNotEqual(data["pathA"], data["pathB"])
        self.assertIsNone(data["rAuto"])
        self.assertIsNone(data["rExt"])
        self.assertIn("DevToolsActivePort", data["cdpErr"])

    def test_group_update_before_group_promise_keeps_opener(self):
        self._run_node(NODE_TEST + """
const messages = [];
const parent = { id: 1, windowId: 2, groupId: -1, url: 'http://127.0.0.1:8080/session-init/#mcl=' + 'a'.repeat(24) };
const popup = { id: 3, openerTabId: parent.id, windowId: 2, groupId: -1, url: 'https://popup.example.test/' };
const event = () => ({ addListener(fn) { this.emit = fn; } });
const port = { onMessage: event(), onDisconnect: event(), postMessage(msg) { messages.push(msg); } };
globalThis.chrome = {
  runtime: { connectNative: () => port },
  tabs: {
    onUpdated: event(), onCreated: event(), onRemoved: event(),
    query: async () => [parent, popup],
    group: async ({ tabIds: [id] }) => {
      const tab = id === parent.id ? parent : popup;
      tab.groupId = 42;
      chrome.tabs.onUpdated.emit(id, { groupId: 42 }, tab);
      return 42;
    },
  },
  tabGroups: { onRemoved: event(), get: async () => ({}), update: async () => {} },
};
require('./extension/tab-groups/background.js');
port.onMessage.emit({ type: 'groupByNonce', sessionId: 'fixture', nonce: 'a'.repeat(24) });
port.onMessage.emit({ type: 'groupByUrl', sessionId: 'fixture', url: popup.url });
setImmediate(() => {
  assert.deepEqual(messages.filter(m => m.type === 'grouped').map(m => m.tabId), [1, 3]);
  assert.ok(!messages.some(m => m.type === 'userTabJoined'));
  console.log('{}');
});
""")

    def _wait_for_headless_port(self, profile, child):
        active = profile / "DevToolsActivePort"
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            self.assertIsNone(child.poll(), "Headless Chrome exited during startup")
            try:
                port, ws_path = active.read_text().splitlines()[:2]
                if port.isdigit() and ws_path.startswith("/devtools/browser/"):
                    return port, ws_path
            except (FileNotFoundError, ValueError):
                pass
            time.sleep(.1)
        self.fail("Headless Chrome did not publish a DevTools port within 30 seconds")

    def test_real_headless_tab_group_extension_and_native_host(self):
        chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        if not os.path.isfile(chrome):
            self.skipTest("Google Chrome not installed")
        extension_id = "pgphdhhfjbhnejoolakoajndccakmdbe"
        profile = self.tmp / "chrome"
        native = profile / "NativeMessagingHosts"
        native.mkdir(parents=True)
        name = "com.mac_control_lanes.tab_groups"
        (native / f"{name}.json").write_text(json.dumps({
            "name": name, "description": "Isolated test host", "type": "stdio", "path": str(HOST),
            "allowed_origins": [f"chrome-extension://{extension_id}/"],
        }))
        state = self.tmp / "broker.json"
        child = subprocess.Popen([
            chrome, f"--user-data-dir={profile}", "--headless=new", "--remote-debugging-port=0",
            "--enable-unsafe-extension-debugging", "--no-first-run", "--no-default-browser-check",
            "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows",
            "--disable-background-timer-throttling", "--disable-gpu",
            "--disable-background-networking", "--use-mock-keychain", "about:blank",
        ], env={**os.environ, "AGENT_CHROME_CORE_LIB": str(self.core_lib), "AGENT_CDP_BROKER_STATE": str(state)},
           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        def stop():
            child.terminate()
            try:
                child.wait(5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        self.addCleanup(stop)
        port, ws_path = self._wait_for_headless_port(profile, child)
        script = NODE_TEST + RELAY_CLIENT + """
const { CDPBroker } = require('./src/cdp-broker.cjs');
(async () => {
  const { CHROME_WS, EXT, EXT_ID, AGENT_CDP_BROKER_STATE, AGENT_CHROME_USER_DATA_DIR } = process.env;
  const admin = await connectClient(CHROME_WS);
  const broker = new CDPBroker({ wsUrlOverride: CHROME_WS, stateFile: AGENT_CDP_BROKER_STATE, userDataDir: AGENT_CHROME_USER_DATA_DIR,
    exitOnChromeClose: false, openTabFn: ({ url }) => broker.upstream.send('Target.createTarget', { url }) });
  const evaluate = async (sid, expression) => {
    const reply = await admin.rpc('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }, sid);
    assert.ok(!reply.exceptionDetails, JSON.stringify(reply.exceptionDetails)); return reply.result.value;
  };
  const attach = async id => (await admin.rpc('Target.attachToTarget', { targetId: id, flatten: true })).sessionId;
  try {
    await broker.start();
    const extension = await admin.rpc('Extensions.loadUnpacked', { path: EXT });
    assert.equal(extension.id, EXT_ID);
    await until(() => broker.tabGroupClients.size === 1);
    const acknowledgments = [];
    const [companion] = broker.tabGroupClients;
    companion.on('message', raw => {
      const message = JSON.parse(raw);
      if (message.type === 'grouped') acknowledgments.push(message);
    });
    const worker = await until(async () => (await admin.rpc('Target.getTargets')).targetInfos.find(
      info => info.type === 'service_worker' && info.url === `chrome-extension://${EXT_ID}/background.js`));
    const workerSession = await attach(worker.targetId);
    await admin.rpc('Runtime.enable', {}, workerSession);
    assert.deepEqual(await evaluate(workerSession, 'chrome.runtime.getManifest().permissions'), ['tabs', 'tabGroups', 'nativeMessaging']);
    const handle = await broker.createSession({ clientName: 'Real lane' });
    const { rpc, events } = await connectClient(handle.wsUrl);
    await rpc('Target.setAutoAttach', { autoAttach: true });
    await until(() => acknowledgments.some(message => message.sessionId === handle.sessionId && message.nonce));
    const group = await until(() => evaluate(workerSession, `chrome.tabGroups.query({ title: 'Real lane' }).then(groups => groups[0])`));
    assert.equal(group.color, 'blue');
    const popupUrl = `http://127.0.0.1:${broker.port}/session-init/?fixture=popup`;
    const parent = events.find(event => event.params?.targetInfo?.targetId === handle.targetId).params.sessionId;
    await rpc('Runtime.evaluate', { expression: `!!window.open(${JSON.stringify(popupUrl)})`, userGesture: true, returnByValue: true }, parent);
    const popup = await until(() => evaluate(workerSession,
      `chrome.tabs.query({groupId: ${group.id}}).then(tabs => tabs.find(tab => tab.status === 'complete' && tab.url === ${JSON.stringify(popupUrl)}))`));
    // Chrome can group the popup natively before groupByUrl observes its URL.
    // Confirm ownership and actual group membership, then test an explicit regroup.
    const session = broker.sessions.get(handle.sessionId);
    const popupTarget = await until(async () => (await admin.rpc('Target.getTargets')).targetInfos.find(
      info => info.url === popupUrl && info.openerId === handle.targetId));
    await until(() => session.ownedTargets.has(popupTarget.targetId) && !session.pendingPopupGroups.has(popupTarget.targetId));
    assert.ok(!session.userSharedTargets.has(popupTarget.targetId));
    await evaluate(workerSession, `chrome.tabs.ungroup(${popup.id})`);
    await until(async () => (await evaluate(workerSession, `chrome.tabs.get(${popup.id})`)).groupId === -1);
    acknowledgments.length = 0;
    broker.sendGroupCommand(session, { type: 'groupByUrl', url: popupUrl });
    await until(() => acknowledgments.some(message => message.sessionId === session.id &&
      message.tabId === popup.id && message.groupId === group.id));
    await until(async () => (await evaluate(workerSession, `chrome.tabs.get(${popup.id})`)).groupId === group.id);
    const userUrl = `http://127.0.0.1:${broker.port}/session-init/?fixture=shared`;
    const userTab = await evaluate(workerSession, `chrome.tabs.create({ active: false, url: ${JSON.stringify(userUrl)} })`);
    const target = await until(async () => (await admin.rpc('Target.getTargets')).targetInfos.find(info => info.url === userUrl));
    await evaluate(workerSession, `chrome.tabs.group({ groupId: ${group.id}, tabIds: [${userTab.id}] })`);
    await until(() => session.userSharedTargets.has(target.targetId));
    const response = await fetch(`http://127.0.0.1:${broker.port}/sessions/${session.id}/close`, {
      method: 'POST', headers: { Authorization: `Bearer ${broker.controlToken}` },
    });
    assert.deepEqual(await response.json(), { closed: 2, connected: true });
    await until(async () => (await evaluate(workerSession, `chrome.tabs.get(${userTab.id})`)).groupId === -1);
    assert.equal((await admin.rpc('Target.getTargetInfo', {targetId: target.targetId})).targetInfo.url, userUrl);
    const page = await admin.rpc('Target.createTarget', { url: 'chrome://extensions' });
    const ui = await attach(page.targetId);
    await until(() => evaluate(ui, '!!globalThis.chrome?.developerPrivate?.getExtensionInfo'));
    const info = await evaluate(ui, `chrome.developerPrivate.getExtensionInfo('${EXT_ID}')`);
    assert.deepEqual(info.manifestErrors, []); assert.deepEqual(info.runtimeErrors, []);
    assert.deepEqual(admin.events.filter(event => event.sessionId === workerSession && event.method === 'Runtime.exceptionThrown'), []);
  } finally { await broker.stop(); admin.ws.close(); }
  console.log('{}');
})().catch(err => { console.error(err); process.exit(1); });
"""
        self._run_node(script, {"CHROME_WS": f"ws://127.0.0.1:{port}{ws_path}", "EXT": str(EXTENSION),
                                "EXT_ID": extension_id, "AGENT_CDP_BROKER_STATE": str(state), "AGENT_CHROME_USER_DATA_DIR": str(profile)})

    def test_real_chrome_stays_attached_when_extension_injects_iframe(self):
        chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        if not os.path.isfile(chrome):
            self.skipTest("Google Chrome not installed")
        patcher = ROOT / "src" / "ensure-patchright-background.py"
        if not (self.core_lib / "coreBundle.js").is_file():
            self.skipTest("patchright-core coreBundle.js not installed")

        import http.server
        import sys
        import threading
        import time

        tmp = Path(tempfile.mkdtemp(prefix="mcl-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, tmp, True)

        deps_copy = tmp / "deps"
        shutil.copytree(self.core_lib.parent, deps_copy / "patchright-core")
        core_lib = deps_copy / "patchright-core/lib"
        subprocess.run([sys.executable, str(patcher), str(core_lib / "coreBundle.js")], check=True)

        ext_dir = tmp / "ext"
        ext_dir.mkdir()
        (ext_dir / "manifest.json").write_text(json.dumps({
            "manifest_version": 3,
            "name": "Fake Password Manager",
            "version": "1.0",
            "content_scripts": [{"matches": ["<all_urls>"], "js": ["content.js"], "run_at": "document_idle"}],
            "web_accessible_resources": [{"resources": ["completion_list.html"], "matches": ["<all_urls>"]}],
        }))
        (ext_dir / "completion_list.js").write_text("parent.postMessage('pm-iframe-loaded', '*');")
        (ext_dir / "completion_list.html").write_text(
            "<!doctype html><html><body><div id='pm-ready'>Saved Passwords Dropdown</div>"
            "<script src='completion_list.js'></script></body></html>"
        )
        (ext_dir / "content.js").write_text(
            "if (document.querySelector('input[type=password]')) {"
            "const h=document.createElement('div');h.id='pm-host';"
            "const f=document.createElement('iframe');f.src=chrome.runtime.getURL('completion_list.html');"
            "h.attachShadow({mode:'open'}).appendChild(f);document.body.appendChild(h);}"
        )

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.end_headers()
                self.wfile.write(
                    b"<!doctype html><html><head><title>Login</title></head><body>"
                    b"<script>window.addEventListener('message',e=>{if(e.data==='pm-iframe-loaded')document.documentElement.dataset.pmLoaded='true';});</script>"
                    b"<input id='email' type='email' autofocus><input id='pw' type='password'>"
                    b"<button onclick=\"this.textContent='Saved once'\">Save demo</button>"
                    b"<iframe srcdoc='<p>Ordinary frame</p>'></iframe>"
                    b"</body></html>"
                )
            def log_message(self, *args):
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        http_port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        def stop_srv():
            srv.shutdown()
            srv.server_close()
        self.addCleanup(stop_srv)

        ud = tmp / "ud"
        ud.mkdir()
        chrome_proc = subprocess.Popen(
            [
                chrome,
                f"--user-data-dir={ud}",
                "--remote-debugging-port=0",
                "--no-first-run",
                "--no-default-browser-check",
                "--enable-unsafe-extension-debugging",
                "--headless=new",
                "--disable-gpu",
                "--disable-renderer-backgrounding",
                "--disable-backgrounding-occluded-windows",
                "--disable-background-timer-throttling",
                "about:blank",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        def stop_chrome():
            chrome_proc.terminate()
            try:
                chrome_proc.wait(timeout=5)
            except Exception:
                chrome_proc.kill()
                chrome_proc.wait()
        self.addCleanup(stop_chrome)

        cport, cpath = self._wait_for_headless_port(ud, chrome_proc)

        subprocess.run([self.node, "-e", f"""
const {{ ws: WebSocket }} = require({json.dumps(str(core_lib / 'utilsBundle.js'))});
const ws = new WebSocket('ws://127.0.0.1:{cport}{cpath}');
ws.once('open', () => ws.send(JSON.stringify({{ id: 1, method: 'Extensions.loadUnpacked', params: {{ path: {json.dumps(str(ext_dir))} }} }})));
ws.on('message', data => {{
  const reply = JSON.parse(String(data));
  if (reply.id !== 1) return;
  ws.close();
  process.exit(reply.error ? 1 : 0);
}});
setTimeout(() => process.exit(1), 15000);
"""], check=True)

        # Start a test CDPBroker instance whose openTabFn uses headless Target.createTarget
        # (since headless Chrome disables ProcessSingleton CLI forwarding).
        cfg = tmp / "cfg"
        cfg.mkdir()
        broker_state = cfg / "cdp-broker.json"
        frame_ids = tmp / "fixture-frame-ids"
        broker_proc = subprocess.Popen(
            [self.node, "-e", (
                "const { CDPBroker } = require(__BROKER__);"
                "(async () => {"
                "  const b = new CDPBroker({"
                "    stateFile: __STATE__,"
                "    userDataDir: __UD__,"
                "    exitOnChromeClose: false,"
                "    openTabFn: async ({ url }) => { await b.upstream.send('Target.createTarget', { url }); },"
                "  });"
                "  const onEvent = b.upstream.onEvent;"
                "  b.upstream.onEvent = msg => {"
                "    if (msg.sessionId && msg.method === 'Target.attachedToTarget' && msg.params.targetInfo.type === 'iframe')"
                "      require('fs').appendFileSync(__FRAMES__, msg.params.sessionId + '\\n');"
                "    onEvent(msg);"
                "  };"
                "  await b.start();"
                "  process.on('SIGTERM', () => b.stop().finally(() => process.exit(0)));"
                "})();"
            )
            .replace("__BROKER__", json.dumps(str(BROKER)))
            .replace("__STATE__", json.dumps(str(broker_state)))
            .replace("__FRAMES__", json.dumps(str(frame_ids)))
            .replace("__UD__", json.dumps(str(ud)))],
            env={**os.environ, "AGENT_CHROME_CORE_LIB": str(core_lib), "AGENT_CHALLENGE_NO_NOTIFY": "1"},
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        def stop_broker():
            broker_proc.terminate()
            try:
                broker_proc.wait(timeout=5)
            except Exception:
                broker_proc.kill()
                broker_proc.wait()
        self.addCleanup(stop_broker)

        deadline = time.time() + 10
        while not broker_state.exists() and time.time() < deadline:
            time.sleep(0.05)
        self.assertTrue(broker_state.exists(), "test CDPBroker did not write state file")

        env = {
            **os.environ,
            "TMPDIR": "/tmp",
            "MCL_CONFIG_DIR": str(cfg),
            "MCL_LOCK_DIR": str(cfg / "locks"),
            "MCL_MCP_CACHE_DIR": str(cfg / "cache"),
            "AGENT_CHROME_CORE_LIB": str(core_lib),
            "AGENT_CHROME_USER_DATA_DIR": str(ud),
            "PWTEST_EXTENSION_USER_DATA_DIR": str(ud),
            "AGENT_CHROME_TRANSPORT": "cdp",
            "AGENT_CHROME_NODE": self.node,
            "AGENT_CDP_BROKER_STATE": str(broker_state),
            "AGENT_CHALLENGE_NO_NOTIFY": "1",
            "PWTEST_EXTENSION_BACKGROUND": "true",
        }
        mcp = subprocess.Popen(
            [
                sys.executable, "-E", "-s", "-B", str(ROOT / "src/serialized-mcp.py"),
                "test-cdp", "--chrome", "--",
                self.node, "--require", str(JANITOR),
                str(core_lib / "entry/mcp.js"),
                "--extension", "--profile-dir-name", "Default",
                "--output-dir", str(tmp / "out"),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        def stop_mcp():
            try:
                if mcp.stdin:
                    mcp.stdin.close()
                mcp.wait(timeout=5)
            except Exception:
                mcp.kill()
                mcp.wait()
            finally:
                for stream in (mcp.stdout, mcp.stderr):
                    try:
                        if stream:
                            stream.close()
                    except Exception:
                        pass
        self.addCleanup(stop_mcp)

        def rpc(msg):
            mcp.stdin.write((json.dumps(msg) + "\n").encode())
            mcp.stdin.flush()
            if "id" not in msg:
                return None
            while True:
                line = mcp.stdout.readline()
                if not line:
                    self.fail(f"MCP exited early: {mcp.stderr.read().decode()}")
                parsed = json.loads(line)
                if parsed.get("id") == msg["id"]:
                    return parsed

        rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
        rpc({"jsonrpc": "2.0", "method": "notifications/initialized"})

        nav = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_navigate", "arguments": {"url": f"http://127.0.0.1:{http_port}/login"}}})
        self.assertFalse(nav["result"].get("isError"), nav)

        # Wait for the extension iframe to actually load and execute its script (postMessage -> __pmLoaded=true),
        # proving the chrome-extension:// OOPIF committed and ran while the page stayed attached and usable!
        ev = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "browser_evaluate", "arguments": {
            "function": "async () => { const deadline = Date.now() + 3000; while (document.documentElement.dataset.pmLoaded !== 'true' && Date.now() < deadline) await new Promise(r => setTimeout(r, 50)); const h=document.getElementById('pm-host'); const f=h&&h.shadowRoot&&h.shadowRoot.querySelector('iframe'); return { loaded: document.documentElement.dataset.pmLoaded === 'true', src: f ? f.src : null }; }"
        }}})
        ev_text = "\n".join(c.get("text", "") for c in ev["result"]["content"])
        self.assertIn('"loaded": true', ev_text, ev_text)
        self.assertIn("chrome-extension://", ev_text)
        self.assertIn("completion_list.html", ev_text)

        # Snapshots should still include ordinary frames. Waiting for the private
        # extension frame would stall each snapshot and time out text confirmation.
        snapshot = rpc({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
                        "params": {"name": "browser_snapshot", "arguments": {}}})
        text = "\n".join(c.get("text", "") for c in snapshot["result"]["content"])
        self.assertIn("Ordinary frame", text)
        self.assertNotIn("Saved Passwords Dropdown", text)
        button = re.search(r'button "Save demo".*?\[ref=([^\]]+)\]', text)
        self.assertIsNotNone(button, text)
        click = rpc({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {
            "name": "browser_click", "arguments": {"target": button[1], "expectText": "Saved once"},
        }})
        self.assertEqual(click["result"]["_meta"]["mac-control-lanes/action"]["state"], "text_observed", click)

        closed = rpc({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "browser_close", "arguments": {}}})
        closed_text = "\n".join(c.get("text", "") for c in closed["result"]["content"])
        self.assertIn("Closed 1 tab", closed_text)

        # Exercise the actual relay with the fixture's private session ID observed on the trusted side.
        frame_ids.unlink(missing_ok=True)
        script = RELAY_CLIENT + """
const assert = require('assert/strict');
const fs = require('fs');
const { ws: WebSocket } = require(require('path').join(process.env.AGENT_CHROME_CORE_LIB, 'utilsBundle.js'));
const { openBrokerSession, closeBrokerSession } = require(__CLIENT__);
(async () => {
  const handle = await openBrokerSession({ profileDirectory: 'Default' });
  try {
    const { events, rpc } = await connectClient(handle.wsUrl);
    await rpc('Target.setAutoAttach', { autoAttach: true, flatten: true });
    const parent = events.find(e => e.params?.targetInfo?.targetId === handle.targetId).params.sessionId;
    await rpc('Target.setAutoAttach', { autoAttach: true, flatten: true, waitForDebuggerOnStart: true }, parent);
    await rpc('Page.navigate', { url: __LOGIN__ }, parent);
    let loaded;
    for (let attempt = 0; attempt < 100 && !loaded; attempt++) {
      loaded = (await rpc('Runtime.evaluate', { expression: "document.documentElement.dataset.pmLoaded === 'true'" }, parent)).result.value;
      if (!loaded) await new Promise(resolve => setTimeout(resolve, 50));
    }
    assert.equal(loaded, true);
    const childIds = fs.readFileSync(__FRAMES__, 'utf8').trim().split(/\\s+/);
    for (const child of childIds) {
      assert.ok(child);
      assert.ok(!events.some(e => e.sessionId === child || e.params?.sessionId === child));
      await assert.rejects(rpc('Runtime.getIsolateId', {}, child), /not owned/);
    }
    assert.equal((await rpc('Runtime.evaluate', { expression: 'document.title' }, parent)).result.value, 'Login');
  } finally { await closeBrokerSession(handle); }
})();
"""
        subprocess.run([self.node, "-e", script.replace("__CLIENT__", json.dumps(str(CLIENT)))
                        .replace("__LOGIN__", json.dumps(f"http://127.0.0.1:{http_port}/login"))
                        .replace("__FRAMES__", json.dumps(str(frame_ids)))], env=env, check=True, timeout=15)


if __name__ == "__main__":
    unittest.main()
