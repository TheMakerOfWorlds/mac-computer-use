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
      setImmediate(() => this.emit('message', JSON.stringify({{ id: msg.id, result: {{}} }})));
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

if __name__ == "__main__":
    unittest.main()
