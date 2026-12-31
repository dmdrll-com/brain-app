(() => {
  chrome.runtime.onMessage.addListener((message, sender, reply) => {
    if (sender.id === chrome.runtime.id && !sender.tab && message?.type === "current-meet-code") {
      reply(brainMeetRoute.parseMeetURL(location.href));
    }
  });
  let left = false;
  let sawNotJoinedAfterLeave = false;
  function send(state) {
    const snapshot = brainMeetDetector.detect(document, location.href);
    if (!snapshot) return;
    if (left && snapshot.state !== "joined") sawNotJoinedAfterLeave = true;
    if (left && sawNotJoinedAfterLeave && snapshot.state === "joined") {
      left = false;
      sawNotJoinedAfterLeave = false;
    }
    if (state) snapshot.state = state;
    if (left) snapshot.state = "left";
    chrome.runtime.sendMessage(snapshot).catch(() => {});
  }
  // The capture-phase click is an explicit owner leave intent, not a guessed DOM disappearance.
  document.addEventListener("click", event => {
    if (brainMeetDetector.isLeave(event.target.closest("button"))) { left = true; send("left"); }
  }, true);
  window.addEventListener("offline", () => send("disconnected"));
  window.addEventListener("pagehide", () => send("disconnected"));
  setInterval(() => send(), 2000);
  send();
})();
