'use strict';
// Persistent local multi-profile CDP broker for Mac Control Lanes.
//
// Holds a single approved native DevTools WebSocket connection to Chrome's
// DevToolsActivePort (enabled via chrome://inspect/#remote-debugging or
// --remote-debugging-port) and exposes per-session scoped virtual CDP
// WebSocket endpoints to Patchright MCP backends.
//
// Why this exists:
//   Chrome's chrome.debugger extension API unconditionally detaches from a tab
//   whenever another extension (e.g. iCloud Passwords, 1Password, Bitwarden)
//   injects a chrome-extension:// iframe (ExtensionMayAttachToURL in
//   debugger_api.cc). Native CDP via DevToolsActivePort has no cross-extension
//   detach restriction, so agents stay attached on login pages and forms
//   without disabling password managers or changing profile settings.
//
// Isolation & security guarantees:
//   - Strict credential separation: control API uses a mode-0600 daemon
//     controlToken; each virtual CDP relay uses a unique per-session relayToken
//     that cannot access control endpoints or any other session.
//   - Explicit root CDP allowlist: never forwards arbitrary root commands to
//     Chrome and never forwards root Target.setAutoAttach, so user tabs across
//     all profiles are never attached to, enumerated, or modified.
//   - Session-scoped command validation: blocks cross-target / cross-context /
//     Browser.* / Extensions.* escape hatches on page and child sessions.
//   - Profile-accurate cookies: translates Storage.{get,set,clear}Cookies to
//     page-scoped Network.{getAllCookies,setCookies,clearBrowserCookies} on an
//     owned tab so Chrome uses that tab's exact profile StoragePartition.
//   - Non-stealing background tabs: omits --new-window in background mode so
//     Chrome uses ShowInactive() + kNewBackgroundTab when a profile window
//     already exists, and suppresses Page.bringToFront / Target.activateTarget.
//   - Zero orphaned tabs: enforces an unclaimed-session lease, cancels pending
//     creations on close, and closes any late-arriving tabs for cancelled
//     nonces.

const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn } = require('child_process');

const BROKER_VERSION = 3;
const GROUP_COLORS = ['blue', 'purple', 'cyan', 'green', 'pink', 'orange', 'yellow', 'red'];
const DEFAULT_UPSTREAM_TIMEOUT_MS = 25000;
const DEFAULT_APPROVAL_TTL_MS = 300000;
const DEFAULT_TAB_CLAIM_TIMEOUT_MS = 15000;
const DEFAULT_UNCLAIMED_LEASE_MS = 15000;
const CANCELLED_NONCE_TTL_MS = 30000;
const UPSTREAM_RPC_TIMEOUT_MS = 15000;
const PING_INTERVAL_MS = 25000;
const APPROVAL_NOTIFY_DELAY_MS = 1500;
const IDLE_EXIT_AFTER_CHROME_CLOSE_MS = 30000;

// Storage.* on Chrome's CDP resolves GetLastUsedProfile() when browserContextId
// is omitted, even on a page session. Translating to Network.* on an owned page
// session binds directly to that page's profile StoragePartition.
const STORAGE_TO_NETWORK_COOKIE_METHOD = {
  'Storage.getCookies': 'Network.getAllCookies',
  'Storage.setCookies': 'Network.setCookies',
  'Storage.clearCookies': 'Network.clearBrowserCookies',
};

const PAGE_SCOPED_NETWORK_COOKIE_METHODS = new Set([
  'Network.getCookies',
  'Network.getAllCookies',
  'Network.setCookie',
  'Network.setCookies',
  'Network.deleteCookies',
  'Network.clearBrowserCookies',
  'Network.clearBrowserCache',
]);

// Commands blocked when sent over a page or child session to prevent escaping
// the session ownership boundary.
const BLOCKED_SESSION_METHODS = new Set([
  'Target.attachToTarget',
  'Target.attachToBrowserTarget',
  'Target.sendMessageToTarget',
  'Target.createTarget',
  'Target.closeTarget',
  'Target.getTargets',
  'Target.setDiscoverTargets',
  'Target.setRemoteLocations',
  'Target.createBrowserContext',
  'Target.disposeBrowserContext',
  'Target.getBrowserContexts',
  'Target.exposeDevToolsProtocol',
  'Storage.getCookies',
  'Storage.setCookies',
  'Storage.clearCookies',
  'Browser.close',
  'Browser.crash',
  'Browser.crashGpuProcess',
  'Browser.grantPermissions',
  'Browser.resetPermissions',
  'Browser.setPermission',
  'Browser.setDownloadBehavior',
  'Browser.cancelDownload',
  'Browser.setWindowBounds',
  'Browser.getWindowBounds',
]);

function loadWsLib(coreLib) {
  const libDir = coreLib || process.env.AGENT_CHROME_CORE_LIB;
  if (!libDir)
    throw new Error('AGENT_CHROME_CORE_LIB is required to load ws');
  const utilsBundle = require(path.join(libDir, 'utilsBundle.js'));
  const WebSocket = utilsBundle.ws;
  const WebSocketServer = utilsBundle.wsServer;
  if (typeof WebSocket !== 'function' || typeof WebSocketServer !== 'function')
    throw new Error('utilsBundle does not export ws and wsServer');
  return { WebSocket, WebSocketServer };
}

function defaultChromeUserDataDir(override = process.env.AGENT_CHROME_USER_DATA_DIR) {
  if (override)
    return override;
  if (process.platform === 'darwin')
    return path.join(os.homedir(), 'Library/Application Support/Google/Chrome');
  if (process.platform === 'win32' && process.env.LOCALAPPDATA)
    return path.join(process.env.LOCALAPPDATA, 'Google/Chrome/User Data');
  return path.join(os.homedir(), '.config/google-chrome');
}

function canonicalUserDataDir(dir) {
  const raw = dir || defaultChromeUserDataDir();
  try {
    return fs.realpathSync(raw);
  } catch {
    return path.resolve(raw);
  }
}

function getBrokerStatePath(userDataDir) {
  if (process.env.AGENT_CDP_BROKER_STATE) return process.env.AGENT_CDP_BROKER_STATE;
  const configDir = process.env.MCL_CONFIG_DIR || path.join(os.homedir(), '.config/mac-control-lanes');
  const canonical = canonicalUserDataDir(userDataDir);
  const suffix = canonical === canonicalUserDataDir(defaultChromeUserDataDir(null)) ? '' :
    '-' + crypto.createHash('sha256').update(canonical).digest('hex').slice(0, 12);
  return path.join(configDir, `cdp-broker${suffix}.json`);
}

function defaultChromeExecutable() {
  if (process.env.AGENT_CHROME_EXECUTABLE)
    return process.env.AGENT_CHROME_EXECUTABLE;
  if (process.platform === 'darwin')
    return '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
  return 'google-chrome';
}

function readDevToolsActivePort(userDataDir) {
  const filePath = path.join(userDataDir || defaultChromeUserDataDir(), 'DevToolsActivePort');
  let raw;
  try {
    raw = fs.readFileSync(filePath, 'utf8');
  } catch {
    return null;
  }
  const lines = raw.split(/\r?\n/).map(s => s.trim()).filter(Boolean);
  if (lines.length < 2)
    return null;
  const port = Number(lines[0]);
  const wsPath = lines[1];
  if (!Number.isInteger(port) || port <= 0 || port > 65535 || !wsPath.startsWith('/'))
    return null;
  return { port, wsPath, wsUrl: `ws://127.0.0.1:${port}${wsPath}`, key: `${port}:${wsPath}`, filePath };
}

function tokensEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string')
    return false;
  const bufA = Buffer.from(a);
  const bufB = Buffer.from(b);
  if (bufA.length !== bufB.length)
    return false;
  return crypto.timingSafeEqual(bufA, bufB);
}

function notifyApprovalNeeded() {
  const skip = String(process.env.AGENT_CHALLENGE_NO_NOTIFY || '').trim().toLowerCase();
  if (skip === '1' || skip === 'true' || skip === 'yes' || process.platform !== 'darwin')
    return;
  try {
    const script = 'on run argv\ndisplay notification (item 1 of argv) with title (item 2 of argv)\nend run';
    const child = spawn('/usr/bin/osascript', [
      '-e', script,
      'Click Allow once in Chrome so agents stay attached on login pages (no more password-manager detaches).',
      'Chrome remote debugging',
    ], { stdio: 'ignore', detached: true });
    child.on('error', () => {});
    child.unref();
  } catch {}
}

function atomicWriteJson(filePath, data, mode = 0o600) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode });
  fs.chmodSync(tmp, mode);
  fs.renameSync(tmp, filePath);
}

class ChromeUpstream {
  constructor({ WebSocket, userDataDir, wsUrlOverride, approvalTtlMs, onEvent, onClose, onConnectFailed }) {
    this.WebSocket = WebSocket;
    this.userDataDir = canonicalUserDataDir(userDataDir);
    this.wsUrlOverride = wsUrlOverride || null;
    this.approvalTtlMs = approvalTtlMs || DEFAULT_APPROVAL_TTL_MS;
    this.onEvent = onEvent;
    this.onClose = onClose;
    this.onConnectFailed = onConnectFailed;

    this.ws = null;
    this.ready = false;
    this.chromePort = null;
    this.chromePath = null;
    this.browserVersion = null;
    this.connectingPromise = null;
    this.connectingWs = null;
    this.cancelConnect = null;
    this.deniedKey = null;
    this.nextId = 1;
    this.pending = new Map(); // id -> { resolve, reject, timer }
    this.pingTimer = null;
  }

  isConnected() {
    return this.ready && this.ws?.readyState === 1;
  }

  approvalState() {
    if (this.isConnected()) return 'connected';
    if (this.connectingPromise) return 'pending';
    if (this.deniedKey && (this.wsUrlOverride || readDevToolsActivePort(this.userDataDir)?.key === this.deniedKey)) return 'rejected';
    return 'disconnected';
  }

  async ensureConnected(timeoutMs = DEFAULT_UPSTREAM_TIMEOUT_MS, { forceRetry = false } = {}) {
    if (this.isConnected())
      return;
    if (!this.connectingPromise) {
      if (this.ws) this._handleClosed('Chrome CDP upstream disconnected');
      const ttl = Math.max(this.approvalTtlMs, timeoutMs);
      const p = this._connect(ttl, { forceRetry }).catch(err => {
        this.onConnectFailed?.();
        throw err;
      }).finally(() => {
        if (this.connectingPromise === p) {
          this.connectingPromise = null;
          this.connectingWs = null;
          this.cancelConnect = null;
        }
      });
      // Prevent UnhandledPromiseRejection if callers timed out before Chrome rejects/expires.
      p.catch(() => {});
      this.connectingPromise = p;
    }

    // Race only the caller's wait against the single shared upstream handshake.
    // Leaving the single pending WS open (up to approvalTtlMs) prevents Chrome from
    // stacking duplicate "Allow remote debugging?" dialogs across retries, and lets
    // a delayed user click on Allow upgrade all subsequent sessions automatically.
    let timer = null;
    try {
      await Promise.race([
        this.connectingPromise,
        new Promise((_resolve, reject) => {
          timer = setTimeout(
            () => reject(new Error(`Timed out after ${timeoutMs}ms waiting for Chrome CDP approval/connection`)),
            timeoutMs
          );
        }),
      ]);
    } finally {
      if (timer)
        clearTimeout(timer);
    }
  }

  async _connect(timeoutMs, { forceRetry = false } = {}) {
    let wsUrl = this.wsUrlOverride;
    let port = null;
    let wsPath = null;
    let activeKey = null;
    if (!wsUrl) {
      const active = readDevToolsActivePort(this.userDataDir);
      if (!active)
        throw new Error('Chrome DevToolsActivePort not found (enable chrome://inspect/#remote-debugging)');
      wsUrl = active.wsUrl;
      port = active.port;
      wsPath = active.wsPath;
      activeKey = active.key;
    } else {
      try {
        const parsed = new URL(wsUrl);
        port = Number(parsed.port) || 0;
        wsPath = parsed.pathname;
        activeKey = `${port}:${wsPath}`;
      } catch {}
    }

    if (!forceRetry && activeKey && this.deniedKey === activeKey) {
      const err = new Error('Chrome remote debugging approval was previously denied for this Chrome session');
      err.denied = true;
      throw err;
    }

    const ws = new this.WebSocket(wsUrl);
    this.connectingWs = ws;
    // Keep a permanent no-op error handler attached through close/terminate so
    // an async ws error emitted after timeout termination never crashes Node.
    ws.on('error', () => {});

    await new Promise((resolve, reject) => {
      let settled = false;
      const done = (err) => {
        if (settled)
          return;
        settled = true;
        clearTimeout(connectTimer);
        clearTimeout(notifyTimer);
        ws.removeListener('open', onOpen);
        ws.removeListener('error', onError);
        ws.removeListener('unexpected-response', onUnexpectedResponse);
        ws.removeListener('close', onCloseBeforeOpen);
        if (err) {
          try { ws.terminate(); } catch {}
          reject(err);
        } else {
          resolve();
        }
      };
      this.cancelConnect = (reason) => done(new Error(reason || 'Chrome CDP connection cancelled'));
      const onOpen = () => done(null);
      const onUnexpectedResponse = (_req, res) => {
        const code = res && res.statusCode;
        const err = new Error(`Chrome CDP handshake rejected (HTTP ${code || 'unknown'})`);
        if (code === 403 && activeKey) {
          this.deniedKey = activeKey;
          err.denied = true;
        }
        done(err);
      };
      const onError = (err) => {
        const msg = (err && err.message) || 'error';
        const wrapped = new Error(`Chrome CDP connection failed: ${msg}`);
        if (msg.includes('403') && activeKey) {
          this.deniedKey = activeKey;
          wrapped.denied = true;
        }
        done(wrapped);
      };
      const onCloseBeforeOpen = (code, reason) => done(
        new Error(`Chrome CDP connection closed before open (code=${code}${reason ? `, ${reason}` : ''})`)
      );
      const connectTimer = setTimeout(
        () => done(new Error(`Timed out after ${timeoutMs}ms waiting for Chrome CDP approval/connection`)),
        timeoutMs
      );
      const notifyTimer = setTimeout(() => {
        if (!settled)
          notifyApprovalNeeded();
      }, APPROVAL_NOTIFY_DELAY_MS);

      ws.once('open', onOpen);
      ws.once('unexpected-response', onUnexpectedResponse);
      ws.once('error', onError);
      ws.once('close', onCloseBeforeOpen);
    });

    if (this.connectingWs !== ws || ws.readyState !== 1)
      throw new Error('Chrome CDP connection cancelled');
    this.deniedKey = null;
    this.ws = ws;
    this.chromePort = port;
    this.chromePath = wsPath;

    ws.on('message', (raw) => { if (this.ws === ws) this._onMessage(raw); });
    ws.on('close', () => {
      if (this.ws === ws) this._handleClosed('Chrome CDP upstream disconnected');
    });

    this.pingTimer = setInterval(() => {
      if (this.ws && this.ws.readyState === 1) {
        try { this.ws.ping(); } catch {}
      }
    }, PING_INTERVAL_MS);

    try {
      const [ver] = await Promise.all([
        this.send('Browser.getVersion', {}),
        this.send('Target.setDiscoverTargets', { discover: true }),
      ]);
      if (this.ws !== ws || ws.readyState !== 1)
        throw new Error('Chrome CDP disconnected during initialization');
      this.browserVersion = ver;
      this.ready = true;
    } catch (err) {
      if (this.ws === ws) this.close();
      throw err;
    }
  }

  _onMessage(raw) {
    let msg;
    try {
      msg = JSON.parse(String(raw));
      if (!msg || typeof msg !== 'object') return;
    } catch {
      return;
    }
    if (msg.id !== undefined) {
      const waiter = this.pending.get(msg.id);
      if (!waiter)
        return;
      this.pending.delete(msg.id);
      clearTimeout(waiter.timer);
      if (msg.error) {
        const err = new Error(msg.error.message || 'CDP error');
        err.cdpCode = msg.error.code;
        err.cdpData = msg.error.data;
        waiter.reject(err);
      } else {
        waiter.resolve(msg.result || {});
      }
      return;
    }
    if (msg.method && this.onEvent) {
      try {
        this.onEvent(msg);
      } catch {}
    }
  }

  _handleClosed(reason) {
    if (this.pingTimer) {
      clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
    this.ws = null;
    this.ready = false;
    this.browserVersion = null;
    for (const waiter of this.pending.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(new Error(reason));
    }
    this.pending.clear();
    if (this.onClose) {
      try { this.onClose(reason); } catch {}
    }
  }

  send(method, params, sessionId, timeoutMs = UPSTREAM_RPC_TIMEOUT_MS) {
    if (this.ws?.readyState !== 1)
      return Promise.reject(new Error('Chrome CDP upstream is not connected'));
    const id = this.nextId++;
    const payload = { id, method };
    if (params !== undefined)
      payload.params = params;
    if (sessionId)
      payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP command timed out: ${method}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.ws.send(JSON.stringify(payload));
      } catch (err) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(err);
      }
    });
  }

  close() {
    if (this.cancelConnect) {
      try { this.cancelConnect('Broker shut down'); } catch {}
    }
    if (this.connectingWs && this.connectingWs !== this.ws) {
      try { this.connectingWs.terminate(); } catch {}
    }
    this.connectingWs = null;
    this.cancelConnect = null;
    if (this.ws) {
      try { this.ws.close(1000, 'broker_shutdown'); } catch {}
    }
    this._handleClosed('Broker shut down');
  }
}

function isPrivilegedChildTarget(targetInfo) {
  return Boolean(
    !targetInfo?.url ||
    /^(?:chrome-extension|devtools|chrome):\/\//i.test(targetInfo.url) ||
    targetInfo.type === 'background_page' ||
    targetInfo.type === 'service_worker'
  );
}

class BrokerSession {
  constructor(broker, options) {
    this.broker = broker;
    this.id = crypto.randomUUID();
    this.sequence = ++broker.sessionSequence;
    // Per-session relay-only credential (cannot call daemon control endpoints
    // or connect to any other session's relay).
    this.relayToken = crypto.randomBytes(24).toString('hex');
    this.profileDir = options.profileDir || 'Default';
    this.executablePath = options.executablePath || defaultChromeExecutable();
    this.userDataDir = options.userDataDir || null;
    this.background = options.background !== false;
    this.clientName = options.clientName || 'mac-control-lanes';
    this.groupTitle = Array.from((options.clientName || '').trim() || 'Agent').slice(0, 20).join('');
    this.groupColor = GROUP_COLORS[(this.sequence - 1) % GROUP_COLORS.length];
    this.groupNonces = new Map();
    this.pendingPopupGroups = new Set();
    this.userSharedTargets = new Set();
    this.sharedTabs = new Map();
    this.closeDetails = { attempted: [], closedIds: [], failedIds: [] };

    this.ownedTargets = new Set();          // targetId (ownership persists across detach until destroyed/closed)
    this.tabSessions = new Map();           // targetId -> { targetId, chromeSessionId, targetInfo, announced }
    this.attaching = new Map();
    this.chromeSessionToTarget = new Map(); // chromeSessionId -> targetId
    this.childSessions = new Map();         // child chromeSessionId -> { targetId, parentSessionId }
    this.virtualBrowserSessions = new Set(); // virtual browser sessionIds for Target.attachToBrowserTarget
    this.pendingNonces = new Set();         // in-flight openProfileTab nonces for this session
    this.initialBlankTargetId = null;
    this.profileBrowserContextId = null;
    this.autoAttach = false;
    this.clientWs = null;
    this.unclaimedLeaseTimer = null;
    this.closed = false;
    this.closingPromise = null;
    this.nextVirtualBrowserSeq = 1;
  }

  startUnclaimedLease(leaseMs = DEFAULT_UNCLAIMED_LEASE_MS) {
    this.clearUnclaimedLease();
    if (!leaseMs || leaseMs <= 0)
      return;
    this.unclaimedLeaseTimer = setTimeout(() => {
      this.unclaimedLeaseTimer = null;
      if (!this.clientWs && !this.closed)
        void this.close({ closeTargets: true });
    }, leaseMs);
    if (typeof this.unclaimedLeaseTimer.unref === 'function')
      this.unclaimedLeaseTimer.unref();
  }

  clearUnclaimedLease() {
    if (this.unclaimedLeaseTimer) {
      clearTimeout(this.unclaimedLeaseTimer);
      this.unclaimedLeaseTimer = null;
    }
  }

  sendToClient(message) {
    if (this.clientWs && this.clientWs.readyState === 1) {
      try {
        this.clientWs.send(JSON.stringify(message));
      } catch {}
    }
  }

  ownsSessionId(sessionId) {
    return this.chromeSessionToTarget.has(sessionId) || this.childSessions.has(sessionId);
  }

  _clearChildSessions() {
    for (const childId of this.childSessions.keys()) this.broker.chromeSessionToSession.delete(childId);
    this.childSessions.clear();
  }

  revokeChildTarget(targetId) {
    for (const [childId, meta] of [...this.childSessions.entries()]) {
      if (meta.targetId !== targetId) continue;
      this.childSessions.delete(childId);
      this.broker.chromeSessionToSession.delete(childId);
      void this.broker.upstream.send('Target.detachFromTarget', { sessionId: childId }, meta.parentSessionId).catch(() => {});
      this.sendToClient({
        method: 'Target.detachedFromTarget',
        params: { sessionId: childId, targetId },
        ...(meta.parentSessionId ? { sessionId: meta.parentSessionId } : {}),
      });
    }
  }

  firstAttachedSessionId() {
    for (const tab of this.tabSessions.values()) {
      if (tab.chromeSessionId)
        return tab.chromeSessionId;
    }
    return null;
  }

  claimTarget(targetInfo, { isInitialBlank = false, userShared = false } = {}) {
    const targetId = targetInfo.targetId;
    const owner = this.broker.targetToSession.get(targetId);
    if (!targetId || this.closed || (owner && owner !== this))
      return false;
    this.ownedTargets.add(targetId);
    if (userShared) this.userSharedTargets.add(targetId);
    this.broker.targetToSession.set(targetId, this);
    this.broker.possiblePopups.delete(targetId);
    if (targetInfo.browserContextId && !this.profileBrowserContextId)
      this.profileBrowserContextId = targetInfo.browserContextId;
    if (isInitialBlank && this.initialBlankTargetId === null)
      this.initialBlankTargetId = targetId;
    return true;
  }

  _assertOwned(targetId) {
    if (this.closed || this.broker.targetToSession.get(targetId) !== this)
      throw new Error(`Target ${targetId} is not owned by this session`);
  }

  async attachTarget(targetId, { emitToClient = false } = {}) {
    this._assertOwned(targetId);
    let record = this.tabSessions.get(targetId);
    if (!record) {
      if (!this.attaching.has(targetId)) {
        const pending = this._attachOwnedTarget(targetId).finally(() => this.attaching.delete(targetId));
        this.attaching.set(targetId, pending);
      }
      record = await this.attaching.get(targetId);
      this._assertOwned(targetId);
      if (this.tabSessions.get(targetId) !== record)
        throw new Error('Target detached while attaching');
    }
    if (emitToClient && this.autoAttach && !record.announced) {
      record.announced = true;
      this._emitAttached(record);
    }
    return record;
  }

  async _attachOwnedTarget(targetId) {
    const { sessionId: chromeSessionId } = await this.broker.upstream.send('Target.attachToTarget', {
      targetId,
      flatten: true,
    });
    let infoRes;
    try {
      this._assertOwned(targetId);
      infoRes = await this.broker.upstream.send('Target.getTargetInfo', { targetId }).catch(() => ({}));
      this._assertOwned(targetId);
      if (this.userSharedTargets.has(targetId)) {
        const share = [...this.sharedTabs.values()].find(item => item.targetId === targetId);
        const info = infoRes.targetInfo;
        if (share && !share.verified) {
          if (info?.targetId !== targetId || info.browserContextId !== this.profileBrowserContextId || info.url !== share.url)
            throw new Error('Shared tab changed before attach');
          share.verified = true;
        }
      }
    } catch (err) {
      void this.broker.upstream.send('Target.detachFromTarget', { sessionId: chromeSessionId }).catch(() => {});
      throw err;
    }
    const targetInfo = infoRes.targetInfo || this.broker.chromeTargets.get(targetId) || {
      targetId,
      type: 'page',
      title: '',
      url: 'about:blank',
      browserContextId: this.profileBrowserContextId || `mcl-ctx-${this.id}`,
    };
    if (!targetInfo.browserContextId)
      targetInfo.browserContextId = this.profileBrowserContextId || `mcl-ctx-${this.id}`;
    else if (!this.profileBrowserContextId)
      this.profileBrowserContextId = targetInfo.browserContextId;

    const record = {
      targetId,
      chromeSessionId,
      targetInfo,
      announced: false,
    };
    this.tabSessions.set(targetId, record);
    this.chromeSessionToTarget.set(chromeSessionId, targetId);
    this.broker.chromeSessionToSession.set(chromeSessionId, this);

    return record;
  }

  _emitAttached(record) {
    this.sendToClient({
      method: 'Target.attachedToTarget',
      params: {
        sessionId: record.chromeSessionId,
        targetInfo: { ...record.targetInfo, attached: true },
        waitingForDebugger: false,
      },
    });
  }

  async maybeCloseUnusedInitialBlank(newTargetId) {
    if (
      this.initialBlankTargetId &&
      this.initialBlankTargetId !== newTargetId &&
      this.ownedTargets.has(this.initialBlankTargetId)
    ) {
      const blankId = this.initialBlankTargetId;
      this.initialBlankTargetId = null;
      await this.closeOwnedTarget(blankId).catch(() => {});
    }
  }

  _detachLocalRecord(targetId) {
    const record = this.tabSessions.get(targetId);
    if (!record)
      return;
    this.tabSessions.delete(targetId);
    this.chromeSessionToTarget.delete(record.chromeSessionId);
    this.broker.chromeSessionToSession.delete(record.chromeSessionId);
    const detached = new Set([record.chromeSessionId]);
    for (const [childId, meta] of this.childSessions) {
      if (!detached.has(meta.parentSessionId)) continue;
      detached.add(childId);
      this.childSessions.delete(childId);
      this.broker.chromeSessionToSession.delete(childId);
    }
    if (record.announced) {
      record.announced = false;
      this.sendToClient({
        method: 'Target.detachedFromTarget',
        params: { sessionId: record.chromeSessionId, targetId },
      });
    }
  }

  async closeOwnedTarget(targetId) {
    if (!this.ownedTargets.has(targetId))
      return false;
    if (this.userSharedTargets.has(targetId)) return false;
    const record = this.tabSessions.get(targetId);
    this.handleTargetDestroyed(targetId);

    if (this.broker.upstream.isConnected()) {
      const res = await this.broker.upstream.send('Target.closeTarget', { targetId }).catch(() => ({ success: false }));
      if (res?.success === false && record)
        await this.broker.upstream.send('Target.detachFromTarget', { sessionId: record.chromeSessionId }).catch(() => {});
      return res && res.success !== false;
    }
    return false;
  }

  handleTargetDestroyed(targetId) {
    if (!this.ownedTargets.has(targetId))
      return;
    this.ownedTargets.delete(targetId);
    this.userSharedTargets.delete(targetId);
    this.groupNonces.delete(targetId);
    this.pendingPopupGroups.delete(targetId);
    for (const [tabId, shared] of this.sharedTabs) {
      if (shared.targetId === targetId) this.sharedTabs.delete(tabId);
    }
    this.broker.targetToSession.delete(targetId);
    if (this.initialBlankTargetId === targetId)
      this.initialBlankTargetId = null;
    this._detachLocalRecord(targetId);
  }

  async releaseTarget(targetId) {
    const record = this.tabSessions.get(targetId);
    this.handleTargetDestroyed(targetId);
    if (record && this.broker.upstream.isConnected())
      await this.broker.upstream.send('Target.detachFromTarget', { sessionId: record.chromeSessionId }).catch(() => {});
  }

  handleTargetDetached(targetId) {
    // Keep target ownership intact until Target.targetDestroyed or explicit close
    // so teardown still closes the tab if it remains open in Chrome.
    if (!this.ownedTargets.has(targetId))
      return;
    this._detachLocalRecord(targetId);
  }

  handleUpstreamSessionEvent(msg) {
    if (msg.method === 'Target.attachedToTarget' && msg.params && msg.params.sessionId) {
      const { targetInfo, sessionId, waitingForDebugger } = msg.params;
      if (isPrivilegedChildTarget(targetInfo)) {
        const resume = waitingForDebugger ? this.broker.upstream.send('Runtime.runIfWaitingForDebugger', {}, sessionId) : Promise.resolve();
        void resume.catch(() => {}).then(() => this.broker.upstream.send('Target.detachFromTarget', { sessionId }, msg.sessionId)).catch(() => {});
        return;
      }
      this.childSessions.set(sessionId, { targetId: targetInfo.targetId || null, parentSessionId: msg.sessionId || null });
      this.broker.chromeSessionToSession.set(sessionId, this);
    } else if (msg.method === 'Target.detachedFromTarget' && msg.params && msg.params.sessionId) {
      if (!this.childSessions.delete(msg.params.sessionId)) return;
      this.broker.chromeSessionToSession.delete(msg.params.sessionId);
    } else if (msg.method === 'Target.targetInfoChanged' && msg.params && msg.params.targetInfo) {
      const info = msg.params.targetInfo;
      if (isPrivilegedChildTarget(info)) {
        if (info.targetId) this.revokeChildTarget(info.targetId);
        return;
      }
    } else if (msg.method === 'Target.receivedMessageFromTarget' && !this.childSessions.has(msg.params?.sessionId)) {
      return;
    }
    this.sendToClient(msg);
  }

  _validateScopedParams(method, params) {
    if (!params || typeof params !== 'object')
      return;
    if (params.targetId !== undefined && !this.ownedTargets.has(params.targetId))
      throw new Error(`Target ${params.targetId} is not owned by this broker session`);
    if (params.browserContextId !== undefined && (!this.profileBrowserContextId || params.browserContextId !== this.profileBrowserContextId))
      throw Object.assign(new Error('Foreign browserContextId is not permitted on this scoped CDP relay'), { cdpCode: -32602 });
  }

  async _executeRootCommand(method, params) {
    switch (method) {
      case 'Browser.getVersion': {
        return this.broker.upstream.browserVersion || await this.broker.upstream.send('Browser.getVersion', {});
      }
      case 'Target.setAutoAttach': {
        this.autoAttach = params?.autoAttach !== false;
        if (!this.autoAttach) {
          this._clearChildSessions();
          await Promise.all([...this.tabSessions.values()].filter(tab => tab.announced).map(tab => {
            this._detachLocalRecord(tab.targetId);
            return this.broker.upstream.send('Target.detachFromTarget', { sessionId: tab.chromeSessionId }).catch(() => {});
          }));
          return {};
        }
        const targetIds = [...this.ownedTargets];
        for (const targetId of targetIds)
          await this.attachTarget(targetId, { emitToClient: true }).catch(() => {});
        return {};
      }
      case 'Target.attachToBrowserTarget': {
        // Virtualize browser session for Patchright's newCDPSession() without
        // exposing raw Chrome root privileges.
        const sid = `mcl-browser-${this.id}-${this.nextVirtualBrowserSeq++}`;
        this.virtualBrowserSessions.add(sid);
        return { sessionId: sid };
      }
      case 'Target.getBrowserContexts': {
        return { browserContextIds: [] };
      }
      case 'Target.disposeBrowserContext': {
        return {};
      }
      case 'Target.getTargetInfo': {
        let targetId = params && params.targetId;
        if (targetId && !this.ownedTargets.has(targetId))
          throw new Error(`Target ${targetId} is not owned by this broker session`);
        if (!targetId)
          targetId = this.ownedTargets.values().next().value;
        const record = targetId ? this.tabSessions.get(targetId) : null;
        if (record)
          return { targetInfo: record.targetInfo };
        if (targetId)
          return await this.broker.upstream.send('Target.getTargetInfo', { targetId });
        return { targetInfo: { targetId: this.id, type: 'browser', title: '', url: '', attached: true } };
      }
      case 'Target.createTarget': {
        const requestedUrl = (params && typeof params.url === 'string' && params.url) ? params.url : 'about:blank';
        const targetInfo = await this.broker.openProfileTab(this, { isInitialBlank: false });
        const record = await this.attachTarget(targetInfo.targetId, { emitToClient: this.autoAttach });
        this._assertOwned(targetInfo.targetId);
        await this.broker.upstream.send('Page.navigate', { url: requestedUrl }, record.chromeSessionId).catch(() => {});
        this._assertOwned(targetInfo.targetId);
        await this.maybeCloseUnusedInitialBlank(targetInfo.targetId);
        this._assertOwned(targetInfo.targetId);
        return { targetId: targetInfo.targetId };
      }
      case 'Target.closeTarget': {
        const targetId = params && params.targetId;
        if (!targetId || !this.ownedTargets.has(targetId))
          return { success: false };
        const ok = await this.closeOwnedTarget(targetId);
        return { success: ok };
      }
      case 'Target.detachFromTarget': {
        const targetSessionId = params && params.sessionId;
        if (!targetSessionId)
          return {};
        if (this.virtualBrowserSessions.delete(targetSessionId))
          return {};
        if (!this.ownsSessionId(targetSessionId))
          return {};
        const result = await this.broker.upstream.send(method, { sessionId: targetSessionId }).catch(() => ({}));
        if (this.childSessions.delete(targetSessionId))
          this.broker.chromeSessionToSession.delete(targetSessionId);
        return result;
      }
      case 'Page.bringToFront':
      case 'Target.activateTarget': {
        if (this.background)
          return {};
        this._validateScopedParams(method, params);
        return await this.broker.upstream.send(method, params);
      }
      case 'Browser.setDownloadBehavior': {
        // Leave Chrome's profile-wide download policy untouched; accept
        // Patchright's internal-browser-default / initialization call as a no-op
        // so unrelated user tabs in this profile are never affected.
        return {};
      }
      case 'Browser.getWindowForTarget': {
        if (!params || !params.targetId || !this.ownedTargets.has(params.targetId))
          throw new Error('Browser.getWindowForTarget requires an owned targetId');
        return await this.broker.upstream.send(method, { targetId: params.targetId });
      }
      default: {
        // Translate Storage.* cookie commands to page-scoped Network.* on an
        // owned tab so Chrome uses that tab's profile StoragePartition rather
        // than GetLastUsedProfile().
        const mappedCookieMethod = STORAGE_TO_NETWORK_COOKIE_METHOD[method];
        if (mappedCookieMethod || PAGE_SCOPED_NETWORK_COOKIE_METHODS.has(method)) {
          this._validateScopedParams(method, params);
          const tabSessionId = this.firstAttachedSessionId();
          if (!tabSessionId)
            throw new Error(`No attached tab to execute profile-scoped command: ${method}`);
          const forwardParams = { ...(params || {}) };
          delete forwardParams.browserContextId;
          return await this.broker.upstream.send(mappedCookieMethod || method, forwardParams, tabSessionId);
        }
        const err = new Error(`Method not allowed on scoped CDP relay: ${method}`);
        err.cdpCode = -32601;
        throw err;
      }
    }
  }

  async handleClientMessage(msg) {
    const { id, method, params, sessionId } = msg;
    const respond = (result) => {
      if (id !== undefined) {
        const out = { id, result: result ?? {} };
        if (sessionId)
          out.sessionId = sessionId;
        this.sendToClient(out);
      }
    };
    const respondError = (err) => {
      if (id !== undefined) {
        const out = {
          id,
          error: {
            code: err && Number.isInteger(err.cdpCode) ? err.cdpCode : -32000,
            message: String((err && err.message) || err || 'CDP error'),
          },
        };
        if (sessionId)
          out.sessionId = sessionId;
        this.sendToClient(out);
      }
    };

    try {
      if (!sessionId || this.virtualBrowserSessions.has(sessionId)) {
        const result = await this._executeRootCommand(method, params);
        respond(result);
        return;
      }

      if (!this.ownsSessionId(sessionId))
        throw new Error(`Session ${sessionId} is not owned by this broker session`);

      if (method === 'Page.close' && this.userSharedTargets.has(this.chromeSessionToTarget.get(sessionId)))
        throw new Error('Cannot close a user-shared tab');

      if (this.background && (method === 'Page.bringToFront' || method === 'Target.activateTarget')) {
        respond({});
        return;
      }

      if (STORAGE_TO_NETWORK_COOKIE_METHOD[method]) {
        this._validateScopedParams(method, params);
        const forwardParams = { ...(params || {}) };
        delete forwardParams.browserContextId;
        const result = await this.broker.upstream.send(
          STORAGE_TO_NETWORK_COOKIE_METHOD[method],
          forwardParams,
          sessionId
        );
        respond(result);
        return;
      }

      if (
        BLOCKED_SESSION_METHODS.has(method) ||
        method.startsWith('Extensions.') ||
        method.startsWith('ServiceWorker.') ||
        (method.startsWith('Browser.') && method !== 'Browser.getVersion' && method !== 'Browser.getWindowForTarget')
      ) {
        const err = new Error(`Method not allowed on scoped CDP session: ${method}`);
        err.cdpCode = -32601;
        throw err;
      }

      this._validateScopedParams(method, params);
      if (method === 'Target.detachFromTarget' && !this.ownsSessionId(params?.sessionId))
        throw new Error('Cannot detach an unowned session');

      if (
        method === 'Page.navigate' &&
        params &&
        typeof params.url === 'string' &&
        params.url &&
        params.url !== 'about:blank'
      ) {
        const targetId = this.chromeSessionToTarget.get(sessionId);
        if (targetId && targetId === this.initialBlankTargetId)
          this.initialBlankTargetId = null;
      }

      const result = await this.broker.upstream.send(method, params, sessionId);
      respond(result);
    } catch (err) {
      respondError(err);
    }
  }

  async close({ closeTargets = true, closeInitialBlank = false } = {}) {
    if (this.closingPromise)
      return await this.closingPromise;
    this.closingPromise = this._closeImpl(closeTargets, closeInitialBlank);
    return await this.closingPromise;
  }

  async _closeImpl(closeTargets, closeInitialBlank = false) {
    this.closed = true;
    this.clearUnclaimedLease();
    this.broker.sessions.delete(this.id);
    this.broker.broadcastGroup({ type: 'releaseSession', sessionId: this.id, ungroupShared: true });
    this.sharedTabs.clear();

    // Cancel any in-flight tab creations so late-arriving tabs are immediately closed.
    for (const nonce of [...this.pendingNonces])
      this.broker.cancelPendingNonce(nonce, 'Broker session closed');
    this.pendingNonces.clear();

    this._clearChildSessions();
    this.virtualBrowserSessions.clear();

    const { attempted, closedIds, failedIds } = this.closeDetails;
    await Promise.all([...this.ownedTargets].map(async targetId => {
      if (this.userSharedTargets.has(targetId) || !(closeTargets || (closeInitialBlank && targetId === this.initialBlankTargetId)))
        return this.releaseTarget(targetId);
      attempted.push(targetId);
      const closed = await this.closeOwnedTarget(targetId).catch(() => false);
      (closed ? closedIds : failedIds).push(targetId);
    }));

    if (this.clientWs) {
      const ws = this.clientWs;
      this.clientWs = null;
      if (ws.readyState === 0 || ws.readyState === 1) {
        try { ws.close(1000, 'session_closed'); } catch {}
      }
    }
    this.broker._scheduleIdleExit();
    return closedIds.length;
  }
}

class CDPBroker {
  constructor(options = {}) {
    const { WebSocket, WebSocketServer } = loadWsLib(options.coreLib);
    this.WebSocket = WebSocket;
    this.WebSocketServer = WebSocketServer;

    this.stateFile = options.stateFile || null;
    this.userDataDir = canonicalUserDataDir(options.userDataDir);
    this.wsUrlOverride = options.wsUrlOverride || null;
    this.openTabFn = options.openTabFn || null;
    this.upstreamTimeoutMs = options.upstreamTimeoutMs || DEFAULT_UPSTREAM_TIMEOUT_MS;
    this.tabClaimTimeoutMs = options.tabClaimTimeoutMs || DEFAULT_TAB_CLAIM_TIMEOUT_MS;
    this.unclaimedLeaseMs = options.unclaimedLeaseMs !== undefined ? options.unclaimedLeaseMs : DEFAULT_UNCLAIMED_LEASE_MS;
    this.exitOnChromeClose = options.exitOnChromeClose !== false;
    this.controlToken = options.token || crypto.randomBytes(24).toString('hex');

    this.server = null;
    this.wss = null;
    this.port = 0;
    this.sessions = new Map();               // sessionId -> BrokerSession
    this.chromeTargets = new Map();          // targetId -> targetInfo
    this.targetToSession = new Map();        // targetId -> BrokerSession
    this.chromeSessionToSession = new Map(); // chromeSessionId -> BrokerSession
    this.pendingNonces = new Map();
    this.pollTimer = null;
    this.pollChanges = null;
    this.sessionSequence = 0;
    this.tabGroupClients = new Set();
    this.possiblePopups = new Map();
    this.cancelledMarkerUrls = new Map();    // markerUrl -> expiryMs
    this.idleExitTimer = null;
    this.stopping = false;

    this.upstream = new ChromeUpstream({
      WebSocket,
      userDataDir: this.userDataDir,
      wsUrlOverride: this.wsUrlOverride,
      approvalTtlMs: options.approvalTtlMs,
      onEvent: (msg) => this._onUpstreamEvent(msg),
      onClose: (reason) => this._onUpstreamClosed(reason),
      onConnectFailed: () => this._scheduleIdleExit(),
    });
  }

  async start() {
    this.server = http.createServer((req, res) => this._handleHttp(req, res));
    this.wss = new this.WebSocketServer({ noServer: true });
    this.groupWss = new this.WebSocketServer({ noServer: true, maxPayload: 65536 });
    this.server.on('upgrade', (req, socket, head) => this._handleUpgrade(req, socket, head));

    await new Promise((resolve, reject) => {
      this.server.once('error', reject);
      this.server.listen(0, '127.0.0.1', () => {
        this.server.removeListener('error', reject);
        resolve();
      });
    });

    const addr = this.server.address();
    this.port = addr.port;
    this._writeStateFile();
    return { port: this.port, token: this.controlToken };
  }

  _writeStateFile() {
    if (!this.stateFile)
      return;
    atomicWriteJson(this.stateFile, {
      version: BROKER_VERSION,
      pid: process.pid,
      port: this.port,
      token: this.controlToken,
      userDataDir: this.userDataDir,
      chromePort: this.upstream.chromePort,
      chromePath: this.upstream.chromePath,
    }, 0o600);
  }

  _extractToken(req, parsedUrl) {
    const auth = req.headers.authorization || '';
    if (auth.startsWith('Bearer '))
      return auth.slice(7);
    return parsedUrl.searchParams.get('token') || '';
  }

  _isControlAuthorized(req, parsedUrl) {
    return tokensEqual(this._extractToken(req, parsedUrl), this.controlToken);
  }

  async _handleHttp(req, res) {
    let parsedUrl;
    try {
      parsedUrl = new URL(req.url, `http://127.0.0.1:${this.port}`);
      decodeURIComponent(parsedUrl.pathname);
    } catch {
      res.writeHead(400).end();
      return;
    }
    const pathname = parsedUrl.pathname;

    // Unauthenticated lightweight HTML marker page for Chrome profile tab discovery.
    if (req.method === 'GET' && pathname.startsWith('/session-init/')) {
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
      });
      res.end('<!doctype html><html><head><title>Mac Control Lanes</title></head><body></body></html>');
      return;
    }

    if (!this._isControlAuthorized(req, parsedUrl)) {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'Unauthorized' }));
      return;
    }

    if (req.method === 'GET' && pathname === '/health') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        ok: true,
        version: BROKER_VERSION,
        pid: process.pid,
        userDataDir: this.userDataDir,
        connected: this.upstream.isConnected(),
        approvalState: this.upstream.approvalState(),
        chromePort: this.upstream.chromePort,
        sessions: this.sessions.size,
      }));
      return;
    }

    if (req.method === 'POST' && pathname === '/sessions') {
      try {
        const body = await this._readJsonBody(req);
        if (!body || typeof body !== 'object' || Array.isArray(body) ||
            ['profileDir', 'executablePath', 'userDataDir', 'clientName'].some(key => body[key] != null && typeof body[key] !== 'string') ||
            ['background', 'forceRetry'].some(key => body[key] != null && typeof body[key] !== 'boolean') ||
            (body.connectTimeoutMs != null && (!Number.isSafeInteger(body.connectTimeoutMs) || body.connectTimeoutMs < 1 || body.connectTimeoutMs > 2147483647)))
          throw new SyntaxError('Invalid session options');
        const result = await this.createSession(body);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(result));
      } catch (err) {
        const status = this.stopping ? 503 : err instanceof SyntaxError ? 400 : err?.denied ? 403 : 502;
        res.writeHead(status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: String((err && err.message) || err), denied: Boolean(err && err.denied) }));
      }
      return;
    }

    const closeMatch = req.method === 'POST' && pathname.match(/^\/sessions\/([^/]+)\/close$/);
    if (closeMatch) {
      const sessionId = decodeURIComponent(closeMatch[1]);
      const session = this.sessions.get(sessionId);
      if (!session) {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ closed: 0, connected: false }));
        return;
      }
      const closed = await session.close({ closeTargets: true });
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ closed, connected: true, ...(parsedUrl.searchParams.get('details') === '1' && session.closeDetails) }));
      return;
    }

    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'Not found' }));
  }

  _readJsonBody(req) {
    return new Promise((resolve, reject) => {
      const chunks = [];
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > 1024 * 64) {
          reject(new Error('Request body too large'));
          req.destroy();
          return;
        }
        chunks.push(chunk);
      });
      req.on('end', () => {
        if (!chunks.length) {
          resolve({});
          return;
        }
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
        } catch (err) {
          reject(err);
        }
      });
      req.on('error', reject);
    });
  }

  _handleUpgrade(req, socket, head) {
    let parsedUrl, session;
    try {
      parsedUrl = new URL(req.url, `http://127.0.0.1:${this.port}`);
      const match = parsedUrl.pathname.match(/^\/cdp\/([^/]+)$/);
      session = match && this.sessions.get(decodeURIComponent(match[1]));
    } catch {
      socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
      return;
    }
    const suppliedToken = this._extractToken(req, parsedUrl);
    if (parsedUrl.pathname === '/tab-groups') {
      if (this.stopping || !this._isControlAuthorized(req, parsedUrl)) {
        socket.end('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
        return;
      }
      this.groupWss.handleUpgrade(req, socket, head, ws => {
        this.tabGroupClients.add(ws);
        ws.on('error', () => {});
        ws.on('close', () => {
          this.tabGroupClients.delete(ws);
          for (const session of this.sessions.values()) {
            for (const [tabId, shared] of session.sharedTabs) {
              if (shared.ws !== ws) continue;
              session.sharedTabs.delete(tabId);
              if (shared.targetId) void session.releaseTarget(shared.targetId);
            }
          }
        });
        ws.on('message', raw => {
          let message;
          try { message = JSON.parse(raw); } catch { ws.close(1007, 'Invalid JSON'); return; }
          void this.handleGroupMessage(ws, message).catch(() => {});
        });
        for (const session of this.sessions.values()) {
          for (const nonce of session.groupNonces.values())
            this.sendGroupCommand(session, { type: 'groupByNonce', nonce }, ws);
        }
      });
      return;
    }
    if (!session || session.closed || session.clientWs) {
      socket.write('HTTP/1.1 404 Not Found\r\n\r\n');
      socket.destroy();
      return;
    }
    if (!tokensEqual(suppliedToken, session.relayToken)) {
      socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
      socket.destroy();
      return;
    }
    this.wss.handleUpgrade(req, socket, head, (ws) => {
      session.clearUnclaimedLease();
      session.clientWs = ws;
      ws.on('message', (raw) => {
        let msg;
        try {
          msg = JSON.parse(String(raw));
          if (!msg || !Number.isSafeInteger(msg.id) || typeof msg.method !== 'string' || !/^[A-Za-z][\w]*\.[A-Za-z][\w]*$/.test(msg.method) ||
              (msg.params !== undefined && (!msg.params || typeof msg.params !== 'object' || Array.isArray(msg.params))) ||
              (msg.sessionId !== undefined && (typeof msg.sessionId !== 'string' || !msg.sessionId)))
            throw new Error('Invalid CDP command');
        } catch {
          ws.close(1007, 'Invalid CDP command');
          return;
        }
        void session.handleClientMessage(msg);
      });
      ws.on('close', () => {
        if (session.clientWs === ws)
          session.clientWs = null;
        if (!session.closed)
          void session.close({ closeTargets: false, closeInitialBlank: true });
      });
      ws.on('error', () => {});
    });
  }

  broadcastGroup(message, client) {
    const payload = JSON.stringify(message);
    for (const ws of client ? [client] : this.tabGroupClients) {
      if (ws.readyState !== 1) continue;
      if (ws.bufferedAmount > 1024 * 1024) { ws.terminate(); continue; }
      try { ws.send(payload); } catch {}
    }
  }

  sendGroupCommand(session, command, client) {
    this.broadcastGroup({ ...command, sessionId: session.id, title: session.groupTitle, color: session.groupColor }, client);
  }

  groupPopup(session, info) {
    if (info.url && info.url !== 'about:blank') {
      session.pendingPopupGroups.delete(info.targetId);
      this.sendGroupCommand(session, { type: 'groupByUrl', url: info.url });
    } else {
      session.pendingPopupGroups.add(info.targetId);
    }
  }

  async handleGroupMessage(ws, message) {
    if (!message || typeof message !== 'object') return;
    const { type, sessionId, nonce, tabId, url } = message;
    if (type === 'nonceSeen') {
      for (const session of this.sessions.values()) {
        if ([...session.groupNonces.values()].includes(nonce))
          this.sendGroupCommand(session, { type: 'groupByNonce', nonce }, ws);
      }
      return;
    }
    const session = this.sessions.get(sessionId);
    if (!session || session.closed) return;
    if (type === 'grouped') {
      for (const [targetId, expected] of session.groupNonces) {
        if (expected === nonce) session.groupNonces.delete(targetId);
      }
      return;
    }
    if (type === 'userTabLeft') {
      const shared = session.sharedTabs.get(tabId);
      if (shared?.ws !== ws) return;
      session.sharedTabs.delete(tabId);
      if (shared?.targetId) await session.releaseTarget(shared.targetId);
      return;
    }
    if (type !== 'userTabJoined' || !session.profileBrowserContextId ||
        typeof url !== 'string' || !/^https?:\/\//i.test(url) || session.sharedTabs.has(tabId)) return;
    const shared = { ws, url };
    session.sharedTabs.set(tabId, shared);
    try {
      const { targetInfos } = await this.upstream.send('Target.getTargets', {});
      if (session.closed || session.sharedTabs.get(tabId) !== shared) return;
      const matches = targetInfos.filter(info => info.type === 'page' && !info.subtype &&
        info.browserContextId === session.profileBrowserContextId && info.url === url);
      if (matches.length !== 1) return;
      const info = matches[0];
      if (message.windowId !== undefined) {
        const window = await this.upstream.send('Browser.getWindowForTarget', { targetId: info.targetId });
        if (window.windowId !== message.windowId || session.closed || session.sharedTabs.get(tabId) !== shared) return;
      }
      if (this.targetToSession.has(info.targetId) || !session.claimTarget(info, { userShared: true })) return;
      shared.targetId = info.targetId;
      try { await session.attachTarget(info.targetId, { emitToClient: session.autoAttach }); }
      catch { if (session.sharedTabs.get(tabId) === shared) await session.releaseTarget(info.targetId); }
    } finally {
      if (!shared.targetId && session.sharedTabs.get(tabId) === shared) session.sharedTabs.delete(tabId);
    }
  }

  async createSession(options) {
    if (this.stopping) throw new Error('CDP broker is stopping');
    if (this.idleExitTimer) {
      clearTimeout(this.idleExitTimer);
      this.idleExitTimer = null;
    }
    await this.upstream.ensureConnected(
      options.connectTimeoutMs || this.upstreamTimeoutMs,
      { forceRetry: Boolean(options.forceRetry) }
    );
    if (this.stopping || !this.upstream.isConnected()) throw new Error('CDP broker is not ready');
    this._writeStateFile();

    const session = new BrokerSession(this, options);
    this.sessions.set(session.id, session);
    try {
      const targetInfo = await this.openProfileTab(session, { isInitialBlank: true });
      const record = await session.attachTarget(targetInfo.targetId, { emitToClient: false });
      session._assertOwned(targetInfo.targetId);
      await this.upstream.send('Page.navigate', { url: 'about:blank' }, record.chromeSessionId).catch(() => {});
      session._assertOwned(targetInfo.targetId);
      record.targetInfo = { ...record.targetInfo, url: 'about:blank', title: '' };
      session.startUnclaimedLease(this.unclaimedLeaseMs);
      return {
        sessionId: session.id,
        targetId: targetInfo.targetId,
        wsUrl: `ws://127.0.0.1:${this.port}/cdp/${encodeURIComponent(session.id)}?token=${encodeURIComponent(session.relayToken)}`,
      };
    } catch (err) {
      await session.close({ closeTargets: true }).catch(() => {});
      throw err;
    }
  }

  cancelPendingNonce(nonce, reason) {
    const entry = this.pendingNonces.get(nonce);
    if (!entry)
      return;
    this._finishNonce(nonce, entry);
    this._recordCancelledMarker(entry.markerUrl);
    entry.reject(new Error(reason));
  }

  _finishNonce(nonce, entry) {
    this.pendingNonces.delete(nonce);
    entry.session.pendingNonces.delete(nonce);
    clearTimeout(entry.timer);
    if (!this.pendingNonces.size) {
      clearTimeout(this.pollTimer);
      this.pollTimer = null;
    }
  }

  _schedulePoll() {
    if (!this.pendingNonces.size || this.pollTimer || this.pollChanges) return;
    this.pollTimer = setTimeout(async () => {
      this.pollTimer = null;
      const changed = this.pollChanges = new Set();
      try {
        const { targetInfos } = await this.upstream.send('Target.getTargets', {});
        for (const info of targetInfos) {
          if (!changed.has(info.targetId)) this._checkPendingNonce(info);
        }
      } catch {} finally {
        this.pollChanges = null;
        this._schedulePoll();
      }
    }, 250);
  }

  _recordCancelledMarker(markerUrl) {
    const now = Date.now();
    this.cancelledMarkerUrls.set(markerUrl, now + CANCELLED_NONCE_TTL_MS);
    for (const [u, exp] of this.cancelledMarkerUrls) {
      if (exp <= now)
        this.cancelledMarkerUrls.delete(u);
    }
  }

  _isCancelledMarker(url) {
    if (typeof url !== 'string')
      return false;
    const now = Date.now();
    for (const [markerUrl, exp] of this.cancelledMarkerUrls) {
      if (exp <= now) {
        this.cancelledMarkerUrls.delete(markerUrl);
        continue;
      }
      if (url === markerUrl)
        return true;
    }
    return false;
  }

  async openProfileTab(session, { isInitialBlank = false } = {}) {
    if (session.closed)
      throw new Error('Broker session is closed');

    const nonce = crypto.randomBytes(12).toString('hex');
    const markerUrl = `http://127.0.0.1:${this.port}/session-init/#mcl=${nonce}`;
    if (isInitialBlank) session.initialMarkerUrl = markerUrl;
    session.pendingNonces.add(nonce);

    const waitPromise = new Promise((resolve, reject) => {
      const timer = setTimeout(() => this.cancelPendingNonce(nonce,
        `Timed out waiting for Chrome profile "${session.profileDir}" tab to open`), this.tabClaimTimeoutMs);
      this.pendingNonces.set(nonce, { markerUrl, session, isInitialBlank, resolve, reject, timer });
      this._schedulePoll();
    });

    if (this.openTabFn) {
      Promise.resolve().then(() => this.openTabFn({
        profileDir: session.profileDir,
        executablePath: session.executablePath,
        userDataDir: session.userDataDir,
        background: session.background,
        url: markerUrl,
      })).catch(err => this.cancelPendingNonce(nonce, err.message));
    } else {
      const args = [];
      if (session.userDataDir)
        args.push(`--user-data-dir=${session.userDataDir}`);
      if (session.profileDir)
        args.push(`--profile-directory=${session.profileDir}`);
      // Omit --new-window in background mode so Chrome's StartupBrowserCreatorImpl
      // takes the `open_in_background && !create_new_browser` branch and calls
      // ShowInactive() + kNewBackgroundTab instead of Show() (zero focus steal).
      if (session.background)
        args.push('--open-in-background');
      args.push(markerUrl);
      let child;
      try {
        child = spawn(session.executablePath, args, {
          windowsHide: true,
          detached: true,
          shell: false,
          stdio: 'ignore',
        });
      } catch (err) {
        this.cancelPendingNonce(nonce, err.message);
        return waitPromise;
      }
      child.on('error', err => this.cancelPendingNonce(nonce, err.message));
      child.once('exit', (code) => {
        if (code && code !== 0 && this.pendingNonces.has(nonce)) {
          this.cancelPendingNonce(
            nonce,
            `Chrome exited with code ${code} while opening profile "${session.profileDir}" tab`
          );
        }
      });
      child.unref();
    }

    const targetInfo = await waitPromise;
    session._assertOwned(targetInfo.targetId);
    session.groupNonces.set(targetInfo.targetId, nonce);
    this.sendGroupCommand(session, { type: 'groupByNonce', nonce });
    return targetInfo;
  }

  _checkPendingNonce(targetInfo) {
    if (!targetInfo || !targetInfo.targetId || targetInfo.type !== 'page' || typeof targetInfo.url !== 'string' ||
        this.targetToSession.has(targetInfo.targetId))
      return false;
    if (this._isCancelledMarker(targetInfo.url)) {
      void this.upstream.send('Target.closeTarget', { targetId: targetInfo.targetId }).catch(() => {});
      return true;
    }
    for (const [nonce, entry] of this.pendingNonces) {
      if (targetInfo.url === entry.markerUrl &&
          entry.session.claimTarget(targetInfo, { isInitialBlank: entry.isInitialBlank })) {
        this._finishNonce(nonce, entry);
        entry.resolve(targetInfo);
        return true;
      }
    }
    return false;
  }

  _onUpstreamEvent(msg) {
    if (msg.sessionId) {
      const session = this.chromeSessionToSession.get(msg.sessionId);
      if (session)
        session.handleUpstreamSessionEvent(msg);
      return;
    }

    const params = msg.params || {};
    switch (msg.method) {
      case 'Target.targetCreated':
      case 'Target.targetInfoChanged': {
        const info = params.targetInfo;
        if (!info || !info.targetId)
          break;
        if (msg.method === 'Target.targetInfoChanged' && isPrivilegedChildTarget(info)) {
          for (const s of this.sessions.values()) s.revokeChildTarget(info.targetId);
        }
        this.pollChanges?.add(info.targetId);
        if (msg.method === 'Target.targetCreated' && info.type === 'page' && this.sessions.size && !this.chromeTargets.has(info.targetId))
          this.possiblePopups.set(info.targetId, this.sessionSequence);
        this.chromeTargets.set(info.targetId, info);
        const owner = this.targetToSession.get(info.targetId);
        if (owner) {
          if (owner.initialBlankTargetId === info.targetId && info.url &&
              info.url !== 'about:blank' && info.url !== owner.initialMarkerUrl)
            owner.initialBlankTargetId = null;
          if (owner.pendingPopupGroups.has(info.targetId)) this.groupPopup(owner, info);
          const rec = owner.tabSessions.get(info.targetId);
          if (rec)
            rec.targetInfo = info;
        } else if (!this._checkPendingNonce(info) && info.type === 'page' && info.openerId && this.possiblePopups.has(info.targetId)) {
          const opener = this.targetToSession.get(info.openerId);
          const lastEligibleSession = this.possiblePopups.get(info.targetId);
          this.possiblePopups.delete(info.targetId);
          if (opener && opener.sequence <= lastEligibleSession &&
              (!info.browserContextId || !opener.profileBrowserContextId || info.browserContextId === opener.profileBrowserContextId) && opener.claimTarget(info)) {
            if (opener.initialBlankTargetId === info.openerId) opener.initialBlankTargetId = null;
            this.groupPopup(opener, info);
            if (opener.autoAttach) void opener.attachTarget(info.targetId, { emitToClient: true }).catch(() => {});
            void opener.maybeCloseUnusedInitialBlank(info.targetId);
          }
        }
        break;
      }
      case 'Target.targetDestroyed': {
        const targetId = params.targetId;
        this.pollChanges?.add(targetId);
        this.chromeTargets.delete(targetId);
        this.possiblePopups.delete(targetId);
        const owner = this.targetToSession.get(targetId);
        if (owner)
          owner.handleTargetDestroyed(targetId);
        break;
      }
      case 'Target.detachedFromTarget': {
        const sessionId = params.sessionId;
        const owner = sessionId ? this.chromeSessionToSession.get(sessionId) : null;
        if (owner) {
          const targetId = owner.chromeSessionToTarget.get(sessionId);
          if (targetId) {
            owner.handleTargetDetached(targetId);
          } else {
            owner.childSessions.delete(sessionId);
            this.chromeSessionToSession.delete(sessionId);
            owner.sendToClient(msg);
          }
        }
        break;
      }
    }
  }

  _onUpstreamClosed(reason) {
    this.chromeTargets.clear();
    this.possiblePopups.clear();
    for (const nonce of [...this.pendingNonces.keys()])
      this.cancelPendingNonce(nonce, reason);

    const active = [...this.sessions.values()];
    for (const session of active)
      void session.close({ closeTargets: false });

    this._scheduleIdleExit();
  }

  _scheduleIdleExit() {
    if (!this.stopping && this.exitOnChromeClose && !this.sessions.size && !this.idleExitTimer) {
      this.idleExitTimer = setTimeout(() => {
        this.idleExitTimer = null;
        if (!this.upstream.isConnected() && !this.upstream.connectingPromise && this.sessions.size === 0)
          void this.stop().then(() => process.exit(0));
      }, IDLE_EXIT_AFTER_CHROME_CLOSE_MS);
    }
  }

  async stop() {
    this.stopping = true;
    if (this.idleExitTimer) {
      clearTimeout(this.idleExitTimer);
      this.idleExitTimer = null;
    }
    const active = [...this.sessions.values()];
    await Promise.all(active.map(s => s.close({ closeTargets: false, closeInitialBlank: true }).catch(() => {})));
    this.upstream.close();
    for (const client of this.tabGroupClients) client.terminate();
    this.groupWss?.close();
    if (this.wss) {
      try { this.wss.close(); } catch {}
    }
    if (this.server) {
      await new Promise(resolve => {
        this.server.close(resolve);
        this.server.closeAllConnections();
      });
    }
    if (this.stateFile) {
      try {
        const current = JSON.parse(fs.readFileSync(this.stateFile, 'utf8'));
        if (current && current.pid === process.pid)
          fs.unlinkSync(this.stateFile);
      } catch {}
    }
  }
}

async function runDaemon() {
  process.umask(0o077);
  const broker = new CDPBroker({
    stateFile: getBrokerStatePath(),
    userDataDir: defaultChromeUserDataDir(),
    wsUrlOverride: process.env.AGENT_CDP_UPSTREAM_WS || null,
    exitOnChromeClose: true,
  });
  await broker.start();
  // The requesting client may have timed out before our state file appeared.
  // Creating the first session cancels this timer.
  broker._scheduleIdleExit();

  const shutdown = () => {
    void broker.stop().finally(() => process.exit(0));
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}

if (require.main === module) {
  runDaemon().catch((err) => {
    process.stderr.write(`[cdp-broker] fatal: ${err && err.stack || err}\n`);
    process.exit(1);
  });
}

module.exports = {
  BROKER_VERSION,
  CDPBroker,
  BrokerSession,
  ChromeUpstream,
  readDevToolsActivePort,
  defaultChromeUserDataDir,
  canonicalUserDataDir,
  getBrokerStatePath,
  defaultChromeExecutable,
};
