'use strict';
// Manages agent-owned tabs and debugger attachment lifecycle for agent-chrome-mcp.
// Preloaded into the Playwright/Patchright MCP server with `node --require`.
//
// Responsibilities:
// 1. Track every tab this session opened (initial connect/blank tab, tabs from
//    Target.createTarget / chrome.tabs.create, and popups opened from those).
//    User tabs dragged into the tab group are never recorded or closed.
// 2. Eliminate the leftover `about:blank` tab: if the initial blank connect tab
//    is never navigated and the agent creates a real tab, close the unused blank
//    tab immediately. If the agent navigates the initial tab directly, keep it.
// 3. Idle-detach `chrome.debugger` after AGENT_CHROME_IDLE_DETACH_TIMEOUT seconds
//    (default 45s; 0 disables) with no CDP commands, dismissing Chrome's yellow
//    "started debugging this browser" infobar without closing any tabs. When
//    serialized-mcp.py receives the next tool call, it sends SIGHUP to re-attach
//    those tabs cleanly via BrowserModel.onTabCreated before forwarding the call.
// 4. On SIGUSR2 (triggered by serialized-mcp.py for browser_close), close all
//    recorded agent-owned tabs, disconnect cleanly (releasing user tabs), and
//    write one JSON line ({closed, connected}) to fd AGENT_CHROME_JANITOR_FD.
// 5. Never strand an unused blank tab when a connection attempt fails (even if Chrome
//    finishes connecting later) or the session ends (SIGWINCH from serialized-mcp.py,
//    or stdin closing). Only a tab this lane itself opened blank qualifies, only if no
//    navigation ever started in it and no tool that can run script or input was called,
//    and only once Chrome confirms its document is empty. Popups never qualify, and any
//    doubt or timeout keeps the tab: everything else is closed by browser_close or the
//    agent, never automatically.
//
// Every hook is defensive. If anything here fails, the MCP server still runs and
// serialized-mcp.py falls back to the stock browser_close.

const fs = require('fs');
const path = require('path');

let brokerClient = null;
let brokerLoadError;
try {
  brokerClient = require('./cdp-broker-client.cjs');
} catch (err) { brokerLoadError = err; }

const EXTENSION_ID = 'mmlmfjhmonkocbjadbfplnigmagldckm';
const CONNECT_PAGE = `chrome-extension://${EXTENSION_ID}/connect.html`;
const REQUEST_TIMEOUT_MS = 2000;
const REATTACH_TIMEOUT_MS = 5000;
const CLOSE_TIMEOUT_MS = 8000;       // under serialized-mcp.py's 10 s wait for browser_close
const CLOSE_RETRY_MS = 250;
const ABANDONED_CONNECT_MS = 120000; // how late a connect page may still open and be closed
const DEFAULT_IDLE_DETACH_SEC = 45;
const EXIT_HOLD_MS = 2000;
const EXIT_HOLD_CONNECTING_MS = 30000;
// Tools that cannot leave work behind in a blank tab. Navigations are tracked per tab instead.
const PASSIVE_TOOLS = new Set(['browser_tabs', 'browser_navigate', 'browser_snapshot', 'browser_take_screenshot',
  'browser_wait_for', 'browser_console_messages', 'browser_network_requests', 'browser_close']);
const EMPTY_DOCUMENT = `location.href === 'about:blank' && !window.opener && !document.body.shadowRoot &&
  document.documentElement.outerHTML === '<html><head></head><body></body></html>'`;

function getIdleDetachMs() {
  const raw = process.env.AGENT_CHROME_IDLE_DETACH_TIMEOUT;
  if (raw === undefined || raw === '')
    return DEFAULT_IDLE_DETACH_SEC * 1000;
  const num = Number(raw);
  if (!Number.isFinite(num) || num <= 0)
    return 0;
  return Math.max(500, Math.round(num * 1000));
}

const sessions = new Set();
const brokerSessions = new Set();
// Connect pages this process opened, by relay path, until they connect or their tab is gone.
const connects = new Map();
let retiring = false;
let toolsReported = false;  // the engine is patched to report its tools; without that, assume every tab is in use
let acted = false;          // a tool ran that can leave a timer, listener or script-built page in a blank tab
let nextRequestId = 0;
let notifyStatus = () => {};

function warn(message) {
  try {
    process.stderr.write(`[agent-control tab-janitor] ${message}\n`);
  } catch {}
}

function parse(data) {
  try {
    return JSON.parse(String(data));
  } catch {
    return undefined;
  }
}

function isBlankOrConnectUrl(url) {
  const s = String(url || '');
  return s === '' || s === 'about:blank' || s.startsWith(CONNECT_PAGE);
}

function settleConnect(relayPath) {
  const connect = connects.get(relayPath);
  if (!connect)
    return;
  connects.delete(relayPath);
  clearTimeout(connect.timer);
  connect.settle();
}

// Called by the patched relay (ensure-patchright-background.py). The connect page turns into
// about:blank before its handshake finishes, so its URL cannot identify it afterwards. Only the
// extension connection can, which is why an abandoned relay keeps listening until that tab is closed.
const connectHooks = {
  opened(relayPath) {
    toolsReported = true;
    let settle;
    const done = new Promise(resolve => { settle = resolve; });
    connects.set(relayPath, { abandoned: false, done, settle, timer: null });
  },
  established(relayPath) {
    if (!retiring && !connects.get(relayPath)?.abandoned)
      settleConnect(relayPath);
  },
  abandon(relayPath) {
    const connect = connects.get(relayPath);
    if (!connect)
      return Promise.resolve();
    connect.abandoned = true;
    clearTimeout(connect.timer);
    connect.timer = setTimeout(() => settleConnect(relayPath), ABANDONED_CONNECT_MS);
    connect.timer.unref();
    for (const session of sessions) {
      if (session.relayPath === relayPath)
        void session.discardIfUnwanted();
    }
    return connect.done;
  },
};

function toolCalled(name) {
  if (!PASSIVE_TOOLS.has(name))
    acted = true;
}

// Tabs Chrome has been asked for but has not reported yet.
function pendingTabs() {
  return connects.size + [...sessions].reduce((sum, session) => sum + session.createRequests.size, 0);
}

class ExtensionSession {
  constructor(socket, options = {}) {
    this.socket = socket;
    this.relayPath = options.relayPath;
    this.openedBlank = new Set();    // tabs this lane opened blank; popups are never among them
    this.owned = new Set();
    this.knownTabs = new Set();
    this.tabUrls = new Map();        // tabId -> last observed URL string
    this.navigatedTabs = new Set();  // tabs that have observed navigation or non-blank content
    this.initialBlankTabId = null;
    this.initialized = false;
    if (typeof options.ownNewWindowLaunch === 'boolean') {
      this.ownNewWindowLaunch = options.ownNewWindowLaunch;
    } else if (
      process.env.AGENT_CHROME_JANITOR_TEST === '1' &&
      process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN === undefined
    ) {
      this.ownNewWindowLaunch = true;
    } else {
      this.ownNewWindowLaunch = Boolean(
        process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN &&
        process.env.PWTEST_EXTENSION_BACKGROUND === 'true'
      );
    }
    this.createRequests = new Map(); // reqId -> { url, done, settle }
    this.removeRequests = new Map();
    this.lateRemovals = new Map();   // timed-out removals: a later detach may have another cause
    this.detachRequests = new Map();
    this.infoRequests = new Map();
    this.targetIds = new Map();
    this.popupCandidates = new Set();
    this.attachRequests = new Map(); // reqId -> tabId
    this.inflightCommands = new Set(); // outgoing extension/CDP request IDs awaiting reply
    this.requests = new Map();
    this.pendingAttachTabs = new Set(); // tabs with in-flight chrome.debugger.attach
    this.attachedTabs = new Set();      // tabs with confirmed chrome.debugger.attach ack
    this.failedAttachTabs = new Set();  // tabs whose chrome.debugger.attach failed/timed out
    this.idleDetached = new Map();      // tabId -> tab object (minimal { id })
    this.attachWaiters = new Map();     // tabId -> Set<resolve>
    this.idleDetachMs = getIdleDetachMs();
    this.idleTimer = null;
    this.closed = new Promise(resolve => socket.once('close', resolve));
    sessions.add(this);

    const rawSend = socket.send.bind(socket);
    this.rawSend = rawSend;
    socket.send = (data, ...rest) => this.onOutgoing(data, rest);
    socket.on('message', data => this.onIncoming(data));
    socket.on('close', () => this.onClosed());
  }

  isOpen() {
    return this.socket.readyState === 1;
  }

  _canIdleDetach() {
    if (!this.isOpen())
      return false;
    // #6: Skip idle detach while the session has more than one tab.
    if (this.attachedTabs.size !== 1 || this.knownTabs.size > 1)
      return false;
    // #17: Never idle-detach while CDP commands or attach requests are outstanding.
    if (this.inflightCommands.size > 0 || this.pendingAttachTabs.size > 0)
      return false;
    return true;
  }

  // Nothing this session has seen suggests the tab was used. Necessary, never sufficient: see closeIfEmpty.
  looksUnused(tabId) {
    return this.owned.has(tabId) && this.openedBlank.has(tabId) && !this.navigatedTabs.has(tabId) &&
      isBlankOrConnectUrl(this.tabUrls.get(tabId));
  }

  async closeIfEmpty(tabId) {
    if (!this.looksUnused(tabId))
      return;
    const deadline = Date.now() + CLOSE_TIMEOUT_MS;
    const reply = await this.request('chrome.debugger.sendCommand', [{ tabId }, 'Runtime.evaluate',
      { expression: EMPTY_DOCUMENT, returnByValue: true }], CLOSE_TIMEOUT_MS);
    // Ask first, then look again: a navigation may have started while Chrome was answering.
    if (reply?.result?.result?.value === true && this.looksUnused(tabId))
      await this._closeTab(tabId, deadline);
  }

  async closeUnused() {
    await Promise.all([...this.owned].map(tabId => this.closeIfEmpty(tabId)));
  }

  // The agent gave up on this connection, or its session ended, before the handshake finished.
  isUnwanted() {
    const connect = connects.get(this.relayPath);
    return Boolean(connect && (connect.abandoned || retiring));
  }

  async discardIfUnwanted() {
    if (!this.initialized || !this.isUnwanted())
      return;
    await this.closeUnused();
    if (this.isOpen())
      this.socket.close(1000, 'connection abandoned');
    settleConnect(this.relayPath);
  }

  resetIdleTimer() {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    if (!this.idleDetachMs || !this.isOpen() || this.attachedTabs.size !== 1 || this.knownTabs.size > 1)
      return;
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      void this.detachAllIdle();
    }, this.idleDetachMs);
    if (typeof this.idleTimer.unref === 'function')
      this.idleTimer.unref();
  }

  async detachAllIdle() {
    if (!this._canIdleDetach()) {
      if (this.idleDetachMs && this.isOpen() && this.attachedTabs.size === 1 && this.knownTabs.size <= 1)
        this.resetIdleTimer();
      return 0;
    }
    const tabIds = [...this.attachedTabs];
    let detached = 0;
    for (const tabId of tabIds) {
      if (!this.attachedTabs.has(tabId))
        continue;
      if (this.inflightCommands.size > 0 || this.pendingAttachTabs.size > 0 || this.knownTabs.size > 1)
        break;
      const reply = await this.request('chrome.debugger.detach', [{ tabId }]);
      if (!reply || reply.error) {
        if (/unknown method|not supported/i.test(JSON.stringify(reply?.error)))
          this.idleDetachMs = 0;
        else
          this.resetIdleTimer();
        break;
      }
      if (!this.attachedTabs.delete(tabId))
        continue;
      this.idleDetached.set(tabId, { id: tabId });
      // Inform BrowserModel so Playwright cleanly drops its stale CRPage/utilityScript
      // while leaving the Chrome tab open in the agent's tab group.
      try {
        this.socket.emit('message', Buffer.from(JSON.stringify({
          method: 'chrome.debugger.onDetach',
          params: [{ tabId }, 'idle'],
        })));
      } catch {}
      detached += 1;
    }
    if (detached > 0)
      notifyStatus({ idleDetached: true, detached });
    return detached;
  }

  _waitForAttach(tabId) {
    if (this.attachedTabs.has(tabId))
      return Promise.resolve(true);
    return new Promise(resolve => {
      let set = this.attachWaiters.get(tabId);
      if (!set) {
        set = new Set();
        this.attachWaiters.set(tabId, set);
      }
      const timer = setTimeout(() => {
        set.delete(done);
        resolve(false);
      }, REATTACH_TIMEOUT_MS);
      const done = ok => {
        clearTimeout(timer);
        set.delete(done);
        resolve(ok);
      };
      set.add(done);
    });
  }

  _notifyAttachResult(tabId, ok) {
    const set = this.attachWaiters.get(tabId);
    if (!set)
      return;
    this.attachWaiters.delete(tabId);
    for (const resolve of set)
      resolve(Boolean(ok));
  }

  async reattachAllIdle() {
    if (!this.isOpen() || this.idleDetached.size === 0)
      return 0;
    const tabs = [...this.idleDetached.values()].filter(tab => {
      if (!this.attachedTabs.has(tab.id))
        return true;
      this.idleDetached.delete(tab.id);  // already reattached (e.g. by the extension's own re-announce)
      this.failedAttachTabs.delete(tab.id);
      return false;
    });
    const waiters = tabs.map(tab => this._waitForAttach(tab.id).then(ok => ({ tab, ok })));
    for (const tab of tabs) {
      if (this.pendingAttachTabs.has(tab.id))
        continue;  // an attach is already in flight; just wait for it
      try {
        this.socket.emit('message', Buffer.from(JSON.stringify({
          method: 'chrome.tabs.onCreated',
          params: [tab],
        })));
      } catch {}
    }
    const results = await Promise.all(waiters);
    let reattached = 0;
    for (const { tab, ok } of results) {
      if (ok && this.attachedTabs.has(tab.id)) {
        this.idleDetached.delete(tab.id);
        this.failedAttachTabs.delete(tab.id);
        reattached += 1;
      } else if (this.knownTabs.has(tab.id)) {
        // Keep failed/timed-out IDs in idleDetached and failedAttachTabs for retry (not released tabs).
        this.idleDetached.set(tab.id, tab);
        this.failedAttachTabs.add(tab.id);
      }
    }
    if (reattached > 0) {
      // Give Playwright CRPage a brief tick to finish Target.attachedToTarget setup.
      await new Promise(resolve => setTimeout(resolve, 150));
    }
    this.resetIdleTimer();
    return reattached;
  }

  _markTabNavigated(tabId, url) {
    if (tabId === undefined || tabId === null)
      return;
    if (typeof url === 'string' && url)
      this.tabUrls.set(tabId, url);
    if (url === undefined || !isBlankOrConnectUrl(url)) {
      this.navigatedTabs.add(tabId);
      if (this.initialBlankTabId === tabId)
        this.initialBlankTabId = null;
    }
  }

  onOutgoing(data, rest) {
    // The session ended, or the call that opened this connection was already reported as failed.
    // Whatever the engine still wants to do must not happen late.
    if (retiring || this.isUnwanted())
      return;
    const message = parse(data);
    if (!message || !message.method)
      return this.rawSend(data, ...rest);

    const params = Array.isArray(message.params) ? message.params : [];
    if (message.id !== undefined)
      this.inflightCommands.add(message.id);

    if (message.method === 'chrome.tabs.create' && message.id !== undefined) {
      let settle;
      const done = new Promise(resolve => { settle = resolve; });
      this.createRequests.set(message.id, { url: params[0]?.url, done, settle });
      this.resetIdleTimer();
      return this.rawSend(data, ...rest);
    }

    if (message.method === 'chrome.tabs.remove' && message.id !== undefined)
      this.removeRequests.set(message.id, [params[0]].flat());

    if (message.method === 'chrome.debugger.attach') {
      const [target] = params;
      if (target && target.tabId !== undefined) {
        this.knownTabs.add(target.tabId);
        if (message.id !== undefined)
          this.attachRequests.set(message.id, target.tabId);
        // Track as pending until acknowledged; do not mark attached before ack.
        this.pendingAttachTabs.add(target.tabId);
        this.resetIdleTimer();
      }
      return this.rawSend(data, ...rest);
    }

    if (message.method === 'chrome.debugger.detach' && message.id !== undefined && params[0]?.tabId !== undefined)
      this.detachRequests.set(message.id, params[0].tabId);

    if (message.method === 'chrome.debugger.sendCommand') {
      const [target, cdpMethod, cdpParams] = params;
      const tabId = target && target.tabId;
      if (tabId !== undefined && !target.sessionId && cdpMethod === 'Target.getTargetInfo' &&
          !cdpParams?.targetId && message.id !== undefined)
        this.infoRequests.set(message.id, tabId);
      if (tabId !== undefined && cdpMethod === 'Page.navigate' && typeof cdpParams?.url === 'string' &&
          !isBlankOrConnectUrl(cdpParams.url)) {
        this._markTabNavigated(tabId, cdpParams.url);
      } else if (tabId !== undefined && cdpMethod === 'Page.setDocumentContent') {
        this._markTabNavigated(tabId);
      }
      this.resetIdleTimer();
      return this.rawSend(data, ...rest);
    }

    this.resetIdleTimer();
    return this.rawSend(data, ...rest);
  }

  _forgetTab(tabId) {
    for (const collection of [this.owned, this.knownTabs, this.tabUrls, this.navigatedTabs, this.attachedTabs,
      this.pendingAttachTabs, this.idleDetached, this.failedAttachTabs, this.targetIds, this.popupCandidates,
      this.openedBlank])
      collection.delete(tabId);
    if (this.initialBlankTabId === tabId)
      this.initialBlankTabId = null;
    this._notifyAttachResult(tabId, false);
    this.resetIdleTimer();
  }

  _recordTarget(tabId, info) {
    if (!this.knownTabs.has(tabId) || !info?.targetId || info.type !== 'page')
      return;
    this.targetIds.set(tabId, info.targetId);
    if (info.url && !isBlankOrConnectUrl(info.url))
      this._markTabNavigated(tabId, info.url);
    if (!this.popupCandidates.delete(tabId) || !info.openerId || this.owned.has(tabId))
      return;
    for (const owner of this.owned) {
      if (this.targetIds.get(owner) === info.openerId) {
        this.owned.add(tabId);
        this._markTabNavigated(owner);  // its script may still be driving the popup
        this._maybeCloseUnusedInitialBlank(tabId);
        return;
      }
    }
  }

  _maybeCloseUnusedInitialBlank(newTabId) {
    if (!this.ownNewWindowLaunch)
      return;
    const blankId = this.initialBlankTabId;
    if (blankId !== null && blankId !== newTabId && this.looksUnused(blankId)) {
      this.initialBlankTabId = null;
      void this.closeIfEmpty(blankId);
    }
  }

  onIncoming(data) {
    const message = parse(data);
    if (!message)
      return;
    if (message.id !== undefined) {
      this.inflightCommands.delete(message.id);
      if (this.detachRequests.has(message.id)) {
        const tabId = this.detachRequests.get(message.id);
        this.detachRequests.delete(message.id);
        if (!message.error) {
          this.pendingAttachTabs.delete(tabId);
          this.attachedTabs.delete(tabId);
          this.idleDetached.delete(tabId);
          this.failedAttachTabs.delete(tabId);
        }
      }
      if (this.infoRequests.has(message.id)) {
        const tabId = this.infoRequests.get(message.id);
        this.infoRequests.delete(message.id);
        this._recordTarget(tabId, message.result?.targetInfo);
      }
      const tabIds = this.removeRequests.get(message.id) || this.lateRemovals.get(message.id);
      if (tabIds) {
        this.removeRequests.delete(message.id);
        this.lateRemovals.delete(message.id);
        if (!message.error) {
          for (const tabId of tabIds)
            this._forgetTab(tabId);
        }
      }
      const resolve = this.requests.get(message.id);
      if (resolve) {
        this.requests.delete(message.id);
        resolve(message);
      } else if (this.attachRequests.has(message.id)) {
        const tabId = this.attachRequests.get(message.id);
        this.attachRequests.delete(message.id);
        this.pendingAttachTabs.delete(tabId);
        if (!this.knownTabs.has(tabId))
          return;
        if (!message.error) {
          this.attachedTabs.add(tabId);
          this.idleDetached.delete(tabId);
          this.failedAttachTabs.delete(tabId);
          this._notifyAttachResult(tabId, true);
          this.resetIdleTimer();
        } else if (/not owned by this client/.test(JSON.stringify(message.error))) {
          // The extension released the tab (e.g. the user dragged it out of the group): stop retrying.
          this._forgetTab(tabId);
        } else {
          this.attachedTabs.delete(tabId);
          this.failedAttachTabs.add(tabId);
          this.idleDetached.set(tabId, { id: tabId });
          this._notifyAttachResult(tabId, false);
        }
      } else if (this.createRequests.has(message.id)) {
        const { url, settle } = this.createRequests.get(message.id);
        const newTabId = message.result?.id;
        this.createRequests.delete(message.id);
        if (newTabId !== undefined) {
          this.owned.add(newTabId);
          this.knownTabs.add(newTabId);
          if (isBlankOrConnectUrl(url))
            this.openedBlank.add(newTabId);
          this._maybeCloseUnusedInitialBlank(newTabId);
        }
        // Created for a call that already ended: the engine never got to use it.
        settle(retiring && newTabId !== undefined ? this.closeIfEmpty(newTabId) : undefined);
        this.resetIdleTimer();
      } else if (this.inflightCommands.size === 0) {
        this.resetIdleTimer();
      }
      return;
    }
    const params = message.params || [];
    switch (message.method) {
      case 'chrome.tabs.onCreated': {
        const tab = params[0];
        if (!tab || tab.id === undefined || this.knownTabs.has(tab.id))
          break;
        this.knownTabs.add(tab.id);
        const url = String(tab.url || tab.pendingUrl || '');
        this.tabUrls.set(tab.id, url);
        const isConnectPage = url.startsWith(CONNECT_PAGE);
        const looksLikeNewWindowFirstTab = tab.index === undefined || tab.index === 0;
        const hasForeignOpener = tab.openerTabId !== undefined && !this.owned.has(tab.openerTabId);
        if (
          !this.initialized &&
          this.initialBlankTabId === null &&
          !hasForeignOpener &&
          (isConnectPage || (this.ownNewWindowLaunch && looksLikeNewWindowFirstTab && (url === 'about:blank' || url === '')))
        ) {
          this.owned.add(tab.id);
          this.openedBlank.add(tab.id);
          this.initialBlankTabId = tab.id;
        } else if (this.initialized && tab.openerTabId !== undefined && this.owned.has(tab.openerTabId)) {
          this.owned.add(tab.id);
          this._markTabNavigated(tab.openerTabId);  // its script may still be driving the popup
          this._maybeCloseUnusedInitialBlank(tab.id);
        } else if (this.initialized && tab.openerTabId === undefined) {
          this.popupCandidates.add(tab.id);
        }
        this.resetIdleTimer();
        break;
      }
      case 'chrome.tabs.onUpdated': {
        const tabId = params[0];
        const changeInfo = params[1] || {};
        const tab = params[2] || {};
        const nextUrl = changeInfo.url || tab.url || tab.pendingUrl;
        if (nextUrl !== undefined) {
          this.tabUrls.set(tabId, String(nextUrl));
          if (!isBlankOrConnectUrl(nextUrl))
            this._markTabNavigated(tabId, String(nextUrl));
        } else if (changeInfo.title && changeInfo.title !== 'about:blank') {
          this._markTabNavigated(tabId);
        }
        break;
      }
      case 'chrome.webNavigation.onBeforeNavigate':
      case 'chrome.webNavigation.onCommitted':
      case 'chrome.webNavigation.onCompleted':
      case 'chrome.webNavigation.onHistoryStateUpdated': {
        const details = params[0];
        if (details && details.tabId !== undefined && details.url && !isBlankOrConnectUrl(details.url))
          this._markTabNavigated(details.tabId, String(details.url));
        break;
      }
      case 'chrome.debugger.onEvent': {
        const source = params[0];
        const cdpMethod = params[1];
        const cdpParams = params[2] || {};
        const tabId = source && source.tabId;
        if (tabId !== undefined) {
          if (cdpMethod === 'Page.frameNavigated') {
            const frameUrl = cdpParams.frame && cdpParams.frame.url;
            if (frameUrl && !isBlankOrConnectUrl(frameUrl))
              this._markTabNavigated(tabId, String(frameUrl));
          } else if (cdpMethod === 'Page.frameStartedNavigating' || cdpMethod === 'Page.frameRequestedNavigation' ||
              cdpMethod === 'Page.frameScheduledNavigation') {
            if (!isBlankOrConnectUrl(cdpParams.url))
              this._markTabNavigated(tabId, String(cdpParams.url));  // counts even before it loads
          } else if (cdpMethod === 'Page.documentOpened') {
            this._markTabNavigated(tabId);  // page.setContent and document.write keep the about:blank URL
          } else if (cdpMethod === 'Page.navigatedWithinDocument') {
            this._markTabNavigated(tabId, cdpParams.url ? String(cdpParams.url) : undefined);
          } else if (cdpMethod === 'Target.targetInfoChanged') {
            const targetUrl = cdpParams.targetInfo && cdpParams.targetInfo.url;
            if (targetUrl && !isBlankOrConnectUrl(targetUrl))
              this._markTabNavigated(tabId, String(targetUrl));
          } else if (cdpMethod === 'DOM.documentUpdated') {
            const knownUrl = this.tabUrls.get(tabId);
            if (knownUrl && !isBlankOrConnectUrl(knownUrl))
              this._markTabNavigated(tabId, knownUrl);
          }
        }
        break;
      }
      case 'chrome.tabs.onRemoved': {
        if (this.attachedTabs.has(params[0]) && ![...this.removeRequests.values()].some(ids => ids.includes(params[0])))
          notifyStatus({ targetChanged: true });
        this._forgetTab(params[0]);
        break;
      }
      case 'chrome.debugger.onDetach': {
        const source = params[0];
        const reason = params[1];
        if (source && source.tabId !== undefined && reason !== 'idle') {
          const wasAttached = this.attachedTabs.has(source.tabId);
          this.attachedTabs.delete(source.tabId);
          this.pendingAttachTabs.delete(source.tabId);
          this.idleDetached.delete(source.tabId);
          this.failedAttachTabs.delete(source.tabId);
          // Chrome force-detaches (target_closed) while another extension's frame, such as a
          // password-manager popup, is in the tab. The tab stays open. The extension re-announces it
          // once right away; if the popup is still up then, reconnect on the agent's next tool call.
          const removing = [...this.removeRequests.values()].some(ids => ids.includes(source.tabId));
          if (reason === 'target_closed' && wasAttached && !removing && this.knownTabs.has(source.tabId)) {
            this.idleDetached.set(source.tabId, { id: source.tabId });
            notifyStatus({ idleDetached: true, forced: true });
          } else if (wasAttached && !removing) {
            notifyStatus({ targetChanged: true });
          }
        }
        break;
      }
      case 'extension.initialized':
        this.initialized = true;
        void this.discardIfUnwanted();
        break;
    }
  }

  onClosed() {
    settleConnect(this.relayPath);
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    sessions.delete(this);
    this.knownTabs.clear();
    this.attachedTabs.clear();
    this.pendingAttachTabs.clear();
    this.idleDetached.clear();
    this.failedAttachTabs.clear();
    this.inflightCommands.clear();
    this.infoRequests.clear();
    this.removeRequests.clear();
    this.lateRemovals.clear();
    for (const { settle } of this.createRequests.values())
      settle();
    this.createRequests.clear();
    this.detachRequests.clear();
    this.targetIds.clear();
    this.popupCandidates.clear();
    this.openedBlank.clear();
    for (const set of this.attachWaiters.values()) {
      for (const resolve of set)
        resolve(false);
    }
    this.attachWaiters.clear();
    for (const resolve of this.requests.values())
      resolve(undefined);
    this.requests.clear();
    if (sessions.size === 0)
      notifyStatus({ disconnected: true });
  }

  request(method, params, timeoutMs = REQUEST_TIMEOUT_MS) {
    if (!this.isOpen())
      return Promise.resolve(undefined);
    const id = `agent-control-${++nextRequestId}`;
    if (method === 'chrome.tabs.remove')
      this.removeRequests.set(id, [params[0]].flat());
    return new Promise(resolve => {
      const timer = setTimeout(() => {
        this.requests.delete(id);
        if (this.removeRequests.has(id)) {
          this.lateRemovals.set(id, this.removeRequests.get(id));  // a late reply still means the tab is gone
          this.removeRequests.delete(id);
        }
        resolve(undefined);
      }, timeoutMs);
      this.requests.set(id, message => {
        clearTimeout(timer);
        resolve(message);
      });
      try {
        this.rawSend(JSON.stringify({ id, method, params }));
      } catch {
        clearTimeout(timer);
        this.requests.delete(id);
        this.removeRequests.delete(id);
        resolve(undefined);
      }
    });
  }

  // Close one tab, retrying refusals such as "user may be dragging a tab".
  async _closeTab(tabId, deadline) {
    for (;;) {
      const reply = await this.request('chrome.tabs.remove', [tabId], Math.max(0, deadline - Date.now()));
      if (reply && !reply.error)
        return 'closed';
      if (/not owned by this client/.test(JSON.stringify(reply?.error)))
        return 'released';
      if (!reply || !this.isOpen() || Date.now() + CLOSE_RETRY_MS >= deadline)
        return 'failed';
      await new Promise(resolve => setTimeout(resolve, CLOSE_RETRY_MS));
    }
  }

  // Close this session's tabs, then disconnect. Disconnecting releases any
  // tab the user shared by dragging it into the group, without closing it.
  // While a tab refuses to close, stay connected: this connection is the only
  // way to find that tab again, so browser_close can be repeated.
  async closeTabs(timeoutMs = CLOSE_TIMEOUT_MS) {
    const attempted = [...this.owned];
    const deadline = Date.now() + timeoutMs;
    const ids = { closed: [], released: [], failed: [] };
    await Promise.all(attempted.map(async tabId => {
      const outcome = await this._closeTab(tabId, deadline);
      ids[outcome].push(tabId);
      if (outcome === 'released')
        this._forgetTab(tabId);
    }));
    for (const list of Object.values(ids))
      list.sort((a, b) => attempted.indexOf(a) - attempted.indexOf(b));
    const stillConnected = ids.failed.length > 0 && this.isOpen();
    if (!stillConnected) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
      this.attachedTabs.clear();
      this.pendingAttachTabs.clear();
      this.idleDetached.clear();
      this.failedAttachTabs.clear();
      if (this.isOpen())
        this.socket.close(1000, 'browser_close');
      await Promise.race([this.closed, new Promise(resolve => setTimeout(resolve, REQUEST_TIMEOUT_MS))]);
      // Let the relay finish resetting so the next tool call reconnects cleanly.
      await new Promise(resolve => setTimeout(resolve, 150));
    }
    return {
      closed: ids.closed.length,
      attempted,
      closedIds: ids.closed,
      releasedIds: ids.released,
      failedIds: ids.failed,
      stillConnected,
    };
  }
}

async function closeAgentTabs() {
  // A page that is still connecting has not reported its tab yet. Disconnecting now would strand it,
  // so give the attempt up instead: its tab is closed as soon as Chrome reports it.
  for (const relayPath of [...connects.keys()])
    void connectHooks.abandon(relayPath);
  const live = [...sessions].filter(session => !connects.has(session.relayPath));
  const liveBroker = [...brokerSessions];
  const attempted = [];
  const closedIds = [];
  const releasedIds = [];
  const failedIds = [];
  let stillConnected = false;
  for (const session of live) {
    const res = await session.closeTabs();
    stillConnected = stillConnected || res.stillConnected;
    attempted.push(...res.attempted);
    closedIds.push(...res.closedIds);
    releasedIds.push(...res.releasedIds);
    failedIds.push(...res.failedIds);
  }
  for (const handle of liveBroker) {
    const res = await brokerClient.closeBrokerSession(handle);
    attempted.push(...res.attempted);
    closedIds.push(...res.closedIds);
    failedIds.push(...res.failedIds);
    brokerSessions.delete(handle);
    try { await handle.browser.close(); } catch {}
  }
  if (!stillConnected)
    acted = false;
  return {
    closed: closedIds.length,
    attempted,
    closedIds,
    releasedIds,
    failedIds,
    stillConnected,
    stillConnecting: connects.size > 0,
    connected: live.length > 0 || liveBroker.length > 0,
  };
}

// The session is ending: close tabs nothing was opened in, including one still connecting.
async function retireUnusedTabs() {
  retiring = true;
  const closing = [...connects.values()].map(connect => connect.done);
  for (const session of [...sessions]) {
    closing.push(...[...session.createRequests.values()].map(create => create.done));
    if (connects.has(session.relayPath))
      closing.push(session.discardIfUnwanted());
    else if (toolsReported && !acted)
      closing.push(session.closeUnused());
  }
  await Promise.all(closing);
  return { retired: true };
}

// The engine exits as soon as stdin closes. Give the cleanup a bounded moment to finish first.
function holdExit(work) {
  const exit = process.exit;
  const limit = new Promise(resolve => setTimeout(resolve, pendingTabs() ? EXIT_HOLD_CONNECTING_MS : EXIT_HOLD_MS));
  process.exit = code => {
    void Promise.race([work.catch(() => {}), limit]).then(() => exit.call(process, code));
  };
}

async function reattachAgentTabs() {
  const live = [...sessions];
  let reattached = 0;
  const failed = [];
  const pending = [];
  for (const session of live) {
    reattached += await session.reattachAllIdle();
    failed.push(...session.failedAttachTabs);
    pending.push(...session.idleDetached.keys());
  }
  return { reattached, failed, pending, connected: live.length > 0 || brokerSessions.size > 0 };
}

async function createBrokerBrowser({ playwright, executablePath, customUserDataDir, userDataDir, profileDirectory, clientName }) {
  if (!brokerClient) {
    if (process.env.AGENT_CHROME_TRANSPORT?.trim().toLowerCase() === 'cdp')
      throw brokerLoadError;
    return null;
  }
  const mode = brokerClient.getTransportMode();
  if (mode === 'extension')
    return null;
  const effectiveUserDataDir = brokerClient.canonicalUserDataDir(customUserDataDir || userDataDir);
  const available = await brokerClient.isChromeRemoteDebuggingAvailable(effectiveUserDataDir);
  if (!available) {
    if (mode === 'cdp')
      throw new Error('Chrome remote debugging (DevToolsActivePort) is not enabled or listening. Enable chrome://inspect/#remote-debugging in Chrome.');
    return null;
  }
  let handle;
  try {
    const background = process.env.PWTEST_EXTENSION_BACKGROUND === 'true';
    handle = await brokerClient.openBrokerSession({
      profileDirectory,
      executablePath,
      customUserDataDir: effectiveUserDataDir,
      clientName,
      background,
      ...(process.env.AGENT_CDP_FORCE_RETRY === '1' && { forceRetry: true }),
    });
    const browser = await playwright.chromium.connectOverCDP(handle.wsUrl, {
      isLocal: true,
      timeout: 15000,
      noDefaults: true,
    });
    handle.browser = browser;
    brokerSessions.add(handle);
    browser.once('disconnected', () => {
      brokerSessions.delete(handle);
    });
    return browser;
  } catch (error) {
    if (handle) {
      try { await brokerClient.closeBrokerSession(handle); } catch {}
    }
    if (mode === 'cdp')
      throw error;
    warn(`CDP broker unavailable (${error && error.message}); falling back to Playwright Extension`);
    return null;
  }
}

function installSocketHook() {
  globalThis.__mclCreateBrowser = createBrokerBrowser;
  globalThis.__mclConnects = connectHooks;
  globalThis.__mclToolCalled = toolCalled;
  const coreLib = process.env.AGENT_CHROME_CORE_LIB;
  if (!coreLib)
    throw new Error('AGENT_CHROME_CORE_LIB is not set');
  const utilsBundle = require(path.join(coreLib, 'utilsBundle.js'));
  const WebSocketServer = utilsBundle.wsServer;
  if (typeof WebSocketServer !== 'function' || typeof WebSocketServer.prototype.emit !== 'function')
    throw new Error('utilsBundle.wsServer is not the ws WebSocketServer');
  const originalEmit = WebSocketServer.prototype.emit;
  WebSocketServer.prototype.emit = function(event, socket, request, ...rest) {
    if (event === 'connection') {
      try {
        const relayPath = String((request && request.url) || '').split('?')[0];
        if (relayPath.startsWith('/extension/'))
          new ExtensionSession(socket, { relayPath });
      } catch (error) {
        warn(`could not watch extension connection: ${error && error.message}`);
      }
    }
    return originalEmit.call(this, event, socket, request, ...rest);
  };
}

if (require.main !== module && process.env.AGENT_CHROME_JANITOR_TEST !== '1') {
  try {
    const statusFd = Number(process.env.AGENT_CHROME_JANITOR_FD);
    if (!Number.isInteger(statusFd) || statusFd <= 2)
      throw new Error('AGENT_CHROME_JANITOR_FD is not set');
    notifyStatus = obj => {
      try {
        fs.writeSync(statusFd, JSON.stringify(obj) + '\n');
      } catch {}
    };
    installSocketHook();
    process.on('SIGUSR2', () => {
      closeAgentTabs().then(
        result => result,
        error => ({ closed: 0, connected: false, error: String(error && error.message) })
      ).then(notifyStatus);
    });
    process.on('SIGHUP', () => {
      reattachAgentTabs().then(
        result => result,
        error => ({ reattached: 0, connected: false, error: String(error && error.message) })
      ).then(notifyStatus);
    });
    process.on('SIGWINCH', () => {
      notifyStatus({ retiring: pendingTabs() });  // serialized-mcp.py waits longer while a tab is still opening
      retireUnusedTabs().then(
        result => result,
        error => ({ retired: false, error: String(error && error.message) })
      ).then(notifyStatus);
    });
    // If serialized-mcp.py was killed, stdin closing is the only notice. Otherwise it signalled first
    // and has already waited as long as it is going to.
    process.stdin.once('end', () => {
      if (!retiring)
        holdExit(retireUnusedTabs());
    });
    // serialized-mcp.py sends signals only after this line.
    notifyStatus({ ready: true });
  } catch (error) {
    warn(`browser_close will use the stock behaviour: ${error && error.message}`);
  }
}

module.exports = { ExtensionSession, closeAgentTabs, connectHooks, getIdleDetachMs, createBrokerBrowser,
  retireUnusedTabs, toolCalled };
