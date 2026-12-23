<script lang="ts">
  import type { Snippet } from 'svelte';
  import { setClickThrough } from '../runtime/yap';

  // The dictation pill, drawn where the overlay draws it (sidecar-overlay's
  // OverlayLayout, win_overlay.rs), that opens into a card and folds back.

  type PillState = 'away' | 'idle' | 'pill' | 'card' | 'gone';

  let {
    state: shape,
    label,
    progress,
    lifted,
    realPill,
    onopen,
    children,
  }: {
    state: PillState;
    /** Beside the bars while tucked in. */
    label: string;
    /** 0...100 fills the bars. */
    progress: number | null;
    /** Raises the card so the real pill shows below it. */
    lifted: boolean;
    /** The dictation pill is on screen. */
    realPill: boolean;
    onopen: () => void;
    children: Snippet;
  } = $props();

  const IDLE = { width: 32, height: 10 };
  const PILL = { width: 62, height: 33 };
  const CARD_WIDTH = 480;
  const IDLE_BOTTOM = navigator.userAgent.includes('Windows') ? 6 : 10;
  const PILL_BOTTOM = 18;
  const LIFTED_BOTTOM = 72;
  const SHADOW_ROOM = 36;
  const BARS = [0.35, 0.5, 0.72, 0.56, 0.86, 1, 0.7, 0.9, 0.6, 0.45, 0.32];

  let shell = $state<HTMLElement | null>(null);
  let bars = $state<HTMLElement | null>(null);
  let labelWidth = $state(0);
  let contentHeight = $state(0);
  let windowHeight = $state(0);

  let isOpen = $derived(shape === 'card');
  let isPill = $derived(shape === 'pill');
  let bottom = $derived(
    isOpen ? (lifted ? LIFTED_BOTTOM : PILL_BOTTOM) : isPill ? PILL_BOTTOM : shape === 'away' ? -40 : IDLE_BOTTOM,
  );
  let cardHeight = $derived(Math.min(contentHeight, windowHeight - bottom - SHADOW_ROOM));
  let size = $derived(
    isOpen
      ? { width: CARD_WIDTH, height: cardHeight }
      : isPill
        ? { width: PILL.width + (label ? labelWidth : 0), height: PILL.height }
        : IDLE,
  );

  const calm = () => window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /** One wave through the bars. */
  export function ripple() {
    if (calm()) return;
    [...(bars?.children ?? [])].forEach((bar, index) => {
      bar.animate([{}, { height: '16px', opacity: 0.9 }, {}], { duration: 340, delay: index * 38, easing: 'ease-in-out' });
    });
  }

  /** "Come back": two short hops. */
  export function hop() {
    if (calm()) return;
    const at = (y: number, offset: number) => ({ translate: `-50% ${y}px`, offset, easing: y ? 'ease-in' : 'ease-out' });
    shell?.animate([at(0, 0), at(-9, 0.25), at(0, 0.5), at(-3, 0.75), at(0, 1)], { duration: 600 });
  }

  // The window covers more than the pill; the rest of it lets the mouse through.
  let clickThrough = true;
  function trackMouse(event: MouseEvent) {
    if (event.buttons) return;
    const outside = !shell?.contains(event.target as Node);
    if (outside === clickThrough) return;
    clickThrough = outside;
    void setClickThrough(outside);
  }
</script>

<svelte:window bind:innerHeight={windowHeight} onmousemove={trackMouse} />

<!-- Holds the pill's place until the real one is up. -->
{#if isOpen && lifted}<div class="setup-handoff" class:done={realPill} style:bottom="{IDLE_BOTTOM}px"></div>{/if}

<div
  bind:this={shell}
  class="setup-shell {shape}"
  style:width="{size.width}px"
  style:height="{size.height}px"
  style:bottom="{bottom}px"
>
  <button class="setup-pill" type="button" tabindex={isPill ? 0 : -1} aria-hidden={!isPill} aria-label={label || 'Yap'} onclick={onopen}>
    <span class="setup-bars" bind:this={bars}>
      {#each BARS as height, index}
        {@const fill = progress === null ? 0 : Math.min(Math.max((progress / 100) * BARS.length - index, 0), 1)}
        <i style:height="{4 + 16 * height * fill}px" style:opacity={0.25 + 0.65 * fill}></i>
      {/each}
    </span>
    <span class="setup-pill-label" class:shown={!!label} bind:offsetWidth={labelWidth}>{label}</span>
  </button>
  <div class="setup-card" inert={!isOpen} style:max-height="{cardHeight}px">
    <div bind:offsetHeight={contentHeight}>{@render children()}</div>
  </div>
</div>
