import { mount } from 'svelte';
import SetupApp from './lib/setup/SetupApp.svelte';

const app = mount(SetupApp, {
  target: document.getElementById('setup')!,
});

export default app;
