//! Local speech models: the Handy model catalog, downloads, and the on-disk cache.
//!
//! The catalog is `catalog.json` from the `@handy-computer/models` npm package.
//! A copy is compiled in (`catalog/catalog.json`) so the picker always works
//! offline; a newer copy of the same 0.x line is fetched at most once a day and
//! cached next to the models.
//!
//! Models live in `<models dir>/<catalog id>/<file>.gguf`, one quant per model.

use once_cell::sync::Lazy;
use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The transcribe.cpp engine version linked into this build. Must match the
/// `transcribe-cpp` crate version in Cargo.toml.
pub const ENGINE_VERSION: &str = "0.6.0";
/// The catalog schema this build understands.
const CATALOG_SCHEMA: u64 = 2;
const BUNDLED_CATALOG: &str = include_str!("../catalog/catalog.json");
const REMOTE_CATALOG_URL: &str =
    "https://cdn.jsdelivr.net/npm/@handy-computer/models@0/catalog.json";
const REMOTE_CATALOG_MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const CATALOG_TIMEOUT: Duration = Duration::from_secs(15);

const MAX_MODEL_BYTES: u64 = 8 * 1024 * 1024 * 1024;
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60 * 60);
const DOWNLOAD_CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const PROGRESS_INTERVAL: Duration = Duration::from_millis(250);

// ---------------------------------------------------------------------------
// Catalog types (only the fields Yap's core needs; the UI reads the raw JSON)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogModel {
    pub id: String,
    pub name: String,
    pub repository: String,
    pub revision: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub quant: String,
    #[serde(default)]
    pub min_engine: Option<String>,
    #[serde(default)]
    pub files: HashMap<String, CatalogFile>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CatalogFile {
    pub filename: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Deserialize)]
struct CatalogData {
    schema: u64,
    #[serde(default)]
    models: Vec<CatalogModel>,
}

#[derive(Clone)]
struct LoadedCatalog {
    raw: Value,
    models: Vec<CatalogModel>,
    /// When the copy was downloaded (None for the bundled one); drives refresh.
    fetched_at: Option<SystemTime>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogResponse {
    pub catalog: Value,
    pub engine_version: &'static str,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalModelList {
    pub models_dir: String,
    pub installed: Vec<InstalledLocalModel>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InstalledLocalModel {
    pub id: String,
    pub quant: String,
    pub file_name: String,
    pub path: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalDownloadRequest {
    pub id: String,
    #[serde(default)]
    pub quant: Option<String>,
}

static CATALOG: Lazy<Mutex<Option<LoadedCatalog>>> = Lazy::new(|| Mutex::new(None));
static CANCEL_FLAGS: Lazy<Mutex<HashMap<String, Arc<AtomicBool>>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

pub fn models_dir() -> PathBuf {
    let base = if cfg!(target_os = "windows") {
        dirs::cache_dir().unwrap_or_else(|| dirs::data_dir().unwrap_or_else(std::env::temp_dir))
    } else {
        dirs::home_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join(".cache")
    };
    base.join("yap").join("models")
}

fn catalog_cache_path() -> PathBuf {
    models_dir().join("catalog.json")
}

// ---------------------------------------------------------------------------
// Catalog
// ---------------------------------------------------------------------------

/// The newest catalog on hand (cached download, else bundled). Never waits on
/// the network: when the copy is older than a day (or `refresh` is set) a
/// background fetch runs and `on_update` receives the newer catalog.
pub fn catalog(
    refresh: bool,
    on_update: impl FnOnce(CatalogResponse) + Send + 'static,
) -> CatalogResponse {
    let loaded = current_catalog();
    let stale = loaded
        .fetched_at
        .and_then(|at| at.elapsed().ok())
        .is_none_or(|age| age >= REMOTE_CATALOG_MAX_AGE);

    if (refresh || stale) && !REFRESHING.swap(true, Ordering::SeqCst) {
        let _ = std::thread::Builder::new()
            .name("yap-model-catalog".into())
            .spawn(move || {
                let result = run_async(fetch_remote_catalog());
                REFRESHING.store(false, Ordering::SeqCst);
                match result {
                    Ok(remote) => {
                        let _ = fs::create_dir_all(models_dir());
                        if let Ok(text) = serde_json::to_string(&remote.raw) {
                            let _ = fs::write(catalog_cache_path(), text);
                        }
                        set_catalog(remote.clone());
                        on_update(response(remote));
                    }
                    Err(error) => {
                        crate::log::info(&format!("model catalog refresh failed: {error}"))
                    }
                }
            });
    }

    response(loaded)
}

fn response(loaded: LoadedCatalog) -> CatalogResponse {
    CatalogResponse {
        catalog: loaded.raw,
        engine_version: ENGINE_VERSION,
    }
}

static REFRESHING: AtomicBool = AtomicBool::new(false);

/// Look up a speech model this engine can load.
pub fn find_model(id: &str) -> Option<CatalogModel> {
    current_catalog()
        .models
        .into_iter()
        .find(|model| model.id == id && is_loadable(model))
}

fn is_loadable(model: &CatalogModel) -> bool {
    model.role == "asr"
        && model
            .min_engine
            .as_deref()
            .is_none_or(|min| compare_versions(min, ENGINE_VERSION) != std::cmp::Ordering::Greater)
}

fn current_catalog() -> LoadedCatalog {
    if let Ok(guard) = CATALOG.lock() {
        if let Some(catalog) = guard.as_ref() {
            return catalog.clone();
        }
    }
    let loaded = load_cached_catalog().unwrap_or_else(bundled_catalog);
    set_catalog(loaded.clone());
    loaded
}

fn set_catalog(catalog: LoadedCatalog) {
    if let Ok(mut guard) = CATALOG.lock() {
        *guard = Some(catalog);
    }
}

fn bundled_catalog() -> LoadedCatalog {
    parse_catalog(BUNDLED_CATALOG, None).expect("bundled model catalog must parse")
}

fn load_cached_catalog() -> Option<LoadedCatalog> {
    let path = catalog_cache_path();
    let text = fs::read_to_string(&path).ok()?;
    let modified = fs::metadata(&path).and_then(|meta| meta.modified()).ok();
    let cached = parse_catalog(&text, modified).ok()?;
    // Never let an older cached download shadow a newer bundled catalog.
    let bundled = bundled_catalog();
    if catalog_version(&cached.raw) < catalog_version(&bundled.raw) {
        return None;
    }
    Some(cached)
}

async fn fetch_remote_catalog() -> Result<LoadedCatalog, String> {
    let client = reqwest::Client::builder()
        .timeout(CATALOG_TIMEOUT)
        .build()
        .map_err(|e| format!("failed to create catalog client: {e}"))?;
    let text = client
        .get(REMOTE_CATALOG_URL)
        .header("User-Agent", "Yap model manager")
        .send()
        .await
        .map_err(|e| format!("catalog download failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("catalog download failed: {e}"))?
        .text()
        .await
        .map_err(|e| format!("failed to read catalog: {e}"))?;
    parse_catalog(&text, Some(SystemTime::now()))
}

fn parse_catalog(text: &str, fetched_at: Option<SystemTime>) -> Result<LoadedCatalog, String> {
    let raw: Value =
        serde_json::from_str(text).map_err(|e| format!("model catalog is not JSON: {e}"))?;
    let data = CatalogData::deserialize(&raw)
        .map_err(|e| format!("model catalog has an unexpected shape: {e}"))?;
    if data.schema != CATALOG_SCHEMA {
        return Err(format!(
            "model catalog schema {} is not supported (expected {CATALOG_SCHEMA})",
            data.schema
        ));
    }
    if data.models.is_empty() {
        return Err("model catalog lists no models".to_string());
    }
    Ok(LoadedCatalog {
        raw,
        models: data.models,
        fetched_at,
    })
}

/// Orders catalogs by the transcribe.cpp release they were built from.
fn catalog_version(raw: &Value) -> Vec<u64> {
    raw.get("transcribeCpp")
        .and_then(Value::as_str)
        .map(version_parts)
        .unwrap_or_default()
}

fn version_parts(version: &str) -> Vec<u64> {
    version
        .split(['.', '-'])
        .map(|part| part.parse::<u64>().unwrap_or(0))
        .collect()
}

fn compare_versions(a: &str, b: &str) -> std::cmp::Ordering {
    let (mut a, mut b) = (version_parts(a), version_parts(b));
    let len = a.len().max(b.len());
    a.resize(len, 0);
    b.resize(len, 0);
    a.cmp(&b)
}

// ---------------------------------------------------------------------------
// Installed models
// ---------------------------------------------------------------------------

pub fn list_local_models() -> Result<LocalModelList, String> {
    let dir = models_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("failed to create models folder: {e}"))?;
    let catalog = current_catalog();
    let mut installed = Vec::new();

    let entries = fs::read_dir(&dir).map_err(|e| format!("failed to read models folder: {e}"))?;
    for entry in entries.flatten() {
        let model_dir = entry.path();
        if !model_dir.is_dir() {
            continue;
        }
        let Some(id) = model_dir
            .file_name()
            .and_then(|n| n.to_str())
            .map(str::to_string)
        else {
            continue;
        };
        let Some(path) = model_file_in(&model_dir) else {
            continue;
        };
        let file_name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or_default()
            .to_string();
        let quant = catalog
            .models
            .iter()
            .find(|model| model.id == id)
            .and_then(|model| {
                model
                    .files
                    .iter()
                    .find(|(_, file)| local_file_name(&file.filename) == file_name)
                    .map(|(quant, _)| quant.clone())
            })
            .unwrap_or_else(|| "custom".to_string());
        installed.push(InstalledLocalModel {
            id,
            quant,
            size_bytes: fs::metadata(&path).map(|m| m.len()).unwrap_or(0),
            file_name,
            path: path.display().to_string(),
        });
    }
    installed.sort_by(|a, b| a.id.cmp(&b.id));

    Ok(LocalModelList {
        models_dir: dir.display().to_string(),
        installed,
    })
}

/// The downloaded file for a catalog model id, if any.
pub fn installed_path(id: &str) -> Option<PathBuf> {
    let id = safe_id(id).ok()?;
    model_file_in(&models_dir().join(id))
}

/// The first model file in `dir`, by name.
pub(crate) fn model_file_in(dir: &Path) -> Option<PathBuf> {
    let mut files = fs::read_dir(dir)
        .ok()?
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_file() && is_model_file(path))
        .collect::<Vec<_>>();
    files.sort();
    files.into_iter().next()
}

pub fn is_model_file(path: &Path) -> bool {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_lowercase();
    !name.starts_with('.') && (name.ends_with(".gguf") || name.ends_with(".bin"))
}

pub fn delete_local_model(id: &str) -> Result<(), String> {
    let id = safe_id(id)?;
    let dir = models_dir().join(id);
    if dir.exists() {
        fs::remove_dir_all(&dir).map_err(|e| format!("failed to delete model: {e}"))?;
    }
    crate::local_engine::forget(&dir);
    Ok(())
}

pub fn reveal_models_dir() -> Result<(), String> {
    let dir = models_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("failed to create models folder: {e}"))?;
    let status = if cfg!(target_os = "macos") {
        Command::new("open").arg(&dir).status()
    } else if cfg!(target_os = "windows") {
        Command::new("explorer").arg(&dir).status()
    } else {
        Command::new("xdg-open").arg(&dir).status()
    }
    .map_err(|e| format!("failed to reveal models folder: {e}"))?;
    // explorer.exe exits with 1 even when it opened the folder.
    if status.success() || cfg!(target_os = "windows") {
        Ok(())
    } else {
        Err("failed to reveal models folder".to_string())
    }
}

// ---------------------------------------------------------------------------
// Downloads
// ---------------------------------------------------------------------------

pub fn cancel_download(id: &str) {
    if let Ok(flags) = CANCEL_FLAGS.lock() {
        if let Some(flag) = flags.get(id) {
            flag.store(true, Ordering::SeqCst);
        }
    }
}

pub fn download_local_model(
    request: LocalDownloadRequest,
    emit: impl Fn(Value),
) -> Result<InstalledLocalModel, String> {
    let id = safe_id(&request.id)?.to_string();
    let model = find_model(&id).ok_or_else(|| format!("{id} is not in the model catalog"))?;
    let quant = request
        .quant
        .filter(|quant| !quant.trim().is_empty())
        .unwrap_or_else(|| model.quant.clone());
    let file = model
        .files
        .get(&quant)
        .cloned()
        .ok_or_else(|| format!("{} has no {quant} file", model.name))?;
    let file_name = local_file_name(&file.filename);
    if !is_model_file(Path::new(&file_name)) {
        return Err(format!("{file_name} is not a model file"));
    }
    if file.size > MAX_MODEL_BYTES {
        return Err(format!("{} is larger than Yap allows", model.name));
    }
    let url = download_url(&model, &file.filename)?;

    let cancel = Arc::new(AtomicBool::new(false));
    {
        let mut flags = CANCEL_FLAGS
            .lock()
            .map_err(|_| "download state is unavailable".to_string())?;
        if flags.contains_key(&id) {
            return Err(format!("{} is already downloading", model.name));
        }
        flags.insert(id.clone(), Arc::clone(&cancel));
    }
    let result = download_inner(&model, &quant, &file, &file_name, url, &cancel, &emit);
    if let Ok(mut flags) = CANCEL_FLAGS.lock() {
        flags.remove(&id);
    }

    match result {
        Ok(installed) => {
            let size = installed.size_bytes;
            emit(progress_event(
                &id, &quant, &file_name, "finished", size, size,
            ));
            Ok(installed)
        }
        Err(_) if cancel.load(Ordering::SeqCst) => {
            emit(json!({ "id": id, "quant": quant, "fileName": file_name, "status": "cancelled" }));
            Ok(InstalledLocalModel {
                id,
                quant,
                file_name,
                path: String::new(),
                size_bytes: 0,
            })
        }
        Err(error) => Err(error),
    }
}

fn download_inner(
    model: &CatalogModel,
    quant: &str,
    file: &CatalogFile,
    file_name: &str,
    url: Url,
    cancel: &AtomicBool,
    emit: &impl Fn(Value),
) -> Result<InstalledLocalModel, String> {
    let model_dir = models_dir().join(&model.id);
    fs::create_dir_all(&model_dir).map_err(|e| format!("failed to create model folder: {e}"))?;
    let final_path = model_dir.join(file_name);
    let temp_path = model_dir.join(format!(
        ".{file_name}.{}.download",
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0)
    ));

    let status = |status: &str, transferred: u64| {
        emit(progress_event(
            &model.id,
            quant,
            file_name,
            status,
            transferred,
            file.size,
        ));
    };
    status("started", 0);
    let progress = |transferred: u64| status("progress", transferred);
    let result = run_async(download_to_temp(
        url, file.size, &temp_path, cancel, &progress,
    ));
    let digest = match result {
        Ok(digest) => digest,
        Err(error) => {
            let _ = fs::remove_file(&temp_path);
            remove_dir_if_empty(&model_dir);
            return Err(error);
        }
    };

    status("verifying", file.size);
    if !digest.eq_ignore_ascii_case(&file.sha256) {
        let _ = fs::remove_file(&temp_path);
        remove_dir_if_empty(&model_dir);
        return Err(format!(
            "{} failed its checksum. The download was removed; try again.",
            model.name
        ));
    }

    // One quant per model: drop any other file before moving the new one in.
    crate::local_engine::forget(&model_dir);
    if let Ok(entries) = fs::read_dir(&model_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path != temp_path && path.is_file() && is_model_file(&path) {
                let _ = fs::remove_file(path);
            }
        }
    }
    fs::rename(&temp_path, &final_path).map_err(|e| {
        let _ = fs::remove_file(&temp_path);
        format!("failed to move model into place: {e}")
    })?;

    Ok(InstalledLocalModel {
        id: model.id.clone(),
        quant: quant.to_string(),
        file_name: file_name.to_string(),
        path: final_path.display().to_string(),
        size_bytes: file.size,
    })
}

/// Streams the file to `temp_path`, hashing as it goes. Returns the hex SHA-256.
async fn download_to_temp(
    url: Url,
    expected_size: u64,
    temp_path: &Path,
    cancel: &AtomicBool,
    progress: &impl Fn(u64),
) -> Result<String, String> {
    let client = reqwest::Client::builder()
        .connect_timeout(DOWNLOAD_CONNECT_TIMEOUT)
        .timeout(DOWNLOAD_TIMEOUT)
        .build()
        .map_err(|e| format!("failed to create download client: {e}"))?;
    let mut response = client
        .get(url)
        .header("User-Agent", "Yap model manager")
        .send()
        .await
        .map_err(|e| format!("model download failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("model download failed: {e}"))?;

    let mut file =
        File::create(temp_path).map_err(|e| format!("failed to create temp model file: {e}"))?;
    let mut hasher = Sha256::new();
    let mut transferred = 0_u64;
    let mut last_progress = Instant::now();

    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| format!("failed to read model download: {e}"))?
    {
        if cancel.load(Ordering::SeqCst) {
            return Err("download cancelled".to_string());
        }
        file.write_all(&chunk)
            .map_err(|e| format!("failed to write model download: {e}"))?;
        hasher.update(&chunk);
        transferred += chunk.len() as u64;
        if transferred > expected_size || transferred > MAX_MODEL_BYTES {
            return Err("model download is larger than the catalog says".to_string());
        }
        if last_progress.elapsed() >= PROGRESS_INTERVAL {
            progress(transferred);
            last_progress = Instant::now();
        }
    }
    file.sync_all()
        .map_err(|e| format!("failed to flush model download: {e}"))?;
    if transferred != expected_size {
        return Err(format!(
            "model download was incomplete: expected {expected_size} bytes, received {transferred}"
        ));
    }
    progress(transferred);

    Ok(hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}

fn download_url(model: &CatalogModel, filename: &str) -> Result<Url, String> {
    let valid_segment =
        |s: &str| !s.is_empty() && s != "." && s != ".." && !s.contains(['\\', '?', '#', ' ']);
    if model.repository.split('/').count() != 2 || !model.repository.split('/').all(valid_segment) {
        return Err(format!("{} has an invalid repository", model.name));
    }
    if !model.revision.chars().all(|c| c.is_ascii_alphanumeric()) || model.revision.is_empty() {
        return Err(format!("{} has an invalid revision", model.name));
    }
    if !filename.split('/').all(valid_segment) {
        return Err(format!("{} has an invalid file name", model.name));
    }
    let url = format!(
        "https://huggingface.co/{}/resolve/{}/{}",
        model.repository, model.revision, filename
    );
    let url = Url::parse(&url).map_err(|e| format!("invalid model URL: {e}"))?;
    if url.host_str() != Some("huggingface.co") {
        return Err("model downloads must come from huggingface.co".to_string());
    }
    Ok(url)
}

/// The catalog file name without any repository sub-folder.
fn local_file_name(filename: &str) -> String {
    filename.rsplit('/').next().unwrap_or(filename).to_string()
}

fn safe_id(id: &str) -> Result<&str, String> {
    let id = id.trim();
    let valid = !id.is_empty()
        && id != "."
        && id != ".."
        && !id.starts_with('.')
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'));
    if valid {
        Ok(id)
    } else {
        Err(format!("invalid model id: {id}"))
    }
}

fn remove_dir_if_empty(dir: &Path) {
    let empty = fs::read_dir(dir)
        .map(|mut entries| entries.next().is_none())
        .unwrap_or(false);
    if empty {
        let _ = fs::remove_dir(dir);
    }
}

/// A `models:local-download` progress payload.
fn progress_event(
    id: &str,
    quant: &str,
    file_name: &str,
    status: &str,
    transferred: u64,
    total: u64,
) -> Value {
    json!({
        "id": id,
        "quant": quant,
        "fileName": file_name,
        "status": status,
        "transferred": transferred,
        "total": total,
        "percent": percent(transferred, total),
    })
}

fn percent(transferred: u64, total: u64) -> f64 {
    if total == 0 {
        return 0.0;
    }
    ((transferred as f64 / total as f64) * 100.0).clamp(0.0, 100.0)
}

fn run_async<T>(future: impl std::future::Future<Output = Result<T, String>>) -> Result<T, String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("failed to start async runtime: {e}"))?
        .block_on(future)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_catalog_parses_and_targets_this_engine() {
        let catalog = bundled_catalog();
        assert_eq!(
            catalog.raw.get("transcribeCpp").and_then(Value::as_str),
            Some(ENGINE_VERSION),
            "bundled catalog must be built for the linked transcribe.cpp"
        );
        let ids = catalog
            .models
            .iter()
            .filter(|m| is_loadable(m))
            .map(|m| m.id.as_str())
            .collect::<std::collections::HashSet<_>>();
        assert!(ids.contains("parakeet-unified-en-0.6b"));
        assert!(
            !ids.contains("silero-vad-v6.2"),
            "non-speech models are hidden"
        );
    }

    #[test]
    fn every_curated_model_has_a_safe_download_for_its_default_quant() {
        for model in bundled_catalog().models.iter().filter(|m| is_loadable(m)) {
            let file = model
                .files
                .get(&model.quant)
                .unwrap_or_else(|| panic!("{} lacks its default quant", model.id));
            let url = download_url(model, &file.filename).expect("valid download URL");
            assert!(url.as_str().contains(&model.revision));
            assert_eq!(file.sha256.len(), 64);
            assert!(
                safe_id(&model.id).is_ok(),
                "{} must be a safe folder name",
                model.id
            );
        }
    }

    #[test]
    fn rejects_unsafe_ids_and_urls() {
        assert!(safe_id("../etc").is_err());
        assert!(safe_id("a/b").is_err());
        assert!(safe_id("").is_err());
        let mut model = bundled_catalog().models[0].clone();
        model.repository = "evil.com/x/y".into();
        assert!(download_url(&model, "a.gguf").is_err());
        model.repository = "org/repo".into();
        assert!(download_url(&model, "../a.gguf").is_err());
    }

    #[test]
    fn version_comparison_handles_minor_and_patch() {
        use std::cmp::Ordering::*;
        assert_eq!(compare_versions("0.2.4", "0.6.0"), Less);
        assert_eq!(compare_versions("0.6.0", "0.6"), Equal);
        assert_eq!(compare_versions("0.10.0", "0.6.0"), Greater);
    }

    #[test]
    fn rejects_other_schemas() {
        let text =
            r#"{"schema": 3, "models": [{"id":"x","name":"x","repository":"a/b","revision":"c"}]}"#;
        assert!(parse_catalog(text, None).is_err());
    }

    #[test]
    fn local_file_name_strips_folders() {
        assert_eq!(
            local_file_name("sub/dir/model-Q8_0.gguf"),
            "model-Q8_0.gguf"
        );
    }
}
