/** Small helpers shared by the settings window and its pickers. */

import { confirmRuntime } from '../runtime/yap';

export function clampPercent(value: number): number {
  return Math.max(0, Math.min(100, Math.round(value)));
}

/** Percent done from an explicit percent, else from transferred / total bytes. */
export function progressPercent(
  transferred: number | undefined,
  total: number | null | undefined,
  percent: number | null | undefined,
): number {
  if (percent !== undefined && percent !== null) return clampPercent(percent);
  if (!total || total <= 0 || !transferred) return 0;
  return clampPercent((transferred / total) * 100);
}

export function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** A Yap warning dialog with a custom confirm button and Cancel. */
export function confirmAction(message: string, okLabel: string): Promise<boolean> {
  return confirmRuntime(message, {
    title: 'Yap',
    kind: 'warning',
    okLabel,
    cancelLabel: 'Cancel',
  });
}

/** Keycap labels for a hotkey spec like `cmd+shift+space`. */
export function hotkeyDisplayParts(key: string): string[] {
  return key
    .split('+')
    .filter(Boolean)
    .map(hotkeyDisplayPartLabel);
}

export function hotkeyDisplayLabel(key: string): string {
  return key
    .split('+')
    .filter(Boolean)
    .map(hotkeyDisplayPartLabel)
    .join('+');
}

function hotkeyDisplayPartLabel(part: string): string {
  if (part === 'cmd') return 'Cmd';
  if (part === 'ctrl') return 'Ctrl';
  if (part === 'option') return 'Option';
  if (part === 'shift') return 'Shift';
  if (part === 'fn') return 'fn';
  if (part === 'space') return 'Space';
  if (part === 'return') return 'Return';
  if (part === 'escape') return 'Esc';
  if (part === 'delete') return 'Delete';
  if (part === 'forwarddelete') return 'Forward Delete';
  if (part === 'capslock') return 'Caps Lock';
  if (part === 'pageup') return 'Page Up';
  if (part === 'pagedown') return 'Page Down';
  if (part === 'left') return 'Left';
  if (part === 'right') return 'Right';
  if (part === 'up') return 'Up';
  if (part === 'down') return 'Down';
  if (part.startsWith('keycode:')) return `Key ${part.slice('keycode:'.length)}`;
  if (part.startsWith('vk:')) return `Key ${part.slice('vk:'.length)}`;
  if (part.length === 1) return part.toUpperCase();
  if (/^f\d{1,2}$/.test(part)) return part.toUpperCase();
  return part;
}
