// Murmur MV3 Offscreen Audio + tinyasr WebAssembly Engine
// Loads tinyasr.wasm (with relaxed-SIMD auto-selection) + IndexedDB model caching so all
// transcription runs 100% locally inside the browser or Chromebook.

const DB_NAME = "murmur-models-v1";
const STORE_NAME = "blobs";

let wasmExports = null;
let wasmMem = null;
let vadBytes = null;
let paraBytes = null;
const loadedModels = new Map(); // file -> tinyasr_models ptr
let manifest = null;

let activeSessionPtr = 0;
let activeLang = "en";
let activeStream = null;
let activeAudioCtx = null;
let committedText = [];

function openDb() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(STORE_NAME);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

async function idbGet(key) {
  const db = await openDb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE_NAME, "readonly");
    const req = tx.objectStore(STORE_NAME).get(key);
    req.onsuccess = () => resolve(req.result || null);
    req.onerror = () => reject(req.error);
  });
}

async function idbPut(key, val) {
  const db = await openDb();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE_NAME, "readwrite");
    tx.objectStore(STORE_NAME).put(val, key);
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

async function gunzip(buf) {
  const b = new Uint8Array(buf, 0, Math.min(2, buf.byteLength));
  if (b[0] !== 0x1f || b[1] !== 0x8b) return new Uint8Array(buf);
  const unpacked = await new Response(new Blob([buf]).stream().pipeThrough(new DecompressionStream("gzip"))).arrayBuffer();
  return new Uint8Array(unpacked);
}

function readCStr(ptr) {
  if (!ptr) return "";
  const u8 = new Uint8Array(wasmMem.buffer);
  let end = ptr;
  while (u8[end]) end++;
  return new TextDecoder().decode(u8.subarray(ptr, end));
}

function allocBytes(bytes) {
  const p = wasmExports.tinyasr_alloc(bytes.length);
  new Uint8Array(wasmMem.buffer, p, bytes.length).set(bytes);
  return [p, bytes.length];
}

function allocCStr(s) {
  return allocBytes(new TextEncoder().encode(s + "\0"));
}

async function bootWasm() {
  if (wasmExports) return;
  manifest = await fetch(chrome.runtime.getURL("models/manifest.json")).then((r) => r.json());

  let wasmBytes = null;
  try {
    const relaxed = await fetch(chrome.runtime.getURL("wasm/tinyasr-relaxed.wasm")).then((r) => r.arrayBuffer());
    if (WebAssembly.validate(relaxed)) wasmBytes = relaxed;
  } catch {}
  if (!wasmBytes) {
    wasmBytes = await fetch(chrome.runtime.getURL("wasm/tinyasr.wasm")).then((r) => r.arrayBuffer());
  }

  const mod = await WebAssembly.compile(wasmBytes);
  const inst = await WebAssembly.instantiate(mod, { env: { now: () => performance.now() / 1000 } });
  wasmExports = inst.exports;
  wasmMem = wasmExports.memory;

  vadBytes = await fetch(chrome.runtime.getURL("models/silero_vad.onnx.gz"))
    .then((r) => r.arrayBuffer())
    .then(gunzip);
  try {
    paraBytes = await fetch(chrome.runtime.getURL("models/tinypar.tpar.gz"))
      .then((r) => r.arrayBuffer())
      .then(gunzip);
  } catch {
    paraBytes = null;
  }
}

async function ensurePackLoaded(langCode) {
  await bootWasm();
  const route = manifest.language_routing[(langCode || "en").toLowerCase()] || manifest.language_routing.en;
  const pack = manifest.packs.find((p) => p.id === route.pack_id);
  if (loadedModels.has(pack.file)) {
    return { modelPtr: loadedModels.get(pack.file), code: route.code };
  }

  let raw = await idbGet(pack.file);
  if (!raw) {
    const url = `${manifest.default_base_url}/${pack.gz_file}`;
    emit({ type: "partial", text: `Downloading ${pack.name} (${(pack.gz_bytes / 1e6).toFixed(1)} MB)…` });
    const resp = await fetch(url);
    if (!resp.ok) throw new Error(`Failed to fetch ${pack.gz_file}: ${resp.status}`);
    raw = await gunzip(await resp.arrayBuffer());
    await idbPut(pack.file, raw);
  }

  const [ap, an] = allocBytes(raw);
  const [vp, vn] = allocBytes(vadBytes);
  const errPtr = wasmExports.tinyasr_alloc(256);
  const mPtr = wasmExports.tinyasr_load(ap, an, vp, vn, errPtr, 256);
  wasmExports.tinyasr_dealloc(ap, an);
  wasmExports.tinyasr_dealloc(vp, vn);
  const errText = readCStr(errPtr);
  wasmExports.tinyasr_dealloc(errPtr, 256);
  if (!mPtr) throw new Error(errText || `Failed to load ${pack.file}`);

  if (paraBytes) {
    const [pp, pn] = allocBytes(paraBytes);
    const pe = wasmExports.tinyasr_alloc(256);
    wasmExports.tinyasr_set_para(mPtr, pp, pn, pe, 256);
    wasmExports.tinyasr_dealloc(pp, pn);
    wasmExports.tinyasr_dealloc(pe, 256);
  }

  loadedModels.set(pack.file, mPtr);
  return { modelPtr: mPtr, code: route.code };
}

function emit(payload) {
  if (typeof globalThis.__murmurEmitFromOffscreen === "function") {
    globalThis.__murmurEmitFromOffscreen(payload);
    return;
  }
  chrome.runtime.sendMessage({ target: "background", ...payload }).catch(() => {});
}

function formatWords(ws) {
  return ws
    .map((w, i) => (w.text === "\n" || w.text === "\n\n" ? w.text : (i && !w.join ? " " : "") + w.text))
    .join("");
}

function handleEventsJson(jsonStr) {
  const events = JSON.parse(jsonStr || "[]");
  for (const ev of events) {
    if (ev.type === "commit") {
      committedText.push(...ev.words);
    } else if (ev.type === "replace") {
      committedText = ev.words;
    } else if (ev.type === "partial") {
      const live = [formatWords(committedText), formatWords(ev.open || []), formatWords(ev.tail || [])]
        .filter(Boolean)
        .join(" ")
        .trim();
      if (live) emit({ type: "partial", text: live });
    }
  }
}

async function startDictation(requestedLang) {
  if (activeSessionPtr) return;
  try {
    const stored = await chrome.storage.local.get(["murmurSettings"]);
    const lang = requestedLang || stored.murmurSettings?.language || "en";
    emit({ type: "state", state: "listening", language: lang });

    const { modelPtr, code } = await ensurePackLoaded(lang);
    activeLang = code;
    committedText = [];

    const [lp, ln] = allocCStr(code);
    const errPtr = wasmExports.tinyasr_alloc(512);
    const sPtr = wasmExports.tinyasr_session_new(modelPtr, lp, wasmExports.tinyasr_clock(), 1, 0, errPtr, 512);
    wasmExports.tinyasr_dealloc(lp, ln);
    const errMsg = readCStr(errPtr);
    wasmExports.tinyasr_dealloc(errPtr, 512);
    if (!sPtr) throw new Error(errMsg || "Could not start WASM session");
    activeSessionPtr = sPtr;

    activeStream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, sampleRate: 16000 } });
    activeAudioCtx = new AudioContext({ sampleRate: 16000 });
    const src = activeAudioCtx.createMediaStreamSource(activeStream);
    const proc = activeAudioCtx.createScriptProcessor(2048, 1, 1);
    proc.onaudioprocess = (ev) => {
      if (!activeSessionPtr) return;
      const pcm = ev.inputBuffer.getChannelData(0);
      const ptr = wasmExports.tinyasr_alloc(pcm.length * 4);
      new Float32Array(wasmMem.buffer, ptr, pcm.length).set(pcm);
      const resPtr = wasmExports.tinyasr_session_push(activeSessionPtr, ptr, pcm.length);
      wasmExports.tinyasr_dealloc(ptr, pcm.length * 4);
      handleEventsJson(readCStr(resPtr));
    };
    src.connect(proc);
    proc.connect(activeAudioCtx.destination);
    emit({ type: "state", state: "listening", language: activeLang });
  } catch (err) {
    cleanupMic();
    emit({ type: "error", message: String(err.message || err) });
  }
}

function cleanupMic() {
  if (activeStream) {
    activeStream.getTracks().forEach((t) => t.stop());
    activeStream = null;
  }
  if (activeAudioCtx) {
    activeAudioCtx.close().catch(() => {});
    activeAudioCtx = null;
  }
}

function stopDictation() {
  cleanupMic();
  if (!activeSessionPtr) return;
  emit({ type: "state", state: "finalizing", language: activeLang });
  const resPtr = wasmExports.tinyasr_session_finish(activeSessionPtr);
  handleEventsJson(readCStr(resPtr));
  wasmExports.tinyasr_session_free(activeSessionPtr);
  activeSessionPtr = 0;

  const rawText = formatWords(committedText).trim();
  emit({ type: "completed", rawText, language: activeLang });
  emit({ type: "state", state: "idle", language: activeLang });
}

function cancelDictation() {
  cleanupMic();
  if (activeSessionPtr) {
    wasmExports.tinyasr_session_free(activeSessionPtr);
    activeSessionPtr = 0;
  }
  committedText = [];
  emit({ type: "state", state: "idle", language: activeLang });
}

function handleOffscreenCommand(msg) {
  if (!msg) return;
  if (msg.type === "start") startDictation(msg.lang);
  else if (msg.type === "stop") stopDictation();
  else if (msg.type === "cancel") cancelDictation();
  else if (msg.type === "toggle") {
    if (activeSessionPtr) stopDictation();
    else startDictation(msg.lang);
  }
}

globalThis.__murmurHandleOffscreen = handleOffscreenCommand;

chrome.runtime.onMessage.addListener((msg) => {
  if (msg?.target !== "offscreen") return;
  handleOffscreenCommand(msg);
});
