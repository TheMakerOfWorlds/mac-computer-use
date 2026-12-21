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
const DEFAULT_IDLE_DETACH_SEC = 45;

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

class ExtensionSession {
  constructor(socket, options = {}) {
    this.socket = socket;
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
    this.createRequests = new Set();
    this.removeRequests = new Map();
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
    const message = parse(data);
    if (!message || !message.method)
      return this.rawSend(data, ...rest);

    const params = Array.isArray(message.params) ? message.params : [];
    if (message.id !== undefined)
      this.inflightCommands.add(message.id);

    if (message.method === 'chrome.tabs.create' && message.id !== undefined) {
      this.createRequests.add(message.id);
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
      if (
        tabId !== undefined &&
        tabId === this.initialBlankTabId &&
        cdpMethod === 'Page.navigate' &&
        cdpParams &&
        typeof cdpParams.url === 'string' &&
        cdpParams.url &&
        !isBlankOrConnectUrl(cdpParams.url)
      ) {
        this._markTabNavigated(tabId, cdpParams.url);
      } else if (
        tabId !== undefined &&
        tabId === this.initialBlankTabId &&
        cdpMethod === 'Page.setDocumentContent'
      ) {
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
      this.pendingAttachTabs, this.idleDetached, this.failedAttachTabs, this.targetIds, this.popupCandidates])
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
        this._maybeCloseUnusedInitialBlank(tabId);
        return;
      }
    }
  }

  _maybeCloseUnusedInitialBlank(newTabId) {
    if (!this.ownNewWindowLaunch)
      return;
    const blankId = this.initialBlankTabId;
    if (
      blankId !== null &&
      blankId !== newTabId &&
      this.owned.has(blankId) &&
      !this.navigatedTabs.has(blankId) &&
      isBlankOrConnectUrl(this.tabUrls.get(blankId))
    ) {
      this.initialBlankTabId = null;
      void this.request('chrome.tabs.remove', [blankId]);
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
      if (this.removeRequests.has(message.id)) {
        const tabIds = this.removeRequests.get(message.id);
        this.removeRequests.delete(message.id);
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
      } else if (this.createRequests.delete(message.id) && message.result && message.result.id !== undefined) {
        const newTabId = message.result.id;
        this.owned.add(newTabId);
        this.knownTabs.add(newTabId);
        this._maybeCloseUnusedInitialBlank(newTabId);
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
          this.initialBlankTabId = tab.id;
        } else if (this.initialized && tab.openerTabId !== undefined && this.owned.has(tab.openerTabId)) {
          this.owned.add(tab.id);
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
        break;
    }
  }

  onClosed() {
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
    this.detachRequests.clear();
    this.targetIds.clear();
    this.popupCandidates.clear();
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

  request(method, params) {
    if (!this.isOpen())
      return Promise.resolve(undefined);
    const id = `agent-control-${++nextRequestId}`;
    if (method === 'chrome.tabs.remove')
      this.removeRequests.set(id, [params[0]].flat());
    return new Promise(resolve => {
      const timer = setTimeout(() => {
        this.requests.delete(id);
        this.removeRequests.delete(id);
        resolve(undefined);
      }, REQUEST_TIMEOUT_MS);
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

  // Close this session's tabs, then disconnect. Disconnecting releases any
  // tab the user shared by dragging it into the group, without closing it.
  async closeTabs() {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    this.attachedTabs.clear();
    this.pendingAttachTabs.clear();
    this.idleDetached.clear();
    this.failedAttachTabs.clear();
    const attempted = [...this.owned];
    const closedIds = [];
    const releasedIds = [];
    const failedIds = [];
    const replies = await Promise.all(
      attempted.map(async tabId => ({ tabId, reply: await this.request('chrome.tabs.remove', [tabId]) }))
    );
    for (const { tabId, reply } of replies) {
      if (reply && !reply.error) {
        closedIds.push(tabId);
      } else if (/not owned by this client/.test(JSON.stringify(reply?.error))) {
        releasedIds.push(tabId);
        this._forgetTab(tabId);
      } else {
        failedIds.push(tabId);
      }
    }
    if (this.isOpen())
      this.socket.close(1000, 'browser_close');
    await Promise.race([this.closed, new Promise(resolve => setTimeout(resolve, REQUEST_TIMEOUT_MS))]);
    // Let the relay finish resetting so the next tool call reconnects cleanly.
    await new Promise(resolve => setTimeout(resolve, 150));
    return {
      closed: closedIds.length,
      attempted,
      closedIds,
      releasedIds,
      failedIds,
    };
  }
}

async function closeAgentTabs() {
  const live = [...sessions];
  const liveBroker = [...brokerSessions];
  const attempted = [];
  const closedIds = [];
  const releasedIds = [];
  const failedIds = [];
  for (const session of live) {
    const res = await session.closeTabs();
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
  return {
    closed: closedIds.length,
    attempted,
    closedIds,
    releasedIds,
    failedIds,
    connected: live.length > 0 || liveBroker.length > 0,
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
        if (String((request && request.url) || '').startsWith('/extension/'))
          new ExtensionSession(socket);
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
    // serialized-mcp.py sends signals only after this line.
    notifyStatus({ ready: true });
  } catch (error) {
    warn(`browser_close will use the stock behaviour: ${error && error.message}`);
  }
}

module.exports = { ExtensionSession, getIdleDetachMs, createBrokerBrowser };
