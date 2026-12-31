/* Owner-granted directory transport. No native host is used after a directory
   has been selected, including when its permission is revoked. */
(function(root) {
  const states = new Set(["recording", "paused", "processing", "ready", "permissions-needed", "automation-off", "conflict", "error", "stopped"]);
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  async function directory(value) {
    if (typeof indexedDB === "undefined") return undefined;
    const db = await new Promise((resolve, reject) => {
      const request = indexedDB.open("brain-meet-directory-v1", 1);
      request.onupgradeneeded = () => request.result.createObjectStore("handles");
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    });
    try {
      return await new Promise((resolve, reject) => {
        const transaction = db.transaction("handles", value ? "readwrite" : "readonly");
        const store = transaction.objectStore("handles");
        const request = value ? store.put(value, "connection") : store.get("connection");
        let result;
        request.onsuccess = () => { result = request.result; };
        transaction.oncomplete = () => resolve(result);
        transaction.onerror = () => reject(transaction.error);
        transaction.onabort = () => reject(transaction.error);
      });
    } finally { db.close(); }
  }
  async function verifiedInbox(handle) {
    if (await handle.queryPermission({ mode: "readwrite" }) !== "granted") throw Error("permission");
    const marker = JSON.parse(await (await (await handle.getFileHandle("brain-connection.json")).getFile()).text());
    if (marker.format !== "brain-meet-connection" || marker.version !== 1 || marker.extensionID !== chrome.runtime.id) throw Error("connection");
    return handle.getDirectoryHandle("BrainMeetSnapshots");
  }
  function owned(name) {
    if (name.startsWith("connection-")) return uuid.test(name.slice(11, -5)) && name.endsWith(".json");
    const match = name.match(/^([0-9a-f-]{36})-(0|[1-9][0-9]{0,9})\.json$/);
    return !!match && uuid.test(match[1]) && Number(match[2]) < 2147483648;
  }
  let commits = Promise.resolve();
  function write(inbox, name, value) {
    const job = commits.then(() => commit(inbox, name, value));
    commits = job.catch(() => {});
    return job;
  }
  async function commit(inbox, name, value) {
    if (!owned(name)) throw Error("filename");
    const data = JSON.stringify(value);
    if (new TextEncoder().encode(data).length > 32768) throw Error("payload");
    let count = 0, exists = false;
    for await (const key of inbox.keys()) {
      if (key === name) exists = true;
      if (owned(key)) count++;
      if (count > 64) throw Error("capacity");
    }
    if (!exists && count >= 64) throw Error("capacity");
    const file = await inbox.getFileHandle(name, { create: true });
    const writer = await file.createWritable();
    try { await writer.write(data); await writer.close(); }
    catch (error) { try { await writer.abort(); } catch {} throw error; }
  }
  async function check(profile, version) {
    try {
      const handle = await directory();
      if (!handle) return null;
      if (!uuid.test(profile)) throw Error("profile");
      const inbox = await verifiedInbox(handle);
      await write(inbox, `connection-${profile}.json`, { version: 1, profile, extensionVersion: version, receivedAt: Date.now() / 1000 });
      const file = await (await inbox.getFileHandle("app-status.json")).getFile();
      if (file.size > 4096) throw Error("status");
      const app = JSON.parse(await file.text());
      const age = Date.now() / 1000 - app.receivedAt;
      const fresh = app.version === 1 && age >= 0 && age <= 15 && states.has(app.state) && Array.isArray(app.profiles) && app.profiles.includes(profile);
      return { ok: true, app: fresh ? app.state : "offline" };
    } catch { return { ok: false, app: "reconnect-needed" }; }
  }
  let snapshots = Promise.resolve();
  function snapshot(profile, message, tab, observedAt = Date.now() / 1000) {
    const job = snapshots.then(() => storeSnapshot(profile, message, tab, observedAt));
    snapshots = job.catch(() => {});
    return job;
  }
  async function storeSnapshot(profile, message, tab, observedAt) {
    try {
      const handle = await directory();
      if (!handle) return null;
      if (!uuid.test(profile) || !Number.isInteger(tab) || tab < 0 || tab >= 2147483648 ||
          !/^(?:[a-z]{3}-[a-z]{4}-[a-z]{3}|(?:zoom|teams|telegram):[a-f0-9]{32})$/.test(message.code) ||
          !["joined", "left", "unknown", "disconnected"].includes(message.state) ||
          typeof message.title !== "string" || !Array.isArray(message.participants) ||
          message.participants.some(p => typeof p !== "string")) throw Error("snapshot");
      const inbox = await verifiedInbox(handle);
      await write(inbox, `${profile}-${tab}.json`, { version: 1, profile, tab, code: message.code,
        state: message.state, title: message.title.slice(0, 200), participants: message.participants.slice(0, 100).map(p => p.slice(0, 200)), receivedAt: observedAt });
      return { ok: true };
    } catch { return { ok: false, app: "reconnect-needed" }; }
  }
  root.brainMeetFiles = { directory, check, snapshot };
  if (typeof module !== "undefined") module.exports = root.brainMeetFiles;
})(globalThis);
