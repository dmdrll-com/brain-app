const status = document.getElementById("status");
const button = document.getElementById("connect");
let connecting = false;
async function connect() {
  if (connecting) return;
  connecting = true;
  button.disabled = true;
  try {
    const permitted = await chrome.permissions.contains({origins: ["http://127.0.0.1/*"]})
      || await chrome.permissions.request({origins: ["http://127.0.0.1/*"]});
    if (!permitted) {
      status.textContent = "Allow the local connection to Brain to continue.";
      return;
    }
    status.textContent = "Connecting to Brain…";
    const deadline = Date.now() + 120000;
    while (Date.now() < deadline) {
      const value = await chrome.runtime.sendMessage({type: "request-connection"});
      if (value?.ok) {
        status.textContent = "Connected. You can close this tab.";
        button.textContent = "Connected";
        return;
      }
      if (value?.state === "setup-needed") {
        status.textContent = "Open Brain and finish choosing your transcripts folder.";
      } else if (value?.state === "busy") {
        status.textContent = "Brain will connect after the current recording ends.";
      } else if (value?.state !== "pending") {
        status.textContent = value?.state === "declined" ? "Connection cancelled in Brain. Try again shortly."
          : "Open or update Brain on this Mac, then try again.";
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
    status.textContent = "Connection timed out. Try again.";
  } catch {
    status.textContent = "Open or update Brain on this Mac, then try again.";
  } finally {
    connecting = false;
    button.disabled = button.textContent === "Connected";
  }
}
button.addEventListener("click", () => { void connect(); });

// Install-time localhost access lets the page reconnect without a second button press.
void chrome.permissions.contains({origins: ["http://127.0.0.1/*"]}).then(allowed => { if (allowed) void connect(); });
