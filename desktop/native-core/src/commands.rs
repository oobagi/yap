use crate::audio;
use crate::cache::CacheCleanupSummary;
use crate::config::{self, AppConfig};
use crate::history::{self, HistoryEntry};
use crate::local_engine::ModelInspection;
use crate::model_manager::{
    self, CatalogResponse, InstalledLocalModel, LocalDownloadRequest, LocalModelList,
};
use crate::ollama::{
    self, OllamaModelList, OllamaModelSearchRequest, OllamaModelSummary, OllamaPullRequest,
};
use serde_json::Value;
use std::sync::Arc;

pub trait CommandHost: Send + Sync + 'static {
    fn on_settings_changed(&self) {}
    fn emit(&self, _event: &'static str, _payload: Value) {}
}

pub fn store_config(cfg: AppConfig, host: &dyn CommandHost) -> Result<(), String> {
    config::save(&cfg)?;
    host.on_settings_changed();
    Ok(())
}

pub fn audio_device_names() -> Vec<String> {
    audio::list_devices()
}

pub fn load_history() -> Vec<HistoryEntry> {
    history::load()
}

pub fn delete_history_entry(id: &str) -> Result<(), String> {
    history::remove(id)
}

pub fn delete_all_history() -> Result<(), String> {
    history::clear()
}

pub fn clear_runtime_cache() -> Result<CacheCleanupSummary, String> {
    crate::dictation::clear_runtime_cache()
}

pub fn model_catalog(refresh: bool, host: Arc<dyn CommandHost>) -> CatalogResponse {
    model_manager::catalog(refresh, move |updated| {
        if let Ok(payload) = serde_json::to_value(updated) {
            host.emit("models:catalog-updated", payload);
        }
    })
}

pub fn list_local_models() -> Result<LocalModelList, String> {
    model_manager::list_local_models()
}

pub fn download_local_model(
    request: LocalDownloadRequest,
    host: &dyn CommandHost,
) -> Result<InstalledLocalModel, String> {
    model_manager::download_local_model(request, |payload| {
        host.emit("models:local-download", payload);
    })
}

pub fn cancel_local_download(id: &str) {
    model_manager::cancel_download(id)
}

pub fn delete_local_model(id: &str) -> Result<(), String> {
    model_manager::delete_local_model(id)
}

pub fn reveal_local_models() -> Result<(), String> {
    model_manager::reveal_models_dir()
}

pub fn inspect_local_model(path: &str) -> Result<ModelInspection, String> {
    crate::local_engine::inspect(path)
}

pub fn list_ollama_models() -> Result<OllamaModelList, String> {
    ollama::list_ollama_models()
}

pub fn search_ollama_models(
    request: OllamaModelSearchRequest,
) -> Result<Vec<OllamaModelSummary>, String> {
    ollama::search_ollama_models(request)
}

pub fn pull_ollama_model(request: OllamaPullRequest, host: &dyn CommandHost) -> Result<(), String> {
    ollama::pull_ollama_model(request, |payload| {
        host.emit("models:ollama-download", payload);
    })
}

pub fn delete_ollama_model(id: &str) -> Result<(), String> {
    ollama::delete_ollama_model(id)
}
