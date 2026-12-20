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
