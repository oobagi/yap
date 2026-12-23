import { app, BrowserWindow, nativeTheme, shell, type NativeTheme } from "electron";
import { join } from "node:path";
import type { AppearanceMode } from "./config";
import { appIconPath, appRoot, preloadPath, rendererDevUrl } from "./paths";

export type WindowLabel = "setup" | "settings";

const windows = new Map<WindowLabel, BrowserWindow>();
let isQuitting = false;

const windowPalettes = {
  dark: {
    background: "#101215",
    titleBar: "#101215",
    titleBarSymbol: "#f6f7f9",
  },
  light: {
    background: "#f4f1ec",
    titleBar: "#f4f1ec",
    titleBarSymbol: "#1d1a16",
  },
} as const;

nativeTheme.on("updated", () => {
  applyAppearanceToAllWindows();
});

app.on("before-quit", () => {
  isQuitting = true;
});

export function allowWindowCloseForQuit(): void {
  isQuitting = true;
}

export function getWindow(label: WindowLabel): BrowserWindow | null {
  const window = windows.get(label);
  return window && !window.isDestroyed() ? window : null;
}

export function windowLabelFor(webContentsId: number): WindowLabel {
  for (const [label, window] of windows) {
    if (window.webContents.id === webContentsId) return label;
  }
  return "settings";
}

export async function showAppWindow(label: WindowLabel): Promise<BrowserWindow> {
  const window = label === "settings" ? await createSettingsWindow() : await createSetupWindow();
  presentWindow(window);
  return window;
}

export async function activateAppWindow(): Promise<BrowserWindow> {
  const settingsWindow = getWindow("settings");
  if (settingsWindow?.isVisible() || settingsWindow?.isMinimized()) {
    presentWindow(settingsWindow);
    return settingsWindow;
  }

  return showAppWindow("settings");
}

function presentWindow(window: BrowserWindow): void {
  if (process.platform === "darwin") {
    app.dock?.show();
  }
  if (window.isMinimized()) window.restore();
  window.show();
  window.focus();
}

export function hideAppWindow(label: WindowLabel): void {
  const window = getWindow(label);
  // Setup runs once; there is nothing to come back to.
  if (label === "setup") window?.destroy();
  else window?.hide();
  hideAppIfNoWindowsVisible();
}

export function hideAppIfNoWindowsVisible(): void {
  const anyVisible = [...windows.values()].some(
    (window) => !window.isDestroyed() && window.isVisible()
  );
  if (!anyVisible && process.platform === "darwin") {
    app.dock?.hide();
  }
}

export function sendToWindow(label: WindowLabel, event: string, payload?: unknown): void {
  getWindow(label)?.webContents.send("yap:event", {
    event,
    payload,
    id: Date.now(),
  });
}

export function sendToAllWindows(event: string, payload?: unknown): void {
  for (const window of windows.values()) {
    if (window.isDestroyed()) continue;
    window.webContents.send("yap:event", {
      event,
      payload,
      id: Date.now(),
    });
  }
}

export function applyNativeAppearance(mode: AppearanceMode): void {
  nativeTheme.themeSource = mode as NativeTheme["themeSource"];
  applyAppearanceToAllWindows();
}

async function createSetupWindow(): Promise<BrowserWindow> {
  const existing = getWindow("setup");
  if (existing) return existing;

  const window = createFramelessWindow("setup", {
    title: "Yap",
    width: 600,
    height: 660,
    minWidth: 600,
    minHeight: 660,
    resizable: false,
    maximizable: false,
    fullscreenable: false,
  });

  await loadRenderer(window, "setup");
  return window;
}

export async function createSettingsWindow(): Promise<BrowserWindow> {
  const existing = getWindow("settings");
  if (existing) return existing;

  const window = createFramelessWindow("settings", {
    title: "Yap Settings",
    width: 860,
    height: 680,
    minWidth: 860,
    minHeight: 680,
    resizable: false,
    maximizable: false,
    fullscreenable: false,
  });

  await loadRenderer(window, "settings");
  return window;
}

function createFramelessWindow(
  label: WindowLabel,
  options: {
    title: string;
    width: number;
    height: number;
    minWidth: number;
    minHeight: number;
    resizable?: boolean;
    maximizable?: boolean;
    fullscreenable?: boolean;
  }
): BrowserWindow {
  const palette = resolvedWindowPalette();
  const window = new BrowserWindow({
    ...options,
    show: false,
    frame: false,
    titleBarStyle: process.platform === "darwin" ? "hiddenInset" : "hidden",
    titleBarOverlay:
      process.platform === "darwin"
        ? false
        : {
            color: palette.titleBar,
            symbolColor: palette.titleBarSymbol,
            height: 36,
          },
    trafficLightPosition: { x: 14, y: 14 },
    icon: appIconPath(),
    backgroundColor: palette.background,
    webPreferences: {
      preload: preloadPath,
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: false,
    },
  });

  windows.set(label, window);

  window.on("close", (event) => {
    if (label === "settings" && !isQuitting) {
      event.preventDefault();
      hideAppWindow(label);
    }
  });
  window.on("closed", () => {
    windows.delete(label);
  });
  window.on("focus", () => {
    sendToWindow(label, "window:focus", null);
  });
  window.on("blur", () => {
    sendToWindow(label, "window:blur", null);
  });
  window.webContents.setWindowOpenHandler(({ url }) => {
    void shell.openExternal(url);
    return { action: "deny" };
  });

  return window;
}

function applyAppearanceToAllWindows(): void {
  const palette = resolvedWindowPalette();
  for (const window of windows.values()) {
    if (window.isDestroyed()) continue;
    window.setBackgroundColor(palette.background);
    if (process.platform !== "darwin") {
      window.setTitleBarOverlay({
        color: palette.titleBar,
        symbolColor: palette.titleBarSymbol,
        height: 36,
      });
    }
  }
}

function resolvedWindowPalette(): (typeof windowPalettes)[keyof typeof windowPalettes] {
  return nativeTheme.shouldUseDarkColors ? windowPalettes.dark : windowPalettes.light;
}

async function loadRenderer(window: BrowserWindow, label: WindowLabel): Promise<void> {
  if (app.isPackaged) {
    // Standalone pages with relative assets; SvelteKit's /_app paths don't resolve over file://.
    await window.loadFile(join(appRoot, "build", `${label}.html`));
    return;
  }

  await window.loadURL(new URL(`/${label}.html`, rendererDevUrl).toString());
}
