importScripts("web-calls.js", "web-access.js", "route.js", "filebridge.js", "transport.js", "authentication.js", "local.js");
let port;
let profilePromise;
const pending = new Map();
let snapshots = Promise.resolve();
function profile() {
  return profilePromise ||= chrome.storage.local.get("brainProfile").then(async value => {
    if (value.brainProfile) return value.brainProfile;
    const id = crypto.randomUUID();
    await chrome.storage.local.set({ brainProfile: id });
    return id;
  });
}
function connect() {
  if (!port) {
    port = chrome.runtime.connectNative("com.deemidroll.brain.meet");
    port.onMessage.addListener(value => {
      if (!value.requestID || !pending.has(value.requestID)) return;
      pending.get(value.requestID)(value);
      pending.delete(value.requestID);
      const recording = value.app === "recording";
      chrome.action.setIcon({ path: { 16: recording ? "recording-16.png" : "icon-16.png", 32: recording ? "recording-32.png" : "icon-32.png" } });
      chrome.storage.local.set({ brainConnection: { app: value.app, checkedAt: Date.now() } });
    });
    port.onDisconnect.addListener(() => {
      void chrome.runtime.lastError;
      port = undefined;
      for (const resolve of pending.values()) resolve({ ok: false });
      pending.clear();
      chrome.storage.local.set({ brainConnection: { app: "disconnected", checkedAt: Date.now() } });
      chrome.action.setIcon({ path: { 16: "icon-16.png", 32: "icon-32.png" } });
    });
  }
  return port;
}
async function checkConnection() {
  const id = await profile();
  const hasCredential = await brainMeetLocal.active();
  const localAllowed = await chrome.permissions?.contains({origins: ["http://127.0.0.1/*"]});
  if (hasCredential || localAllowed) {
    let value = hasCredential ? await brainMeetLocal.send({version: 1, type: "hello", profile: id,
      extensionVersion: chrome.runtime.getManifest().version}) : null;
    if (!value?.ok && localAllowed) {
      try {
        const result = await brainMeetLocal.requestConnection(id);
        value = result.ok ? await brainMeetLocal.send({version: 1, type: "hello", profile: id,
          extensionVersion: chrome.runtime.getManifest().version}) :
          {ok: false, app: result.state === "pending" ? "connecting" : result.state, state: result.state};
      } catch { value = {ok: false, app: "offline", state: "unavailable"}; }
    }
    value ||= {ok: false, app: "disconnected", state: "unavailable"};
    chrome.action.setIcon({path: {16: value.app === "recording" ? "recording-16.png" : "icon-16.png",
      32: value.app === "recording" ? "recording-32.png" : "icon-32.png"}});
    await chrome.storage.local.set({brainConnection: {app: value.app, checkedAt: Date.now()}});
    return value;
  }
  const directory = await brainMeetFiles.check(id, chrome.runtime.getManifest().version);
  const files = directory || (brainMeetDirectoryOnly ? { ok: false, app: "reconnect-needed" } : null);
  if (files) {
    chrome.action.setIcon({ path: { 16: files.app === "recording" ? "recording-16.png" : "icon-16.png", 32: files.app === "recording" ? "recording-32.png" : "icon-32.png" } });
    await chrome.storage.local.set({ brainConnection: { app: files.app, checkedAt: Date.now() } });
    return files;
  }
  const requestID = crypto.randomUUID();
  return new Promise(resolve => {
    const timeout = setTimeout(() => { pending.delete(requestID); resolve({ ok: false }); }, 3000);
    pending.set(requestID, value => { clearTimeout(timeout); resolve(value); });
    try {
      connect().postMessage({ version: 1, type: "hello", requestID, profile: id, extensionVersion: chrome.runtime.getManifest().version });
    } catch {
      clearTimeout(timeout); pending.delete(requestID); resolve({ ok: false });
    }
  });
}
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  const popup = sender.id === chrome.runtime.id && !sender.tab && sender.url === chrome.runtime.getURL("popup.html");
  const connectionPage = sender.id === chrome.runtime.id && sender.url === chrome.runtime.getURL("connect.html");
  if (connectionPage && message.type === "request-connection") {
    checkConnection().then(value => reply(value.ok ? {ok: true, state: "connected"}
      : {ok: false, state: value.state || "unavailable"})).catch(() => reply({ok: false, state: "unavailable"}));
    return true;
  }
  if (popup && message.type === "recording-control" && ["start", "stop"].includes(message.action)) {
    profile().then(async id => {
      if (!await brainMeetLocal.active()) return {ok: false, app: "reconnect-needed"};
      return brainMeetLocal.send({version: 1, type: "control", action: message.action,
        profile: id, extensionVersion: chrome.runtime.getManifest().version});
    }).then(reply).catch(() => reply({ok: false}));
    return true;
  }
  if (connectionPage && message.type === "pair-local") {
    profile().then(id => brainMeetLocal.pair(message.code, id)).then(reply).catch(() => reply({ok: false}));
    return true;
  }
  if (connectionPage && message.type === "files-connected") {
    if (port) port.disconnect();
    checkConnection().then(reply);
    return true;
  }
  if ((popup || connectionPage) && message.type === "check") {
    checkConnection().then(reply);
    return true;
  }
  if (popup && message.type === "profile") {
    profile().then(id => reply({ profile: id }));
    return true;
  }
  const observedAt = Date.now() / 1000;
  const web = message?.type === "web-call";
  if (web) {
    message = brainWebCalls.verified(sender, message, chrome.runtime.id);
    if (!message) return false;
  }
  const verification = web
    ? chrome.permissions.contains({origins: brainWebCalls.sites[brainWebCalls.serviceFor(sender.url)].origins})
        .then(allowed => allowed ? message.code : null)
    : brainMeetRoute.verifiedSenderCode(sender, message, chrome.runtime.id,
    (tab, documentId) => chrome.tabs.sendMessage(tab, {type: "current-meet-code"}, {documentId})
  );
  verification.then(async code => {
    if (!code) { reply({ok: false}); return; }
    const id = await profile();
    snapshots = snapshots.then(async () => {
    if (await brainMeetLocal.active()) {
      const value = await brainMeetLocal.send({version: 1, type: "snapshot", profile: id,
        extensionVersion: chrome.runtime.getManifest().version, tab: sender.tab.id,
        code: message.code, state: message.state, title: message.title,
        participants: message.participants, receivedAt: observedAt});
      reply(value);
      if (value.ok) void checkConnection();
      return;
    }
    const directory = await brainMeetFiles.snapshot(id, message, sender.tab.id, observedAt);
    const files = directory || (brainMeetDirectoryOnly ? { ok: false, app: "reconnect-needed" } : null);
    if (files) {
      if (files.ok) void checkConnection();
      reply(files);
      return;
    }
    connect().postMessage({ version: 1, profile: id, tab: sender.tab.id,
      code: message.code, state: message.state, title: message.title, participants: message.participants });
    reply({ ok: true });
    }).catch(() => reply({ ok: false }));
  }).catch(() => reply({ ok: false }));
  return true;
});
// A native messaging port keeps the MV3 worker alive on supported Chrome versions.
chrome.runtime.onInstalled.addListener(() => { void checkConnection(); });
chrome.runtime.onStartup.addListener(() => { void checkConnection(); });
setInterval(() => { void checkConnection(); }, 5000);
void checkConnection();
