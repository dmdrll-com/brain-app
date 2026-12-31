// Optional permissions are the source of truth, including revocation from Chrome settings.
let registration = Promise.resolve();
function reconcile() {
  registration = registration.catch(() => {}).then(async () => {
    for (const [service, site] of Object.entries(brainWebCalls.sites)) {
      const id = "brain-" + service;
      const allowed = await chrome.permissions.contains({origins: site.origins});
      const [existing] = await chrome.scripting.getRegisteredContentScripts({ids: [id]});
      if (!allowed && existing) await chrome.scripting.unregisterContentScripts({ids: [id]});
      if (allowed && !existing) {
        const matches = service === "zoom" ? site.origins.map(origin => origin.replace("/*", "/wc/*")) : site.origins;
        await chrome.scripting.registerContentScripts([{id, matches, js: ["web-calls.js", "web-content.js"], runAt: "document_idle"}]);
      }
    }
  });
  return registration;
}
chrome.permissions.onAdded.addListener(reconcile);
chrome.permissions.onRemoved.addListener(reconcile);
chrome.runtime.onInstalled.addListener(reconcile);
chrome.runtime.onStartup.addListener(reconcile);
