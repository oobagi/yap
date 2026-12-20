//! On-device transcription with transcribe.cpp (GGUF models from the Handy catalog).
//!
//! Two paths share one loaded model:
//! - batch: the finished recording is transcribed after the key is released;
//! - live: streaming models decode while the user talks, so the overlay can
//!   show text as it arrives and the final text is ready almost immediately.
//!
//! The model stays loaded between dictations (loading costs hundreds of ms to
//! seconds), and is swapped when the selected model changes.

use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::Mutex;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use once_cell::sync::Lazy;
use serde::Serialize;
use transcribe_cpp::{
    Model, ModelOptions, ParakeetBufferedStreamOptions, RunOptions, StreamExtension, StreamOptions,
};

use crate::model_manager;

pub const SAMPLE_RATE: u32 = 16_000;
/// Minimum spacing between live text updates sent to the overlay.
const LIVE_UPDATE_INTERVAL: Duration = Duration::from_millis(60);
const LIVE_CHUNK_MS: i32 = 160;
const LIVE_RIGHT_MS: i32 = 160;

struct LoadedModel {
    path: PathBuf,
    /// The config value that last resolved to `path`.
    key: String,
    engine: Engine,
}

/// A loaded model plus what it can do, probed once at load time.
#[derive(Clone)]
pub struct Engine {
    model: Model,
    languages: Vec<String>,
    /// Stream options the model accepts; None when it does not stream.
    stream_options: Option<StreamOptions>,
}

static LOADED: Lazy<Mutex<Option<LoadedModel>>> = Lazy::new(|| Mutex::new(None));

// ---------------------------------------------------------------------------
// Model resolution and loading
// ---------------------------------------------------------------------------

/// Resolve the configured model (a catalog id, or a path to a model file or a
/// folder holding one) to a file on disk.
pub fn resolve_model_path(model: &str) -> Result<PathBuf, String> {
    let model = model.trim();
    if model.is_empty() {
        return Err("Choose a local model in Transcription Settings.".to_string());
    }

    if looks_like_path(model) {
        let path = expand_home(model);
        if path.is_dir() {
            return model_manager::model_file_in(&path)
                .ok_or_else(|| format!("No .gguf model file was found in {}", path.display()));
        }
        if path.is_file() {
            return Ok(path);
        }
        return Err(format!("Local model file not found: {}", path.display()));
    }

    if let Some(path) = model_manager::installed_path(model) {
        return Ok(path);
    }
    match model_manager::find_model(model) {
        Some(entry) => Err(format!(
            "{} is not downloaded yet. Download it in Transcription Settings.",
            entry.name
        )),
        None => Err(
            "Choose a local model in Transcription Settings. The saved model is no longer available."
                .to_string(),
        ),
    }
}

fn looks_like_path(model: &str) -> bool {
    model.contains('/')
        || model.contains('\\')
        || model.starts_with('~')
        || model.ends_with(".gguf")
        || model.ends_with(".bin")
}

fn expand_home(path: &str) -> PathBuf {
    if path == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from(path));
    }
    if let Some(rest) = path.strip_prefix("~/") {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(path)
}

/// The loaded model for `model` (a config value), loading or swapping as needed.
pub fn load(model: &str) -> Result<Engine, String> {
    let key = model.trim();
    let path = resolve_model_path(key)?;
    let mut loaded = LOADED
        .lock()
        .map_err(|_| "local model state is unavailable".to_string())?;
    if let Some(current) = loaded.as_mut() {
        if current.path == path {
            if current.key != key {
                current.key = key.to_string();
            }
            return Ok(current.engine.clone());
        }
    }
    // Drop the old model before loading the new one to keep peak memory down.
    *loaded = None;

    quiet_engine_logs();
    let started = Instant::now();
    let model = Model::load(&path)
        .map_err(|e| format!("Failed to load the local model at {}: {e}", path.display()))?;
    let Ok(capabilities) = model.capabilities() else {
        return Err(format!("{} is not a speech-to-text model.", path.display()));
    };
    let stream_options = capabilities
        .supports_streaming
        .then(|| probe_stream_options(&model));
    let engine = Engine {
        model,
        languages: capabilities.languages,
        stream_options,
    };
    crate::log::info(&format!(
        "local model loaded: {} ({}, backend {}) in {} ms",
        path.display(),
        engine.model.arch(),
        engine.model.backend(),
        started.elapsed().as_millis()
    ));
    *loaded = Some(LoadedModel {
        path,
        key: key.to_string(),
        engine: engine.clone(),
    });
    Ok(engine)
}

/// Buffered Parakeet models default to ~1 s chunks; 160 ms chunks with 320 ms
/// of lookahead make words appear as they are spoken, at the same accuracy
/// (transcribe.cpp's parity table puts them within 0.02 points). Other
/// streaming families reject this extension and keep their defaults.
fn probe_stream_options(model: &Model) -> StreamOptions {
    let low_latency = StreamOptions {
        family: Some(StreamExtension::ParakeetBuffered(
            ParakeetBufferedStreamOptions {
                left_ms: Some(5600),
                chunk_ms: Some(LIVE_CHUNK_MS),
                right_ms: Some(LIVE_RIGHT_MS),
            },
        )),
        ..Default::default()
    };
    // A stream opened and dropped here costs no audio.
    let accepted = model
        .session()
        .is_ok_and(|mut session| session.stream(&RunOptions::default(), &low_latency).is_ok());
    if accepted {
        low_latency
    } else {
        StreamOptions::default()
    }
}

/// Whether the loaded model for `model` streams; None when it is not loaded.
pub fn loaded_model_streams(model: &str) -> Option<bool> {
    let loaded = LOADED.lock().ok()?;
    let current = loaded.as_ref()?;
    (current.key == model.trim()).then(|| current.engine.stream_options.is_some())
}

/// Load the selected model in the background so the first dictation is fast.
pub fn preload(model: &str) {
    let model = model.trim().to_string();
    if model.is_empty() {
        return;
    }
    let _ = std::thread::Builder::new()
        .name("yap-local-model-preload".into())
        .spawn(move || {
            if let Err(error) = load(&model) {
                crate::log::info(&format!("local model preload skipped: {error}"));
            }
        });
}

/// Unload the model if it was loaded from inside `dir` (before deleting files).
pub fn forget(dir: &Path) {
    if let Ok(mut loaded) = LOADED.lock() {
        if loaded
            .as_ref()
            .is_some_and(|current| current.path.starts_with(dir))
        {
            *loaded = None;
        }
    }
}

fn quiet_engine_logs() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(transcribe_cpp::disable_logging);
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelInspection {
    pub path: String,
    pub name: String,
    pub streaming: bool,
    pub languages: Vec<String>,
}

/// Validate a user-supplied model file ("Use existing" in Settings).
pub fn inspect(path: &str) -> Result<ModelInspection, String> {
    let resolved = resolve_model_path(path)?;
    quiet_engine_logs();
    let options = ModelOptions {
        metadata_only: true,
        ..Default::default()
    };
    let model = Model::load_with(&resolved, &options)
        .map_err(|e| format!("This file is not a model Yap can run: {e}"))?;
    let capabilities = model
        .capabilities()
        .map_err(|_| "This file is not a speech-to-text model.".to_string())?;
    let name = resolved
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or("Local model")
        .to_string();
    Ok(ModelInspection {
        path: resolved.display().to_string(),
        name,
        streaming: capabilities.supports_streaming,
        languages: capabilities.languages,
    })
}

// ---------------------------------------------------------------------------
// Batch transcription
// ---------------------------------------------------------------------------

pub fn transcribe_file(audio_path: &Path, model: &str, language: &str) -> Result<String, String> {
    let engine = load(model)?;
    let pcm = load_wav_16k_mono(audio_path)?;
    let options = run_options(&engine, language);
    let mut session = engine
        .model
        .session()
        .map_err(|e| format!("failed to start a local model session: {e}"))?;
    let transcript = session
        .run(&pcm, &options)
        .map_err(|e| format!("local transcription failed: {e}"))?;
    Ok(transcript.text.trim().to_string())
}

/// Pass the language only when the model knows it; otherwise let it detect.
fn run_options(engine: &Engine, language: &str) -> RunOptions {
    let language = normalize_language(language)
        .filter(|language| engine.languages.iter().any(|known| known == language));
    RunOptions {
        language,
        ..Default::default()
    }
}

fn normalize_language(language: &str) -> Option<String> {
    let language = language.trim();
    if language.is_empty() || language.eq_ignore_ascii_case("auto") {
        return None;
    }
    let primary = language
        .split(['-', '_'])
        .next()
        .unwrap_or(language)
        .trim()
        .to_lowercase();
    (!primary.is_empty()).then_some(primary)
}

// ---------------------------------------------------------------------------
// Live (streaming) transcription
// ---------------------------------------------------------------------------

/// Audio for the live session: mono samples at the capture rate.
pub struct AudioChunk {
    pub sample_rate: u32,
    pub samples: Vec<f32>,
}

enum LiveMessage {
    Audio(AudioChunk),
    Finish,
}

/// What a live session produced.
pub enum LiveOutcome {
    /// The streamed transcript.
    Text(String),
    /// The model does not stream (or the stream could not start): transcribe
    /// the recording in batch instead.
    Batch,
}

pub struct LiveSession {
    tx: Sender<LiveMessage>,
    worker: Option<JoinHandle<Result<LiveOutcome, String>>>,
}

impl LiveSession {
    /// Start decoding on a worker thread. Audio sent before the model has
    /// loaded is queued, so nothing said at the start is lost. `on_text`
    /// receives (committed, tentative) as the transcript changes.
    pub fn start(
        model: &str,
        language: &str,
        on_text: impl Fn(&str, &str) + Send + 'static,
    ) -> Result<Self, String> {
        let model = model.to_string();
        let language = language.to_string();
        let (tx, rx) = mpsc::channel();
        let worker = std::thread::Builder::new()
            .name("yap-live-transcription".into())
            .spawn(move || run_live(&model, &language, rx, on_text))
            .map_err(|e| format!("failed to start live transcription: {e}"))?;
        Ok(Self {
            tx,
            worker: Some(worker),
        })
    }

    /// A sender for audio callbacks.
    pub fn audio_sender(&self) -> LiveAudioSender {
        LiveAudioSender(self.tx.clone())
    }

    /// Flush the stream and wait for the final text.
    pub fn finish(mut self) -> Result<LiveOutcome, String> {
        let _ = self.tx.send(LiveMessage::Finish);
        match self.worker.take().map(JoinHandle::join) {
            Some(Ok(result)) => result,
            Some(Err(_)) => Err("live transcription crashed".to_string()),
            None => Ok(LiveOutcome::Batch),
        }
    }
}

impl Drop for LiveSession {
    fn drop(&mut self) {
        // Abandoned (cancelled or silent recording): stop the worker without waiting.
        let _ = self.tx.send(LiveMessage::Finish);
    }
}

#[derive(Clone)]
pub struct LiveAudioSender(Sender<LiveMessage>);

impl LiveAudioSender {
    /// False once the session's worker has exited.
    pub fn send(&self, sample_rate: u32, samples: Vec<f32>) -> bool {
        self.0
            .send(LiveMessage::Audio(AudioChunk {
                sample_rate,
                samples,
            }))
            .is_ok()
    }
}

fn run_live(
    model: &str,
    language: &str,
    rx: Receiver<LiveMessage>,
    on_text: impl Fn(&str, &str),
) -> Result<LiveOutcome, String> {
    // Batch will hit any load error and report it with the usual wording.
    let Ok(engine) = load(model) else {
        return Ok(LiveOutcome::Batch);
    };
    let Some(stream_options) = engine.stream_options.as_ref() else {
        return Ok(LiveOutcome::Batch);
    };

    let options = run_options(&engine, language);
    let mut session = engine
        .model
        .session()
        .map_err(|e| format!("failed to start a local model session: {e}"))?;
    let mut stream = match session.stream(&options, stream_options) {
        Ok(stream) => stream,
        Err(error) => {
            crate::log::info(&format!("live stream unavailable, using batch: {error}"));
            return Ok(LiveOutcome::Batch);
        }
    };

    let mut resampler = Resampler::default();
    let mut last_sent = (String::new(), String::new());
    let mut last_emit = Instant::now() - LIVE_UPDATE_INTERVAL;
    let mut pending_emit = false;
    let mut finished = false;

    while !finished {
        // Wait for audio, but wake up to flush a throttled update.
        let first = match rx.recv_timeout(LIVE_UPDATE_INTERVAL) {
            Ok(message) => Some(message),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => {
                finished = true;
                None
            }
        };

        // Coalesce everything queued so a slow feed never falls behind chunk by chunk.
        let mut pcm = Vec::new();
        let mut messages = first
            .into_iter()
            .chain(std::iter::from_fn(|| rx.try_recv().ok()));
        for message in &mut messages {
            match message {
                LiveMessage::Audio(chunk) => {
                    resampler.push(chunk.sample_rate, &chunk.samples, &mut pcm)
                }
                LiveMessage::Finish => {
                    finished = true;
                    break;
                }
            }
        }

        if !pcm.is_empty() {
            let update = stream
                .feed(&pcm)
                .map_err(|e| format!("live transcription failed: {e}"))?;
            pending_emit |= update.committed_changed || update.tentative_changed;
        }

        if pending_emit && last_emit.elapsed() >= LIVE_UPDATE_INTERVAL && !finished {
            let text = stream.text();
            if (text.committed.as_str(), text.tentative.as_str())
                != (last_sent.0.as_str(), last_sent.1.as_str())
            {
                on_text(&text.committed, &text.tentative);
                last_sent = (text.committed, text.tentative);
            }
            last_emit = Instant::now();
            pending_emit = false;
        }
    }

    stream
        .finalize()
        .map_err(|e| format!("live transcription failed to finish: {e}"))?;
    Ok(LiveOutcome::Text(stream.text().full.trim().to_string()))
}

/// Streaming linear resampler to 16 kHz that keeps its phase across chunks.
#[derive(Default)]
struct Resampler {
    source_rate: u32,
    /// Position of the next output sample, in source samples, relative to `last`.
    position: f64,
    last: Option<f32>,
}

impl Resampler {
    fn push(&mut self, sample_rate: u32, samples: &[f32], out: &mut Vec<f32>) {
        if sample_rate == 0 || samples.is_empty() {
            return;
        }
        if sample_rate == SAMPLE_RATE {
            out.extend_from_slice(samples);
            return;
        }
        if sample_rate != self.source_rate {
            *self = Self {
                source_rate: sample_rate,
                ..Default::default()
            };
        }
        let step = sample_rate as f64 / SAMPLE_RATE as f64;
        // Index -1 is the previous chunk's last sample.
        let sample_at = |index: isize, last: Option<f32>| -> f32 {
            if index < 0 {
                last.unwrap_or(samples[0])
            } else {
                samples[index as usize]
            }
        };
        let offset = if self.last.is_some() { -1.0 } else { 0.0 };
        let mut pos = self.position + offset;
        let max = (samples.len() - 1) as f64;
        while pos <= max {
            let left = pos.floor();
            let frac = (pos - left) as f32;
            let li = left as isize;
            let a = sample_at(li, self.last);
            let b = if (li + 1) as f64 <= max {
                sample_at(li + 1, self.last)
            } else {
                a
            };
            out.push(a + (b - a) * frac);
            pos += step;
        }
        // Next position relative to this chunk's last sample (index -1 next time).
        self.position = pos - max;
        self.last = samples.last().copied();
    }
}

// ---------------------------------------------------------------------------
// WAV loading
// ---------------------------------------------------------------------------

fn load_wav_16k_mono(audio_path: &Path) -> Result<Vec<f32>, String> {
    let (mono, sample_rate) = crate::vad::read_wav_mono(audio_path)?;
    Ok(if sample_rate == SAMPLE_RATE {
        mono
    } else {
        resample_to_16k(&mono, sample_rate)
    })
}

/// One-shot linear resample of a whole clip to 16 kHz.
pub(crate) fn resample_to_16k(samples: &[f32], sample_rate: u32) -> Vec<f32> {
    let mut out = Vec::new();
    Resampler::default().push(sample_rate, samples, &mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn resample_in_chunks(input: &[f32], rate: u32, chunk: usize) -> Vec<f32> {
        let mut resampler = Resampler::default();
        let mut out = Vec::new();
        for piece in input.chunks(chunk) {
            resampler.push(rate, piece, &mut out);
        }
        out
    }

    #[test]
    fn chunked_resampling_matches_one_shot() {
        let input: Vec<f32> = (0..48_000).map(|i| (i as f32 * 0.01).sin()).collect();
        let whole = resample_in_chunks(&input, 48_000, input.len());
        let pieces = resample_in_chunks(&input, 48_000, 441);
        assert!(
            (whole.len() as i64 - 16_000).abs() <= 1,
            "got {}",
            whole.len()
        );
        assert!((whole.len() as i64 - pieces.len() as i64).abs() <= 1);
        for (a, b) in whole.iter().zip(&pieces) {
            assert!((a - b).abs() < 1e-4);
        }
    }

    #[test]
    fn resampling_44k1_produces_expected_length() {
        let input = vec![0.25; 44_100];
        let out = resample_in_chunks(&input, 44_100, 512);
        assert!((out.len() as i64 - 16_000).abs() <= 1, "got {}", out.len());
        assert!(out.iter().all(|s| (s - 0.25).abs() < 1e-6));
    }

    #[test]
    fn sixteen_khz_passes_through() {
        let input = vec![0.5; 1000];
        assert_eq!(resample_in_chunks(&input, 16_000, 100), input);
    }

    #[test]
    fn normalizes_bcp47_language_to_primary_code() {
        assert_eq!(normalize_language("en-US").as_deref(), Some("en"));
        assert_eq!(normalize_language("JA_jp").as_deref(), Some("ja"));
        assert_eq!(normalize_language("").as_deref(), None);
        assert_eq!(normalize_language("auto").as_deref(), None);
    }

    #[test]
    fn empty_or_unknown_model_asks_the_user_to_choose() {
        for model in ["", "  "] {
            assert!(resolve_model_path(model)
                .unwrap_err()
                .contains("Choose a local model"));
        }
        assert!(resolve_model_path("large-v3-turbo-q5_0")
            .unwrap_err()
            .contains("Choose a local model"));
    }

    #[test]
    fn paths_are_recognized() {
        assert!(looks_like_path("/models/x.gguf"));
        assert!(looks_like_path("~/models"));
        assert!(looks_like_path("C:\\models\\x.gguf"));
        assert!(looks_like_path("ggml-base.en.bin"));
        assert!(!looks_like_path("parakeet-unified-en-0.6b"));
    }

    /// Set YAP_TEST_LOCAL_MODEL (catalog id or path) and YAP_TEST_LOCAL_WAV to run.
    #[test]
    fn transcribes_fixture_when_model_and_audio_are_provided() {
        let (Ok(model), Ok(audio)) = (
            std::env::var("YAP_TEST_LOCAL_MODEL"),
            std::env::var("YAP_TEST_LOCAL_WAV"),
        ) else {
            return;
        };
        let text = transcribe_file(Path::new(&audio), &model, "en").expect("batch transcription");
        eprintln!("batch: {text}");
        assert!(!text.is_empty());

        // Same audio through the live path, in 10 ms chunks at 48 kHz-like pacing.
        let pcm = load_wav_16k_mono(Path::new(&audio)).unwrap();
        let session =
            LiveSession::start(&model, "en", |c, t| eprintln!("live: [{c}] [{t}]")).unwrap();
        let sender = session.audio_sender();
        let paced = std::env::var("YAP_TEST_PACED").is_ok();
        for chunk in pcm.chunks(160) {
            sender.send(SAMPLE_RATE, chunk.to_vec());
            if paced {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        let finish_started = Instant::now();
        let outcome = session.finish().expect("live transcription");
        eprintln!("finish took {} ms", finish_started.elapsed().as_millis());
        match outcome {
            LiveOutcome::Text(live) => {
                eprintln!("live final: {live}");
                assert!(!live.is_empty());
            }
            LiveOutcome::Batch => eprintln!("model does not stream"),
        }
    }
}
