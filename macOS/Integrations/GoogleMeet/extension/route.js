/* One strict route contract for DOM detection and service-worker sender validation. */
(function (root) {
  function parseMeetURL(href) {
    let url;
    try { url = new URL(href); } catch { return null; }
    const authority = /^https:\/\/([^/?#]+)/.exec(href);
    if (!authority || authority[1].toLowerCase() !== "meet.google.com") return null;
    if (url.protocol !== "https:" || url.origin !== "https://meet.google.com" || url.username || url.password) return null;
    const rawPath = href.slice(authority[0].length).split(/[?#]/, 1)[0];
    const match = /^\/(?:meet\/)?([a-z]{3}-[a-z]{4}-[a-z]{3})\/?$/.exec(rawPath);
    return match ? match[1] : null;
  }
  function validSenderCode(sender, message, extensionID) {
    if (!sender || sender.frameId !== 0 || !sender.tab || sender.id !== extensionID) return null;
    const code = parseMeetURL(sender.url);
    return code && message && message.code === code ? code : null;
  }
  // Chrome may retain the initial /new URL after Meet changes location
  // in place. Verify the live route in that same top-level document.
  async function verifiedSenderCode(sender, message, extensionID, queryDocument) {
    const direct = validSenderCode(sender, message, extensionID);
    if (direct) return direct;
    if (!sender || sender.id !== extensionID || sender.frameId !== 0 ||
        sender.origin !== "https://meet.google.com" || !sender.documentId ||
        !Number.isInteger(sender.tab?.id) || sender.tab.id < 0 ||
        !/^https:\/\/meet\.google\.com\/new\/?(?:[?#].*)?$/.test(sender.url) ||
        !/^[a-z]{3}-[a-z]{4}-[a-z]{3}$/.test(message?.code)) return null;
    try {
      const code = await queryDocument(sender.tab.id, sender.documentId);
      return code === message.code ? code : null;
    } catch { return null; }
  }
  const api = { parseMeetURL, validSenderCode, verifiedSenderCode };
  if (typeof module !== "undefined") module.exports = api;
  else root.brainMeetRoute = api;
})(globalThis);
