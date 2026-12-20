import { app, Menu, nativeImage, Tray } from "electron";
import type { NativeImage } from "electron";
import type { MenuItemConstructorOptions } from "electron";
import {
  clearHistory,
  copyHistoryEntryToClipboard,
  historyMenuLabel,
  loadHistory,
  menuEntries,
} from "./history";
import { trayIconPath } from "./paths";
import { sendToWindow, showAppWindow } from "./windows";

let tray: Tray | null = null;
let enabled = true;
let availableUpdateVersion: string | null = null;
let baseIcon: NativeImage | null = null;
let badgedIcon: NativeImage | null = null;

const TRAY_ICON_PIXELS = 36;
const TRAY_ICON_SCALE = 2;

interface RuntimeController {
  setEnabled(enabled: boolean): Promise<void>;
}

let runtimeController: RuntimeController | null = null;

export async function installTray(controller: RuntimeController): Promise<void> {
  if (tray) return;

  runtimeController = controller;
  buildTrayIcons();
  tray = new Tray(currentTrayIcon());
  tray.setToolTip("Yap");
  await refreshHistoryMenu();
}

/** Show or clear the update dot on the tray icon and the menu's update item. */
export function setTrayUpdateAvailable(version: string | null): void {
  if (availableUpdateVersion === version) return;
  availableUpdateVersion = version;
  if (!tray) return;
  tray.setImage(currentTrayIcon());
  tray.setToolTip(version ? `Yap: update ${version} available` : "Yap");
  void refreshHistoryMenu();
}

function currentTrayIcon(): NativeImage {
  return (availableUpdateVersion ? badgedIcon : baseIcon) ?? nativeImage.createEmpty();
}

function buildTrayIcons(): void {
  const source = nativeImage.createFromPath(trayIconPath());
  if (source.isEmpty()) {
    baseIcon = nativeImage.createEmpty();
    badgedIcon = baseIcon;
    return;
  }
  const pixels = source.resize({ width: TRAY_ICON_PIXELS, height: TRAY_ICON_PIXELS }).toBitmap();
  baseIcon = trayImageFromBitmap(pixels);
  badgedIcon = trayImageFromBitmap(drawUpdateDot(Buffer.from(pixels)));
}

function trayImageFromBitmap(bitmap: Buffer): NativeImage {
  const image = nativeImage.createFromBitmap(bitmap, {
    width: TRAY_ICON_PIXELS,
    height: TRAY_ICON_PIXELS,
    scaleFactor: TRAY_ICON_SCALE,
  });
  if (process.platform === "darwin") {
    image.setTemplateImage(true);
  }
  return image;
}

/**
 * Draws a dot in the top-right corner with a transparent ring around it, so
 * it reads apart from the glyph. The bitmap is BGRA. macOS renders the tray
 * icon as a template, so only alpha matters there; Windows shows the red.
 */
function drawUpdateDot(bitmap: Buffer): Buffer {
  const size = TRAY_ICON_PIXELS;
  const radius = 5.5;
  const ring = 2.5;
  const cx = size - radius - 0.5;
  const cy = radius + 0.5;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const distance = Math.hypot(x + 0.5 - cx, y + 0.5 - cy);
      const offset = (y * size + x) * 4;
      if (distance <= radius + 0.5) {
        const coverage = Math.min(1, Math.max(0, radius + 0.5 - distance));
        const alpha = Math.round(255 * coverage);
        bitmap[offset] = Math.round(59 * coverage);
        bitmap[offset + 1] = Math.round(48 * coverage);
        bitmap[offset + 2] = Math.round(255 * coverage);
        bitmap[offset + 3] = alpha;
      } else if (distance <= radius + ring) {
        bitmap[offset] = 0;
        bitmap[offset + 1] = 0;
        bitmap[offset + 2] = 0;
        bitmap[offset + 3] = 0;
      }
    }
  }
  return bitmap;
}

export async function refreshHistoryMenu(): Promise<void> {
  if (!tray) return;
  tray.setContextMenu(Menu.buildFromTemplate(await menuTemplate()));
}

async function menuTemplate(): Promise<MenuItemConstructorOptions[]> {
  const historyEntries = menuEntries(await loadHistory());
  const historySubmenu: MenuItemConstructorOptions[] =
    historyEntries.length === 0
      ? [{ label: "No entries", enabled: false }]
      : [
          ...historyEntries.map((entry) => ({
            label: historyMenuLabel(entry.text),
            click: () => {
              void copyHistoryEntryToClipboard(entry.id);
            },
          })),
          { type: "separator" as const },
          {
            label: "Show All...",
            click: () => {
              void showAppWindow("settings").then(() => sendToWindow("settings", "settings:show-history"));
            },
          },
          {
            label: "Clear History",
            click: () => {
              void clearHistory().then(async () => {
                await refreshHistoryMenu();
                sendToWindow("settings", "tray:history-cleared");
              });
            },
          },
        ];

  const updateItems: MenuItemConstructorOptions[] = availableUpdateVersion
    ? [
        {
          label: `Update Available (${availableUpdateVersion})...`,
          click: openUpdater,
        },
        { type: "separator" },
      ]
    : [];

  return [
    { label: "Yap", enabled: false },
    { type: "separator" },
    ...updateItems,
    {
      label: "Enabled",
      type: "checkbox",
      checked: enabled,
      click: (item) => {
        const nextEnabled = item.checked;
        void setEnabled(nextEnabled);
      },
    },
    { label: "History", submenu: historySubmenu },
    {
      label: "Open Settings",
      click: () => {
        void showAppWindow("settings");
      },
    },
    {
      label: "Check for Updates...",
      click: openUpdater,
    },
    { type: "separator" },
    {
      label: "Quit",
      click: () => app.quit(),
    },
  ];
}

function openUpdater(): void {
  void showAppWindow("settings").then(() => sendToWindow("settings", "settings:show-updates"));
}

async function setEnabled(nextEnabled: boolean): Promise<void> {
  const previousEnabled = enabled;
  enabled = nextEnabled;
  await refreshHistoryMenu();

  try {
    await runtimeController?.setEnabled(nextEnabled);
  } catch (error) {
    enabled = previousEnabled;
    await refreshHistoryMenu();
    const message = error instanceof Error ? error.message : String(error);
    sendToWindow("settings", "dictation:error", {
      title: "Yap could not update",
      message,
    });
  }
}
