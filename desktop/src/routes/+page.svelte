<script lang="ts">
  import Setup from '$lib/setup/Setup.svelte';
  import type { AppConfig } from '$lib/settings/metadata';
  import { invokeRuntimeOptional, isNativeRuntime, showSettings } from '$lib/runtime/yap';

  // First run (or a setup left open on its last step) shows setup; otherwise a pointer to the tray.
  let mode = $state<'loading' | 'setup' | 'running'>('loading');

  async function decide() {
    if (!isNativeRuntime()) {
      mode = 'setup';
      return;
    }
    const config = await invokeRuntimeOptional<AppConfig>('config.get', undefined, 5000);
    const inProgress = localStorage.getItem('yap.setup.step') !== null;
    mode = !config || !config.setupComplete || inProgress ? 'setup' : 'running';
  }

  void decide();
</script>

{#if mode === 'setup'}
  <Setup onDone={() => (mode = 'running')} />
{:else if mode === 'running'}
  <main class="running">
    <img src="./favicon.png" alt="Yap" width="72" height="72" />
    <h1>Yap</h1>
    <p>Yap is running from the menu bar.</p>
    <button type="button" onclick={() => showSettings()}>Open Settings</button>
  </main>
{/if}

<style>
  .running {
    min-height: 100vh;
    display: grid;
    place-content: center;
    justify-items: center;
    gap: 14px;
    text-align: center;
    font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif;
  }

  h1,
  p {
    margin: 0;
  }

  h1 {
    font-size: 28px;
    font-weight: 700;
  }

  p {
    max-width: 280px;
    color: #888;
    font-size: 14px;
    line-height: 1.45;
  }
</style>
