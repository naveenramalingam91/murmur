/**
 * Murmur Browser Extension — Tier 1 deterministic offline post-processing (JS mirror of murmur-postprocess).
 * Runs in < 1 ms in the content/offscreen script with zero external requests.
 */
(() => {
  const FILLERS = {
    en: new Set(["um", "umm", "uh", "uhh", "erm", "er", "hmm", "hmmm"]),
    fr: new Set(["euh", "heu", "ben", "bah", "hm", "hmm"]),
    de: new Set(["äh", "ähm", "öhm", "hmm"]),
    es: new Set(["eh", "em", "este", "hmm"]),
    ru: new Set(["ээ", "мм", "нуу"]),
  };

  function stripEdgePunct(token) {
    return token.replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, "");
  }

  function capitalizeFirst(s) {
    return s.replace(/(\p{L})/u, (m) => m.toUpperCase());
  }

  function cleanTranscript(rawText, opts = {}) {
    let text = String(rawText || "").trim();
    if (!text) return "";

    const langBase = String(opts.language || "en").split(/[-_]/)[0].toLowerCase();
    const snippets = Array.isArray(opts.snippets) ? opts.snippets : [];
    const dictionary = Array.isArray(opts.dictionary) ? opts.dictionary : [];

    // 1. Exact utterance snippet match
    const normWhole = text
      .split(/\s+/)
      .map((w) => stripEdgePunct(w).toLowerCase())
      .filter(Boolean)
      .join(" ");
    for (const s of snippets) {
      const trig = String(s.trigger || "")
        .split(/\s+/)
        .map((w) => stripEdgePunct(w).toLowerCase())
        .filter(Boolean)
        .join(" ");
      if (trig && trig === normWhole) return String(s.expansion || "");
    }

    // 2. Spoken formatting commands
    if (opts.enableVoiceCommands !== false) {
      text = text
        .replace(/\bnew paragraph\b[.,;:]*/gi, "\n\n")
        .replace(/\bnew line\b[.,;:]*/gi, "\n")
        .replace(/\bbullet point\b[.,;:]*/gi, "\n- ")
        .replace(/\n\s*\n-\s/g, "\n- ");
    }

    // 3. Filler removal & stutter collapse
    if (opts.removeFillers !== false) {
      const fillerSet = FILLERS[langBase] || FILLERS.en;
      const lines = text.split("\n").map((line) => {
        const kept = [];
        let capNext = false;
        for (const tok of line.split(/\s+/).filter(Boolean)) {
          const core = stripEdgePunct(tok).toLowerCase();
          if (core && fillerSet.has(core)) {
            if (/^\p{Lu}/u.test(tok) && kept.length === 0) capNext = true;
            if (tok.endsWith(",") && kept.length && kept[kept.length - 1].endsWith(",")) {
              kept[kept.length - 1] = kept[kept.length - 1].slice(0, -1);
            }
            continue;
          }
          let out = capNext ? capitalizeFirst(tok) : tok;
          capNext = false;
          if (
            opts.collapseStutters !== false &&
            kept.length > 0 &&
            !/[.!?;:]$/.test(kept[kept.length - 1]) &&
            stripEdgePunct(kept[kept.length - 1]).toLowerCase() === core &&
            /^\p{L}+$/u.test(core)
          ) {
            kept[kept.length - 1] = /^\p{Lu}/u.test(kept[kept.length - 1]) ? capitalizeFirst(out) : out;
            continue;
          }
          kept.push(out);
        }
        return kept.join(" ");
      });
      text = lines.join("\n");
    }

    // 4. Dictionary canonicalization & inline snippets
    for (const d of dictionary) {
      const terms = [d.canonical, ...(d.aliases || [])].filter(Boolean);
      for (const t of terms) {
        const esc = t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        text = text.replace(new RegExp(`\\b${esc}\\b`, "gi"), d.canonical);
      }
    }
    for (const s of snippets) {
      if (s.exact) continue;
      const esc = String(s.trigger || "").replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
      if (esc) text = text.replace(new RegExp(`\\b${esc}\\b`, "gi"), String(s.expansion || ""));
    }

    return text
      .replace(/[ \t]+([,.!?;:])/g, "$1")
      .replace(/[ \t]{2,}/g, " ")
      .replace(/^[,;:\s]+/, "")
      .trim();
  }

  globalThis.MurmurPostprocess = { cleanTranscript };
})();
