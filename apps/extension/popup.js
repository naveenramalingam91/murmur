(async () => {
  const langSelect = document.getElementById("lang");
  const fillersEl = document.getElementById("fillers");
  const commandsEl = document.getElementById("commands");
  const toggleBtn = document.getElementById("toggleBtn");

  const manifest = await fetch(chrome.runtime.getURL("models/manifest.json")).then((r) => r.json());
  const stored = await chrome.storage.local.get(["murmurSettings"]);
  const prefs = stored.murmurSettings || {
    language: "en",
    removeFillers: true,
    collapseStutters: true,
    enableVoiceCommands: true,
  };

  for (const pack of manifest.packs) {
    for (const code of pack.primary_languages) {
      const opt = document.createElement("option");
      opt.value = code;
      opt.textContent = `${manifest.language_names[code] || code} (${code})`;
      langSelect.appendChild(opt);
    }
  }
  langSelect.value = prefs.language || "en";
  fillersEl.checked = prefs.removeFillers !== false;
  commandsEl.checked = prefs.enableVoiceCommands !== false;

  async function save() {
    await chrome.storage.local.set({
      murmurSettings: {
        ...prefs,
        language: langSelect.value,
        removeFillers: fillersEl.checked,
        collapseStutters: fillersEl.checked,
        enableVoiceCommands: commandsEl.checked,
      },
    });
  }

  langSelect.addEventListener("change", save);
  fillersEl.addEventListener("change", save);
  commandsEl.addEventListener("change", save);

  toggleBtn.addEventListener("click", async () => {
    await save();
    chrome.runtime.sendMessage({ target: "background", type: "toggle", lang: langSelect.value });
    window.close();
  });
})();
