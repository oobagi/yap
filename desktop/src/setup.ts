import { mount } from 'svelte';
import Setup from './lib/setup/Setup.svelte';

document.documentElement.classList.add('setup-window');

const app = mount(Setup, {
  target: document.getElementById('setup')!,
});

export default app;
