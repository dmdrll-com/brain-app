(function (root) {
  const sites = {
    zoom: {name: "Zoom Web", origins: ["https://*.zoom.us/*", "https://*.zoom.com/*"]},
    telegram: {name: "Telegram Web", origins: ["https://web.telegram.org/*"]},
    teams: {name: "Teams Web", origins: ["https://teams.microsoft.com/*", "https://teams.live.com/*", "https://teams.cloud.microsoft/*"]}
  };

  function serviceFor(href) {
    let url;
    try { url = new URL(href); } catch { return null; }
    if (url.protocol !== "https:" || url.username || url.password || url.port) return null;
    if (url.hostname === "web.telegram.org" && /^\/[ak](?:\/|$)/.test(url.pathname)) return "telegram";
    if (sites.teams.origins.includes(url.origin + "/*")) return "teams";
    if (/(^|\.)zoom\.(us|com)$/.test(url.hostname) && /^\/wc(?:\/|$)/.test(url.pathname)) return "zoom";
    return null;
  }

  function verified(sender, message, id) {
    const service = serviceFor(sender?.url);
    if (!service || sender.id !== id || sender.frameId !== 0 || !sender.documentId ||
        !Number.isInteger(sender.tab?.id) || sender.tab.id < 0 ||
        sender.origin !== new URL(sender.url).origin || message?.type !== "web-call" ||
        typeof message.code !== "string" || !new RegExp("^" + service + ":[a-f0-9]{32}$").test(message.code) ||
        !["joined", "left", "disconnected"].includes(message.state)) return null;
    return {code: message.code, state: message.state, title: sites[service].name, participants: []};
  }

  function visible(scope, selector) {
    return Array.from(scope.querySelectorAll(selector)).find(node =>
      !node.hidden && !node.closest('[aria-hidden="true"]') && node.getClientRects().length > 0);
  }

  // Only inspect call controls and elapsed time; never scan page text or chat messages.
  function joined(doc, service) {
    if (service === "teams") {
      return !!(visible(doc, '#hangup-button, [data-tid="call-hangup"], [data-tid="hangup-button"]') &&
        visible(doc, '#microphone-button, [data-tid="call-mute"], [data-tid="microphone-button"]') &&
        !visible(doc, '[data-tid="prejoin-join-button"], [data-tid="calling-screen"], [data-tid="lobby-screen"]'));
    }
    if (service === "zoom") {
      return !!(visible(doc, '.footer__leave-btn, .leave-meeting-options__btn, #wc-footer button[aria-label="Leave"]') &&
        visible(doc, '.footer-button__button.audio-option, #wc-footer button[aria-label^="Mute"], #wc-footer button[aria-label^="Unmute"], .footer__inner .audio-option, .footer__inner .join-audio-container') &&
        !visible(doc, '.waiting-room-container, .preview-meeting-info'));
    }
    if (service === "telegram") {
      const hangup = visible(doc, '.popup-call .tgico-endcall_filled, .Modal .icon-phone-discard, .popup-call .call-buttons.is-second button');
      const panel = hangup?.closest(".popup-call, .Modal");
      if (!panel) return false;
      const time = visible(panel, '.call-subtitle, [class*="status" i], [class*="duration" i]');
      return /^(?:\d{1,2}:)?\d{1,2}:[0-5]\d$/.test(time?.textContent.trim() || "");
    }
    return false;
  }

  // Preserve identity across brief DOM loss. Stop sending once a call has ended.
  function session(service, makeID) {
    let code, absent;
    return (present, online, now) => {
      if (present && online) {
        code ||= service + ":" + makeID();
        absent = undefined;
        return {type: "web-call", code, state: "joined"};
      }
      if (!code) return null;
      if (!online) absent = undefined;
      else absent ??= now;
      const state = absent !== undefined && now - absent >= 12000 ? "left" : "disconnected";
      const event = {type: "web-call", code, state};
      if (state === "left") code = absent = undefined;
      return event;
    };
  }
  const api = {sites, serviceFor, verified, joined, session};
  if (typeof module !== "undefined") module.exports = api;
  else root.brainWebCalls = api;
})(globalThis);
