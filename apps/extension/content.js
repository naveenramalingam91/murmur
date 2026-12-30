// Murmur Browser Extension Content Script — injects floating pill and inserts clean text
// into any <input>, <textarea>, or [contenteditable] (Gmail, Docs, Slack Web, ChatGPT, Notion, ChromeOS).

(() => {
  let pillEl = null;
  let previewEl = null;
  let langEl = null;
  let lastEditable = null;

  document.addEventListener("focusin", (ev) => {
    const el = ev.target;
    if (isEditable(el)) lastEditable = el;
  });

  function isEditable(el) {
    if (!el || !(el instanceof HTMLElement)) return false;
    if (el.isContentEditable) return true;
    const tag = el.tagName;
    if (tag === "TEXTAREA") return true;
    if (tag === "INPUT") {
      const t = (el.getAttribute("type") || "text").toLowerCase();
      return ["text", "search", "email", "url", "tel"].includes(t);
    }
    return false;
  }

  function ensurePill() {
    if (pillEl) return;
    pillEl = document.createElement("div");
    pillEl.id = "murmur-ext-pill";
    pillEl.innerHTML = `
      <span class="murmur-dot"></span>
      <span class="murmur-lang">AUTO</span>
      <span class="murmur-preview">Listening offline…</span>
      <button class="murmur-stop" type="button">Insert</button>
      <button class="murmur-cancel" type="button">×</button>
    `;
    previewEl = pillEl.querySelector(".murmur-preview");
    langEl = pillEl.querySelector(".murmur-lang");
    pillEl.querySelector(".murmur-stop").addEventListener("click", () => {
      chrome.runtime.sendMessage({ target: "background", type: "stop" });
    });
    pillEl.querySelector(".murmur-cancel").addEventListener("click", () => {
      chrome.runtime.sendMessage({ target: "background", type: "cancel" });
    });
    document.documentElement.appendChild(pillEl);
  }

  function insertTextAtCursor(text) {
    if (!text) return;
    const target = isEditable(document.activeElement) ? document.activeElement : lastEditable;
    if (!target) {
      navigator.clipboard?.writeText(text).catch(() => {});
      return;
    }
    target.focus();

    if (target.tagName === "INPUT" || target.tagName === "TEXTAREA") {
      const start = target.selectionStart ?? target.value.length;
      const end = target.selectionEnd ?? target.value.length;
      target.setRangeText(text, start, end, "end");
      target.dispatchEvent(new Event("input", { bubbles: true }));
      return;
    }

    // Contenteditable editors (Gmail, Slack, Notion, ChatGPT)
    if (!document.execCommand("insertText", false, text)) {
      const sel = window.getSelection();
      if (sel && sel.rangeCount > 0) {
        const range = sel.getRangeAt(0);
        range.deleteContents();
        range.insertNode(document.createTextNode(text));
        range.collapse(false);
      }
    }
  }

  chrome.runtime.onMessage.addListener((msg) => {
    ensurePill();
    if (msg.type === "state") {
      if (msg.language) langEl.textContent = msg.language;
      if (msg.state === "listening") {
        previewEl.textContent = "Listening offline…";
        pillEl.classList.add("visible");
      } else if (msg.state === "finalizing") {
        previewEl.textContent = "Finishing…";
      } else {
        pillEl.classList.remove("visible");
      }
    } else if (msg.type === "partial") {
      if (msg.text) previewEl.textContent = msg.text;
    } else if (msg.type === "completed") {
      pillEl.classList.remove("visible");
      chrome.storage.local.get(["murmurSettings"], (res) => {
        const prefs = res.murmurSettings || {};
        const cleaned = globalThis.MurmurPostprocess
          ? globalThis.MurmurPostprocess.cleanTranscript(msg.rawText, {
              language: msg.language,
              removeFillers: prefs.removeFillers !== false,
              collapseStutters: prefs.collapseStutters !== false,
              enableVoiceCommands: prefs.enableVoiceCommands !== false,
              dictionary: prefs.dictionary || [],
              snippets: prefs.snippets || [],
            })
          : msg.rawText;
        insertTextAtCursor(cleaned);
      });
    } else if (msg.type === "error") {
      previewEl.textContent = msg.message || "Error";
      pillEl.classList.add("visible");
      setTimeout(() => pillEl.classList.remove("visible"), 3000);
    }
  });
})();
