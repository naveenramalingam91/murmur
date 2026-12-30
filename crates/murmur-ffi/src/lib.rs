//! UniFFI mobile FFI facade for Murmur (Android Kotlin JNI + iOS/iPadOS Swift XCFramework).
//!
//! Includes Android big-core CPU affinity pinning (reading `/sys/devices/system/cpu/cpu*/cpu_capacity`,
//! matching `tinyasr.h`) and clean memory eviction (`unload_models_from_ram`) for mobile memory pressure.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use murmur_engine::{
    DictationContext, DictationEvent, DictationOutput, LanguageMode, LiveDictationHandle, MurmurConfig, MurmurEngine,
};
use murmur_models::PackInstallStatus;
use murmur_postprocess::{AppTone, DictionaryEntry, SnippetMatchMode, VoiceSnippet};
use thiserror::Error;

uniffi::setup_scaffolding!();

#[derive(Debug, Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum MurmurFfiError {
    #[error("{0}")]
    Message(String),
}

impl From<murmur_engine::EngineError> for MurmurFfiError {
    fn from(e: murmur_engine::EngineError) -> Self {
        Self::Message(e.to_string())
    }
}

impl From<murmur_models::ModelError> for MurmurFfiError {
    fn from(e: murmur_models::ModelError) -> Self {
        Self::Message(e.to_string())
    }
}

impl From<murmur_store::StoreError> for MurmurFfiError {
    fn from(e: murmur_store::StoreError) -> Self {
        Self::Message(e.to_string())
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiDictationContext {
    pub app_id: Option<String>,
    pub window_title: Option<String>,
    pub surrounding_text: Option<String>,
    pub selected_text: Option<String>,
    pub raw_mode: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiModelPack {
    pub id: String,
    pub name: String,
    pub format: String,
    pub languages: Vec<String>,
    pub gz_bytes: u64,
    pub raw_bytes: u64,
    pub approx_ram_mib: u32,
    /// `"installed"`, `"seeded_offline"`, or `"not_installed"`
    pub status: String,
    pub loaded_in_ram: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiDictationOutput {
    pub raw_text: String,
    pub clean_text: String,
    pub language: String,
    pub pack_id: String,
    pub duration_ms: u64,
    pub asr_ms: u64,
    pub postprocess_ms: u64,
    pub language_switched: bool,
    pub used_slm: bool,
    pub command_mode: bool,
}

impl From<DictationOutput> for FfiDictationOutput {
    fn from(o: DictationOutput) -> Self {
        Self {
            raw_text: o.raw_text,
            clean_text: o.clean_text,
            language: o.language,
            pack_id: o.pack_id,
            duration_ms: o.duration_ms,
            asr_ms: o.asr_ms,
            postprocess_ms: o.postprocess_ms,
            language_switched: o.language_switched,
            used_slm: o.used_slm,
            command_mode: o.command_mode,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiDictionaryEntry {
    pub canonical: String,
    pub aliases: Vec<String>,
    pub language: Option<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiVoiceSnippet {
    pub trigger: String,
    pub expansion: String,
    pub exact_utterance: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiHistoryRecord {
    pub id: i64,
    pub created_at_ms: i64,
    pub duration_ms: i64,
    pub language: String,
    pub clean_text: String,
    pub word_count: i64,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct FfiUsageStats {
    pub total_dictations: i64,
    pub total_words: i64,
    pub total_duration_ms: i64,
    pub average_wpm: f64,
}

/// Callback interface implemented natively in Kotlin (Android) and Swift (iOS).
#[uniffi::export(callback_interface)]
pub trait FfiDictationListener: Send + Sync {
    fn on_state(&self, state: String, language: Option<String>, pack_id: Option<String>);
    fn on_audio_level(&self, normalized: f32, dbfs: f32);
    fn on_partial(&self, committed: String, open: String, tail: String);
    fn on_language_switched(&self, from_lang: String, to_lang: String, confidence: f32);
    fn on_completed(&self, output: FfiDictationOutput);
    fn on_error(&self, message: String);
}

/// Active live dictation session handle exposed to Kotlin / Swift audio capture callbacks.
#[derive(uniffi::Object)]
pub struct FfiLiveSession {
    handle: Mutex<Option<LiveDictationHandle>>,
}

#[uniffi::export]
impl FfiLiveSession {
    /// Push signed 16-bit PCM audio frames (standard Android `AudioRecord` / iOS `AVAudioPCMBuffer`).
    pub fn push_i16(&self, samples: Vec<i16>) -> Result<(), MurmurFfiError> {
        let guard = self.handle.lock().unwrap();
        if let Some(ref h) = *guard {
            h.push_i16(&samples)?;
        }
        Ok(())
    }

    /// Push normalized `[-1.0, 1.0]` mono/interleaved float PCM frames.
    pub fn push_f32(&self, samples: Vec<f32>) -> Result<(), MurmurFfiError> {
        let guard = self.handle.lock().unwrap();
        if let Some(ref h) = *guard {
            h.push_f32(&samples)?;
        }
        Ok(())
    }

    /// Finish recording, run second-pass full-context decode + Tier 1/2 cleanup, and return clean text.
    pub fn finish(&self) -> Result<FfiDictationOutput, MurmurFfiError> {
        let handle = self
            .handle
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| MurmurFfiError::Message("session already finished".into()))?;
        let out = handle.finish()?;
        Ok(out.into())
    }

    /// Cancel dictation immediately without saving to history.
    pub fn cancel(&self) {
        if let Some(h) = self.handle.lock().unwrap().take() {
            h.cancel();
        }
    }
}

/// Primary Murmur engine object instantiated once per mobile process (Android Application / iOS Container App).
#[derive(uniffi::Object)]
pub struct MurmurMobileEngine {
    engine: Arc<MurmurEngine>,
}

#[uniffi::export]
impl MurmurMobileEngine {
    #[uniffi::constructor]
    pub fn new(
        cache_dir: String,
        db_path: String,
        seed_dir: Option<String>,
        max_loaded_models: u32,
        low_cpu: bool,
        allow_download: bool,
    ) -> Result<Arc<Self>, MurmurFfiError> {
        // Pin inference thread to prime/big cores on Android/Linux (per tinyasr.h recommendation).
        let big_cores = pin_to_big_cores();
        let mut cfg = MurmurConfig::new(PathBuf::from(cache_dir));
        cfg.db_path = Some(PathBuf::from(db_path));
        if let Some(seed) = seed_dir.filter(|s| !s.trim().is_empty()) {
            cfg.seed_dirs.push(PathBuf::from(seed));
        }
        cfg.max_loaded_models = (max_loaded_models as usize).max(1);
        cfg.low_cpu = low_cpu;
        cfg.allow_model_download = allow_download;
        if big_cores > 0 {
            cfg.threads = big_cores.min(4);
        }

        let engine = Arc::new(MurmurEngine::new(cfg)?);
        Ok(Arc::new(Self { engine }))
    }

    pub fn set_language_mode(&self, auto_detect: bool, fixed_language: String, candidates: Vec<String>) {
        self.engine.update_config(|cfg| {
            cfg.language_mode = if auto_detect {
                LanguageMode::Auto { candidates }
            } else {
                LanguageMode::Fixed {
                    language: fixed_language,
                }
            };
        });
    }

    pub fn set_cleanup_options(
        &self,
        remove_fillers: bool,
        collapse_stutters: bool,
        enable_voice_commands: bool,
        chat_drop_trailing_period: bool,
    ) {
        self.engine.update_config(|cfg| {
            cfg.cleanup.remove_fillers = remove_fillers;
            cfg.cleanup.collapse_stutters = collapse_stutters;
            cfg.cleanup.enable_voice_commands = enable_voice_commands;
            cfg.cleanup.chat_drop_trailing_period = chat_drop_trailing_period;
        });
    }

    pub fn list_models(&self) -> Vec<FfiModelPack> {
        let manifest = self.engine.manifest();
        let store = self.engine.models().store();
        let loaded = self.engine.models().loaded_pack_ids();

        manifest
            .packs
            .iter()
            .map(|p| {
                let status = match store.pack_status(&p.id).unwrap_or(PackInstallStatus::NotInstalled) {
                    PackInstallStatus::Installed => "installed",
                    PackInstallStatus::SeededOffline => "seeded_offline",
                    PackInstallStatus::NotInstalled => "not_installed",
                };
                FfiModelPack {
                    id: p.id.clone(),
                    name: p.name.clone(),
                    format: p.format.clone(),
                    languages: p.languages.clone(),
                    gz_bytes: p.gz_bytes,
                    raw_bytes: p.raw_bytes,
                    approx_ram_mib: p.approx_ram_mib,
                    status: status.to_string(),
                    loaded_in_ram: loaded.iter().any(|id| id == &p.id),
                }
            })
            .collect()
    }

    pub fn prepare_model(&self, pack_or_lang: String) -> Result<String, MurmurFfiError> {
        let manifest = self.engine.manifest();
        let pack_id = if manifest.pack(&pack_or_lang).is_some() {
            pack_or_lang
        } else if let Some(r) = manifest.resolve_language(&pack_or_lang) {
            r.pack_id
        } else {
            return Err(MurmurFfiError::Message(format!("unknown pack or language: {pack_or_lang}")));
        };
        let store = self.engine.models().store();
        store.ensure_core_assets(None)?;
        let path = store.ensure_pack(&pack_id, None)?;
        Ok(path.display().to_string())
    }

    pub fn delete_model(&self, pack_id: String) -> Result<bool, MurmurFfiError> {
        self.engine.models().unload_all();
        Ok(self.engine.models().store().delete_pack(&pack_id)?)
    }

    /// Evict cached ASR & LID models from RAM (call on Android `onTrimMemory` or iOS memory warnings).
    pub fn unload_models_from_ram(&self) {
        self.engine.models().unload_all();
    }

    pub fn start_session(
        &self,
        context: FfiDictationContext,
        sample_rate: u32,
        channels: u32,
        listener: Option<Box<dyn FfiDictationListener>>,
    ) -> Result<Arc<FfiLiveSession>, MurmurFfiError> {
        let inferred_tone = AppTone::infer_from_app(context.app_id.as_deref(), context.window_title.as_deref());
        let ctx = DictationContext {
            app_id: context.app_id,
            window_title: context.window_title,
            surrounding_text: context.surrounding_text,
            selected_text: context.selected_text,
            tone_override: Some(inferred_tone),
            extra_bias_phrases: Vec::new(),
            language_override: None,
            raw_mode: context.raw_mode,
        };

        let cb = listener.map(|l| {
            let shared: Arc<dyn FfiDictationListener> = Arc::from(l);
            Arc::new(move |ev: DictationEvent| match ev {
                DictationEvent::Listening { language, pack_id } => {
                    shared.on_state("listening".into(), Some(language), Some(pack_id));
                }
                DictationEvent::AudioLevel { normalized, dbfs, .. } => {
                    shared.on_audio_level(normalized, dbfs);
                }
                DictationEvent::Partial { committed, open, tail } => {
                    shared.on_partial(committed, open, tail);
                }
                DictationEvent::LanguageSwitched {
                    from,
                    to,
                    confidence,
                    ..
                } => {
                    shared.on_language_switched(from, to, confidence);
                }
                DictationEvent::Completed(out) => {
                    shared.on_completed(out.into());
                }
                DictationEvent::Error { message } => {
                    shared.on_error(message);
                }
                DictationEvent::Eou { .. } => {}
            }) as murmur_engine::EventCallback
        });

        let handle = self
            .engine
            .start_session(ctx, sample_rate, channels.max(1) as usize, cb)?;
        Ok(Arc::new(FfiLiveSession {
            handle: Mutex::new(Some(handle)),
        }))
    }

    pub fn transcribe_wav(
        &self,
        wav_path: String,
        context: FfiDictationContext,
    ) -> Result<FfiDictationOutput, MurmurFfiError> {
        let ctx = DictationContext {
            app_id: context.app_id,
            window_title: context.window_title,
            surrounding_text: context.surrounding_text,
            selected_text: context.selected_text,
            tone_override: None,
            extra_bias_phrases: Vec::new(),
            language_override: None,
            raw_mode: context.raw_mode,
        };
        Ok(self.engine.transcribe_wav_file(wav_path, ctx)?.into())
    }

    pub fn list_dictionary(&self) -> Result<Vec<FfiDictionaryEntry>, MurmurFfiError> {
        Ok(self
            .engine
            .store()
            .list_dictionary()?
            .into_iter()
            .map(|e| FfiDictionaryEntry {
                canonical: e.canonical,
                aliases: e.aliases,
                language: e.language,
            })
            .collect())
    }

    pub fn upsert_dictionary(&self, entry: FfiDictionaryEntry) -> Result<(), MurmurFfiError> {
        self.engine.store().upsert_dictionary_entry(&DictionaryEntry {
            canonical: entry.canonical,
            aliases: entry.aliases,
            language: entry.language,
            boost: 0.0,
        })?;
        Ok(())
    }

    pub fn delete_dictionary(&self, canonical: String) -> Result<bool, MurmurFfiError> {
        Ok(self.engine.store().delete_dictionary_entry(&canonical)?)
    }

    pub fn list_snippets(&self) -> Result<Vec<FfiVoiceSnippet>, MurmurFfiError> {
        Ok(self
            .engine
            .store()
            .list_snippets()?
            .into_iter()
            .map(|s| FfiVoiceSnippet {
                trigger: s.trigger,
                expansion: s.expansion,
                exact_utterance: s.match_mode == SnippetMatchMode::ExactUtterance,
            })
            .collect())
    }

    pub fn upsert_snippet(&self, snippet: FfiVoiceSnippet) -> Result<(), MurmurFfiError> {
        self.engine.store().upsert_snippet(&VoiceSnippet {
            trigger: snippet.trigger,
            expansion: snippet.expansion,
            match_mode: if snippet.exact_utterance {
                SnippetMatchMode::ExactUtterance
            } else {
                SnippetMatchMode::Inline
            },
        })?;
        Ok(())
    }

    pub fn delete_snippet(&self, trigger: String) -> Result<bool, MurmurFfiError> {
        Ok(self.engine.store().delete_snippet(&trigger)?)
    }

    pub fn list_history(&self, limit: u32) -> Result<Vec<FfiHistoryRecord>, MurmurFfiError> {
        Ok(self
            .engine
            .store()
            .list_history(limit as usize, 0)?
            .into_iter()
            .map(|h| FfiHistoryRecord {
                id: h.id,
                created_at_ms: h.created_at_ms,
                duration_ms: h.duration_ms,
                language: h.language,
                clean_text: h.clean_text,
                word_count: h.word_count,
            })
            .collect())
    }

    pub fn delete_history(&self, id: i64) -> Result<bool, MurmurFfiError> {
        Ok(self.engine.store().delete_history(id)?)
    }

    pub fn get_stats(&self) -> Result<FfiUsageStats, MurmurFfiError> {
        let s = self.engine.store().stats()?;
        Ok(FfiUsageStats {
            total_dictations: s.total_dictations,
            total_words: s.total_words,
            total_duration_ms: s.total_duration_ms,
            average_wpm: s.average_wpm,
        })
    }
}

/// Pin current thread to big/prime CPU cores on Android & heterogeneous ARM64 Linux SoCs
/// (per `tinyasr.h`, avoids straggler slowdown across big/little clusters).
#[cfg(any(target_os = "linux", target_os = "android"))]
fn pin_to_big_cores() -> usize {
    let mut caps = Vec::new();
    let mut max_cap = 0u32;
    for cpu in 0..128usize {
        let path = format!("/sys/devices/system/cpu/cpu{cpu}/cpu_capacity");
        let Ok(raw) = std::fs::read_to_string(&path) else {
            break;
        };
        let cap: u32 = raw.trim().parse().unwrap_or(0);
        if cap > max_cap {
            max_cap = cap;
        }
        caps.push(cap);
    }
    if max_cap == 0 || caps.is_empty() {
        return 0;
    }
    // Only pin on genuinely heterogeneous big.LITTLE CPUs (not uniform desktop/server CPUs).
    let min_cap = caps.iter().copied().min().unwrap_or(max_cap);
    if min_cap * 10 >= max_cap * 9 {
        return 0;
    }
    unsafe {
        let mut set: libc::cpu_set_t = std::mem::zeroed();
        libc::CPU_ZERO(&mut set);
        let mut big = 0usize;
        for (i, &c) in caps.iter().enumerate() {
            if c * 10 >= max_cap * 9 {
                libc::CPU_SET(i, &mut set);
                big += 1;
            }
        }
        if big > 0 {
            let _ = libc::sched_setaffinity(0, std::mem::size_of::<libc::cpu_set_t>(), &set);
        }
        big
    }
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn pin_to_big_cores() -> usize {
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mobile_engine_lists_37_packs_and_persists_dictionary() {
        let tmp = std::env::temp_dir().join(format!("murmur_ffi_test_{}", std::process::id()));
        let eng = MurmurMobileEngine::new(
            tmp.join("models").display().to_string(),
            tmp.join("murmur.db").display().to_string(),
            None,
            1,
            true,
            false,
        )
        .unwrap();

        let packs = eng.list_models();
        assert_eq!(packs.len(), 37);

        eng.upsert_dictionary(FfiDictionaryEntry {
            canonical: "Murmur".into(),
            aliases: vec!["mermer".into()],
            language: None,
        })
        .unwrap();
        assert_eq!(eng.list_dictionary().unwrap().len(), 1);
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
