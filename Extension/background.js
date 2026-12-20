// Thin adapter: reports Chrome's bookmarks and carries out edits. All decisions are made by the Mac app.
const HOST = "moe.shawn.bookmarksync";
let port = null;
let importing = false;
let timer = null;
// Requests run one at a time, also when a new connection replaces one that dropped during an `apply`.
let queue = Promise.resolve();

// Every bookmark event bumps this, so the app can tell whether Chrome changed after it read the tree.
// A restarted worker starts a new epoch, which never matches an older stamp.
const epoch = crypto.randomUUID();
let edits = 0;
const stamp = () => `${epoch}:${edits}`;

// Looked up once. On the first run two callers at a time would each make up an ID, and the app could tie
// its baseline to the one that isn't stored.
let instance = null;
const instanceId = () => (instance ??= storedInstance().catch((e) => { instance = null; throw e; }));
async function storedInstance() {
  const { instance: known } = await chrome.storage.local.get("instance");
  if (known) return known;
  const fresh = crypto.randomUUID();
  await chrome.storage.local.set({ instance: fresh });
  return fresh;
}

async function connect() {
  if (port) return;
  const p = (port = chrome.runtime.connectNative(HOST)); // An open native port keeps this worker alive.
  p.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    if (port === p) port = null;
  });
  p.onMessage.addListener((m) => { queue = queue.then(() => { if (port === p) return handle(p, m); }); });
  const instance = await instanceId();
  if (port === p) p.postMessage({ type: "hello", instance, version: chrome.runtime.getManifest().version });
}

async function handle(p, m) {
  let reply;
  try {
    if (m.type === "hello?") reply = { type: "hello", instance: await instanceId(), version: chrome.runtime.getManifest().version };
    else if (m.type === "getTree") {
      const before = stamp(); // Taken first: a change during the read makes the stamp stale, never fresh.
      reply = { type: "reply", id: m.id, tree: await snapshot(), stamp: before };
    } else if (m.type === "apply") {
      // The app plans from the tree it read. If Chrome changed since, it reads again instead.
      if (m.expect != null && m.expect !== stamp()) reply = { type: "reply", id: m.id, stale: true };
      else reply = { type: "reply", id: m.id, results: await apply(m.ops, m.first) };
    } else if (m.type === "reconnect") {
      // The app didn't accept this host process (left from an older copy of the app). Drop it; the
      // reconnect alarm has Chrome start the current one.
      if (port === p) port = null;
      p.disconnect();
      return;
    } else if (m.type === "reload") {
      // The app was updated and has put new files in this extension's folder.
      chrome.runtime.reload();
      return;
    } else return;
  } catch (e) {
    reply = { type: "reply", id: m.id, error: String(e?.message ?? e) };
  }
  try { p.postMessage(reply); } catch { /* disconnected; the app times out and retries */ }
}

// --- Reading -------------------------------------------------------------------------------------

// Chrome can hold both an account and a device-only copy of each root; use the one that Chrome Sync covers.
async function roots() {
  const top = (await chrome.bookmarks.getTree())[0].children;
  const pick = (type, id) => {
    const all = top.filter((n) => (n.folderType ? n.folderType === type : n.id === id));
    return all.find((n) => n.syncing) ?? all[0];
  };
  const bar = pick("bookmarks-bar", "1"), other = pick("other", "2"), mobile = pick("mobile", "3");
  if (!bar || !other) throw new Error("Chrome's bookmark folders aren't ready");
  return { bar, other, mobile };
}

// Half an emoji (from a title cut short by a page) isn't valid JSON for the app, which would drop the
// whole message.
const titleOf = (n) => n.title.toWellFormed();

function convert(n) {
  if (n.unmodifiable) return [];
  if (n.url !== undefined) return [{ id: n.id, kind: "bookmark", title: titleOf(n), url: n.url }];
  return [{ id: n.id, kind: "folder", title: titleOf(n), children: (n.children ?? []).flatMap(convert) }];
}

async function snapshot() {
  if (importing) throw new Error("Chrome is importing bookmarks");
  const { bar, other, mobile } = await roots();
  const tree = { bar: bar.children.flatMap(convert), other: other.children.flatMap(convert) };
  // Bookmarks saved in Chrome on a phone live here. Safari shows them as an ordinary folder. Sent even
  // when empty, so that folder can match it; the app doesn't copy an empty one.
  if (mobile) {
    tree.other.push({ id: mobile.id, kind: "folder", title: "Mobile Bookmarks", permanent: true, children: (mobile.children ?? []).flatMap(convert) });
  }
  return tree;
}

// --- Writing -------------------------------------------------------------------------------------

let made = new Map();    // "new:<pair>" -> Chrome ID
let skipped = new Map(); // refused "new:<pair>" -> what it would have followed

async function apply(ops, first) {
  if (first) { made = new Map(); skipped = new Map(); }
  const { bar, other } = await roots();
  const resolve = (ref) => (ref === "root:bar" ? bar.id : ref === "root:other" ? other.id : made.get(ref) ?? ref);

  // chrome.bookmarks counts positions before removal, so "previous sibling + 1" is right for moves too.
  const place = async (op) => {
    const parentId = resolve(op.parent);
    let after = op.after;
    while (after != null && skipped.has(after)) after = skipped.get(after);
    if (after == null) return { parentId, index: 0 };
    const [prev] = await chrome.bookmarks.get(resolve(after)).catch(() => []);
    return prev?.parentId === parentId ? { parentId, index: prev.index + 1 } : { parentId };
  };

  const results = [];
  for (const op of ops) {
    try {
      if (op.verb === "create") {
        if (op.kind === "bookmark" && !op.url) throw new Error("Invalid URL."); // Chrome would make a folder.
        const node = await chrome.bookmarks.create({ ...(await place(op)), title: op.title ?? "", ...(op.kind === "bookmark" ? { url: op.url } : {}) });
        made.set(op.ref, node.id);
        results.push({ ok: true, id: node.id, title: titleOf(node), url: node.url });
      } else if (op.verb === "update") {
        const node = await chrome.bookmarks.update(resolve(op.ref), { title: op.title ?? "", ...(op.kind === "bookmark" ? { url: op.url } : {}) });
        results.push({ ok: true, title: titleOf(node), url: node.url });
      } else if (op.verb === "move") {
        await chrome.bookmarks.move(resolve(op.ref), await place(op));
        results.push({ ok: true });
      } else {
        const [node] = await chrome.bookmarks.get(op.ref).catch(() => []);
        if (node) await chrome.bookmarks.remove(op.ref); // Refuses non-empty folders. Never removeTree.
        results.push({ ok: true });
      }
    } catch (e) {
      const error = String(e?.message ?? e);
      if (op.verb === "create") skipped.set(op.ref, op.after ?? null);
      results.push({ ok: false, error, permanent: /invalid url/i.test(error) });
    }
  }
  return results;
}

// --- Events --------------------------------------------------------------------------------------

function changed() {
  edits++;
  if (importing) return;
  clearTimeout(timer);
  timer = setTimeout(() => {
    if (port) port.postMessage({ type: "changed" });
    else connect();
  }, 400);
}
const b = chrome.bookmarks;
for (const e of [b.onCreated, b.onChanged, b.onMoved, b.onRemoved, b.onChildrenReordered]) e.addListener(changed);
b.onImportBegan.addListener(() => { edits++; importing = true; });
b.onImportEnded.addListener(() => { importing = false; changed(); });

chrome.runtime.onInstalled.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
chrome.alarms.create("reconnect", { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(connect);
connect();
