//! Tier 2 100% offline AI polish & Command Mode for Murmur.
//!
//! Architecture:
//! 1. **Zero-latency deterministic backtracking** (`apply_backtracking`): resolves common spoken
//!    self-corrections ("Tuesday, wait no, Wednesday" -> "Wednesday") even with no SLM loaded.
//! 2. **Strict localhost-only SLM runtime (`LocalOpenAiBackend`)**: connects to a local
//!    `llama-server` (`llama.cpp`), Ollama, or LM Studio endpoint on `127.0.0.1` / `localhost`
//!    (refuses non-loopback hosts so voice transcripts never leave the device).
//! 3. **Managed `llama-server` lifecycle (`ManagedLlamaServer`)**: spawns & cleanly stops a local
//!    `llama-server` process for a curated GGUF catalog (`Qwen3-0.6B`, `Qwen3-1.7B`, `Gemma-3-1B`).
//! 4. **Anti-hallucination guardrails**: strips `<think>` tags / chat preambles, validates length
//!    ratios and latency budgets, and falls back gracefully to Tier 1 output if anything diverges.

#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use murmur_postprocess::AppTone;
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum LlmError {
    #[error("refusing non-localhost endpoint for offline privacy: {0}")]
    NonLocalEndpoint(String),
    #[error("local SLM backend unavailable: {0}")]
    Unavailable(String),
    #[error("SLM inference failed: {0}")]
    Inference(String),
    #[error("i/o error: {0}")]
    Io(#[from] std::io::Error),
}

pub type Result<T> = std::result::Result<T, LlmError>;

/// Curated compact multilingual GGUF models suited for offline dictation polish & Command Mode.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SlmModelSpec {
    pub id: String,
    pub name: String,
    pub filename: String,
    pub approx_disk_mib: u32,
    pub approx_ram_mib: u32,
    pub recommended_for: String,
    pub download_url: String,
}

pub fn recommended_slm_catalog() -> Vec<SlmModelSpec> {
    vec![
        SlmModelSpec {
            id: "qwen3-0.6b-q4".into(),
            name: "Qwen3 0.6B Instruct (Q4_K_M)".into(),
            filename: "Qwen3-0.6B-Q4_K_M.gguf".into(),
            approx_disk_mib: 410,
            approx_ram_mib: 650,
            recommended_for: "Mobile & 8 GB laptops — fastest multilingual polish (100+ languages)".into(),
            download_url: "https://huggingface.co/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q4_K_M.gguf".into(),
        },
        SlmModelSpec {
            id: "gemma-3-1b-q4".into(),
            name: "Gemma 3 1B IT (Q4_K_M)".into(),
            filename: "gemma-3-1b-it-Q4_K_M.gguf".into(),
            approx_disk_mib: 710,
            approx_ram_mib: 1050,
            recommended_for: "Balanced prose cleanup & 140+ language coverage".into(),
            download_url: "https://huggingface.co/bartowski/google_gemma-3-1b-it-GGUF/resolve/main/google_gemma-3-1b-it-Q4_K_M.gguf".into(),
        },
        SlmModelSpec {
            id: "qwen3-1.7b-q4".into(),
            name: "Qwen3 1.7B Instruct (Q4_K_M)".into(),
            filename: "Qwen3-1.7B-Q4_K_M.gguf".into(),
            approx_disk_mib: 1120,
            approx_ram_mib: 1650,
            recommended_for: "Desktop flagship — strongest backtracking, tone styling & Command Mode".into(),
            download_url: "https://huggingface.co/Qwen/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf".into(),
        },
    ]
}

/// Configuration for Tier 2 offline polish & Command Mode.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PolishConfig {
    /// Master switch for Tier 2 local SLM rewriting.
    pub enabled: bool,
    /// Enable zero-latency deterministic backtracking even if SLM is disabled or offline.
    pub deterministic_backtracking: bool,
    /// Enable Command Mode when text is selected in the target app.
    pub command_mode_enabled: bool,
    /// Strictly localhost OpenAI-compatible chat completions base URL
    /// (e.g. `http://127.0.0.1:8090/v1` for `llama-server` or `http://127.0.0.1:11434/v1` for Ollama).
    pub endpoint_url: String,
    /// Model identifier sent to the local runtime (e.g. `qwen3:0.6b` or `local-gguf`).
    pub model_name: String,
    /// Hard latency budget in milliseconds before falling back cleanly to Tier 1 output.
    pub timeout_ms: u64,
}

impl Default for PolishConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            deterministic_backtracking: true,
            command_mode_enabled: true,
            endpoint_url: "http://127.0.0.1:8090/v1".to_string(),
            model_name: "local-gguf".to_string(),
            timeout_ms: 2_500,
        }
    }
}

/// Request sent to Tier 2 polishing.
#[derive(Clone, Debug)]
pub struct PolishRequest<'a> {
    pub text: &'a str,
    pub language: &'a str,
    pub tone: AppTone,
    pub selected_text: Option<&'a str>,
    pub window_title: Option<&'a str>,
    pub dictionary_terms: &'a [String],
}

/// Result of Tier 2 polishing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PolishResponse {
    pub text: String,
    pub used_slm: bool,
    pub command_mode: bool,
    pub backtracked: bool,
    pub latency_ms: u64,
    pub fallback_reason: Option<String>,
}

/// Trait implemented by any local on-device SLM runtime (`llama-server`, Ollama, MLX, LiteRT-LM, mock).
pub trait SlmBackend: Send + Sync {
    fn complete(&self, system_prompt: &str, user_prompt: &str, timeout: Duration) -> Result<String>;
}

/// Validate that an endpoint URL resolves strictly to local loopback so audio/transcripts never leave the machine.
pub fn validate_localhost_url(url: &str) -> Result<()> {
    let trimmed = url.trim().to_lowercase();
    let rest = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
        .ok_or_else(|| LlmError::NonLocalEndpoint(url.to_string()))?;
    let host_port = rest.split('/').next().unwrap_or("");
    let host = if host_port.starts_with('[') {
        host_port.split(']').next().unwrap_or("").trim_start_matches('[')
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    if matches!(host, "127.0.0.1" | "localhost" | "::1") {
        Ok(())
    } else {
        Err(LlmError::NonLocalEndpoint(url.to_string()))
    }
}

/// Localhost OpenAI-compatible backend (`llama-server`, Ollama, LM Studio, Apple MLX server).
#[derive(Clone, Debug)]
pub struct LocalOpenAiBackend {
    endpoint_url: String,
    model_name: String,
}

impl LocalOpenAiBackend {
    pub fn new(endpoint_url: impl Into<String>, model_name: impl Into<String>) -> Result<Self> {
        let endpoint_url = endpoint_url.into();
        validate_localhost_url(&endpoint_url)?;
        Ok(Self {
            endpoint_url,
            model_name: model_name.into(),
        })
    }
}

impl SlmBackend for LocalOpenAiBackend {
    #[cfg(feature = "local-http")]
    fn complete(&self, system_prompt: &str, user_prompt: &str, timeout: Duration) -> Result<String> {
        validate_localhost_url(&self.endpoint_url)?;
        let url = format!("{}/chat/completions", self.endpoint_url.trim_end_matches('/'));
        let body = serde_json::json!({
            "model": self.model_name,
            "temperature": 0.1,
            "max_tokens": 512,
            "stream": false,
            "messages": [
                { "role": "system", "content": system_prompt },
                { "role": "user", "content": user_prompt }
            ]
        });

        let agent = ureq::AgentBuilder::new().timeout(timeout).build();
        let resp = agent
            .post(&url)
            .send_json(body)
            .map_err(|e| LlmError::Unavailable(e.to_string()))?;

        let json: serde_json::Value = resp
            .into_json()
            .map_err(|e| LlmError::Inference(e.to_string()))?;

        json["choices"][0]["message"]["content"]
            .as_str()
            .map(|s| s.to_string())
            .ok_or_else(|| LlmError::Inference("missing choices[0].message.content in local SLM response".into()))
    }

    #[cfg(not(feature = "local-http"))]
    fn complete(&self, _system_prompt: &str, _user_prompt: &str, _timeout: Duration) -> Result<String> {
        Err(LlmError::Unavailable("murmur-llm built without `local-http` feature".into()))
    }
}

/// Optional lifecycle wrapper for spawning a local `llama-server` (`llama.cpp`) subprocess bound strictly to `127.0.0.1`.
pub struct ManagedLlamaServer {
    child: Mutex<Option<Child>>,
    port: u16,
}

impl ManagedLlamaServer {
    pub fn spawn(llama_server_bin: &Path, gguf_model: &Path, port: u16, threads: usize) -> Result<Self> {
        let child = Command::new(llama_server_bin)
            .args([
                "-m",
                &gguf_model.display().to_string(),
                "--host",
                "127.0.0.1",
                "--port",
                &port.to_string(),
                "-t",
                &threads.max(1).to_string(),
                "-c",
                "2048",
                "--no-webui",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;

        Ok(Self {
            child: Mutex::new(Some(child)),
            port,
        })
    }

    pub fn endpoint_url(&self) -> String {
        format!("http://127.0.0.1:{}/v1", self.port)
    }

    pub fn stop(&self) {
        if let Ok(mut guard) = self.child.lock() {
            if let Some(mut c) = guard.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
}

impl Drop for ManagedLlamaServer {
    fn drop(&mut self) {
        self.stop();
    }
}

/// High-level Tier 2 polisher combining fast deterministic backtracking + optional local SLM.
pub struct SmartPolisher {
    config: PolishConfig,
    backend: Option<Box<dyn SlmBackend>>,
}

impl SmartPolisher {
    pub fn new(config: PolishConfig) -> Self {
        let backend = if config.enabled {
            LocalOpenAiBackend::new(config.endpoint_url.clone(), config.model_name.clone())
                .ok()
                .map(|b| Box::new(b) as Box<dyn SlmBackend>)
        } else {
            None
        };
        Self { config, backend }
    }

    pub fn with_backend(config: PolishConfig, backend: Box<dyn SlmBackend>) -> Self {
        Self {
            config,
            backend: Some(backend),
        }
    }

    pub fn config(&self) -> &PolishConfig {
        &self.config
    }

    pub fn polish(&self, req: PolishRequest<'_>) -> PolishResponse {
        let t0 = Instant::now();
        let trimmed = req.text.trim();
        if trimmed.is_empty() {
            return PolishResponse {
                text: String::new(),
                used_slm: false,
                command_mode: false,
                backtracked: false,
                latency_ms: 0,
                fallback_reason: None,
            };
        }

        // Step 1: Deterministic mid-sentence backtracking (always fast, 0 ms).
        let (base_text, backtracked) = if self.config.deterministic_backtracking {
            apply_backtracking(trimmed)
        } else {
            (trimmed.to_string(), false)
        };

        let is_command_mode = self.config.command_mode_enabled
            && req.selected_text.is_some_and(|s| !s.trim().is_empty());

        if !self.config.enabled {
            return PolishResponse {
                text: base_text,
                used_slm: false,
                command_mode: false,
                backtracked,
                latency_ms: t0.elapsed().as_millis() as u64,
                fallback_reason: None,
            };
        }

        let Some(ref backend) = self.backend else {
            return PolishResponse {
                text: base_text,
                used_slm: false,
                command_mode: false,
                backtracked,
                latency_ms: t0.elapsed().as_millis() as u64,
                fallback_reason: Some("local SLM backend not configured".into()),
            };
        };

        let (sys, usr) = if is_command_mode {
            build_command_prompts(
                req.selected_text.unwrap_or(""),
                &base_text,
                req.language,
                req.tone,
            )
        } else {
            build_dictation_prompts(&base_text, req.language, req.tone, req.window_title, req.dictionary_terms)
        };

        let timeout = Duration::from_millis(self.config.timeout_ms.max(250));
        match backend.complete(&sys, &usr, timeout) {
            Ok(raw_out) => match sanitize_and_validate(&base_text, &raw_out, is_command_mode) {
                Ok(clean) => PolishResponse {
                    text: clean,
                    used_slm: true,
                    command_mode: is_command_mode,
                    backtracked,
                    latency_ms: t0.elapsed().as_millis() as u64,
                    fallback_reason: None,
                },
                Err(reason) => PolishResponse {
                    text: base_text,
                    used_slm: false,
                    command_mode: false,
                    backtracked,
                    latency_ms: t0.elapsed().as_millis() as u64,
                    fallback_reason: Some(reason),
                },
            },
            Err(e) => PolishResponse {
                text: base_text,
                used_slm: false,
                command_mode: false,
                backtracked,
                latency_ms: t0.elapsed().as_millis() as u64,
                fallback_reason: Some(e.to_string()),
            },
        }
    }
}

/// Resolve common spoken mid-sentence self-corrections deterministically in < 0.1 ms.
///
/// Examples:
/// - `"We should meet on Tuesday, wait no, Wednesday."` -> `"We should meet on Wednesday."`
/// - `"Send it to John, sorry, Sarah."` -> `"Send it to Sarah."`
/// - `"Book at 3pm, actually make that 4pm."` -> `"Book at 4pm."`
pub fn apply_backtracking(input: &str) -> (String, bool) {
    let mut cur = input.to_string();
    let mut changed = false;

    const CUES: &[&str] = &[
        "wait no",
        "no wait",
        "actually make that",
        "sorry make that",
        "i meant",
        "sorry",
        "wait",
    ];

    loop {
        let lower = cur.to_lowercase();
        let mut best_match: Option<(usize, usize)> = None;

        for &cue in CUES {
            if let Some((s, e)) = find_comma_or_pause_cue(&lower, cue) {
                if best_match.is_none_or(|(bs, _)| s < bs) {
                    best_match = Some((s, e));
                }
            }
        }

        let Some((cue_start, cue_end)) = best_match else {
            break;
        };

        let left_raw = cur[..cue_start].trim_end_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | '—' | '-'));
        let right_raw = cur[cue_end..].trim_start_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '—' | '-'));

        if left_raw.is_empty() || right_raw.is_empty() {
            break;
        }

        // Replace the trailing word (or 1–2 word target phrase) immediately before the cue.
        let right_first_tokens: Vec<&str> = right_raw.split_whitespace().take(3).collect();
        let drop_words = if right_first_tokens.len() >= 2
            && right_first_tokens[0].eq_ignore_ascii_case("at")
        {
            2
        } else {
            1
        };

        let mut left_words: Vec<&str> = left_raw.split_whitespace().collect();
        if left_words.is_empty() {
            break;
        }
        let remove_n = drop_words.min(left_words.len());
        left_words.truncate(left_words.len() - remove_n);

        let next = if left_words.is_empty() {
            right_raw.to_string()
        } else {
            format!("{} {}", left_words.join(" "), right_raw)
        };

        if next == cur {
            break;
        }
        cur = next;
        changed = true;
    }

    (cur, changed)
}

fn find_comma_or_pause_cue(lower: &str, cue: &str) -> Option<(usize, usize)> {
    let mut from = 0usize;
    while let Some(rel) = lower[from..].find(cue) {
        let s = from + rel;
        let e = s + cue.len();
        let left_slice = &lower[..s];
        let right_slice = &lower[e..];

        // Require a pause marker (comma/dash/period) before OR right after the cue to avoid false positives
        // in natural sentences like "I am sorry to hear that" or "Please wait for me".
        let left_has_pause = left_slice
            .trim_end()
            .chars()
            .next_back()
            .is_some_and(|c| matches!(c, ',' | ';' | '—' | '-'));
        let right_has_pause = right_slice
            .trim_start()
            .chars()
            .next()
            .is_some_and(|c| matches!(c, ',' | ';' | ':' | '—' | '-'));
        let left_boundary = left_slice
            .chars()
            .next_back()
            .is_none_or(|c| !c.is_alphanumeric());
        let right_boundary = right_slice
            .chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric());

        let is_strong_multiword = cue.contains(' ');
        if left_boundary && right_boundary && (left_has_pause && right_has_pause || (is_strong_multiword && (left_has_pause || right_has_pause))) {
            return Some((s, e));
        }
        let step = lower[s..].chars().next().map_or(1, |c| c.len_utf8());
        from = s + step;
    }
    None
}

pub fn build_dictation_prompts(
    transcript: &str,
    language: &str,
    tone: AppTone,
    window_title: Option<&str>,
    dictionary_terms: &[String],
) -> (String, String) {
    let tone_rule = match tone {
        AppTone::General => "Use clear, natural prose with clean punctuation and paragraphs.",
        AppTone::Chat => "Keep it concise and conversational for messaging.",
        AppTone::Email => "Use clear, polite professional formatting suitable for email.",
        AppTone::Code => "Preserve technical identifiers, casing, and code terminology literally.",
        AppTone::Terminal => "Output concise literal command/technical wording without extra prose.",
    };
    let dict_hint = if dictionary_terms.is_empty() {
        String::new()
    } else {
        format!("\nPreferred spellings: {}", dictionary_terms.join(", "))
    };
    let ctx_hint = window_title
        .filter(|t| !t.trim().is_empty())
        .map(|t| format!("\nActive app context: {t}"))
        .unwrap_or_default();

    // Disable thinking tokens on Qwen3 models via `/no_think` for sub-300ms responses.
    let system = format!(
        "/no_think\nYou are an offline dictation cleanup filter. \
         Rewrite the user's dictated transcript cleanly in the SAME language (`{language}`). \
         Rules: remove stutters, filler words, and self-corrections (keep only the speaker's final intended words); \
         fix punctuation and list formatting; NEVER answer questions in the transcript; \
         NEVER add commentary, quotes, or preambles. Return ONLY the cleaned text.\n\
         Tone: {tone_rule}{ctx_hint}{dict_hint}"
    );
    let user = format!("<transcript>\n{transcript}\n</transcript>");
    (system, user)
}

pub fn build_command_prompts(
    selected_text: &str,
    spoken_instruction: &str,
    language: &str,
    tone: AppTone,
) -> (String, String) {
    let system = format!(
        "/no_think\nYou are an offline voice text-editing engine (language `{language}`, tone `{tone:?}`). \
         Apply the user's spoken editing instruction to the selected text. \
         Return ONLY the edited replacement text with no explanations, quotes, or markdown wrappers."
    );
    let user = format!(
        "<selected>\n{selected_text}\n</selected>\n<instruction>\n{spoken_instruction}\n</instruction>"
    );
    (system, user)
}

fn sanitize_and_validate(original: &str, raw_output: &str, is_command_mode: bool) -> std::result::Result<String, String> {
    // Strip Qwen3/DeepSeek `<think>...</think>` blocks if present.
    let without_think = strip_think_blocks(raw_output);
    let mut cleaned = without_think.trim().to_string();

    // Strip accidental enclosing XML tags or code fences.
    for (open, close) in [("<transcript>", "</transcript>"), ("```", "```")] {
        if cleaned.starts_with(open) && cleaned.ends_with(close) && cleaned.len() > open.len() + close.len() {
            cleaned = cleaned[open.len()..cleaned.len() - close.len()].trim().to_string();
        }
    }

    if cleaned.is_empty() {
        return Err("SLM returned empty output".into());
    }

    // Reject common chatty assistant refusals/preambles.
    let lower = cleaned.to_lowercase();
    for bad_prefix in ["here is the cleaned", "here's the cleaned", "sure, here", "as an ai"] {
        if lower.starts_with(bad_prefix) {
            return Err(format!("SLM output violated no-preamble guardrail ({bad_prefix})"));
        }
    }

    if !is_command_mode {
        let orig_chars = original.chars().count().max(1) as f64;
        let new_chars = cleaned.chars().count() as f64;
        let ratio = new_chars / orig_chars;
        if !(0.20..=1.85).contains(&ratio) && (new_chars - orig_chars).abs() > 40.0 {
            return Err(format!("SLM length ratio {ratio:.2} out of safe bounds"));
        }
    }

    Ok(cleaned)
}

fn strip_think_blocks(s: &str) -> String {
    let mut out = s.to_string();
    while let Some(start) = out.find("<think>") {
        if let Some(end_rel) = out[start..].find("</think>") {
            out.replace_range(start..start + end_rel + "</think>".len(), "");
        } else {
            out.truncate(start);
            break;
        }
    }
    out
}

/// Helper locating local `.gguf` files inside `<cache_dir>/llm/`.
pub fn local_gguf_path(cache_dir: &Path, spec: &SlmModelSpec) -> PathBuf {
    cache_dir.join("llm").join(&spec.filename)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct MockSlm(String);
    impl SlmBackend for MockSlm {
        fn complete(&self, _sys: &str, _usr: &str, _timeout: Duration) -> Result<String> {
            Ok(self.0.clone())
        }
    }

    #[test]
    fn localhost_validation_blocks_remote_hosts() {
        assert!(validate_localhost_url("http://127.0.0.1:8090/v1").is_ok());
        assert!(validate_localhost_url("http://localhost:11434/v1").is_ok());
        assert!(validate_localhost_url("http://[::1]:8080/v1").is_ok());
        assert!(validate_localhost_url("https://api.openai.com/v1").is_err());
        assert!(validate_localhost_url("http://192.168.1.50:8080/v1").is_err());
    }

    #[test]
    fn deterministic_backtracking_fixes_mid_sentence_corrections() {
        let (out, changed) = apply_backtracking("We should meet on Tuesday, wait no, Wednesday.");
        assert!(changed);
        assert_eq!(out, "We should meet on Wednesday.");

        let (out2, changed2) = apply_backtracking("Send the invoice to John, sorry, Sarah.");
        assert!(changed2);
        assert_eq!(out2, "Send the invoice to Sarah.");

        // Natural non-backtracking sentence must stay untouched.
        let (safe, changed3) = apply_backtracking("I am sorry to hear about the delay.");
        assert!(!changed3);
        assert_eq!(safe, "I am sorry to hear about the delay.");
    }

    #[test]
    fn slm_polisher_strips_think_tags_and_enforces_guardrails() {
        let cfg = PolishConfig {
            enabled: true,
            ..Default::default()
        };
        let polisher = SmartPolisher::with_backend(
            cfg.clone(),
            Box::new(MockSlm("<think>checking</think>\nLet's ship Murmur tomorrow.".into())),
        );
        let res = polisher.polish(PolishRequest {
            text: "Let's ship murmur tomorrow.",
            language: "en",
            tone: AppTone::Chat,
            selected_text: None,
            window_title: Some("Slack"),
            dictionary_terms: &["Murmur".into()],
        });
        assert!(res.used_slm);
        assert_eq!(res.text, "Let's ship Murmur tomorrow.");

        // Preamble violation -> falls back cleanly to original text.
        let bad = SmartPolisher::with_backend(
            cfg,
            Box::new(MockSlm("Here is the cleaned text: hello".into())),
        );
        let res_bad = bad.polish(PolishRequest {
            text: "Hello world.",
            language: "en",
            tone: AppTone::General,
            selected_text: None,
            window_title: None,
            dictionary_terms: &[],
        });
        assert!(!res_bad.used_slm);
        assert!(res_bad.fallback_reason.is_some());
        assert_eq!(res_bad.text, "Hello world.");
    }

    #[test]
    fn command_mode_transforms_selected_text() {
        let cfg = PolishConfig {
            enabled: true,
            command_mode_enabled: true,
            ..Default::default()
        };
        let polisher = SmartPolisher::with_backend(
            cfg,
            Box::new(MockSlm("Please review the PR by Friday.".into())),
        );
        let res = polisher.polish(PolishRequest {
            text: "Make this more polite and concise",
            language: "en",
            tone: AppTone::Email,
            selected_text: Some("hey look at the pr before friday ok"),
            window_title: Some("Gmail"),
            dictionary_terms: &[],
        });
        assert!(res.used_slm);
        assert!(res.command_mode);
        assert_eq!(res.text, "Please review the PR by Friday.");
    }
}
