const test = require("node:test");
const assert = require("node:assert/strict");
const {sites, serviceFor, verified, session} = require("../extension/web-calls");
const manifest = require("../extension/manifest.json");

test("optional origins cover only the declared adapters", () => {
  assert.deepEqual(manifest.optional_host_permissions, Object.values(sites).flatMap(s => s.origins));
  assert.deepEqual(manifest.content_scripts.flatMap(s => s.matches), ["https://meet.google.com/*"]);
  for (const url of ["https://zoom.us.evil.org/wc/123", "https://zoom.us/j/123", "http://web.telegram.org/k/",
    "https://teams.microsoft.com@other.test/", "https://teams.microsoft.com:8443/", "https://web.telegram.org/",
    "https://facetime.apple.com/join", "https://meet.google.com/new"]) assert.equal(serviceFor(url), null);
  assert.equal(serviceFor("https://web.telegram.org/k/#123"), "telegram");
  assert.equal(serviceFor("https://teams.cloud.microsoft/v2/"), "teams");
  assert.equal(serviceFor("https://teams.live.com/"), "teams");
});

for (const [service, url] of Object.entries({
  zoom: "https://us02web.zoom.us/wc/123/join?pwd=secret",
  teams: "https://teams.microsoft.com/v2/",
  telegram: "https://web.telegram.org/a/#private"
})) {
  test(service + ": require matching site, extension and top-level document; drop page metadata", () => {
    const sender = {id:"brain", documentId:"doc", tab:{id:1}, frameId:0, url, origin:new URL(url).origin};
    const code = service + ":" + "b".repeat(32);
    const message = {code, state:"joined", type:"web-call", title:"private", participants:["private"], url};
    assert.deepEqual(verified(sender, message, "brain"), {code, state:"joined", title:sites[service].name, participants:[]});
    for (const delta of [{id:"other"}, {frameId:2}, {origin:"https://untrusted.test"}, {documentId:null}])
      assert.equal(verified({...sender,...delta}, message, "brain"), null);
    for (const delta of [{code:"abc-defg-hij"}, {code:code+"x"}, {state:"ringing"}, {type:"control"}])
      assert.equal(verified(sender, {...message,...delta}, "brain"), null);
  });
  test(service + ": no lobby, reconnect, leave, new identity", () => {
    let i = 0;
    const poll = session(service, () => String(++i).repeat(32));
    assert.equal(poll(false,true,0), null);
    const first = poll(true,true,100);
    assert.equal(first.state, "joined");
    assert.equal(poll(false,true,200).state, "disconnected");
    assert.equal(poll(false,false,16000).state, "disconnected");
    assert.deepEqual(poll(true,true,18000),first);
    assert.equal(poll(false,true,20000).state, "disconnected");
    assert.equal(poll(false,true,32000).state, "left");
    assert.equal(poll(false,true,33000), null);
    assert.notEqual(poll(true,true,34000).code,first.code);
  });
}

test("worker registers only granted sites, strips chat metadata and stops forwarding on revocation", async () => {
  const vm = require("node:vm");
  const read = file => require("node:fs").readFileSync(require.resolve("../extension/" + file), "utf8");
  const registered = new Map(), sent = [];
  let enabled = true, receive, reconcile;
  const noop = {addListener() {}};
  const context = vm.createContext({
    URL, setInterval() {},
    chrome: {
      runtime: {id:"brain", getManifest: () => manifest, getURL: name => "chrome-extension://brain/" + name,
        onInstalled:noop, onStartup:noop, onMessage:{addListener(fn) { receive = fn; }}},
      permissions: {contains: async ({origins}) => enabled && origins[0] === sites.telegram.origins[0],
        onAdded:{addListener(fn) { reconcile = fn; }}, onRemoved:noop},
      scripting: {
        getRegisteredContentScripts: async ({ids}) => ids.map(id => registered.get(id)).filter(Boolean),
        registerContentScripts: async ([script]) => registered.set(script.id, script),
        unregisterContentScripts: async ({ids}) => registered.delete(ids[0])
      },
      storage:{local:{get: async () => ({brainProfile:"profile"}), set: async () => {}}},
      action:{setIcon() {}}
    },
    brainMeetLocal: {active:async () => true, send:async event => {sent.push(event); return {ok:true};}},
    importScripts(...files) {
      for (const file of files.filter(f => f.startsWith("web-") || f === "route.js")) vm.runInContext(read(file),context);
    }
  });
  vm.runInContext(read("background.js"), context);
  await reconcile();
  assert.deepEqual([...registered.keys()], ["brain-telegram"]);
  const sender = {id:"brain", documentId:"doc", tab:{id:1}, frameId:0, url:"https://web.telegram.org/a/#test", origin:"https://web.telegram.org"};
  const send = () => new Promise(resolve => receive({type:"web-call", code:"telegram:"+"b".repeat(32),
    state:"joined", title:"private", participants:["private"]},sender,resolve));
  assert.ok((await send()).ok);
  enabled = false;
  await reconcile();
  assert.equal(registered.size,0);
  assert.equal((await send()).ok,false);
  const events = sent.filter(e => e.type === "snapshot");
  assert.equal(events.length,1);
  assert.equal(events[0].title,"Telegram Web");
  assert.equal(events[0].participants.length,0);
});
