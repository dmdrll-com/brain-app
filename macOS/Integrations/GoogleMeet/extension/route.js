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
  const api = { parseMeetURL, validSenderCode };
  if (typeof module !== "undefined") module.exports = api;
  else root.brainMeetRoute = api;
})(globalThis);
