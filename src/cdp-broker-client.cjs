'use strict';
// Client for the persistent local CDP Broker daemon (src/cdp-broker.cjs).
// Used by chrome-tab-janitor.cjs / Patchright's createExtensionBrowser hook to
// seamlessly prefer native Chrome CDP over DevToolsActivePort (immune to
// password-manager chrome.debugger detaches) and fall back to the Playwright
// Extension when remote debugging is unavailable or declined.

const fs = require('fs');
const http = require('http');
const net = require('net');
const path = require('path');
const { spawn } = require('child_process');
const {
  readDevToolsActivePort,
  canonicalUserDataDir,
  getBrokerStatePath,
  BROKER_VERSION,
} = require('./cdp-broker.cjs');

const BROKER_START_TIMEOUT_MS = 5000;
const HTTP_TIMEOUT_MS = 30000;

function getTransportMode() {
  // The Playwright Extension unless the lane explicitly opts into CDP ("auto" or "cdp").
  const raw = String(process.env.AGENT_CHROME_TRANSPORT || 'extension').trim().toLowerCase();
  if (raw === 'cdp' || raw === 'extension' || raw === 'auto')
    return raw;
  return 'extension';
}

function isTcpPortListening(port, host = '127.0.0.1', timeoutMs = 400) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (ok) => {
      if (settled) return;
      settled = true;
      try { sock.destroy(); } catch {}
      resolve(ok);
    };
    const sock = net.createConnection({ host, port });
    sock.setTimeout(timeoutMs);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false));
    sock.once('error', () => finish(false));
  });
}

function readTrustedState(statePath, expectedUserDataDir) {
  let fd;
  try {
    fd = fs.openSync(statePath, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    const st = fs.fstatSync(fd);
    if (!st.isFile() || st.size > 65536 || (st.mode & 0o7777) !== 0o600 ||
        (typeof process.getuid === 'function' && st.uid !== process.getuid())) return null;
    const data = JSON.parse(fs.readFileSync(fd, 'utf8'));
    if (
      data &&
      Number.isInteger(data.port) &&
      data.port > 0 && data.port <= 65535 &&
      typeof data.token === 'string' &&
      data.token.length >= 16
    ) {
      if (expectedUserDataDir && data.userDataDir && canonicalUserDataDir(data.userDataDir) !== canonicalUserDataDir(expectedUserDataDir))
        return null;
      return data;
    }
  } catch {} finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
  return null;
}

function httpJson({ port, token, method, pathname, body, timeoutMs = HTTP_TIMEOUT_MS }) {
  return new Promise((resolve, reject) => {
    const payload = body !== undefined ? Buffer.from(JSON.stringify(body), 'utf8') : null;
    const headers = {
      Authorization: `Bearer ${token}`,
    };
    if (payload) {
      headers['Content-Type'] = 'application/json';
      headers['Content-Length'] = payload.length;
    }
    const req = http.request({
      host: '127.0.0.1',
      port,
      method,
      path: pathname,
      headers,
      timeout: timeoutMs,
    }, (res) => {
      const chunks = [];
      let settled = false;
      const fail = (err) => {
        if (settled) return;
        settled = true;
        reject(err);
      };
      res.on('data', c => chunks.push(c));
      res.once('error', fail);
      res.once('close', () => {
        if (!res.complete)
          fail(new Error(`CDP broker response truncated: ${method} ${pathname}`));
      });
      res.on('end', () => {
        if (settled) return;
        settled = true;
        const text = Buffer.concat(chunks).toString('utf8');
        let parsed = null;
        try { parsed = JSON.parse(text); } catch {}
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolve(parsed || {});
        } else {
          const msg = (parsed && parsed.error) || text || `HTTP ${res.statusCode}`;
          const err = new Error(msg);
          err.statusCode = res.statusCode;
          err.denied = Boolean(parsed && parsed.denied);
          reject(err);
        }
      });
    });
    req.once('timeout', () => {
      req.destroy(new Error(`CDP broker request timed out: ${method} ${pathname}`));
    });
    req.once('error', reject);
    if (payload)
      req.write(payload);
    req.end();
  });
}

async function checkBrokerAlive(state, expectedUserDataDir) {
  if (!state)
    return false;
  let res;
  try {
    res = await httpJson({
      port: state.port,
      token: state.token,
      method: 'GET',
      pathname: '/health',
      timeoutMs: 1000,
    });
  } catch {
    return false;
  }
  if (!res || !res.ok)
    return false;
  if (expectedUserDataDir && canonicalUserDataDir(res.userDataDir) !== canonicalUserDataDir(expectedUserDataDir))
    return false;
  if (res.version !== BROKER_VERSION || !res.approvalState)
    throw new Error('Restart the running CDP broker to apply updated session isolation');
  return true;
}

const START_LOCKED_BROKER = `
import fcntl, os, sys
lock = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(0)
os.set_inheritable(lock, True)
os.execvp(sys.argv[2], sys.argv[2:])
`;

// One readiness check and launcher per local profile, even when several
// sessions arrive together. The kernel lock still handles other processes.
const startingBrokers = new Map();
function ensureBrokerRunning(userDataDir) {
  const canonicalDir = canonicalUserDataDir(userDataDir);
  const statePath = getBrokerStatePath(canonicalDir);
  const key = JSON.stringify([canonicalDir, statePath]);
  if (!startingBrokers.has(key)) {
    const ready = startBroker(canonicalDir, statePath).finally(() => startingBrokers.delete(key));
    startingBrokers.set(key, ready);
  }
  return startingBrokers.get(key);
}

async function startBroker(canonicalDir, statePath) {
  const existing = readTrustedState(statePath, canonicalDir);
  if (existing && await checkBrokerAlive(existing, canonicalDir))
    return existing;

  const lockDir = path.dirname(statePath);
  fs.mkdirSync(lockDir, { recursive: true, mode: 0o700 });
  const child = spawn(path.join(__dirname, '../python.sh'), [
    '-c', START_LOCKED_BROKER, `${statePath}.lock`,
    process.env.AGENT_CHROME_NODE || process.execPath, path.join(__dirname, 'cdp-broker.cjs'),
  ], {
    detached: true, stdio: 'ignore',
    env: { ...process.env, AGENT_CDP_BROKER_STATE: statePath, AGENT_CHROME_USER_DATA_DIR: canonicalDir },
  });
  let spawnError;
  child.on('error', err => { spawnError = err; });
  child.unref();
  const deadline = Date.now() + BROKER_START_TIMEOUT_MS;
  while (Date.now() < deadline) {
    if (spawnError) throw spawnError;
    if (child.exitCode) throw new Error(`CDP broker startup exited with code ${child.exitCode}`);
    const state = readTrustedState(statePath, canonicalDir);
    if (state && await checkBrokerAlive(state, canonicalDir)) return state;
    await new Promise(r => setTimeout(r, 60));
  }
  throw new Error('CDP broker failed to start within 5s');
}

async function isChromeRemoteDebuggingAvailable(userDataDir) {
  if (process.env.AGENT_CDP_UPSTREAM_WS)
    return true;
  const active = readDevToolsActivePort(canonicalUserDataDir(userDataDir));
  if (!active)
    return false;
  return await isTcpPortListening(active.port);
}

async function openBrokerSession({ profileDirectory, executablePath, customUserDataDir, clientName, background = true, forceRetry = false }) {
  const userDataDir = canonicalUserDataDir(customUserDataDir);
  const state = await ensureBrokerRunning(userDataDir);
  const res = await httpJson({
    port: state.port,
    token: state.token,
    method: 'POST',
    pathname: '/sessions',
    body: {
      profileDir: profileDirectory || 'Default',
      executablePath: executablePath || undefined,
      userDataDir,
      background,
      clientName,
      ...(forceRetry && { forceRetry: true }),
    },
    timeoutMs: 35000,
  });
  return {
    state,
    sessionId: res.sessionId,
    wsUrl: res.wsUrl,
    targetId: res.targetId,
  };
}

async function closeBrokerSession(handle) {
  const empty = { closed: 0, connected: false, attempted: [], closedIds: [], failedIds: [] };
  if (!handle || !handle.state || !handle.sessionId)
    return empty;
  try {
    const res = await httpJson({
      port: handle.state.port,
      token: handle.state.token,
      method: 'POST',
      pathname: `/sessions/${encodeURIComponent(handle.sessionId)}/close?details=1`,
      timeoutMs: 5000,
    });
    return { ...empty, ...res };
  } catch {
    return { ...empty, attempted: [handle.sessionId], failedIds: [handle.sessionId] };
  }
}

module.exports = {
  getBrokerStatePath,
  canonicalUserDataDir,
  getTransportMode,
  isTcpPortListening,
  isChromeRemoteDebuggingAvailable,
  ensureBrokerRunning,
  openBrokerSession,
  closeBrokerSession,
  readTrustedState,
};
