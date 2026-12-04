// Entry of the device page (DevicePage.html): Synara's own simulator panel, alone in the pane's
// Simulator tab. Native pushes the context (which owner, light or dark, visible or not) and the
// owner's device state as `device` events; the page renders DevicePanel for that owner and talks
// back only through the bridge (bridge.ts, SYNARA.md "The device page").
import "../storage";
import "../bridge";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ThreadId } from "@synara/contracts";
import { StrictMode, useEffect, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";

import DevicePanel from "~/components/DevicePanel";
import { AnchoredToastProvider, ToastProvider } from "~/components/ui/toast";
import { useAppDensity } from "~/hooks/useAppDensity";
import { useAppTypography } from "~/hooks/useAppTypography";
import { useDeviceEventBridge } from "~/hooks/useDeviceEventBridge";
import { useNativeFontSmoothing } from "~/hooks/useNativeFontSmoothing";
import { useTheme } from "~/hooks/useTheme";

import { emit, latestPush, onPush, reportError, type DeviceContext } from "../bridge";

const queryClient = new QueryClient({
  defaultOptions: {
    queries: { retry: false, refetchOnWindowFocus: false },
    mutations: { retry: false },
  },
});

function subscribeContext(listener: () => void) {
  return onPush("context", listener);
}
function readContext() {
  return latestPush<DeviceContext>("context") ?? null;
}

/** What Synara's root route sets up for every screen: theme and type scale, as the chat page does. */
function Appearance({ context }: { context: DeviceContext }) {
  const { setTheme, themeState, updateThemePack } = useTheme();
  useAppTypography();
  useAppDensity();
  useNativeFontSmoothing();
  const variant = context.appearance === "dark" ? "dark" : "light";
  useEffect(() => {
    setTheme(variant);
  }, [variant, setTheme]);
  const surface = themeState.chromeThemes[variant].surface;
  useEffect(() => {
    if (context.surface && context.surface.toLowerCase() !== surface) {
      updateThemePack(variant, { surface: context.surface });
    }
  }, [context.surface, surface, variant, updateThemePack]);
  useEffect(() => {
    if (context.locale) document.documentElement.lang = context.locale;
  }, [context.locale]);
  return null;
}

function Page() {
  // Fills deviceStateStore from the `device` pushes, as Synara's EventRouter does.
  useDeviceEventBridge();
  const context = useSyncExternalStore(subscribeContext, readContext, readContext);
  if (!context) return null;
  return (
    <>
      <Appearance context={context} />
      <DevicePanel
        key={context.threadId}
        mode="sidebar"
        threadId={context.threadId as ThreadId}
        runtimeMode="live"
        isVisible={context.visible}
        onClosePanel={() => emit("closePanel")}
      />
    </>
  );
}

try {
  const root = document.getElementById("chat");
  if (!root) throw new Error("The device page has no #chat element.");
  createRoot(root).render(
    <StrictMode>
      <QueryClientProvider client={queryClient}>
        <ToastProvider position="top-center">
          <AnchoredToastProvider>
            <Page />
          </AnchoredToastProvider>
        </ToastProvider>
      </QueryClientProvider>
    </StrictMode>,
  );
  emit("ready");
} catch (error) {
  reportError(error);
}
