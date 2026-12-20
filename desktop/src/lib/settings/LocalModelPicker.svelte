<script lang="ts">
  /**
   * Local model picker: Handy's transcribe.cpp catalog with grades, speeds,
   * recommendations, downloads, and a path field for models already on disk.
   */

  import { onDestroy } from 'svelte';
  import {
    invokeRuntime,
    invokeRuntimeOptional,
    listenRuntimeEvent,
    onRuntimeFocusChanged,
    type Unlisten,
  } from '../runtime/yap';
  import { confirmAction, errorMessage, progressPercent } from './util';
  import {
    bundledLocalCatalog,
    catalogFromResponse,
    catalogLanguages,
    defaultPickerLanguage,
    fileNameFromPath,
    formatErrorPercent,
    formatModelSize,
    formatWaitSeconds,
    isModelPath,
    languageLabel,
    localModelRows,
    localModelSorts,
    modelFileSize,
    recommendedRoles,
    roleLabels,
    type CatalogModel,
    type InspectedLocalModel,
    type LoadedCatalog,
    type LocalCatalogResponse,
    type LocalDownloadEvent,
    type LocalModelList,
    type LocalModelSort,
  } from './localModels';

  let {
    model = $bindable(''),
    speechLocale = '',
    nativeRuntime = false,
  }: { model: string; speechLocale?: string; nativeRuntime?: boolean } = $props();

  let loaded = $state<LoadedCatalog | null>(null);
  let catalogLoading = $state(false);
  let installedList = $state<LocalModelList | null>(null);
  let listError = $state('');

  let query = $state('');
  let sort = $state<LocalModelSort>('recommended');
  let showAll = $state(false);
  let languages = $state<string[]>([]);
  let languageQuery = $state('');
  // Languages listed first in the open menu; fixed while it is open so rows don't jump.
  let pinnedLanguages = $state<string[]>([]);
  let openMenu = $state<'language' | 'sort' | null>(null);
  let languageSeed = '';

  let downloads = $state<Record<string, LocalDownloadEvent>>({});
  let pendingUse = $state<string | null>(null);
  let rowErrors = $state<Record<string, string>>({});

  let existingPath = $state('');
  let existingChecking = $state(false);
  let existingError = $state('');
  let existingInfo = $state<InspectedLocalModel | null>(null);

  // ── Derived ───────────────────────────────────────────────────────────

  let availableLanguages = $derived(loaded ? catalogLanguages(loaded) : []);
  // Picks depend only on the chosen languages, so typing a search doesn't re-run them.
  let roles = $derived(loaded ? recommendedRoles(loaded, languages) : undefined);
  let rows = $derived(loaded ? localModelRows(loaded, { languages, query, sort, showAll }, roles) : []);
  let installedIds = $derived(new Set((installedList?.installed ?? []).map((entry) => entry.id)));
  let selectedValue = $derived(model.trim());
  let selectedIsPath = $derived(isModelPath(selectedValue));
  let selectedModel = $derived<CatalogModel | undefined>(
    loaded && selectedValue && !selectedIsPath ? loaded.catalog.getModel(selectedValue) : undefined,
  );
  let selectedInstalled = $derived(!!selectedModel && installedIds.has(selectedModel.id));
  let selectedVisible = $derived(!!selectedModel && rows.some((row) => row.model.id === selectedModel?.id));
  let activeDownloadId = $derived(
    Object.values(downloads).find((event) => isActiveStatus(event.status))?.id ?? null,
  );
  let pendingDownloadModel = $derived(
    loaded && pendingUse && downloadFor(pendingUse) ? loaded.catalog.getModel(pendingUse) : undefined,
  );
  let sortLabel = $derived(localModelSorts.find((option) => option.value === sort)?.label ?? 'Recommended');
  let languageButtonLabel = $derived.by(() => {
    if (languages.length === 0) return 'Any language';
    if (languages.length === 1) return languageLabel(languages[0]);
    return `${languages.length} languages`;
  });
  let filteredLanguages = $derived.by(() => {
    const term = languageQuery.trim().toLowerCase();
    const matches = availableLanguages.filter((language) => (
      !term || language.label.toLowerCase().includes(term) || language.code === term
    ));
    return [
      ...matches.filter((language) => pinnedLanguages.includes(language.code)),
      ...matches.filter((language) => !pinnedLanguages.includes(language.code)),
    ];
  });

  // Follow the Language setting until the user picks languages here.
  $effect(() => {
    if (!loaded) return;
    const seed = speechLocale;
    if (seed === languageSeed && languages.length > 0) return;
    languageSeed = seed;
    languages = [defaultPickerLanguage(seed, availableLanguages)];
  });

  // ── Loading ───────────────────────────────────────────────────────────

  // The core answers at once with the catalog on hand, refreshes a stale one
  // in the background, and sends `models:catalog-updated` when it has news.
  async function loadCatalog() {
    if (!nativeRuntime) {
      loaded = bundledLocalCatalog();
      return;
    }
    catalogLoading = true;
    try {
      const response = await invokeRuntimeOptional<LocalCatalogResponse>('models.catalog', {}, 10000);
      if (response || !loaded) loaded = catalogFromResponse(response);
    } finally {
      catalogLoading = false;
    }
  }

  async function loadInstalled() {
    if (!nativeRuntime) {
      installedList = { modelsDir: '', installed: [] };
      return;
    }
    try {
      const result = await invokeRuntime<LocalModelList>('models.local.list');
      installedList = result;
      listError = '';
    } catch (error) {
      listError = errorMessage(error);
      console.error('Failed to list local models:', error);
    }
  }

  void loadCatalog();
  void loadInstalled();

  // ── Actions ───────────────────────────────────────────────────────────

  async function downloadModel(entry: CatalogModel) {
    if (!nativeRuntime || activeDownloadId) return;
    rowErrors = withoutKey(rowErrors, entry.id);
    downloads = { ...downloads, [entry.id]: { id: entry.id, status: 'started', total: modelFileSize(entry) } };
    pendingUse = entry.id;
    try {
      await invokeRuntime('models.local.download', { id: entry.id });
    } catch (error) {
      downloads = withoutKey(downloads, entry.id);
      pendingUse = null;
      rowErrors = { ...rowErrors, [entry.id]: errorMessage(error) };
      console.error('Failed to start model download:', error);
    }
  }

  async function cancelDownload(id: string) {
    if (!nativeRuntime) return;
    try {
      await invokeRuntime('models.local.cancel', { id });
    } catch (error) {
      rowErrors = { ...rowErrors, [id]: errorMessage(error) };
    }
  }

  async function deleteModel(entry: CatalogModel) {
    if (!nativeRuntime) return;
    const confirmed = await confirmAction(
      `Delete ${entry.name}? This removes the downloaded model file from Yap.`,
      'Delete',
    );
    if (!confirmed) return;
    try {
      await invokeRuntime('models.local.delete', { id: entry.id });
      if (model.trim() === entry.id) model = '';
      await loadInstalled();
    } catch (error) {
      rowErrors = { ...rowErrors, [entry.id]: errorMessage(error) };
    }
  }

  async function revealFolder() {
    if (!nativeRuntime) return;
    try {
      await invokeRuntime('models.local.reveal');
    } catch (error) {
      listError = errorMessage(error);
    }
  }

  async function useExisting() {
    const path = existingPath.trim();
    if (!path || existingChecking) return;
    existingError = '';
    existingInfo = null;
    if (!nativeRuntime) {
      model = path;
      return;
    }
    existingChecking = true;
    try {
      const info = await invokeRuntime<InspectedLocalModel>('models.local.inspect', { path });
      existingInfo = info;
      model = info.path || path;
      existingPath = '';
    } catch (error) {
      existingError = errorMessage(error);
    } finally {
      existingChecking = false;
    }
  }

  function toggleLanguage(code: string) {
    languageSeed = speechLocale;
    languages = languages.includes(code)
      ? languages.filter((language) => language !== code)
      : [...languages, code];
  }

  function clearLanguages() {
    languageSeed = speechLocale;
    languages = [];
  }

  function chooseSort(value: LocalModelSort) {
    sort = value;
    openMenu = null;
  }

  function toggleMenu(menu: 'language' | 'sort') {
    openMenu = openMenu === menu ? null : menu;
    if (openMenu === 'language') {
      languageQuery = '';
      pinnedLanguages = [...languages];
    }
  }

  function onWindowClick(event: MouseEvent) {
    if (!openMenu) return;
    const target = event.target as HTMLElement | null;
    if (target?.closest('.lm-menu-anchor')) return;
    openMenu = null;
  }

  function onWindowKeydown(event: KeyboardEvent) {
    if (event.key === 'Escape' && openMenu) {
      event.stopPropagation();
      openMenu = null;
    }
  }

  // ── Row helpers ───────────────────────────────────────────────────────

  function isActiveStatus(status: LocalDownloadEvent['status']): boolean {
    return status === 'started' || status === 'progress' || status === 'verifying';
  }

  function downloadFor(id: string): LocalDownloadEvent | null {
    const event = downloads[id];
    return event && isActiveStatus(event.status) ? event : null;
  }

  function downloadPercent(event: LocalDownloadEvent): number {
    if (event.status === 'verifying') return 100;
    return progressPercent(event.transferred, event.total, event.percent);
  }

  function downloadLabel(event: LocalDownloadEvent): string {
    if (event.status === 'verifying') return 'Verifying download';
    if (event.total && event.transferred !== undefined) {
      return `${formatModelSize(event.transferred) || '0 MB'} of ${formatModelSize(event.total)}`;
    }
    return 'Starting download';
  }

  function withoutKey<T>(record: Record<string, T>, key: string): Record<string, T> {
    const next = { ...record };
    delete next[key];
    return next;
  }

  // ── Events ────────────────────────────────────────────────────────────

  const unlisteners: Unlisten[] = [];
  let destroyed = false;

  function keepListener(pending: Promise<Unlisten>) {
    pending.then((fn) => {
      if (destroyed) fn();
      else unlisteners.push(fn);
    });
  }

  function listenForRuntimeEvents() {
    if (!nativeRuntime) return;
    keepListener(listenRuntimeEvent<LocalDownloadEvent>('models:local-download', (payload) => {
      if (!payload?.id) return;
      if (payload.status === 'finished') {
        downloads = withoutKey(downloads, payload.id);
        if (pendingUse === payload.id) {
          model = payload.id;
          pendingUse = null;
        }
        void loadInstalled();
      } else if (payload.status === 'error') {
        downloads = withoutKey(downloads, payload.id);
        if (pendingUse === payload.id) pendingUse = null;
        rowErrors = { ...rowErrors, [payload.id]: payload.error || 'The download failed. Try again.' };
      } else if (payload.status === 'cancelled') {
        downloads = withoutKey(downloads, payload.id);
        if (pendingUse === payload.id) pendingUse = null;
      } else {
        downloads = { ...downloads, [payload.id]: payload };
      }
    }));

    keepListener(listenRuntimeEvent<LocalCatalogResponse>('models:catalog-updated', (payload) => {
      if (payload?.catalog) loaded = catalogFromResponse(payload);
    }));

    keepListener(onRuntimeFocusChanged((focused) => {
      if (focused) void loadInstalled();
    }));
  }

  listenForRuntimeEvents();

  onDestroy(() => {
    destroyed = true;
    for (const unlisten of unlisteners) unlisten();
  });
</script>

<svelte:window onclick={onWindowClick} onkeydown={onWindowKeydown} />

{#snippet downloadIcon()}
  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
    <path d="M8 2.5v7.5M4.8 7 8 10.2 11.2 7M3 12.5h10" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
{/snippet}

{#snippet languageIcon()}
  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
    <path d="M2 3.5h6M5 2v1.5M3.5 3.5c.4 2.2 1.9 4 3.9 4.9M6.6 3.5C6.1 5.8 4.6 7.7 2.5 8.6" stroke-linecap="round" stroke-linejoin="round" />
    <path d="m8.5 14 2.6-6.2L13.7 14M9.4 12h3.4" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
{/snippet}

{#snippet checkIcon()}
  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" aria-hidden="true">
    <path d="m3.5 8.5 3 3 6-7" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
{/snippet}

<div class="field-row local-model-picker">
  <div class="local-models-header">
    <div class="field-copy">
      <span class="field-label">Models</span>
      <span class="field-description">
        Grades and speeds come from Handy's benchmark GPU, not your computer.
        Streaming models show your words live in the pill while you talk.
      </span>
    </div>
  </div>

  {#if !selectedValue && pendingDownloadModel}
    <div class="model-setup-state lm-status" role="status">
      <div class="field-copy">
        <span class="model-setup-title">Downloading {pendingDownloadModel.name}</span>
        <span class="field-description">Yap will use it when the download finishes.</span>
      </div>
    </div>
  {:else if !selectedValue}
    <div class="model-setup-state lm-status" role="status">
      <div class="field-copy">
        <span class="model-setup-title">Choose a model</span>
        <span class="field-description">Download a model below to dictate offline. It stays on this computer.</span>
      </div>
    </div>
  {:else if selectedIsPath}
    <div class="lm-status lm-status-quiet" role="status">
      <div class="field-copy">
        <span class="lm-status-title">Using {existingInfo?.name || fileNameFromPath(selectedValue)}</span>
        <span class="field-description lm-path" title={selectedValue}>{selectedValue}</span>
      </div>
      <button class="btn" type="button" onclick={() => { model = ''; existingInfo = null; }}>Clear</button>
    </div>
  {:else if loaded && !selectedModel}
    <div class="model-setup-state lm-status" role="status">
      <div class="field-copy">
        <span class="model-setup-title">Choose a new model</span>
        <span class="field-description">
          Your previous model, {selectedValue}, isn't available anymore. Pick one below to keep dictating offline.
        </span>
      </div>
    </div>
  {:else if selectedModel && !selectedInstalled && installedList}
    {@const active = downloadFor(selectedModel.id)}
    <div class="model-setup-state lm-status" role="status">
      <div class="field-copy">
        <span class="model-setup-title">{selectedModel.name} isn't downloaded yet</span>
        <span class="field-description">
          {active ? 'Downloading now. You can dictate once it finishes.' : 'Download it to start dictating.'}
        </span>
      </div>
      {#if !active}
        <button
          class="btn btn-primary lm-btn-icon"
          type="button"
          disabled={!!activeDownloadId || !nativeRuntime}
          onclick={() => selectedModel && downloadModel(selectedModel)}
        >
          {@render downloadIcon()}
          Download
        </button>
      {/if}
    </div>
  {:else if selectedModel && selectedInstalled && !selectedVisible}
    <div class="lm-status lm-status-quiet" role="status">
      <div class="field-copy">
        <span class="lm-status-title">Using {selectedModel.name}</span>
        <span class="field-description">Hidden by the current filters.</span>
      </div>
    </div>
  {/if}

  <div class="lm-toolbar">
    <label class="lm-search">
      <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
        <circle cx="7" cy="7" r="4.5" />
        <path d="m10.5 10.5 3 3" stroke-linecap="round" />
      </svg>
      <span class="sr-only">Search models</span>
      <input class="input" type="search" placeholder="Search models" bind:value={query} />
    </label>

    <div class="lm-menu-anchor">
      <button
        class="btn lm-toolbar-btn"
        type="button"
        aria-haspopup="true"
        aria-expanded={openMenu === 'language'}
        onclick={() => toggleMenu('language')}
      >
        {@render languageIcon()}
        <span class="lm-toolbar-label">{languageButtonLabel}</span>
      </button>
      {#if openMenu === 'language'}
        <div class="lm-menu lm-language-menu" role="group" aria-label="Filter by language">
          <input
            class="input lm-menu-search"
            type="search"
            placeholder="Find a language"
            bind:value={languageQuery}
          />
          <div class="lm-menu-list">
            {#each filteredLanguages as language (language.code)}
              <label class="lm-menu-check">
                <input
                  type="checkbox"
                  checked={languages.includes(language.code)}
                  onchange={() => toggleLanguage(language.code)}
                />
                <span>{language.label}</span>
              </label>
            {:else}
              <span class="lm-menu-empty">No languages match.</span>
            {/each}
          </div>
          <div class="lm-menu-footer">
            <span>{languages.length === 0 ? 'Showing every language' : `${languages.length} selected`}</span>
            <button class="lm-link" type="button" disabled={languages.length === 0} onclick={clearLanguages}>
              Clear
            </button>
          </div>
        </div>
      {/if}
    </div>

    <div class="lm-menu-anchor">
      <button
        class="btn lm-toolbar-btn"
        type="button"
        aria-haspopup="true"
        aria-expanded={openMenu === 'sort'}
        onclick={() => toggleMenu('sort')}
      >
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
          <path d="M5 13V3M2.5 5.5 5 3l2.5 2.5M11 3v10M8.5 10.5 11 13l2.5-2.5" stroke-linecap="round" stroke-linejoin="round" />
        </svg>
        <span class="lm-toolbar-label">{sortLabel}</span>
      </button>
      {#if openMenu === 'sort'}
        <div class="lm-menu lm-sort-menu" role="radiogroup" aria-label="Sort models">
          {#each localModelSorts as option (option.value)}
            <button
              class="lm-menu-item"
              class:active={sort === option.value}
              type="button"
              role="radio"
              aria-checked={sort === option.value}
              onclick={() => chooseSort(option.value)}
            >
              <span>{option.label}</span>
              {#if sort === option.value}
                {@render checkIcon()}
              {/if}
            </button>
          {/each}
        </div>
      {/if}
    </div>
  </div>

  <div class="lm-list" role="list" aria-busy={!loaded || catalogLoading}>
    {#if !loaded}
      <div class="lm-empty">Loading models...</div>
    {:else if rows.length === 0}
      <div class="lm-empty">
        {#if query.trim()}
          <span class="history-empty-title">No models match "{query.trim()}"</span>
          <span class="lm-empty-actions">
            <button class="lm-link" type="button" onclick={() => { query = ''; }}>Clear search</button>
            {#if !showAll}
              <button class="lm-link" type="button" onclick={() => { showAll = true; }}>Search all models</button>
            {/if}
          </span>
        {:else if languages.length > 0}
          <span class="history-empty-title">
            No {showAll ? '' : 'recommended '}models speak {languages.map(languageLabel).join(' and ')}
          </span>
          {#if !showAll}
            <button class="lm-link" type="button" onclick={() => { showAll = true; }}>Show all models</button>
          {:else}
            <button class="lm-link" type="button" onclick={clearLanguages}>Show every language</button>
          {/if}
        {:else}
          <span class="history-empty-title">No models available</span>
        {/if}
      </div>
    {:else}
      {#each rows as row (row.model.id)}
        {@const entry = row.model}
        {@const installed = installedIds.has(entry.id)}
        {@const selected = selectedValue === entry.id}
        {@const active = downloadFor(entry.id)}
        <div class="lm-row" class:selected role="listitem">
          <div class="lm-row-main">
            <div class="lm-row-title">
              <span class="lm-name">{entry.name}</span>
              {#each row.roles as role (role)}
                <span class="lm-badge lm-badge-pick">
                  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
                    <path d="m8 2.2 1.75 3.6 3.95.55-2.87 2.77.7 3.93L8 11.2l-3.53 1.85.7-3.93L2.3 6.35l3.95-.55Z" stroke-linejoin="round" />
                  </svg>
                  {roleLabels[role]}
                </span>
              {/each}
              {#if entry.capabilities.streaming}
                <span class="lm-badge">
                  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
                    <path d="M2.5 7v2M5 5v6M7.5 3v10M10 5.5v5M12.5 7v2" stroke-linecap="round" />
                  </svg>
                  Streaming
                </span>
              {/if}
              {#if entry.capabilities.translate}
                <span class="lm-badge">
                  {@render languageIcon()}
                  Translate
                </span>
              {/if}
            </div>
            {#if entry.description}
              <span class="lm-description">{entry.description}</span>
            {/if}
            <div class="lm-stats">
              {#each row.grades as grade (grade.language)}
                <span>
                  {languageLabel(grade.language)}: <strong>{grade.label}</strong>
                  {#if row.grades.length === 1}({formatErrorPercent(grade.error)} error){/if}
                </span>
              {/each}
              {#if row.waitSeconds !== undefined}
                <span>Speed: <strong>{formatWaitSeconds(row.waitSeconds)} s</strong> / 30 s</span>
              {/if}
              {#if row.grades.length === 0 && row.waitSeconds === undefined}
                <span>Not benchmarked</span>
              {/if}
              {#if entry.languages.length > 1}
                <span>{entry.languages.length} languages</span>
              {/if}
              {#if row.sizeBytes}
                <span>{formatModelSize(row.sizeBytes)}</span>
              {/if}
            </div>
            {#if active}
              <div
                class="model-progress"
                role="progressbar"
                aria-label={`Download progress for ${entry.name}`}
                aria-valuemin="0"
                aria-valuemax="100"
                aria-valuenow={downloadPercent(active)}
              >
                <div class="model-progress-header">
                  <span>{downloadLabel(active)}</span>
                  {#if active.status !== 'verifying'}
                    <span>{downloadPercent(active)}%</span>
                  {/if}
                </div>
                <div class="update-progress-track lm-progress-track">
                  <div
                    class="update-progress-fill"
                    class:lm-progress-verifying={active.status === 'verifying'}
                    style={`width: ${downloadPercent(active)}%`}
                  ></div>
                </div>
              </div>
            {/if}
            {#if rowErrors[entry.id]}
              <span class="field-description update-error">{rowErrors[entry.id]}</span>
            {/if}
          </div>

          <div class="lm-row-actions">
            {#if active}
              <button
                class="btn"
                type="button"
                aria-label={`Cancel download of ${entry.name}`}
                disabled={active.status === 'verifying'}
                onclick={() => cancelDownload(entry.id)}
              >
                Cancel
              </button>
            {:else if installed}
              {#if selected}
                <span class="lm-selected">
                  {@render checkIcon()}
                  Selected
                </span>
              {:else}
                <button
                  class="btn"
                  type="button"
                  aria-label={`Use model ${entry.name}`}
                  onclick={() => { model = entry.id; }}
                >
                  Use
                </button>
              {/if}
              <button
                class="icon-button danger lm-delete"
                type="button"
                aria-label={`Delete model ${entry.name}`}
                title="Delete"
                onclick={() => deleteModel(entry)}
              >
                <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true">
                  <path d="M3 4.5h10M6.5 4.5V3h3v1.5M4.5 4.5l.6 8.5h5.8l.6-8.5M6.8 7v4M9.2 7v4" stroke-linecap="round" stroke-linejoin="round" />
                </svg>
              </button>
            {:else}
              <button
                class="btn lm-btn-icon"
                type="button"
                aria-label={`Download model ${entry.name}`}
                title={activeDownloadId ? 'Wait for the current download to finish' : undefined}
                disabled={!nativeRuntime || !!activeDownloadId}
                onclick={() => downloadModel(entry)}
              >
                {@render downloadIcon()}
                Download
              </button>
            {/if}
          </div>
        </div>
      {/each}
    {/if}
  </div>

  <div class="lm-footer">
    <label class="checkbox-row">
      <input type="checkbox" bind:checked={showAll} />
      <span class="checkbox-label">Show all models</span>
    </label>
    {#if nativeRuntime}
      <button class="lm-link" type="button" onclick={revealFolder}>Open models folder</button>
    {/if}
  </div>

  {#if listError}
    <span class="field-description update-error">{listError}</span>
  {/if}

  <div class="model-search-row lm-existing">
    <input
      class="input"
      type="text"
      placeholder="Already downloaded elsewhere? Paste the model file or folder path"
      aria-label="Model file or folder path"
      bind:value={existingPath}
      onkeydown={(event) => {
        if (event.key === 'Enter') void useExisting();
      }}
    />
    <button
      class="btn"
      type="button"
      disabled={!existingPath.trim() || existingChecking}
      onclick={useExisting}
    >
      {existingChecking ? 'Checking' : 'Use existing'}
    </button>
  </div>
  {#if existingError}
    <span class="field-description update-error">{existingError}</span>
  {/if}
</div>
