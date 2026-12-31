const test = require("node:test");
const assert = require("node:assert/strict");
const { verifiedSenderCode } = require("../extension/route");
const origin = "https://meet.google.com";
const sender = { id: "brain", frameId: 0, documentId: "doc", tab: {id: 7}, origin, url: origin + "/new" };
const code = "abc-defg-hij";
const check = (changes, query) => verifiedSenderCode({...sender, ...changes}, {code}, "brain", query);

test("Meet /new verifies the document that actually sent the snapshot", async () => {
  assert.equal(await check({}, async (tab, doc) => {
    assert.deepEqual([tab, doc], [7, "doc"]);
    return code;
  }), code);
  assert.equal(await check({}, async () => "xyz-defg-hij"), null);
  assert.equal(await check({}, async () => { throw Error("closed"); }), null);
});

test("direct calls still work and unrelated senders cannot request a route check", async () => {
  let queries = 0;
  const query = async () => { queries++; return code; };
  assert.equal(await check({url: origin + "/" + code}, query), code);
  for (const change of [{frameId:1}, {id:"other"}, {documentId:null}, {origin:"null"},
    {url:origin+"/xyz-defg-hij"}, {url:origin+"/home"}, {url:"https://meet.google.com.example/new"}]) {
    assert.equal(await check(change, query), null);
  }
  assert.equal(queries, 0);
});

test("in-place navigation checks the live content script and still requires call controls", async () => {
  const vm = require("node:vm");
  const fs = require("node:fs");
  let listener, tick, snapshot;
  const labels = [];
  const location = {href: sender.url};
  const context = vm.createContext({
    URL, location, window: {addEventListener() {}},
    document: {
      title: "Google Meet", addEventListener() {},
      querySelectorAll(selector) {
        return selector === "button[aria-label]" ? labels.map(label => ({
          getClientRects: () => [1], getAttribute: () => label
        })) : [];
      }
    },
    setInterval(fn) { tick = fn; },
    chrome: {runtime: {id: "brain", onMessage: {addListener(fn) { listener = fn; }},
      async sendMessage(message) { snapshot = message; }}}
  });
  for (const file of ["route", "detector", "content"]) {
    vm.runInContext(fs.readFileSync(require.resolve("../extension/" + file), "utf8"), context);
  }
  assert.equal(snapshot, undefined);
  location.href = origin + "/" + code;
  tick();
  assert.equal(snapshot.state, "unknown");
  labels.push("Leave call", "Turn off microphone");
  tick();
  assert.equal(snapshot.state, "joined");
  const query = () => new Promise(resolve => listener({type:"current-meet-code"}, {id:"brain"}, resolve));
  assert.equal(await verifiedSenderCode(sender, snapshot, "brain", query), code);
  location.href = origin + "/home";
  assert.equal(await verifiedSenderCode(sender, snapshot, "brain", query), null);
});
