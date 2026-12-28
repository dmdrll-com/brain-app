// App-private, authenticated loopback transport. Credentials stay in this profile.
(() => {
  const endpoint = "http://127.0.0.1:49436";
  const auth = globalThis.brainMeetLocalAuthentication;
  let session;
  let sequence = 0;
  let queue = Promise.resolve();
  function serialize(operation) {
    const result = queue.then(operation);
    queue = result.catch(() => {});
    return result;
  }
  function nonce() { return auth.encode(crypto.getRandomValues(new Uint8Array(32))); }
  async function post(path, value, headers = {}) {
    const response = await fetch(endpoint + path, { method: "POST", headers: {"Content-Type": "application/json", ...headers},
      body: value, cache: "no-store", credentials: "omit", redirect: "error", signal: AbortSignal.timeout(4000) });
    const bytes = new Uint8Array(await response.arrayBuffer());
    if (bytes.length > 32768) throw Error("oversized response");
    return {response, bytes};
  }
  async function handshake(path, value) {
    const body = JSON.stringify(value);
    let result;
    try { result = await post(path, body); }
    catch (error) {
      if (path !== "/pair/complete") throw error;
      result = await post(path, body);
    }
    const {response, bytes} = result;
    if (response.status !== 200) throw Error("connection rejected");
    return JSON.parse(new TextDecoder().decode(bytes));
  }
  async function pair(code, profile) {
    return serialize(async () => {
      const clientNonce = nonce();
      const challenge = await handshake("/pair/challenge", {version: 1, profile, clientNonce});
      const proof = await auth.pair(code, challenge, profile, chrome.runtime.id, clientNonce);
      const complete = await handshake("/pair/complete", {version: 1, profile, clientNonce,
        serverNonce: challenge.serverNonce, proof: proof.clientProof});
      if (complete.profile !== proof.credential.profile || complete.extensionID !== chrome.runtime.id ||
          !await proof.verifyServer(complete.serverProof)) throw Error("unverified pairing");
      await chrome.storage.local.set({brainLocalCredential: proof.credential, brainLocalMode: true});
      session = undefined;
      return {ok: true};
    });
  }
  let approval;
  let connectionRequest;
  function requestConnection(profile) {
    connectionRequest ||= performConnectionRequest(profile).finally(() => { connectionRequest = undefined; });
    return connectionRequest;
  }
  async function performConnectionRequest(profile) {
    const current = approval ||= await auth.approval(profile, chrome.runtime.id);
    const value = await handshake("/pair/request", current.request);
    if (value.state === "approved") {
      const code = await current.open(value);
      const result = await pair(code, profile);
      approval = undefined;
      return {...result, state: "connected"};
    }
    if (value.state === "declined") approval = undefined;
    return {ok: false, state: value.state};
  }
  async function active() {
    const values = await chrome.storage.local.get(["brainLocalMode", "brainLocalCredential"]);
    return values.brainLocalMode === true || !!values.brainLocalCredential;
  }
  async function send(message) {
    return serialize(async () => {
      try {
        const {brainLocalCredential: credential} = await chrome.storage.local.get("brainLocalCredential");
        if (!credential || credential.profile !== message.profile.toLowerCase()) throw Error("reconnect required");
        if (!session) {
          const clientNonce = nonce();
          const wire = await handshake("/session", {version: 1, profile: credential.profile, clientNonce});
          session = await auth.session(credential, wire, clientNonce);
          sequence = 0;
        }
        const current = session;
        const currentSequence = ++sequence;
        const body = JSON.stringify(message);
        const requestBytes = new TextEncoder().encode(body);
        const headers = {"X-Brain-Profile": current.profile, "X-Brain-Session": current.sessionNonce,
          "X-Brain-Sequence": String(currentSequence),
          "X-Brain-Proof": await current.requestProof(currentSequence, "POST", "/context", requestBytes)};
        let result;
        // A lost reply retries exactly the same signed request in the same session.
        try { result = await post("/context", body, headers); }
        catch { result = await post("/context", body, headers); }
        if (!await current.verifyResponse(result.response.headers.get("x-brain-proof"), currentSequence,
            "POST", "/context", requestBytes, result.response.status, result.bytes)) throw Error("unverified response");
        const value = JSON.parse(new TextDecoder().decode(result.bytes));
        if (result.response.status !== 200 || value.profile !== current.profile) throw Error("context rejected");
        return value;
      } catch {
        session = undefined;
        return {ok: false, app: "reconnect-needed"};
      }
    });
  }
  globalThis.brainMeetLocal = {active, pair, requestConnection, send};
})();
