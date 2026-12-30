// Murmur Manifest V3 Background Script
// Supports both Chromium (Offscreen Document) and Firefox (in-process MV3 background scripts).

async function ensureOffscreenDocument() {
  if (!chrome.offscreen?.createDocument) return;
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

async function dispatchToOffscreen(msg) {
  if (typeof globalThis.__murmurHandleOffscreen === "function") {
    globalThis.__murmurHandleOffscreen(msg);
    return;
  }
  await ensureOffscreenDocument();
  chrome.runtime.sendMessage({ target: "offscreen", ...msg });
}

// Direct hook used when offscreen.js shares the Firefox MV3 background page.
globalThis.__murmurEmitFromOffscreen = (payload) => {
  sendToActiveTab(payload);
};

chrome.commands.onCommand.addListener(async (command) => {
  if (command !== "toggle-dictation") return;
  await dispatchToOffscreen({ type: "toggle" });
});

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (msg?.target === "background") {
    (async () => {
      if (msg.type === "start" || msg.type === "stop" || msg.type === "toggle" || msg.type === "cancel") {
        await dispatchToOffscreen({ type: msg.type, lang: msg.lang });
      } else if (msg.type === "state" || msg.type === "partial" || msg.type === "completed" || msg.type === "error") {
        await sendToActiveTab(msg);
      }
      sendResponse({ ok: true });
    })();
    return true;
  }
});
