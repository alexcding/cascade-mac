// Shim of apps/web/src/lib/binaryFrameSource.ts.
//
// Synara's module is the WebSocket mechanism under its frame sources, and imports the whole
// transport (wsTransport.ts) for the socket URL. The device page reads frames from a streaming
// fetch instead (shims/web/lib/deviceFrameSource.ts), so only what the panel and its video hook
// import from here is kept: the status and reset types and the reconnect backoff, byte for byte.

export type FrameSourceResetReason = "closed" | "error" | "decode-failed";

/**
 * What a frame pane shows. `connecting` covers both the first stream and every
 * reconnect after a `closed` reset; `error` waits for the pane's inputs to change.
 */
export type FrameStreamStatus =
  | { readonly kind: "idle" }
  | { readonly kind: "unsupported" }
  | { readonly kind: "connecting" }
  | { readonly kind: "streaming" }
  | { readonly kind: "error"; readonly message: string };

const FRAME_RECONNECT_MAX_DELAY_MS = 5_000;

/** Delay before reconnect attempt `attempt` (1-based): 500 ms doubling, capped at 5 s. */
export function frameReconnectDelayMs(attempt: number): number {
  return Math.min(500 * 2 ** (attempt - 1), FRAME_RECONNECT_MAX_DELAY_MS);
}

/** Kept for the type's importers; the device page has no WebSocket. */
export interface WebSocketLike {
  binaryType: string;
  readonly readyState?: number;
  readonly send: (data: string) => void;
  readonly close: () => void;
  readonly addEventListener: (
    type: "message" | "close" | "error" | "open",
    listener: (event: never) => void,
  ) => void;
}
