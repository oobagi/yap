<script lang="ts">
  import { onDestroy, onMount, tick, untrack } from 'svelte';
  import LocalModelPicker from '../settings/LocalModelPicker.svelte';
  import SetupPill from './SetupPill.svelte';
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

  let config = $state<AppConfig | null>(null);
  let step = $state<Step>(restoredStep());
  let saving = $state(false);
  let saveError = $state('');
  let showKey = $state(false);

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

  // The pill. Setup opens out of it, and tucks back in while a model downloads
  // or another app is in front.
  let pill = $state<ReturnType<typeof SetupPill> | null>(null);
  let entrance = $state<'away' | 'idle' | 'pill' | null>('away');
  let tucked = $state(false);
  let downloaded = $state(false);
  let leaving = $state(false);
  let realPill = $state(false);
  let focused = true;
  let askingForMicrophone = false;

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

  let downloadPercent = $derived.by((): number | null => {
    const active = step === 'speech' ? download : step === 'cleanup' ? ollamaPull : null;
    return active ? Math.round(percentOf(active)) : null;
  });
  let pillLabel = $derived(downloadPercent !== null ? `${downloadPercent}%` : downloaded ? 'Ready' : 'Set up Yap');

  function restoredStep(): Step {
    const saved = localStorage.getItem(STEP_KEY) as Step | null;
    // The last step needs the save that comes before it.
    return saved && steps.includes(saved) && saved !== 'try' ? saved : 'welcome';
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
    // macOS takes focus to ask; setup waits behind its question.
    askingForMicrophone = true;
    try {
      permissions = await invokeRuntimeOptional<PermissionStatus>('permissions.request_microphone');
    } finally {
      askingForMicrophone = false;
    }
  }

  async function requestAccessibility() {
    // Yap relaunches once access is granted; setup resumes on this step.
    permissions = await invokeRuntimeOptional<PermissionStatus>('permissions.request_accessibility');
  }

  async function downloadModel(model: CatalogModel) {
    downloadError = '';
    download = { id: model.id, status: 'started', total: modelFileSize(model) };
    tuck();
    try {
      await invokeRuntime('models.local.download', { id: model.id });
    } catch (error) {
      download = null;
      downloadError = errorMessage(error);
      open();
    }
  }

  async function cancelModelDownload() {
    if (!download) return;
    await invokeRuntimeOptional('models.local.cancel', { id: download.id });
  }

  async function pullFormatter() {
    ollamaError = '';
    ollamaPull = { id: FORMATTER_MODEL, model: FORMATTER_MODEL, status: 'started' };
    tuck();
    try {
      await invokeRuntime('models.ollama.pull', { id: FORMATTER_MODEL });
    } catch (error) {
      ollamaPull = null;
      ollamaError = errorMessage(error);
      open();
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

  // ── The pill ─────────────────────────────────────────────────────────

  onMount(() => {
    const timers = [
      setTimeout(() => (entrance = 'idle'), 300),
      setTimeout(() => {
        entrance = 'pill';
        pill?.ripple();
      }, 1000),
      setTimeout(() => (entrance = null), 1700),
    ];
    return () => timers.forEach(clearTimeout);
  });

  function tuck() {
    tucked = true;
    downloaded = false;
  }

  function open() {
    tucked = false;
    downloaded = false;
  }

  /** A finished download opens setup again, unless the user is off in another app. */
  function downloadDone() {
    if (!tucked) return;
    downloaded = true;
    pill?.hop();
    if (focused) setTimeout(open, 700);
  }

  function onFocusChanged(now: boolean) {
    focused = now;
    if (now) open();
    // The first look plays out, and the last step stays up: that's where the words land.
    else if (!entrance && step !== 'try' && !askingForMicrophone) tuck();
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
    showKey = false;
    localStorage.setItem(STEP_KEY, target);
  }

  function finish() {
    localStorage.removeItem(STEP_KEY);
    // The card folds into the pill, which stays.
    leaving = true;
    setTimeout(() => {
      void hideWindow('setup');
    }, 650);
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
      downloadDone();
    } else if (payload.status === 'error') {
      download = null;
      downloadError = payload.error || 'The download failed. Try again.';
      if (focused) open();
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
      downloadDone();
    } else if (payload.status === 'error') {
      ollamaPull = null;
      ollamaError = payload.error || payload.message || 'The download failed. Try again.';
      if (focused) open();
    } else {
      ollamaPull = payload;
    }
  }));

  keepListener(listenRuntimeEvent<LocalCatalogResponse>('models:catalog-updated', (payload) => {
    if (payload?.catalog) catalog = catalogFromResponse(payload);
  }));

  keepListener(listenRuntimeEvent('overlay:ready', () => (realPill = true)));

  keepListener(onRuntimeFocusChanged((now) => {
    onFocusChanged(now);
    if (!now) return;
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

{#snippet head(glyph: string, title: string, sub = '')}
  <div class="setup-head">
    <span class="setup-glyph">{@render icon(glyph, 26)}</span>
    <h1>{title}</h1>
    {#if sub}<p class="setup-sub">{sub}</p>{/if}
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
  <div class="update-progress setup-progress">
    <div class="update-progress-header"><span>{label}</span><span>{Math.round(value)}%</span></div>
    <div class="update-progress-track lm-progress-track"><div class="update-progress-fill" style:width="{value}%"></div></div>
  </div>
{/snippet}

{#snippet cloudFields(providers: CloudProvider[], provider: string, setProvider: (value: string) => void, key: string, setKey: (value: string) => void, keyOptional: boolean)}
  <div class="setup-cloud">
    <div class="segmented-control" role="radiogroup" aria-label="Service">
      {#each providers as choice}
        <label class="segment-option">
          <input
            type="radio"
            name="cloud-service"
            value={choice.value}
            checked={provider === choice.value}
            onchange={() => setProvider(choice.value)}
          />
          <span>{choice.label}</span>
        </label>
      {/each}
    </div>
    <div class="password-wrapper">
      <input
        class="input"
        type={showKey ? 'text' : 'password'}
        autocomplete="off"
        spellcheck="false"
        placeholder={keyOptional ? 'Same key as speech' : 'Paste your API key'}
        value={key}
        oninput={(event) => setKey(event.currentTarget.value)}
      />
      <button
        class="password-toggle"
        type="button"
        aria-label={showKey ? 'Hide API key' : 'Show API key'}
        onclick={() => (showKey = !showKey)}
      >
        <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">
          <path d="M1 8s2.5-5 7-5 7 5 7 5-2.5 5-7 5-7-5-7-5Z" />
          <circle cx="8" cy="8" r="2" />
          {#if !showKey}<line x1="2" y1="14" x2="14" y2="2" />{/if}
        </svg>
      </button>
    </div>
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

<SetupPill
  bind:this={pill}
  state={leaving ? 'gone' : (entrance ?? (tucked ? 'pill' : 'card'))}
  label={entrance ? '' : pillLabel}
  progress={downloadPercent ?? (downloaded ? 100 : null)}
  lifted={step === 'try'}
  {realPill}
  onopen={open}
>
  <main class="setup" class:centered={step === 'welcome'}>
    {#key step}
      <section class="setup-step">
        {#if step === 'welcome'}
          <img class="setup-icon" src="./favicon.png" alt="" />
          <h1>Welcome to Yap</h1>
          <p class="setup-lead">Hold a key, talk, and your words land wherever you type.</p>
        {:else if step === 'permissions'}
          {@render head('shield', 'Allow access', 'So Yap can hear you and type for you.')}
          <div class="setup-list">
            <div class="setup-row">
              <span class="setup-option-icon">{@render icon('mic')}</span>
              <span class="setup-row-text">
                <span class="setup-row-label">Microphone</span>
                <span class="setup-row-detail">Hears you while you talk</span>
              </span>
              {#if permissions?.microphone === 'granted'}
                <span class="setup-ok">{@render check()} Allowed</span>
              {:else}
                <button class="btn" type="button" onclick={requestMicrophone}>
                  {permissions?.microphone === 'denied' || permissions?.microphone === 'restricted' ? 'Open Settings' : 'Allow'}
                </button>
              {/if}
            </div>
            <div class="setup-row">
              <span class="setup-option-icon">{@render icon('access')}</span>
              <span class="setup-row-text">
                <span class="setup-row-label">Accessibility</span>
                <span class="setup-row-detail">Types into your apps. Yap restarts after.</span>
              </span>
              {#if permissions?.accessibility}
                <span class="setup-ok">{@render check()} Allowed</span>
              {:else}
                <button class="btn" type="button" onclick={requestAccessibility}>Allow</button>
              {/if}
            </div>
          </div>
        {:else if step === 'speech'}
          {@render head('mic', 'Speech to text', 'Turns your voice into text.')}
          <div class="setup-list" role="radiogroup" aria-label="Speech to text">
            <div class="setup-choice" class:selected={speechChoice === 'local'}>
              {@render option(speechChoice === 'local', 'laptop', 'On this computer', 'Free, private, and offline', () => (speechChoice = 'local'), 'Recommended')}
              {#if speechChoice === 'local'}
                <div class="setup-panel">
                  {#if !catalog}
                    <div class="setup-muted">Loading models…</div>
                  {:else if chosenModel}
                    <div class="setup-model">
                      <button type="button" class="setup-select" aria-expanded={showAllModels} onclick={() => (showAllModels = !showAllModels)}>
                        <span class="setup-select-name">{chosenModel.name}</span>
                        <span class="setup-select-meta">{formatModelSize(modelFileSize(chosenModel))}</span>
                        <svg class="setup-select-chevron" viewBox="0 0 16 16" width="15" height="15" aria-hidden="true">
                          <path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" />
                        </svg>
                      </button>
                      {#if chosenInstalled}
                        <span class="setup-ok">{@render check()} Ready</span>
                      {:else if download && download.id === chosenModel.id}
                        <button class="btn" type="button" onclick={cancelModelDownload}>Cancel</button>
                      {:else}
                        <button class="btn btn-primary" type="button" disabled={!!download} onclick={() => chosenModel && downloadModel(chosenModel)}>Download</button>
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
                {@render option(speechChoice === 'apple', 'apple', 'Apple speech', 'Built into macOS 26', () => (speechChoice = 'apple'))}
              </div>
            {/if}
            <div class="setup-choice" class:selected={speechChoice === 'cloud'}>
              {@render option(speechChoice === 'cloud', 'cloud', 'Cloud service', 'Needs an API key', () => (speechChoice = 'cloud'))}
              {#if speechChoice === 'cloud'}
                <div class="setup-panel">
                  {@render cloudFields(speechClouds, speechCloud, (value) => (speechCloud = value), speechKey, (value) => (speechKey = value), false)}
                </div>
              {/if}
            </div>
          </div>
        {:else if step === 'cleanup'}
          {@render head('pen', 'Cleanup', 'Fixes punctuation and removes filler words like “um.”')}
          <div class="setup-list" role="radiogroup" aria-label="Cleanup">
            <div class="setup-choice" class:selected={cleanupChoice === 'ollama'}>
              {@render option(cleanupChoice === 'ollama', 'laptop', 'On this computer', 'Free and private, using Ollama', () => (cleanupChoice = 'ollama'), 'Recommended')}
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
                      <button class="btn btn-primary" type="button" onclick={() => openExternal('https://ollama.com/download')}>Get Ollama</button>
                    {:else if formatterInstalled}
                      <span class="setup-ok">{@render check()} Ready</span>
                    {:else if !ollamaPull}
                      <button class="btn btn-primary" type="button" onclick={pullFormatter}>Download</button>
                    {/if}
                  </div>
                  {#if ollamaPull}
                    {@render progress(percentOf(ollamaPull), 'Downloading')}
                  {/if}
                  {#if ollamaError}<div class="setup-error">{ollamaError}</div>{/if}
                </div>
              {/if}
            </div>
            {#if isMac}
              <div class="setup-choice" class:selected={cleanupChoice === 'apple'}>
                {@render option(cleanupChoice === 'apple', 'apple', 'Apple Intelligence', 'Built into macOS', () => (cleanupChoice = 'apple'))}
              </div>
            {/if}
            <div class="setup-choice" class:selected={cleanupChoice === 'cloud'}>
              {@render option(cleanupChoice === 'cloud', 'cloud', 'Cloud service', 'Needs an API key', () => (cleanupChoice = 'cloud'))}
              {#if cleanupChoice === 'cloud'}
                <div class="setup-panel">
                  {@render cloudFields(cleanupClouds, cleanupCloud, (value) => (cleanupCloud = value), cleanupKey, (value) => (cleanupKey = value), usesSpeechKey)}
                </div>
              {/if}
            </div>
            <div class="setup-choice" class:selected={cleanupChoice === 'off'}>
              {@render option(cleanupChoice === 'off', 'off', 'Off', 'Pastes exactly what you said', () => (cleanupChoice = 'off'))}
            </div>
          </div>
        {:else if step === 'try'}
          {@render head('keyboard', 'Try it')}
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
          <p class="setup-tip">Double-tap <span class="keycap-stack setup-tip-keys">{@render keys()}</span> for hands-free, or click the pill.</p>
        {/if}

        <div class="setup-cta">
          <div class="setup-cta-row">
            {#if stepIndex > 0}
              <button class="btn setup-button back" type="button" onclick={back}>Back</button>
            {/if}
            <button class="btn btn-primary setup-button" type="button" disabled={!canContinue || saving} onclick={next}>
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
</SetupPill>
