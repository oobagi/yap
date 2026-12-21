<script lang="ts">
  import { onDestroy, tick, untrack } from 'svelte';
  import LocalModelPicker from '../settings/LocalModelPicker.svelte';
  import {
    catalogFromResponse,
    catalogLanguages,
    defaultPickerLanguage,
    formatModelSize,
    loadableAsrModels,
    modelFileSize,
    recommendedRoles,
    type CatalogModel,
    type LoadedCatalog,
    type LocalCatalogResponse,
    type LocalDownloadEvent,
    type LocalModelList,
  } from '../settings/localModels';
  import type { AppConfig, OllamaDownloadEvent, OllamaModelList } from '../settings/metadata';
  import { errorMessage, hotkeyDisplayParts, progressPercent } from '../settings/util';
  import {
    hideWindow,
    invokeRuntime,
    invokeRuntimeOptional,
    listenRuntimeEvent,
    onRuntimeFocusChanged,
    openExternal,
    type Unlisten,
  } from '../runtime/yap';
  import '../settings/settings.css';
  import './setup.css';

  type Step = 'welcome' | 'permissions' | 'speech' | 'cleanup' | 'try';
  type SpeechChoice = 'local' | 'apple' | 'cloud';
  type CleanupChoice = 'ollama' | 'apple' | 'cloud' | 'off';
  type PermissionStatus = { microphone: string; accessibility: boolean };

  const STEP_KEY = 'yap.setup.step';
  const FORMATTER_MODEL = 'qwen3.5:4b';
  const FORMATTER_LABEL = 'Qwen 3.5 4B';

  const userAgent = navigator.userAgent.toLowerCase();
  const isMac = userAgent.includes('macintosh') || userAgent.includes('mac os');

  const steps: Step[] = isMac
    ? ['welcome', 'permissions', 'speech', 'cleanup', 'try']
    : ['welcome', 'speech', 'cleanup', 'try'];

  type CloudProvider = { value: string; label: string; keyUrl: string };

  const speechClouds: CloudProvider[] = [
    { value: 'gemini', label: 'Gemini', keyUrl: 'https://aistudio.google.com/apikey' },
    { value: 'openai', label: 'OpenAI', keyUrl: 'https://platform.openai.com/api-keys' },
    { value: 'deepgram', label: 'Deepgram', keyUrl: 'https://console.deepgram.com/' },
    { value: 'elevenlabs', label: 'ElevenLabs', keyUrl: 'https://elevenlabs.io/app/settings/api-keys' },
  ];
  const cleanupClouds: CloudProvider[] = [
    { value: 'gemini', label: 'Gemini', keyUrl: 'https://aistudio.google.com/apikey' },
    { value: 'openai', label: 'OpenAI', keyUrl: 'https://platform.openai.com/api-keys' },
    { value: 'anthropic', label: 'Anthropic', keyUrl: 'https://console.anthropic.com/settings/keys' },
    { value: 'groq', label: 'Groq', keyUrl: 'https://console.groq.com/keys' },
  ];

  let { onDone }: { onDone?: () => void } = $props();

  let config = $state<AppConfig | null>(null);
  let step = $state<Step>(restoredStep());
  let saving = $state(false);
  let saveError = $state('');

  // Permissions
  let permissions = $state<PermissionStatus | null>(null);
  let permissionPoll: ReturnType<typeof setInterval> | null = null;

  // Speech
  let speechChoice = $state<SpeechChoice>('local');
  let speechCloud = $state('gemini');
  let speechKey = $state('');
  let txModel = $state('');
  let catalog = $state<LoadedCatalog | null>(null);
  let installed = $state<LocalModelList | null>(null);
  let download = $state<LocalDownloadEvent | null>(null);
  let downloadError = $state('');
  let showAllModels = $state(false);

  // Cleanup
  let cleanupChoice = $state<CleanupChoice>('ollama');
  let cleanupCloud = $state('gemini');
  let cleanupKey = $state('');
  let ollama = $state<OllamaModelList | null>(null);
  let ollamaChecking = $state(false);
  let ollamaPull = $state<OllamaDownloadEvent | null>(null);
  let ollamaError = $state('');

  // Try it
  let tryText = $state('');
  let tryInput = $state<HTMLTextAreaElement | null>(null);

  let stepIndex = $derived(steps.indexOf(step));
  let hotkeyParts = $derived(hotkeyDisplayParts(config?.hotkey ?? (isMac ? 'fn' : 'capslock')));

  let recommended = $derived.by((): CatalogModel | null => {
    if (!catalog) return null;
    const language = defaultPickerLanguage(navigator.language, catalogLanguages(catalog));
    const roles = recommendedRoles(catalog, [language]);
    const models = loadableAsrModels(catalog);
    const best = models.find((model) => roles.get(model.id)?.includes('best'));
    return best ?? models.find((model) => roles.has(model.id)) ?? models[0] ?? null;
  });
  let chosenModel = $derived.by((): CatalogModel | null => {
    if (!catalog) return null;
    return catalog.catalog.models.find((model) => model.id === txModel) ?? recommended;
  });
  let chosenInstalled = $derived(
    !!chosenModel && !!installed?.installed.some((model) => model.id === chosenModel?.id),
  );
  let formatterInstalled = $derived(
    !!ollama?.models.some((model) => model.installed && sameOllamaModel(model.id, FORMATTER_MODEL)),
  );
  let usesSpeechKey = $derived(speechChoice === 'cloud' && speechCloud === cleanupCloud);

  let canContinue = $derived.by(() => {
    switch (step) {
      case 'permissions':
        return !!permissions && permissions.microphone === 'granted' && permissions.accessibility;
      case 'speech':
        if (speechChoice === 'local') return chosenInstalled && !!chosenModel;
        if (speechChoice === 'cloud') return speechKey.trim().length > 0;
        return true;
      case 'cleanup':
        if (cleanupChoice === 'ollama') return formatterInstalled;
        if (cleanupChoice === 'cloud') return usesSpeechKey || cleanupKey.trim().length > 0;
        return true;
      default:
        return true;
    }
  });

  function restoredStep(): Step {
    const saved = localStorage.getItem(STEP_KEY) as Step | null;
    return saved && (isMac || saved !== 'permissions') ? saved : 'welcome';
  }

  function sameOllamaModel(a: string, b: string): boolean {
    const normal = (id: string) => id.trim().toLowerCase().replace(/:latest$/, '');
    return normal(a) === normal(b);
  }

  // ── Loading ──────────────────────────────────────────────────────────

  async function loadConfig() {
    config = await invokeRuntimeOptional<AppConfig>('config.get', undefined, 5000);
    if (!config) return;
    if (config.txProvider === 'local') txModel = config.txModel;
  }

  async function loadCatalog() {
    const response = await invokeRuntimeOptional<LocalCatalogResponse>('models.catalog', {}, 10000);
    catalog = catalogFromResponse(response);
  }

  async function loadInstalled() {
    installed = await invokeRuntimeOptional<LocalModelList>('models.local.list', undefined, 5000);
  }

  async function checkPermissions() {
    permissions = await invokeRuntimeOptional<PermissionStatus>('permissions.status', undefined, 2000);
  }

  async function checkOllama() {
    ollamaChecking = true;
    ollamaError = '';
    try {
      ollama = (await invokeRuntimeOptional<OllamaModelList>('models.ollama.list', undefined, 10000)) ?? {
        serviceAvailable: false,
        models: [],
      };
    } finally {
      ollamaChecking = false;
    }
  }

  // ── Actions ──────────────────────────────────────────────────────────

  async function requestMicrophone() {
    permissions = await invokeRuntimeOptional<PermissionStatus>('permissions.request_microphone');
  }

  async function requestAccessibility() {
    // Yap relaunches once access is granted; setup resumes on this step.
    permissions = await invokeRuntimeOptional<PermissionStatus>('permissions.request_accessibility');
  }

  async function downloadModel(model: CatalogModel) {
    downloadError = '';
    download = { id: model.id, status: 'started', total: modelFileSize(model) };
    try {
      await invokeRuntime('models.local.download', { id: model.id });
    } catch (error) {
      download = null;
      downloadError = errorMessage(error);
    }
  }

  async function cancelModelDownload() {
    if (!download) return;
    await invokeRuntimeOptional('models.local.cancel', { id: download.id });
  }

  async function pullFormatter() {
    ollamaError = '';
    ollamaPull = { id: FORMATTER_MODEL, model: FORMATTER_MODEL, status: 'started' };
    try {
      await invokeRuntime('models.ollama.pull', { id: FORMATTER_MODEL });
    } catch (error) {
      ollamaPull = null;
      ollamaError = errorMessage(error);
    }
  }

  async function save(changes: Partial<AppConfig>): Promise<boolean> {
    if (!config) return false;
    saving = true;
    saveError = '';
    try {
      const next = { ...config, ...changes };
      await invokeRuntime('config.save', { config: next });
      config = next;
      return true;
    } catch (error) {
      saveError = errorMessage(error);
      return false;
    } finally {
      saving = false;
    }
  }

  function speechChanges(): Partial<AppConfig> {
    if (speechChoice === 'local') return { txProvider: 'local', txModel: chosenModel?.id ?? '', txApiKey: '' };
    if (speechChoice === 'apple') return { txProvider: 'none', txModel: '', txApiKey: '' };
    return { txProvider: speechCloud, txModel: '', txApiKey: speechKey.trim() };
  }

  function cleanupChanges(): Partial<AppConfig> {
    if (cleanupChoice === 'ollama') return { fmtProvider: 'ollama', fmtModel: FORMATTER_MODEL, fmtApiKey: '' };
    if (cleanupChoice === 'apple') return { fmtProvider: 'apple', fmtModel: '', fmtApiKey: '' };
    if (cleanupChoice === 'cloud') {
      return { fmtProvider: cleanupCloud, fmtModel: '', fmtApiKey: usesSpeechKey ? '' : cleanupKey.trim() };
    }
    return { fmtProvider: 'none', fmtModel: '', fmtApiKey: '' };
  }

  async function next() {
    if (!canContinue || saving) return;
    if (step === 'speech' && !(await save(speechChanges()))) return;
    if (step === 'cleanup' && !(await save(cleanupChanges()))) return;
    // Saving setupComplete starts the hotkey, so the try step can record.
    if (steps[stepIndex + 1] === 'try' && !(await save({ setupComplete: true }))) return;
    if (step === 'try') {
      finish();
      return;
    }
    go(steps[stepIndex + 1]);
  }

  function back() {
    if (stepIndex > 0) go(steps[stepIndex - 1]);
  }

  function go(target: Step) {
    step = target;
    localStorage.setItem(STEP_KEY, target);
  }

  function finish() {
    localStorage.removeItem(STEP_KEY);
    onDone?.();
    void hideWindow('main');
  }

  // ── Step side effects ────────────────────────────────────────────────

  $effect(() => {
    if (step !== 'permissions') return;
    void checkPermissions();
    permissionPoll = setInterval(checkPermissions, 1000);
    return () => {
      if (permissionPoll) clearInterval(permissionPoll);
      permissionPoll = null;
    };
  });

  // Load once per visit; the loaders' own state is untracked so a failed load can't loop.
  $effect(() => {
    if (step !== 'speech') return;
    untrack(() => {
      if (!catalog) void loadCatalog();
      void loadInstalled();
    });
  });

  $effect(() => {
    if (step !== 'cleanup' || cleanupChoice !== 'ollama') return;
    untrack(() => {
      if (!ollama && !ollamaChecking) void checkOllama();
    });
  });

  $effect(() => {
    if (step !== 'try') return;
    void tick().then(() => tryInput?.focus());
  });

  // Pick the downloaded recommendation once it lands.
  $effect(() => {
    if (!txModel && chosenModel && chosenInstalled) txModel = chosenModel.id;
  });

  // ── Runtime events ───────────────────────────────────────────────────

  const unlisteners: Unlisten[] = [];
  let destroyed = false;

  function keepListener(pending: Promise<Unlisten>) {
    pending.then((fn) => {
      if (destroyed) fn();
      else unlisteners.push(fn);
    });
  }

  keepListener(listenRuntimeEvent<LocalDownloadEvent>('models:local-download', (payload) => {
    if (!payload?.id) return;
    if (payload.status === 'finished') {
      download = null;
      txModel = payload.id;
      void loadInstalled();
    } else if (payload.status === 'error') {
      download = null;
      downloadError = payload.error || 'The download failed. Try again.';
    } else if (payload.status === 'cancelled') {
      download = null;
    } else {
      download = payload;
    }
  }));

  keepListener(listenRuntimeEvent<OllamaDownloadEvent>('models:ollama-download', (payload) => {
    if (!payload || !sameOllamaModel(payload.id ?? payload.model, FORMATTER_MODEL)) return;
    if (payload.status === 'finished') {
      ollamaPull = null;
      void checkOllama();
    } else if (payload.status === 'error') {
      ollamaPull = null;
      ollamaError = payload.error || payload.message || 'The download failed. Try again.';
    } else {
      ollamaPull = payload;
    }
  }));

  keepListener(listenRuntimeEvent<LocalCatalogResponse>('models:catalog-updated', (payload) => {
    if (payload?.catalog) catalog = catalogFromResponse(payload);
  }));

  keepListener(onRuntimeFocusChanged((focused) => {
    if (!focused) return;
    if (step === 'cleanup' && cleanupChoice === 'ollama' && !ollamaPull) void checkOllama();
    if (step === 'speech') void loadInstalled();
  }));

  onDestroy(() => {
    destroyed = true;
    for (const unlisten of unlisteners) unlisten();
  });

  void loadConfig();

  function percentOf(event: { transferred?: number; total?: number; percent?: number } | null): number {
    if (!event) return 0;
    return progressPercent(event.transferred, event.total, event.percent);
  }
</script>

{#snippet check(size = 14)}
  <svg viewBox="0 0 16 16" width={size} height={size} aria-hidden="true">
    <path d="M3.5 8.5l3 3 6-7" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" />
  </svg>
{/snippet}

{#snippet icon(name: string, size = 20)}
  <svg viewBox="0 0 24 24" width={size} height={size} aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
    {#if name === 'shield'}
      <path d="M12 3l7 3v5.5c0 4.3-2.9 7.7-7 9.5-4.1-1.8-7-5.2-7-9.5V6z" /><path d="M9 12l2.2 2.2L15.5 10" />
    {:else if name === 'mic'}
      <rect x="9" y="3" width="6" height="11" rx="3" /><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21" />
    {:else if name === 'pen'}
      <path d="M4 7h9M4 12h6M4 17h4" /><path d="M14 19.5l6.2-6.2a1.6 1.6 0 0 0-2.3-2.3L11.7 17.2 11 20z" />
    {:else if name === 'keyboard'}
      <rect x="2.5" y="6" width="19" height="12" rx="2.5" /><path d="M6.5 10h.01M10 10h.01M13.5 10h.01M17 10h.01M8 14h8" />
    {:else if name === 'laptop'}
      <rect x="4" y="5" width="16" height="11" rx="1.8" /><path d="M2.5 19h19" />
    {:else if name === 'apple'}
      <path transform="translate(2.4 2.2) scale(0.8)" fill="currentColor" stroke="none" d="M12.152 6.896c-.948 0-2.415-1.078-3.96-1.04-2.04.027-3.91 1.183-4.961 3.014-2.117 3.675-.546 9.103 1.519 12.09 1.013 1.454 2.208 3.09 3.792 3.039 1.52-.065 2.09-.987 3.935-.987 1.831 0 2.35.987 3.96.948 1.637-.026 2.676-1.48 3.676-2.948 1.156-1.688 1.636-3.325 1.662-3.415-.039-.013-3.182-1.221-3.22-4.857-.026-3.04 2.48-4.494 2.597-4.559-1.429-2.09-3.623-2.324-4.39-2.376-2-.156-3.675 1.09-4.61 1.09zM15.53 3.83c.843-1.012 1.4-2.427 1.245-3.83-1.207.052-2.662.805-3.532 1.818-.78.896-1.454 2.338-1.273 3.714 1.338.104 2.715-.688 3.559-1.701" />
    {:else if name === 'cloud'}
      <path d="M7 18.5h10a4 4 0 0 0 .6-7.95A5.5 5.5 0 0 0 7.1 9.1 4.7 4.7 0 0 0 7 18.5z" />
    {:else if name === 'off'}
      <circle cx="12" cy="12" r="8.5" /><path d="M6 6l12 12" />
    {:else if name === 'access'}
      <circle cx="12" cy="4.8" r="1.6" /><path d="M5 8.5l7 1.5 7-1.5M12 10v4.5M12 14.5l-3 6M12 14.5l3 6" />
    {/if}
  </svg>
{/snippet}

{#snippet head(glyph: string, title: string, sub: string)}
  <div class="setup-head">
    <span class="setup-glyph">{@render icon(glyph, 26)}</span>
    <h1>{title}</h1>
    <p class="setup-sub">{sub}</p>
  </div>
{/snippet}

{#snippet option(selected: boolean, glyph: string, label: string, detail: string, choose: () => void, badge = '')}
  <button type="button" class="setup-option" role="radio" aria-checked={selected} onclick={choose}>
    <span class="setup-option-icon">{@render icon(glyph)}</span>
    <span class="setup-row-text">
      <span class="setup-row-label">{label}{#if badge}<span class="setup-badge">{badge}</span>{/if}</span>
      {#if detail}<span class="setup-row-detail">{detail}</span>{/if}
    </span>
    <span class="setup-mark" class:selected aria-hidden="true">{#if selected}{@render check(11)}{/if}</span>
  </button>
{/snippet}

{#snippet progress(value: number, label: string)}
  <div class="setup-progress">
    <div class="setup-progress-meta"><span>{label}</span><span>{Math.round(value)}%</span></div>
    <div class="setup-progress-track"><div class="setup-progress-fill" style:width="{value}%"></div></div>
  </div>
{/snippet}

{#snippet cloudFields(providers: CloudProvider[], provider: string, setProvider: (value: string) => void, key: string, setKey: (value: string) => void, keyOptional: boolean)}
  <div class="setup-cloud">
    <div class="setup-segments" role="radiogroup" aria-label="Service">
      {#each providers as choice}
        <button
          type="button"
          role="radio"
          aria-checked={provider === choice.value}
          class="setup-segment"
          class:active={provider === choice.value}
          onclick={() => setProvider(choice.value)}
        >{choice.label}</button>
      {/each}
    </div>
    <input
      class="setup-field"
      type="password"
      autocomplete="off"
      spellcheck="false"
      placeholder={keyOptional ? 'Same key as speech' : 'Paste your API key'}
      value={key}
      oninput={(event) => setKey(event.currentTarget.value)}
    />
    {#if !keyOptional}
      {@const current = providers.find((choice) => choice.value === provider)}
      {#if current}
        <button class="setup-link" type="button" onclick={() => openExternal(current.keyUrl)}>Get a {current.label} key</button>
      {/if}
    {/if}
  </div>
{/snippet}

{#snippet keys()}
  {#each hotkeyParts as part, index}
    <span class="keycap">{part}</span>
    {#if index < hotkeyParts.length - 1}<span class="keycap-plus">+</span>{/if}
  {/each}
{/snippet}

<div class="setup" class:platform-macos={isMac}>
  <header class="setup-titlebar">
    <ol class="setup-dots" class:hidden={step === 'welcome'} aria-label="Setup progress">
      {#each steps.slice(1) as dot, index}
        <li class:done={index + 1 < stepIndex} class:current={dot === step}><span class="sr-only">{dot}</span></li>
      {/each}
    </ol>
  </header>

  <main class="setup-body" class:centered={step === 'welcome'}>
    {#key step}
      <section class="setup-step">
        {#if step === 'welcome'}
          <img class="setup-icon" src="./favicon.png" alt="" />
          <h1>Welcome to Yap</h1>
          <p class="setup-lead">Hold a key, talk, and your words land wherever you type.</p>
          <ol class="setup-overview">
            {#if isMac}<li><span class="setup-option-icon">{@render icon('shield', 18)}</span>Allow access</li>{/if}
            <li><span class="setup-option-icon">{@render icon('mic', 18)}</span>Choose how Yap hears you</li>
            <li><span class="setup-option-icon">{@render icon('pen', 18)}</span>Choose how Yap tidies your words</li>
            <li><span class="setup-option-icon">{@render icon('keyboard', 18)}</span>Try it</li>
          </ol>
        {:else if step === 'permissions'}
          {@render head('shield', 'Allow access', 'Yap needs two permissions to hear you and type for you.')}
          <div class="setup-list">
            <div class="setup-row">
              <span class="setup-option-icon">{@render icon('mic')}</span>
              <span class="setup-row-text">
                <span class="setup-row-label">Microphone</span>
                <span class="setup-row-detail">Hears you while you hold the key</span>
              </span>
              {#if permissions?.microphone === 'granted'}
                <span class="setup-ok">{@render check()} Allowed</span>
              {:else}
                <button class="setup-pill" type="button" onclick={requestMicrophone}>
                  {permissions?.microphone === 'denied' || permissions?.microphone === 'restricted' ? 'Open Settings' : 'Allow'}
                </button>
              {/if}
            </div>
            <div class="setup-row">
              <span class="setup-option-icon">{@render icon('access')}</span>
              <span class="setup-row-text">
                <span class="setup-row-label">Accessibility</span>
                <span class="setup-row-detail">Types your words into the app you're using. Yap restarts once you allow it.</span>
              </span>
              {#if permissions?.accessibility}
                <span class="setup-ok">{@render check()} Allowed</span>
              {:else}
                <button class="setup-pill" type="button" onclick={requestAccessibility}>Allow</button>
              {/if}
            </div>
          </div>
        {:else if step === 'speech'}
          {@render head('mic', 'Speech to text', 'This turns your voice into words. Choose where it runs.')}
          <div class="setup-list" role="radiogroup" aria-label="Speech to text">
            <div class="setup-choice" class:selected={speechChoice === 'local'}>
              {@render option(speechChoice === 'local', 'laptop', 'On this computer', 'Free and private. Works offline.', () => (speechChoice = 'local'), 'Recommended')}
              {#if speechChoice === 'local'}
                <div class="setup-panel">
                  {#if !catalog}
                    <div class="setup-muted">Loading models…</div>
                  {:else if chosenModel}
                    <div class="setup-model">
                      <button type="button" class="setup-select" aria-expanded={showAllModels} onclick={() => (showAllModels = !showAllModels)}>
                        <span class="setup-select-name">{chosenModel.name}</span>
                        <span class="setup-select-meta">{formatModelSize(modelFileSize(chosenModel))}</span>
                        <svg class="setup-select-chevron" viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
                          <path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
                        </svg>
                      </button>
                      {#if chosenInstalled}
                        <span class="setup-ok">{@render check()} Ready</span>
                      {:else if download && download.id === chosenModel.id}
                        <button class="setup-pill" type="button" onclick={cancelModelDownload}>Cancel</button>
                      {:else}
                        <button class="setup-pill primary" type="button" disabled={!!download} onclick={() => chosenModel && downloadModel(chosenModel)}>Download</button>
                      {/if}
                    </div>
                    {#if download && download.id === chosenModel.id}
                      {@render progress(percentOf(download), download.status === 'verifying' ? 'Verifying' : 'Downloading')}
                    {/if}
                    {#if downloadError}<div class="setup-error">{downloadError}</div>{/if}
                    {#if showAllModels}
                      <div class="setup-picker">
                        <LocalModelPicker bind:model={txModel} speechLocale={navigator.language} nativeRuntime compact />
                      </div>
                    {/if}
                  {/if}
                </div>
              {/if}
            </div>
            {#if isMac}
              <div class="setup-choice" class:selected={speechChoice === 'apple'}>
                {@render option(speechChoice === 'apple', 'apple', 'Apple speech', 'Built into macOS 26 and later. Nothing to download.', () => (speechChoice = 'apple'))}
              </div>
            {/if}
            <div class="setup-choice" class:selected={speechChoice === 'cloud'}>
              {@render option(speechChoice === 'cloud', 'cloud', 'Cloud service', 'Gemini, OpenAI, and more. Needs your API key.', () => (speechChoice = 'cloud'))}
              {#if speechChoice === 'cloud'}
                <div class="setup-panel">
                  {@render cloudFields(speechClouds, speechCloud, (value) => (speechCloud = value), speechKey, (value) => (speechKey = value), false)}
                </div>
              {/if}
            </div>
          </div>
        {:else if step === 'cleanup'}
          {@render head('pen', 'Cleanup', 'After Yap hears you, an AI model fixes punctuation and drops filler words before pasting.')}
          <div class="setup-example" aria-label="Example">
            <div class="setup-example-row">
              <span class="setup-example-tag">You say</span>
              <span class="setup-example-said">um so can you send me the uh report by friday</span>
            </div>
            <div class="setup-example-row">
              <span class="setup-example-tag">Yap types</span>
              <span>Can you send me the report by Friday?</span>
            </div>
          </div>
          <div class="setup-list" role="radiogroup" aria-label="Cleanup">
            <div class="setup-choice" class:selected={cleanupChoice === 'ollama'}>
              {@render option(cleanupChoice === 'ollama', 'laptop', 'On this computer', 'Free and private. Runs in Ollama, a free app.', () => (cleanupChoice = 'ollama'), 'Recommended')}
              {#if cleanupChoice === 'ollama'}
                <div class="setup-panel">
                  <div class="setup-model">
                    <div class="setup-select static">
                      <span class="setup-select-name">{FORMATTER_LABEL}</span>
                      <span class="setup-select-meta">{ollama && !ollama.serviceAvailable ? 'Needs Ollama' : '4 GB'}</span>
                    </div>
                    {#if !ollama}
                      <span class="setup-muted">Checking…</span>
                    {:else if !ollama.serviceAvailable}
                      <button class="setup-pill primary" type="button" onclick={() => openExternal('https://ollama.com/download')}>Get Ollama</button>
                    {:else if formatterInstalled}
                      <span class="setup-ok">{@render check()} Ready</span>
                    {:else if !ollamaPull}
                      <button class="setup-pill primary" type="button" onclick={pullFormatter}>Download</button>
                    {/if}
                  </div>
                  {#if ollama && !ollama.serviceAvailable}
                    <p class="setup-hint">Install Ollama and open it. Yap finds it when you come back.</p>
                  {/if}
                  {#if ollamaPull}
                    {@render progress(percentOf(ollamaPull), 'Downloading')}
                  {/if}
                  {#if ollamaError}<div class="setup-error">{ollamaError}</div>{/if}
                </div>
              {/if}
            </div>
            {#if isMac}
              <div class="setup-choice" class:selected={cleanupChoice === 'apple'}>
                {@render option(cleanupChoice === 'apple', 'apple', 'Apple Intelligence', 'Built into macOS. Needs Apple Intelligence turned on.', () => (cleanupChoice = 'apple'))}
              </div>
            {/if}
            <div class="setup-choice" class:selected={cleanupChoice === 'cloud'}>
              {@render option(cleanupChoice === 'cloud', 'cloud', 'Cloud service', 'Gemini, OpenAI, and more. Needs your API key.', () => (cleanupChoice = 'cloud'))}
              {#if cleanupChoice === 'cloud'}
                <div class="setup-panel">
                  {@render cloudFields(cleanupClouds, cleanupCloud, (value) => (cleanupCloud = value), cleanupKey, (value) => (cleanupKey = value), usesSpeechKey)}
                </div>
              {/if}
            </div>
            <div class="setup-choice" class:selected={cleanupChoice === 'off'}>
              {@render option(cleanupChoice === 'off', 'off', 'Off', 'Pastes exactly what you said.', () => (cleanupChoice = 'off'))}
            </div>
          </div>
        {:else if step === 'try'}
          {@render head('keyboard', 'Try it', 'Let go when you finish. Your words appear in the box below.')}
          <div class="keycap-stack setup-keys">
            <span class="setup-try-word">Hold</span>
            {@render keys()}
            <span class="setup-try-word">and talk</span>
          </div>
          <textarea
            bind:this={tryInput}
            bind:value={tryText}
            class="setup-try-box"
            class:filled={tryText.trim().length > 0}
            placeholder="Your words show up here"
            rows="4"
          ></textarea>
          <ul class="setup-tips">
            <li><span class="setup-tip-label">Hands-free</span><span class="setup-tip-text">Double-tap <span class="keycap-stack setup-tip-keys">{@render keys()}</span> to record without holding.</span></li>
            <li><span class="setup-tip-label">The pill</span><span class="setup-tip-text">Click the pill at the bottom of your screen.</span></li>
            <li><span class="setup-tip-label">Settings</span><span class="setup-tip-text">Open it anytime from the Yap icon in your {isMac ? 'menu bar' : 'system tray'}.</span></li>
          </ul>
        {/if}

        <div class="setup-cta">
          <div class="setup-cta-row">
            {#if stepIndex > 0}
              <button class="setup-button secondary" type="button" onclick={back}>Back</button>
            {/if}
            <button class="setup-button" type="button" disabled={!canContinue || saving} onclick={next}>
              {step === 'welcome' ? 'Get started' : step === 'try' ? 'Done' : 'Continue'}
            </button>
          </div>
          {#if step === 'cleanup' && cleanupChoice !== 'off' && !canContinue}
            <button class="setup-link muted" type="button" onclick={() => { cleanupChoice = 'off'; void next(); }}>Skip for now</button>
          {/if}
          {#if saveError}<div class="setup-error">{saveError}</div>{/if}
        </div>
      </section>
    {/key}
  </main>
</div>
