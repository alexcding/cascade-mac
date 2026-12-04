// Shim of apps/web/src/wsNativeApi.ts.
//
// Synara's WebSocket NativeApi, which the page never builds (`nativeApi.ts`'s shim is the bridge).
// Since 1.7.5 `lib/serverReactQuery.ts` reads the config and settings the WebSocket's welcome
// carried before asking `server.getConfig`/`server.getSettings`; with no socket Synara's own
// functions answer null (no instance), and so do these, so the queries ask the bridge as before.
// Only the four functions the page's closure imports: the original would pull the whole
// transport (wsTransport.ts, its host clients) into the bundle.
import type { ServerConfig, ServerGetSettingsResult } from "@synara/contracts";

export function readLatestServerConfigSnapshot(): ServerConfig | null {
  return null;
}

export function waitForInitialServerConfigSnapshot(_timeoutMs?: number): Promise<ServerConfig | null> | null {
  return null;
}

export function readLatestServerSettingsSnapshot(): ServerGetSettingsResult | null {
  return null;
}

export function waitForInitialServerSettingsSnapshot(
  _timeoutMs?: number,
): Promise<ServerGetSettingsResult | null> | null {
  return null;
}
