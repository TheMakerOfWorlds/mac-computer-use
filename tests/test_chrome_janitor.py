import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JANITOR = ROOT / "src" / "chrome-tab-janitor.cjs"


class ChromeTabJanitorTest(unittest.TestCase):
    def setUp(self):
        self.node = shutil.which("node")
        if not self.node:
            self.skipTest("node not on PATH")

    def _run_node(self, script):
        res = subprocess.run(
            [self.node, "-e", script],
            env={"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "AGENT_CHROME_JANITOR_TEST": "1"},
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            self.fail(f"node failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        return json.loads(res.stdout)

    def test_unused_initial_blank_tab_closed_on_first_real_tab_and_user_tabs_preserved(self):
        script = f"""
const {{ EventEmitter }} = require('events');
const {{ ExtensionSession }} = require({json.dumps(str(JANITOR))});

class FakeSocket extends EventEmitter {{
  constructor() {{
    super();
    this.readyState = 1;
    this.sent = [];
  }}
  send(data) {{
    const msg = JSON.parse(String(data));
    this.sent.push(msg);
    if (msg.id && String(msg.id).startsWith('agent-control-')) {{
      setImmediate(() => this.emit('message', JSON.stringify({{ id: msg.id, result: msg.params[1] === 'Runtime.evaluate' ? {{ result: {{ value: true }} }} : {{}} }})));
    }}
  }}
  close() {{ this.readyState = 3; this.emit('close'); }}
}}

(async () => {{
  const sock = new FakeSocket();
  const sess = new ExtensionSession(sock);

  // Initial connect/blank tab before extension.initialized
  sock.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: 10, url: 'about:blank' }}] }}));
  sock.emit('message', JSON.stringify({{ method: 'extension.initialized', params: [] }}));
  // User drags tab 99 into the group (no openerTabId -> must never be owned or closed)
  sock.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: 99, url: 'https://user.example' }}] }}));

  // Agent creates a new real tab (tab 20)
  sock.send(JSON.stringify({{ id: 1, method: 'chrome.tabs.create', params: [{{ url: 'https://example.com', active: false }}] }}));
  sock.emit('message', JSON.stringify({{ id: 1, result: {{ id: 20 }} }}));

  await new Promise(r => setTimeout(r, 30));

  const removedIds = sock.sent
    .filter(m => m.method === 'chrome.tabs.remove')
    .flatMap(m => m.params);

  // Now test that if initial blank tab IS navigated directly, it is kept.
  const sock2 = new FakeSocket();
  const sess2 = new ExtensionSession(sock2);
  sock2.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: 30, url: 'about:blank' }}] }}));
  sock2.emit('message', JSON.stringify({{ method: 'extension.initialized', params: [] }}));
  sock2.send(JSON.stringify({{ id: 2, method: 'chrome.debugger.sendCommand', params: [{{ tabId: 30 }}, 'Page.navigate', {{ url: 'https://example.org' }}] }}));
  sock2.send(JSON.stringify({{ id: 3, method: 'chrome.tabs.create', params: [{{ url: 'https://other.example', active: false }}] }}));
  sock2.emit('message', JSON.stringify({{ id: 3, result: {{ id: 31 }} }}));
  await new Promise(r => setTimeout(r, 30));

  const removedIds2 = sock2.sent
    .filter(m => m.method === 'chrome.tabs.remove')
    .flatMap(m => m.params);

  console.log(JSON.stringify({{
    removedIds,
    owned1: [...sess.owned],
    removedIds2,
    owned2: [...sess2.owned],
  }}));
}})();
"""
        data = self._run_node(script)
        self.assertEqual(data["removedIds"], [10])
        self.assertEqual(data["owned1"], [20])
        self.assertNotIn(99, data["owned1"])
        self.assertEqual(data["removedIds2"], [])
        self.assertEqual(sorted(data["owned2"]), [30, 31])

    def test_idle_detach_and_transparent_reattach(self):
        script = f"""
const {{ EventEmitter }} = require('events');
const {{ ExtensionSession }} = require({json.dumps(str(JANITOR))});

class FakeSocket extends EventEmitter {{
  constructor() {{
    super();
    this.readyState = 1;
    this.sent = [];
  }}
  send(data) {{
    const msg = JSON.parse(String(data));
    this.sent.push(msg);
    if (msg.id && String(msg.id).startsWith('agent-control-')) {{
      setImmediate(() => this.emit('message', JSON.stringify({{ id: msg.id, result: {{}} }})));
    }}
  }}
  close() {{ this.readyState = 3; this.emit('close'); }}
}}

(async () => {{
  const sock = new FakeSocket();
  const sess = new ExtensionSession(sock);
  sess.idleDetachMs = 0; // trigger explicitly for deterministic test

  const relayEvents = [];
  sock.on('message', raw => {{
    const m = JSON.parse(String(raw));
    if (m.method) relayEvents.push(m);
  }});

  sock.send(JSON.stringify({{ id: 1, method: 'chrome.debugger.attach', params: [{{ tabId: 42 }}, '1.3'] }}));
  sock.emit('message', JSON.stringify({{ id: 1, result: {{}} }}));

  const detached = await sess.detachAllIdle();
  const detachCalls = sock.sent.filter(m => m.method === 'chrome.debugger.detach').map(m => m.params[0].tabId);
  const removeCalls = sock.sent.filter(m => m.method === 'chrome.tabs.remove');

  // Simulate BrowserModel reacting to chrome.tabs.onCreated by calling chrome.debugger.attach
  sock.on('message', raw => {{
    const m = JSON.parse(String(raw));
    if (m.method === 'chrome.tabs.onCreated' && m.params[0] && m.params[0].id === 42) {{
      sock.send(JSON.stringify({{ id: 99, method: 'chrome.debugger.attach', params: [{{ tabId: 42 }}, '1.3'] }}));
      setImmediate(() => sock.emit('message', JSON.stringify({{ id: 99, result: {{}} }})));
    }}
  }});

  const reattached = await sess.reattachAllIdle();

  console.log(JSON.stringify({{
    detached,
    detachCalls,
    removeCallsCount: removeCalls.length,
    sawIdleOnDetach: relayEvents.some(e => e.method === 'chrome.debugger.onDetach' && e.params[1] === 'idle'),
    reattached,
    attachedAfter: [...sess.attachedTabs],
  }}));
}})();
"""
        data = self._run_node(script)
        self.assertEqual(data["detached"], 1)
        self.assertEqual(data["detachCalls"], [42])
        self.assertEqual(data["removeCallsCount"], 0)
        self.assertTrue(data["sawIdleOnDetach"])
        self.assertEqual(data["reattached"], 1)
        self.assertEqual(data["attachedAfter"], [42])


    def test_extension_v2_detach_rejection_and_popup_provenance(self):
        data = self._run_node(f"""
const {{ EventEmitter }} = require('events');
const {{ ExtensionSession }} = require({json.dumps(str(JANITOR))});
""" + """
const socket = new EventEmitter();
const removed = [];
let attempts = 0;
const emit = msg => socket.emit('message', JSON.stringify(msg));
socket.readyState = 1;
socket.close = () => { socket.readyState = 3; socket.emit('close'); };
socket.send = data => {
  const { id, method, params } = JSON.parse(data);
  if (method === 'chrome.debugger.detach') {
    attempts++;
    emit({id, error: 'Unknown method: chrome.debugger.detach'});
  } else if (method === 'chrome.tabs.remove') {
    removed.push(params[0]);
    if (params[0] === 16)
      return emit({id,error:'tab not owned by this client'});
    emit({method:'chrome.debugger.onDetach', params:[{tabId:params[0]},'target_closed']});
    emit({id,result:{}});
  }
};
const session = new ExtensionSession(socket);
function announce(tabId, openerId) {
  emit({method:'chrome.tabs.onCreated',params:[{id:tabId,url:'about:blank'}]});
  socket.send(JSON.stringify({id:tabId, method:'chrome.debugger.attach', params:[{tabId}]}));
  emit({id:tabId,result:{}});
  socket.send(JSON.stringify({id:tabId+100,method:'chrome.debugger.sendCommand',params:[{tabId},'Target.getTargetInfo']}));
  emit({id:tabId+100,result:{targetInfo:{targetId:'target'+tabId,type:'page',openerId}}});
}
(async () => {
  announce(10);
  socket.send(JSON.stringify({id:1,method:'chrome.debugger.sendCommand',params:[{tabId:10},'Page.navigate',{url:'https://example.test'}]}));
  emit({id:1,result:{}});
  const detached = await session.detachAllIdle();
  socket.send(JSON.stringify({id:19,method:'chrome.debugger.detach',params:[{tabId:10}]}));
  const attached = [...session.attachedTabs];
  const idle = session.idleDetachMs;
  emit({method:'chrome.tabs.onCreated',params:[{id:15,url:'https://shared.test'}]});
  emit({method:'extension.initialized'});
  announce(11, 'target10');
  announce(12, 'unknown');
  announce(13);
  announce(14, 'target10');
  announce(15, 'target10');
  announce(16, 'target10');
  emit({method:'chrome.tabs.onCreated',params:[{id:17,openerTabId:99}]});
  announce(17, 'target10');
  socket.send(JSON.stringify({id:20,method:'chrome.tabs.remove',params:[14]}));
  const pending = [...session.idleDetached.keys()];
  const close = await session.closeTabs();
  console.log(JSON.stringify({detached, attached, idle, attempts, pending, removed, close}));
})();
""")
        self.assertEqual(data["detached"], 0)
        self.assertEqual(data["attached"], [10])
        self.assertEqual((data["idle"], data["attempts"]), (0, 2))
        self.assertEqual(data["pending"], [])
        self.assertEqual(data["removed"], [14, 10, 11, 16])
        self.assertEqual(data["close"]["attempted"], [10, 11, 16])
        self.assertEqual(data["close"]["closedIds"], [10, 11])
        self.assertEqual(data["close"]["releasedIds"], [16])

    def test_forced_detach_reconnects_on_next_call_without_duplicates(self):
        script = f"""
const {{ EventEmitter }} = require('events');
const {{ ExtensionSession }} = require({json.dumps(str(JANITOR))});

class FakeSocket extends EventEmitter {{
  constructor() {{
    super();
    this.readyState = 1;
    this.sent = [];
  }}
  send(data) {{
    this.sent.push(JSON.parse(String(data)));
  }}
  close() {{ this.readyState = 3; this.emit('close'); }}
}}

(async () => {{
  const sock = new FakeSocket();
  const sess = new ExtensionSession(sock);
  sess.idleDetachMs = 0;
  let attachId = 100;
  const announced = [];
  let ownedByUs = new Set([42, 43, 44]);
  // BrowserModel stand-in: an announced tab is attached through the extension.
  sock.on('message', raw => {{
    const m = JSON.parse(String(raw));
    if (m.method !== 'chrome.tabs.onCreated') return;
    const tabId = m.params[0].id;
    announced.push(tabId);
    const id = ++attachId;
    sock.send(JSON.stringify({{ id, method: 'chrome.debugger.attach', params: [{{ tabId }}, '1.3'] }}));
    const error = ownedByUs.has(tabId) ? undefined : `Tab ${{tabId}} is not owned by this client`;
    setImmediate(() => sock.emit('message', JSON.stringify(error ? {{ id, error }} : {{ id, result: {{}} }})));
  }});
  for (const tabId of [42, 43, 44])
    sock.emit('message', JSON.stringify({{ method: 'chrome.tabs.onCreated', params: [{{ id: tabId }}] }}));
  await new Promise(r => setTimeout(r, 20));
  announced.length = 0;

  // 42: password-manager popup force-detaches it; 43: the user's explicit cancel; 44: released by the extension.
  sock.emit('message', JSON.stringify({{ method: 'chrome.debugger.onDetach', params: [{{ tabId: 42 }}, 'target_closed'] }}));
  sock.emit('message', JSON.stringify({{ method: 'chrome.debugger.onDetach', params: [{{ tabId: 43 }}, 'canceled_by_user'] }}));
  ownedByUs.delete(44);
  sock.emit('message', JSON.stringify({{ method: 'chrome.debugger.onDetach', params: [{{ tabId: 44 }}, 'target_closed'] }}));
  const pendingAfterDetach = [...sess.idleDetached.keys()].sort();

  const first = await sess.reattachAllIdle();
  const announcedFirst = [...announced].sort();
  const pendingAfterFirst = [...sess.idleDetached.keys()];

  // A tab the extension already re-attached by itself is not announced again.
  sock.emit('message', JSON.stringify({{ method: 'chrome.debugger.onDetach', params: [{{ tabId: 42 }}, 'target_closed'] }}));
  sock.send(JSON.stringify({{ id: 7, method: 'chrome.debugger.attach', params: [{{ tabId: 42 }}, '1.3'] }}));
  sock.emit('message', JSON.stringify({{ id: 7, result: {{}} }}));
  announced.length = 0;
  const second = await sess.reattachAllIdle();

  console.log(JSON.stringify({{
    pendingAfterDetach, first, announcedFirst, pendingAfterFirst,
    second, announcedSecond: announced, attached: [...sess.attachedTabs].sort(),
    closeCalls: sock.sent.filter(m => m.method === 'chrome.tabs.remove').length,
  }}));
}})();
"""
        data = self._run_node(script)
        self.assertEqual(data["pendingAfterDetach"], [42, 44])  # never the user's explicit cancel
        self.assertEqual(data["announcedFirst"], [42, 44])
        self.assertEqual(data["first"], 1)
        self.assertEqual(data["pendingAfterFirst"], [])  # released tab is dropped, not retried forever
        self.assertEqual(data["second"], 0)
        self.assertEqual(data["announcedSecond"], [])
        self.assertEqual(data["attached"], [42])
        self.assertEqual(data["closeCalls"], 0)

    UNUSED_TABS = """
const { EventEmitter } = require('events');
const { ExtensionSession, closeAgentTabs, connectHooks, retireUnusedTabs, toolCalled } = require(__JANITOR__);
class Extension extends EventEmitter {
  constructor(relayPath, options = {}) {
    super();
    this.readyState = 1; this.removed = []; this.sent = []; this.refusals = 0;
    this.empty = () => true;  // what Chrome answers when asked whether the document is empty
    this.session = new ExtensionSession(this, { relayPath, ownNewWindowLaunch: true });
  }
  event(method, ...params) { this.emit('message', JSON.stringify({ method, params })); }
  reply(id, result = {}) { this.emit('message', JSON.stringify({ id, result })); }
  connect(tabId) {  // a complete connection made by a patched engine
    connectHooks.opened(this.session.relayPath); this.handshake(tabId); connectHooks.established(this.session.relayPath);
  }
  handshake(tabId) { this.event('chrome.tabs.onCreated', { id: tabId, url: 'about:blank' }); this.event('extension.initialized'); }
  navigate(id, tabId, url) { this.send(JSON.stringify({ id, method: 'chrome.debugger.sendCommand', params: [{ tabId }, 'Page.navigate', { url }] })); }
  send(data) {
    const { id, method, params } = JSON.parse(data);
    this.sent.push(method);
    if (params[1] === 'Runtime.evaluate') {
      const value = this.empty(params[0].tabId);
      return value === undefined ? undefined : setImmediate(() => this.reply(id, { result: { value } }));
    }
    if (method !== 'chrome.tabs.remove') return;
    if (this.refusals-- > 0)
      return setImmediate(() => this.emit('message', JSON.stringify({ id, error: 'Tabs cannot be edited right now (user may be dragging a tab).' })));
    this.removed.push(params[0]); setImmediate(() => this.reply(id));
  }
  close() { this.readyState = 3; this.emit('close'); }
}
const tick = (ms = 20) => new Promise(resolve => setTimeout(resolve, ms));
"""

    def _unused(self, body):
        return self._run_node(self.UNUSED_TABS.replace("__JANITOR__", json.dumps(str(JANITOR))) +
                              "(async () => {" + body + "})();")

    def test_abandoned_connection_closes_its_tab_whenever_the_handshake_finishes(self):
        data = self._unused("""
  // Timed out after the extension connected but before it reported the tab.
  connectHooks.opened('/extension/a');
  const early = new Extension('/extension/a');
  const earlyDone = connectHooks.abandon('/extension/a');
  await tick();
  const before = [...early.removed];
  early.handshake(1);
  // Timed out before the connect page even opened.
  connectHooks.opened('/extension/b');
  const lateDone = connectHooks.abandon('/extension/b');
  await tick();
  const late = new Extension('/extension/b');
  late.handshake(2);
  // A connection that succeeded is left alone, and never opening one is not an error.
  connectHooks.opened('/extension/c');
  const good = new Extension('/extension/c');
  good.handshake(3);
  connectHooks.established('/extension/c');
  await Promise.all([earlyDone, lateDone, connectHooks.abandon('/extension/none')]);
  console.log(JSON.stringify({ before, early: [early.removed, early.readyState],
    late: [late.removed, late.readyState], good: [good.removed, good.readyState] }));
""")
        self.assertEqual(data, {"before": [], "early": [[1], 3], "late": [[2], 3], "good": [[], 1]})

    def test_session_end_closes_only_proven_unused_tabs(self):
        data = self._unused("""
  const x = new Extension('/extension/a');
  x.connect(1);
  x.navigate(101, 1, 'https://used.test/');
  x.event('chrome.tabs.onCreated', { id: 99, url: 'about:blank' });             // shared by the user
  x.event('chrome.tabs.onCreated', { id: 50, url: '', openerTabId: 1 });        // popup, by opener tab
  x.event('chrome.tabs.onCreated', { id: 51, url: 'about:blank' });             // popup, by opener target
  x.session._recordTarget(1, { targetId: 't1', type: 'page', url: 'https://used.test/' });
  x.session._recordTarget(51, { targetId: 't51', type: 'page', url: 'about:blank', openerId: 't1' });
  for (const tabId of [2, 3, 4, 5, 6, 7, 8]) {
    x.send(JSON.stringify({ id: tabId, method: 'chrome.tabs.create', params: [{ url: 'about:blank' }] }));
    x.reply(tabId, { id: tabId });
  }
  const page = (tabId, method, params) => x.event('chrome.debugger.onEvent', { tabId }, method, params);
  page(2, 'Page.frameNavigated', { frame: { url: 'https://page.test/' } });
  page(3, 'Page.documentOpened', { frame: { url: 'about:blank' } });              // page.setContent
  page(4, 'Page.frameStartedNavigating', { url: 'https://loading.test/' });       // still loading
  x.navigate(205, 5, 'https://failed.test/');                                     // the agent used it
  x.reply(205, { frameId: 'f', errorText: 'net::ERR_ABORTED' });
  x.empty = tabId => ({ 6: true, 7: false, 8: undefined })[tabId];                // 7: script built a document; 8: no answer
  void retireUnusedTabs();
  await tick(200);
  console.log(JSON.stringify({ owned: [...x.session.owned].sort((a, b) => a - b), removed: x.removed, open: x.readyState }));
""")
        self.assertEqual(data["removed"], [6])
        self.assertEqual(data["owned"], [1, 2, 3, 4, 5, 7, 8, 50, 51])
        self.assertEqual(data["open"], 1)

    def test_navigation_that_starts_during_the_check_keeps_the_tab(self):
        data = self._unused("""
  const x = new Extension('/extension/a');
  x.connect(1);
  x.empty = () => {
    x.event('chrome.debugger.onEvent', { tabId: 1 }, 'Page.frameStartedNavigating', { url: 'https://just.test/' });
    return true;
  };
  await retireUnusedTabs();
  console.log(JSON.stringify(x.removed));
""")
        self.assertEqual(data, [])

    def test_nothing_the_engine_sends_after_the_session_ended_reaches_chrome(self):
        # An earlier attempt is still connecting, so the backend lingers after a later call timed out.
        data = self._unused("""
  connectHooks.opened('/extension/old');
  connectHooks.abandon('/extension/old');
  const x = new Extension('/extension/a');
  x.connect(1);
  x.navigate(101, 1, 'https://used.test/');
  void retireUnusedTabs();
  x.navigate(102, 1, 'https://late.test/');
  await tick();
  console.log(JSON.stringify(x.sent));
""")
        self.assertEqual(data, ["chrome.debugger.sendCommand"])

    def test_session_ending_mid_connect_waits_for_the_tab(self):
        data = self._unused("""
  connectHooks.opened('/extension/a');
  const x = new Extension('/extension/a');
  let finished = false;
  const done = retireUnusedTabs().then(() => { finished = true; });
  await tick();
  const waited = !finished;
  x.handshake(1);
  connectHooks.established('/extension/a');
  // The engine now runs the call that was already reported as failed.
  x.send(JSON.stringify({ id: 7, method: 'chrome.tabs.create', params: [{ url: 'https://late.test/' }] }));
  await done;
  console.log(JSON.stringify({ waited, removed: x.removed, sent: x.sent, open: x.readyState }));
""")
        self.assertEqual(data, {"waited": True, "removed": [1], "open": 3,
                                "sent": ["chrome.debugger.sendCommand", "chrome.tabs.remove"]})

    def test_tabs_are_kept_once_a_tool_could_have_left_script_behind(self):
        # A pending timer or listener leaves no trace in the document, so Chrome still calls it empty.
        for tool, removed in (("browser_tabs", [1]), ("browser_navigate", [1]), ("browser_evaluate", []),
                              ("browser_run_code_unsafe", []), ("browser_press_key", []), ("a_page_tool", [])):
            data = self._unused("""
  const x = new Extension('/extension/a');
  x.connect(1);
  toolCalled('__TOOL__');
  await retireUnusedTabs();
  console.log(JSON.stringify(x.removed));
""".replace("__TOOL__", tool))
            self.assertEqual(data, removed, tool)

    def test_engine_that_does_not_report_its_tools_keeps_every_tab(self):
        data = self._unused("""
  const x = new Extension('/extension/a');
  x.handshake(1);
  await retireUnusedTabs();
  console.log(JSON.stringify(x.removed));
""")
        self.assertEqual(data, [])

    def test_blank_tab_that_opened_a_popup_is_kept(self):
        data = self._unused("""
  const byTab = new Extension('/extension/a'); byTab.connect(1);
  byTab.event('chrome.tabs.onCreated', { id: 2, url: 'about:blank', openerTabId: 1 });
  const byTarget = new Extension('/extension/b'); byTarget.connect(1);
  byTarget.event('chrome.tabs.onCreated', { id: 2, url: 'about:blank' });
  byTarget.session._recordTarget(1, { targetId: 't1', type: 'page', url: 'about:blank' });
  byTarget.session._recordTarget(2, { targetId: 't2', type: 'page', url: 'about:blank', openerId: 't1' });
  await tick();
  await retireUnusedTabs();
  console.log(JSON.stringify([byTab.removed, byTarget.removed]));
""")
        self.assertEqual(data, [[], []])

    def test_tab_created_for_a_call_that_already_ended_is_closed(self):
        data = self._unused("""
  const x = new Extension('/extension/a');
  x.connect(1);
  x.navigate(101, 1, 'https://used.test/');
  toolCalled('browser_run_code_unsafe');
  x.send(JSON.stringify({ id: 7, method: 'chrome.tabs.create', params: [{ url: 'about:blank' }] }));
  let finished = false;
  const done = retireUnusedTabs().then(() => { finished = true; });
  await tick();
  const waited = !finished;
  x.reply(7, { id: 2 });
  await done;
  console.log(JSON.stringify({ waited, removed: x.removed }));
""")
        self.assertEqual(data, {"waited": True, "removed": [2]})

    def test_browser_close_does_not_strand_a_tab_that_is_still_connecting(self):
        data = self._unused("""
  connectHooks.opened('/extension/a');
  void connectHooks.abandon('/extension/a');   // the connection timed out
  connectHooks.opened('/extension/b');         // a cancelled call left this one connecting
  const a = new Extension('/extension/a'), b = new Extension('/extension/b');
  const first = await closeAgentTabs();
  const open = [a.readyState, b.readyState];
  a.handshake(1);
  b.handshake(2);
  connectHooks.established('/extension/b');
  await tick(50);
  const second = await closeAgentTabs();
  console.log(JSON.stringify({ first: [first.stillConnecting, first.connected], open, removed: [a.removed, b.removed],
    after: [a.readyState, b.readyState], second: second.stillConnecting }));
""")
        self.assertEqual(data, {"first": [True, False], "open": [1, 1], "removed": [[1], [2]],
                                "after": [3, 3], "second": False})

    def test_detach_after_a_timed_out_close_still_counts_as_a_change(self):
        data = self._unused("""
  const x = new Extension('/extension/a');
  x.connect(1);
  x.send(JSON.stringify({ id: 5, method: 'chrome.debugger.attach', params: [{ tabId: 1 }, '1.3'] }));
  x.reply(5);
  const send = x.session.rawSend;
  let closeId;
  x.session.rawSend = data => { closeId = JSON.parse(data).id; };  // a dialog blocks the close: no reply
  const result = await x.session.closeTabs(100);
  x.session.rawSend = send;
  x.event('chrome.debugger.onDetach', { tabId: 1 }, 'target_closed');
  const pending = [...x.session.idleDetached.keys()];
  x.reply(closeId);  // the close went through after all
  console.log(JSON.stringify({ stillConnected: result.stillConnected, pending, owned: [...x.session.owned] }));
""")
        self.assertEqual(data, {"stillConnected": True, "pending": [1], "owned": []})

    def test_close_retries_while_the_user_drags_a_tab(self):
        data = self._unused("""
  const x = new Extension('/extension/a'); x.handshake(1); x.refusals = 2;
  const result = await x.session.closeTabs();
  console.log(JSON.stringify({ closed: result.closedIds, stillConnected: result.stillConnected, open: x.readyState }));
""")
        self.assertEqual(data, {"closed": [1], "stillConnected": False, "open": 3})


if __name__ == "__main__":
    unittest.main()
