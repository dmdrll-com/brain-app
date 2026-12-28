/* Conservative DOM adapter. Unknown/localization changes fail closed. No page scripts,
   captions, chat, images or microphone inspection. These labels need physical acceptance. */
(function (root) {
  const route = typeof module !== "undefined" ? require("./route.js") : root.brainMeetRoute;
  const leaveLabels = new Set(["Leave call", "Покинуть звонок", "Выйти из звонка"]);
  const endedLabels = new Set([
    "you've left the meeting", "you left the meeting", "the host has ended the meeting", "this meeting has ended",
    "вы покинули встречу", "вы вышли из встречи", "организатор завершил встречу", "встреча завершена"
  ]);
  const micLabels = /^(Turn (off|on) microphone|Выключить микрофон|Включить микрофон)(\s*\(.*\))?$/;
  function visible(node) { return !!node && !node.hidden && node.getClientRects().length > 0; }
  function isLeave(node) { return leaveLabels.has(node?.getAttribute("aria-label")); }
  function detect(doc, href, online = globalThis.navigator?.onLine !== false) {
    const code = route.parseMeetURL(href);
    if (!code) return null;
    const buttons = [...doc.querySelectorAll("button[aria-label]")].filter(visible);
    const reconnecting = [...doc.querySelectorAll('[role="alert"], [role="status"]')].filter(visible)
      .some(n => /reconnecting|trying to (re)?connect|connection lost|повторное подключение|восстановление соединения|соединение потеряно/i.test(n.textContent));
    const joined = online && !reconnecting && buttons.some(isLeave) && buttons.some(b => micLabels.test(b.getAttribute("aria-label")));
    const ended = !joined && [...doc.querySelectorAll('h1, h2, [role="heading"], [role="alert"]')]
      .filter(visible).some(n => endedLabels.has(n.textContent.trim().toLowerCase().replace(/[’‘]/g, "\'").replace(/[.!]+$/, "")));
    let title = joined ? doc.title.replace(/^(?:Google\s+)?Meet\s*[-–—]\s*|\s*[-–—]\s*(?:Google\s+)?Meet$/gi, "").trim().slice(0, 200) : "";
    const identity = title.replace(/^[\[\(\s]+|[\]\)\s]+$/g, "");
    if (["meet", "google meet", "untitled meeting"].includes(identity.toLowerCase()) || /^[a-z]{3}-[a-z]{4}-[a-z]{3}$/i.test(identity)) title = "";
    const participants = joined ? [...new Set([...doc.querySelectorAll("[data-participant-id][data-display-name]")]
      .filter(visible).map(n => n.getAttribute("data-display-name").trim()).filter(Boolean))].slice(0, 100) : [];
    return { code, state: joined ? "joined" : (ended ? "left" : "unknown"), title, participants };
  }
  const api = { detect, isLeave };
  if (typeof module !== "undefined") module.exports = api;
  else root.brainMeetDetector = api;
})(globalThis);
