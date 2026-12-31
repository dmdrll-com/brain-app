const states = {
  connecting: ["Connecting…", "Brain is connecting automatically on this Mac."],
  busy: ["Waiting for Brain", "Brain will connect after the current recording ends."],
  "setup-needed": ["Finish Brain setup", "Open Brain and confirm where to save your notes."],
  "reconnect-needed": ["Not connected", "Connect once and confirm in Brain on this Mac."],
  stopped: ["Connected", "Recording stopped. You can start another recording."],
  "finish-current-call": ["Finish current call", "Stop the current recording in Brain before reconnecting."],
  error: ["Needs attention", "Open Brain Settings to check recording access."],
  recording: ["Recording", "Audio stays on this Mac. Press the dot to stop."],
  paused: ["Paused", "Waiting for the meeting to reconnect. Press the dot to stop."],
  processing: ["Processing", "Brain is preparing your previous recording."],
  ready: ["Connected", "Automatic transcription follows your settings in Brain."],
  "automation-off": ["Connected", "To transcribe calls automatically, enable it in Brain Settings."],
  "permissions-needed": ["Audio access needed", "Allow recording access in Brain Settings."],
  conflict: ["Multiple calls", "Leave the other call to continue."],
  offline: ["Open Brain", "Open Brain on this Mac to record."],
  disconnected: ["Not connected", "Open Brain, then connect and confirm on this Mac."]
};
const record = document.getElementById("record");
let connection;
let connected = false;
let checking = false;
let controlling = false;
function openConnection() {
  chrome.tabs.create({url: chrome.runtime.getURL("connect.html")});
}
async function check() {
  if (checking || controlling) return;
  checking = true;
  try {
    connection = await chrome.runtime.sendMessage({type: "check"});
  } catch { connection = null; }
  const state = connection?.app === "reconnect-needed" ? connection.app
    : (connection?.ok ? connection.app : "disconnected");
  const [title, detail] = states[state] || states.disconnected;
  connected = connection?.ok === true && !["reconnect-needed", "disconnected", "offline"].includes(state);
  const recording = connection?.canStop ?? ["recording", "paused"].includes(state);
  record.classList.toggle("recording", recording);
  const controlsSupported = typeof connection?.canStop === "boolean";
  const label = recording ? "Stop recording" : "Start recording";
  record.setAttribute("aria-label", label);
  record.title = `${label}. ${detail}`;
  record.disabled = !connected || !controlsSupported || (!recording && connection.canStart === false);
  document.getElementById("status").textContent = connected && !controlsSupported ? `${title} · update Brain` : title;
  document.getElementById("connect").hidden = connected;
  checking = false;
}
record.addEventListener("click", async () => {
  if (!connected) return;
  if (controlling) return;
  controlling = true;
  record.disabled = true;
  try {
    await chrome.runtime.sendMessage({type: "recording-control", action: connection.canStop
      || ["recording", "paused"].includes(connection.app) ? "stop" : "start"});
  } catch {
    document.getElementById("status").textContent = "Open Brain";
  } finally {
    controlling = false;
    await check();
  }
});
document.getElementById("connect").addEventListener("click", openConnection);
void check();
setInterval(() => { void check(); }, 2000);

for (const {name, origins} of Object.values(brainWebCalls.sites)) {
  const box = document.createElement("input");
  box.type = "checkbox";
  box.disabled = true;
  const label = document.createElement("label");
  label.append(name, box);
  document.getElementById("access").insertBefore(label, document.getElementById("hint"));
  const refresh = async () => {
    box.checked = await chrome.permissions.contains({origins});
    box.disabled = false;
  };
  box.addEventListener("change", async () => {
    box.disabled = true;
    try {
      if (box.checked) await chrome.permissions.request({origins});
      else await chrome.permissions.remove({origins});
    } finally { await refresh(); }
  });
  void refresh();
}
