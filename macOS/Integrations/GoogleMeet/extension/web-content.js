(() => {
  const service = brainWebCalls.serviceFor(location.href);
  if (!service) return;
  const update = brainWebCalls.session(service, () => crypto.randomUUID().replaceAll("-", ""));
  function poll(hiding = false) {
    if (!chrome.runtime?.id) return;
    const present = !hiding && brainWebCalls.serviceFor(location.href) === service &&
      brainWebCalls.joined(document, service);
    const event = update(present, navigator.onLine && !hiding, Date.now());
    if (event) chrome.runtime.sendMessage(event).catch(() => {});
  }
  window.addEventListener("offline", () => poll());
  window.addEventListener("pagehide", () => poll(true));
  setInterval(poll, 2000);
  poll();
})();
