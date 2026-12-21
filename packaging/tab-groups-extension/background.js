'use strict';

const nonces = new Map(), sessions = new Map(), groups = new Map();
let port, retry, delay = 1000, commands = Promise.resolve();

function send(message) {
  try { port?.postMessage(message); } catch {}
}

function connect() {
  if (port) return;
  clearTimeout(retry);
  retry = null;
  const disconnected = () => {
    port = null;
    retry = setTimeout(connect, delay);
    delay = Math.min(30000, delay * 2);
  };
  try { port = chrome.runtime.connectNative('com.mac_control_lanes.tab_groups'); }
  catch { disconnected(); return; }
  port.onDisconnect.addListener(() => { void chrome.runtime.lastError; disconnected(); });
  port.onMessage.addListener(message => {
    delay = 1000;
    commands = commands.then(() => handle(message)).catch(() => {});
  });
}

function marker(url) {
  return /^http:\/\/127\.0\.0\.1:\d+\/session-init\/#mcl=([a-f0-9]{24})$/.exec(url)?.[1];
}

function observe(tab) {
  const nonce = marker(tab.pendingUrl) || marker(tab.url);
  if (!port && (!retry || nonce)) connect();
  if (!nonce || nonces.get(nonce) === tab.id) return;
  nonces.delete(nonce);
  nonces.set(nonce, tab.id);
  if (nonces.size > 512) nonces.delete(nonces.keys().next().value);
  send({ type: 'nonceSeen', nonce });
}

async function handle({ type, sessionId, nonce, url, title, color, ungroupShared }) {
  let session = sessions.get(sessionId);
  if (type === 'releaseSession') {
    if (!session) return;
    sessions.delete(sessionId);
    groups.delete(session.groupId);
    if (ungroupShared && session.groupId != null) {
      const remaining = await chrome.tabs.query({ groupId: session.groupId });
      const ids = remaining.filter(tab => session.shared.has(tab.id)).map(tab => tab.id);
      if (ids.length) await chrome.tabs.ungroup(ids);
    }
    return;
  }
  let tab;
  if (type === 'groupByNonce') {
    if (typeof nonce !== 'string' || !/^[a-f0-9]{24}$/.test(nonce)) return;
    if (nonces.has(nonce)) tab = await chrome.tabs.get(nonces.get(nonce)).catch(() => null);
    if (!tab) {
      const matches = (await chrome.tabs.query({})).filter(item => marker(item.pendingUrl) === nonce || marker(item.url) === nonce);
      if (matches.length === 1) tab = matches[0];
    }
  } else if (type === 'groupByUrl' && session) {
    const matches = (await chrome.tabs.query({ windowId: session.windowId })).filter(item =>
      session.tabIds.has(item.openerTabId) && (item.pendingUrl || item.url) === url);
    if (matches.length === 1 && (matches[0].groupId === -1 || matches[0].groupId === session.groupId)) tab = matches[0];
  }
  if (!tab || (session && session.windowId !== tab.windowId)) return;
  if (!session) {
    session = { groupId: null, windowId: tab.windowId, tabIds: new Set(), shared: new Set(), title, color };
    sessions.set(sessionId, session);
  }
  if (session.groupId != null && !await chrome.tabGroups.get(session.groupId).catch(() => null)) {
    groups.delete(session.groupId);
    session.groupId = null;
  }
  try {
    const creating = session.groupId == null;
    if (creating) {
      session.groupId = await chrome.tabs.group({ tabIds: [tab.id] });
      groups.set(session.groupId, sessionId);
    }
    // onUpdated can fire before group() returns the new group ID. Register
    // its opener only once that event can be attributed to this session.
    session.tabIds.add(tab.id);
    session.shared.delete(tab.id);
    if (!creating && tab.groupId !== session.groupId) {
      await chrome.tabs.group({ groupId: session.groupId, tabIds: [tab.id] });
    }
    await chrome.tabGroups.update(session.groupId, { title, color });
    send({ type: 'grouped', sessionId, nonce, tabId: tab.id, groupId: session.groupId, windowId: tab.windowId });
  } catch { session.tabIds.delete(tab.id); }
}

function left(sessionId, session, tabId) {
  session.tabIds.delete(tabId);
  if (session.shared.delete(tabId)) send({ type: 'userTabLeft', sessionId, tabId });
}

chrome.tabs.onCreated.addListener(observe);
chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  observe(tab);
  if (changeInfo.groupId === undefined) return;
  const owner = groups.get(changeInfo.groupId);
  for (const [sessionId, session] of sessions) {
    if (sessionId !== owner && session.tabIds.has(tabId)) left(sessionId, session, tabId);
  }
  const session = sessions.get(owner);
  if (!session || session.tabIds.has(tabId)) return;
  session.tabIds.add(tabId);
  session.shared.add(tabId);
  send({ type: 'userTabJoined', sessionId: owner, tabId, windowId: tab.windowId, url: tab.url || tab.pendingUrl || '', title: tab.title || '' });
});
chrome.tabs.onRemoved.addListener(tabId => {
  for (const [id, session] of sessions) left(id, session, tabId);
  for (const [nonce, cached] of nonces) if (cached === tabId) nonces.delete(nonce);
});
chrome.tabGroups.onRemoved.addListener(({ id }) => {
  const session = sessions.get(groups.get(id));
  if (session) session.groupId = null;
  groups.delete(id);
});
connect();
