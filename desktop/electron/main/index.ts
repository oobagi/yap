import { app, Menu } from "electron";
import { configureAppIdentity } from "./appIdentity";
import { getConfigSnapshot, loadConfig } from "./config";
import { installIpcHandlers } from "./ipc";
import { appRoot } from "./paths";
import { isAccessibilityPayload, PermissionSupervisor } from "./permissions";
import { relaunchApp } from "./relaunch";
import { YapCoreSidecar } from "./sidecar";
import { installTray, refreshHistoryMenu } from "./tray";
import { startBackgroundUpdateChecks } from "./updater";
import {
  activateAppWindow,
  applyNativeAppearance,
  getWindow,
  hideAppIfNoWindowsVisible,
  sendToAllWindows,
  sendToWindow,
  showAppWindow,
} from "./windows";

if (process.platform === "darwin") {
  app.commandLine.appendSwitch("use-mock-keychain");
}

const sidecar = new YapCoreSidecar({
  appRoot,
  onEvent: handleSidecarEvent,
});
const permissions = new PermissionSupervisor({
  onAccessibilityGranted: () => relaunchApp(() => sidecar.stop()),
});

app.whenReady().then(async () => {
  configureAppIdentity();
  Menu.setApplicationMenu(null);
  installIpcHandlers(sidecar, permissions);
  const config = await loadConfig();
  applyNativeAppearance(config.appearanceMode);
  // First-run setup asks for permissions itself, one at a time.
  if (config.setupComplete) await permissions.preflight();
  await installTray({
    setEnabled: async (enabled) => {
      await sidecar.invoke(enabled ? "runtime.start" : "runtime.stop", {});
    },
  });
  startBackgroundUpdateChecks();
  if (config.setupComplete) {
    hideAppIfNoWindowsVisible();
  } else {
    await showAppWindow("setup");
  }
  // The hotkey listener triggers macOS permission prompts, so it waits until setup has asked for them.
  // The pill is there from the start.
  void sidecar.invoke(config.setupComplete ? "runtime.start" : "overlay.show", {}).catch((error) => {
    console.warn("[yap-core] runtime start skipped:", error.message);
  });
});

app.on("activate", () => {
  if (!getConfigSnapshot().setupComplete || getWindow("setup")) {
    void showAppWindow("setup");
    return;
  }
  void activateAppWindow();
});

app.on("window-all-closed", () => {
  // Yap remains tray-first; the tray Quit action owns process shutdown.
});

app.on("before-quit", () => {
  permissions.stop();
  void sidecar.stop();
});

async function handleSidecarEvent({
  event,
  payload,
  target = "all",
}: {
  event: string;
  payload?: unknown;
  target?: "setup" | "settings" | "all" | "tray";
}): Promise<void> {
  if (target === "tray" || event === "history:changed" || event === "tray:refresh-history") {
    await refreshHistoryMenu();
    if (target === "tray") return;
  }

  if (event === "setup:open") {
    await showAppWindow("setup");
    return;
  }

  if (event === "settings:open") {
    await showAppWindow("settings");
    return;
  }

  if (event === "settings:show-section") {
    await showAppWindow("settings");
    sendToWindow("settings", event, payload);
    return;
  }

  if (event === "dictation:permission-required" && isAccessibilityPayload(payload)) {
    permissions.ensureAccessibility("runtime");
  }

  if (target === "setup" || target === "settings") {
    sendToWindow(target, event, payload);
    return;
  }

  sendToAllWindows(event, payload);
}
