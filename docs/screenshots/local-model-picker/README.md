# Local model picker screenshots

Captured from the real Yap settings components at `/settings.html` (Vite dev server), in headless Chrome at 860 × 900 CSS pixels, scale 2. The settings window itself is 860 × 680.

Capture date: 2026-12-17. Source: working tree based on `0cd58ad` with the catalog picker changes.

- `01-picker-light.png`, `01-picker-dark.png`: default view for English, sorted by Recommended. The selected model is installed; another model is downloading.
- `02-language-filter-light.png`: language filter open with English and German chosen.
- `03-sort-menu-light.png`: sort menu with picks for English and German.
- `04-old-whisper-model-dark.png`: a saved Whisper model id (`base.en`) that the catalog doesn't have.
- `05-selected-not-downloaded-light.png`: a selected model that isn't downloaded yet.
- `06-empty-search-light.png`: a search with no results.
- `07-no-model-verifying-dark.png`: no model selected yet; the first download is verifying.

The catalog is the real `catalog.json` from `@handy-computer/models` 0.5.0, returned by a mocked `models.catalog` command. Config, installed models, and download events are synthetic fixtures served by an in-memory preload bridge. No native runtime, real downloads, or inference were exercised. The browser blocked all traffic outside the dev server.
