// Murmur Manifest V3 Background Service Worker
// Bridges keyboard shortcut (`Alt+Shift+M`), popup UI, active tab content script, and the WASM offscreen worker.

async function ensureOffscreenDocument() {
  const existing = await chrome.offscreen.hasDocument?.();
  if (existing) return;
  await chrome.offscreen.createDocument({
    url: "offscreen.html",
    reasons: ["USER_MEDIA"],
    justification: "Run 100% offline tinyasr WebAssembly speech recognition on microphone audio.",
  });
}

async function sendToActiveTab(message) {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (tab?.id) {
    chrome.tabs.sendMessage(tab.id, message).catch(() => {});
  }
}

chrome.commands.onCommand.addListener(async (command) => {
  if (command !== "toggle-dictation") return;
  await ensureOffscreenDocument();
  chrome.runtime.sendMessage({ target: "offscreen", type: "toggle" });
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (msg?.target === "background") {
    (async () => {
      if (msg.type === "start" || msg.type === "stop" || msg.type === "toggle" || msg.type === "cancel") {
        await ensureOffscreenDocument();
        chrome.runtime.sendMessage({ target: "offscreen", type: msg.type, lang: msg.lang });
      } else if (msg.type === "state" || msg.type === "partial" || msg.type === "completed" || msg.type === "error") {
        await sendToActiveTab(msg);
      }
      sendResponse({ ok: true });
    })();
    return true;
  }
});
