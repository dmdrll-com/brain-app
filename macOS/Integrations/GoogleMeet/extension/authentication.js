// Shared by the extension transport and Web Crypto interoperability checks.
// This module has no storage, network, DOM or recording side effects.
(() => {
  let encoder;
  const cryptography = globalThis.crypto;
  const text = value => (encoder ||= new TextEncoder()).encode(value);
  function concat(parts) {
    const result = new Uint8Array(parts.reduce((count, value) => count + value.length, 0));
    let offset = 0;
    for (const value of parts) { result.set(value, offset); offset += value.length; }
    return result;
  }
  function transcript(fields) {
    return concat(fields.flatMap(field => {
      const length = new Uint8Array(8);
      new DataView(length.buffer).setBigUint64(0, BigInt(field.length));
      return [length, field];
    }));
  }
  function encode(value) { return btoa(String.fromCharCode(...value)); }
  function decode(value) {
    if (typeof value !== "string" || value.length !== 44) throw Error("invalid nonce");
    const result = Uint8Array.from(atob(value), character => character.charCodeAt(0));
    if (result.length !== 32 || encode(result) !== value) throw Error("invalid nonce");
    return result;
  }
  function identity(profile, extensionID) {
    if (typeof profile !== "string" || profile.length !== 36 ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(profile) ||
        typeof extensionID !== "string" || extensionID.length !== 32 || ![...extensionID].every(value => value >= "a" && value <= "p")) {
      throw Error("invalid identity");
    }
    return {profile: profile.toLowerCase(), extensionID};
  }
  function fields(value) { return [text(value.profile), text(value.extensionID)]; }
  async function hmac(key, message) {
    const imported = await cryptography.subtle.importKey("raw", key, {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
    return new Uint8Array(await cryptography.subtle.sign("HMAC", imported, message));
  }
  async function verify(key, message, authentication) {
    const imported = await cryptography.subtle.importKey("raw", key, {name: "HMAC", hash: "SHA-256"}, false, ["verify"]);
    return cryptography.subtle.verify("HMAC", imported, authentication, message);
  }
  async function derive(key, salt, info) {
    const imported = await cryptography.subtle.importKey("raw", key, "HKDF", false, ["deriveBits"]);
    return new Uint8Array(await cryptography.subtle.deriveBits({name: "HKDF", hash: "SHA-256", salt, info}, imported, 256));
  }
  async function hash(value) { return new Uint8Array(await cryptography.subtle.digest("SHA-256", value)); }

  async function pair(code, wire, expectedProfile, expectedExtension, expectedClientNonce) {
    const expected = identity(expectedProfile, expectedExtension);
    const received = identity(wire.profile, wire.extensionID);
    if (wire.version !== 1 || expected.profile !== received.profile || expected.extensionID !== received.extensionID) throw Error("wrong pairing identity");
    if (wire.clientNonce !== expectedClientNonce) throw Error("wrong pairing challenge");
    const clientNonce = decode(wire.clientNonce), serverNonce = decode(wire.serverNonce);
    const message = transcript([text("brain-meet/pair/v1"), ...fields(expected), clientNonce, serverNonce]);
    const ownerCode = decode(code);
    const credential = await derive(ownerCode, concat([serverNonce, clientNonce]), transcript([text("brain-meet/credential/v1"), message]));
    return {
      credential: {version: 1, ...expected, key: encode(credential)},
      clientProof: encode(await hmac(ownerCode, message)),
      verifyServer: value => verify(credential, transcript([text("brain-meet/pair/server/v1"), message]), decode(value))
    };
  }

  async function session(credential, wire, expectedClientNonce) {
    const expected = identity(credential.profile, credential.extensionID);
    const received = identity(wire.profile, wire.extensionID);
    if (credential.version !== 1 || wire.version !== 1 || received.profile !== expected.profile || received.extensionID !== expected.extensionID) throw Error("wrong session identity");
    if (wire.clientNonce !== expectedClientNonce) throw Error("wrong session challenge");
    const nonces = [decode(wire.appNonce), decode(wire.clientNonce), decode(wire.sessionNonce)];
    const key = await derive(decode(credential.key), concat(nonces), transcript([text("brain-meet/session/v1"), ...fields(expected)]));
    const serverMessage = transcript([text("brain-meet/session/server/v1"), ...fields(expected), ...nonces]);
    if (!await verify(key, serverMessage, decode(wire.serverProof))) throw Error("unverified Brain session");
    async function message(sequence, method, path, body) {
      if (!Number.isSafeInteger(sequence) || sequence <= 0) throw Error("invalid sequence");
      return transcript([text("brain-meet/request/v1"), ...fields(expected), ...nonces, text(String(sequence)), text(method), text(path), await hash(body)]);
    }
    return {
      profile: expected.profile,
      appNonce: wire.appNonce,
      sessionNonce: wire.sessionNonce,
      requestProof: async (sequence, method, path, body) => encode(await hmac(key, await message(sequence, method, path, body))),
      verifyResponse: async (authentication, sequence, method, path, requestBody, status, responseBody) => verify(key,
        transcript([text("brain-meet/response/v1"), await message(sequence, method, path, requestBody), text(String(status)), await hash(responseBody)]), decode(authentication))
    };
  }
  async function approval(profile, extensionID) {
    const peer = identity(profile, extensionID);
    const keys = await cryptography.subtle.generateKey({name: "ECDH", namedCurve: "P-256"}, false, ["deriveBits"]);
    const publicKey = new Uint8Array(await cryptography.subtle.exportKey("raw", keys.publicKey));
    const clientNonce = cryptography.getRandomValues(new Uint8Array(32));
    return {
      request: {version: 1, profile: peer.profile, clientNonce: encode(clientNonce), publicKey: encode(publicKey)},
      open: async wire => {
        if (wire.version !== 1 || wire.profile !== peer.profile || wire.extensionID !== peer.extensionID ||
            wire.clientNonce !== encode(clientNonce)) throw Error("wrong approval identity");
        const serverPublicKey = Uint8Array.from(atob(wire.publicKey), character => character.charCodeAt(0));
        const sealed = Uint8Array.from(atob(wire.sealed), character => character.charCodeAt(0));
        if (serverPublicKey.length !== 65 || sealed.length !== 60) throw Error("invalid approval");
        const serverKey = await cryptography.subtle.importKey("raw", serverPublicKey,
          {name: "ECDH", namedCurve: "P-256"}, false, []);
        const shared = new Uint8Array(await cryptography.subtle.deriveBits(
          {name: "ECDH", public: serverKey}, keys.privateKey, 256));
        const info = transcript([text("brain-meet/approval/v1"), ...fields(peer), publicKey, serverPublicKey]);
        const keyBytes = await derive(shared, clientNonce, info);
        const key = await cryptography.subtle.importKey("raw", keyBytes, "AES-GCM", false, ["decrypt"]);
        const code = await cryptography.subtle.decrypt({name: "AES-GCM", iv: sealed.slice(0, 12),
          additionalData: info, tagLength: 128}, key, sealed.slice(12));
        return encode(new Uint8Array(code));
      }
    };
  }
  const api = {pair, session, approval, encode, decode, identity};
  globalThis.brainMeetLocalAuthentication = api;
  if (typeof module !== "undefined") module.exports = api;
})();
