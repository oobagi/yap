import { mount } from 'svelte';
import Setup from './lib/setup/Setup.svelte';

const app = mount(Setup, {
  target: document.getElementById('setup')!,
});

export default app;
