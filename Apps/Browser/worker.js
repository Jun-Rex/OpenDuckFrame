// One explicit toolbar gesture owns one foreground tab and one top-level document.
// Never persist browsing information or ask for permission on every site.
let session = null;
const badges = { idle: "", waiting: "…", scaling: "HD", detail: "ON", missing: "?", ambiguous: "2+", blocked: "!", reselect: "?" };

function status(tabId, state) {
  const color = state === "scaling" || state === "detail" ? "#005CBF" : "#664516";
  // A tab can close between the event and the badge update.
  Promise.all([
    chrome.action.setTitle({ tabId, title: chrome.i18n.getMessage(state) }),
    chrome.action.setBadgeBackgroundColor({ tabId, color }),
    chrome.action.setBadgeText({ tabId, text: badges[state] })
  ]).catch(() => {});
}

function removeRule(rule) {
  // The document may have gone away along with its activeTab grant.
  chrome.scripting.removeCSS(rule).catch(() => {});
}

function end(owner, state = "idle") {
  if (session !== owner) return;
  session = null;
  owner.port?.disconnect();
  if (owner.rule) removeRule(owner.rule);
  status(owner.tabId, state);
}

async function toggle(tab) {
  const tabId = tab.id;
  if (session) {
    const again = session.tabId === tabId;
    end(session);
    if (again) return;
  }
  if (!tab.active || !/^https?:\/\//.test(tab.url) || tab.pendingUrl) {
    status(tabId, "blocked");
    return;
  }
  const owner = { tabId, windowId: tab.windowId };
  session = owner;
  status(tabId, "waiting");
  try {
    const [frame] = await chrome.scripting.executeScript({
      target: { tabId }, files: ["lanczos.js", "video.js"]
    });
    if (session !== owner) return;
    if (!frame?.documentId || frame.frameId !== 0) return end(owner);
    if (!frame.result?.token) return end(owner, frame.result?.reason || "blocked");

    // A normal user-origin rule yields to all website styles, including
    // layered CSS. It never enters the site's document.styleSheets list.
    const token = frame.result.token;
    const rule = {
      target: { tabId, documentIds: [frame.documentId] }, origin: "USER",
      css: "video[data-odf-" + token + "] { filter: url(#odf-" + token + ") }"
    };
    await chrome.scripting.insertCSS(rule);
    if (session !== owner) return removeRule(rule);
    owner.rule = rule;
    const now = await chrome.tabs.get(tabId);
    if (session !== owner) return;
    if (!now.active || now.windowId !== owner.windowId || now.pendingUrl || now.url !== tab.url) return end(owner);

    // A later navigation, even to the same URL, must not receive this port.
    const port = chrome.tabs.connect(tabId, { documentId: frame.documentId, name: token });
    owner.port = port;
    port.onDisconnect.addListener(() => {
      void chrome.runtime.lastError;
      end(owner);
    });
    port.onMessage.addListener(state => {
      if (session !== owner) return;
      if (["waiting", "scaling", "detail"].includes(state)) status(tabId, state);
      else if (Object.hasOwn(badges, state)) end(owner, state);
    });
    port.postMessage("start");
  } catch {
    end(owner, "blocked");
  }
}

chrome.action.onClicked.addListener(toggle);
chrome.tabs.onActivated.addListener(({tabId, windowId}) => {
  if (session && session.windowId === windowId && session.tabId !== tabId) end(session);
});
chrome.windows.onFocusChanged.addListener(windowId => {
  if (session && windowId !== chrome.windows.WINDOW_ID_NONE && windowId !== session.windowId) end(session);
});
chrome.tabs.onUpdated.addListener((id, change) => {
  if (id === session?.tabId && (change.discarded || change.status === "loading" && !session.port)) end(session);
});
function retire(id) {
  if (id === session?.tabId) end(session);
}
chrome.tabs.onRemoved.addListener(retire);
chrome.tabs.onDetached.addListener(retire);
chrome.tabs.onReplaced.addListener((added, removed) => retire(removed));
