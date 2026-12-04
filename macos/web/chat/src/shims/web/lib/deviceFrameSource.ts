// Shim of apps/web/src/lib/deviceFrameSource.ts.
//
// Synara reads a device's encoded video from a binary WebSocket. The page has no network (its
// CSP allows `fetch` of its own scheme only), so the frames come as a streaming fetch of
// `cascade-chat://page/device-frames/<udid>?stream=<id>`: a byte stream of records, each a u32
// little-endian length and then one device-frame envelope, cut at arbitrary chunk boundaries.
// The body ending is the socket closing (`onReset("closed")`; Synara's reconnect backoff opens a
// new stream), and aborting the fetch closes the stream natively. The resync request and the live
// touch go to the app as bridge requests instead of socket messages. Each SPS is given a VUI that
// says no frame is reordered, for WebKit's decoder (`lowLatencySps.ts`).
//
// Exports, resync cooldown and touch semantics are Synara's, so useDeviceVideoStream runs as is.
import { decodeDeviceFrame, type DeviceFrame, type DeviceFrameTouchPhase } from "@synara/shared/deviceFrame";
import type { DeviceFrameServerMessage, DeviceUdid } from "@synara/contracts";

import { request } from "../../../bridge";
import { withLowLatencySps } from "./lowLatencySps";
import type { FrameSourceResetReason, WebSocketLike } from "./binaryFrameSource";

export interface DeviceFrameSourceHandlers {
  readonly onFrame: (frame: DeviceFrame) => void;
  readonly onReset: (reason: DeviceFrameSourceResetReason) => void;
  readonly onControl?: (message: DeviceFrameServerMessage) => void;
}

export type DeviceFrameSourceResetReason = FrameSourceResetReason;

/**
 * Debounce window for keyframe resync requests. With in-place `stream.keyframe`
 * IDR generation on the helper, recovery takes milliseconds, while a short
 * cooldown still prevents bursts of dropped frames from flooding the server.
 */
export const DEVICE_FRAME_RESYNC_COOLDOWN_MS = 300;

export interface DeviceFrameSource {
  readonly requestResync: () => boolean;
  /** Send a live touch event to the app when the stream is open. */
  readonly sendTouch: (phase: DeviceFrameTouchPhase, x: number, y: number) => boolean;
  readonly close: () => void;
}

export interface DeviceFrameSourceOptions {
  readonly udid: DeviceUdid;
  readonly handlers: DeviceFrameSourceHandlers;
  /** Test seam; defaults to `fetch`. */
  readonly fetchStream?: (url: string, init: { readonly signal: AbortSignal }) => Promise<Response>;
  readonly now?: () => number;
  readonly resyncCooldownMs?: number;
  /** Test seam: the stream id the URL carries. */
  readonly streamId?: string;
}

export type { WebSocketLike };

/** A record longer than this is not a frame; the stream cannot be trusted past it. */
const MAX_RECORD_BYTES = 64 * 1024 * 1024;

let streamCounter = 0;
const streamToken = (() => {
  try {
    return crypto.randomUUID();
  } catch {
    return Math.random().toString(16).slice(2, 14);
  }
})();
function nextStreamId(): string {
  streamCounter += 1;
  return `${streamToken}-${streamCounter}`;
}

/** The URL of one frame stream of `udid`; `streamId` is unique per open. */
export function deviceFrameSocketUrl(input: {
  readonly udid: DeviceUdid;
  readonly streamId?: string;
}): string {
  return `cascade-chat://page/device-frames/${encodeURIComponent(input.udid)}?stream=${encodeURIComponent(
    input.streamId ?? nextStreamId(),
  )}`;
}

export function createDeviceFrameSource(options: DeviceFrameSourceOptions): DeviceFrameSource {
  const streamId = options.streamId ?? nextStreamId();
  const url = deviceFrameSocketUrl({ udid: options.udid, streamId });
  const now = options.now ?? (() => Date.now());
  const cooldownMs = options.resyncCooldownMs ?? DEVICE_FRAME_RESYNC_COOLDOWN_MS;
  const abort = new AbortController();
  let closed = false;
  let open = false;
  let lastResyncAt: number | null = null;
  // A gap can be detected before the stream answers (the first frames of a fresh connection).
  // Remember the intent and send it once open rather than dropping it.
  let resyncPending = false;
  let active: { readonly x: number; readonly y: number } | null = null;

  const reset = (reason: DeviceFrameSourceResetReason) => {
    if (closed) return;
    if (reason === "closed") active = null;
    options.handlers.onReset(reason);
  };

  const sendResync = (): boolean => {
    if (closed) return false;
    request("device.frames.resync", { stream: streamId }).catch(() => undefined);
    return true;
  };

  const onRecord = (record: Uint8Array) => {
    if (closed) return;
    const result = decodeDeviceFrame(record);
    if (!result.ok) {
      // A malformed envelope means the two sides disagree about the wire format.
      reset("decode-failed");
      return;
    }
    const frame = result.frame;
    // Parameter sets come in the config frame and may lead a keyframe: say no frame is reordered,
    // so WebKit shows each one as it is decoded (`lowLatencySps.ts`).
    options.handlers.onFrame(
      frame.header.codecConfig || frame.header.keyframe
        ? { ...frame, payload: withLowLatencySps(frame.payload) }
        : frame,
    );
  };

  /** Splits `u32le length | bytes` records across chunks. */
  let pending: Uint8Array = new Uint8Array(0);
  const feed = (chunk: Uint8Array): boolean => {
    if (pending.byteLength === 0) pending = chunk;
    else {
      const joined = new Uint8Array(pending.byteLength + chunk.byteLength);
      joined.set(pending, 0);
      joined.set(chunk, pending.byteLength);
      pending = joined;
    }
    let offset = 0;
    while (pending.byteLength - offset >= 4) {
      const length =
        (pending[offset]! | (pending[offset + 1]! << 8) | (pending[offset + 2]! << 16) | (pending[offset + 3]! << 24)) >>> 0;
      if (length > MAX_RECORD_BYTES) {
        reset("decode-failed");
        return false;
      }
      if (pending.byteLength - offset - 4 < length) break;
      // Copied: the chunk's buffer is not ours to hold, and the decoder keeps views of it.
      onRecord(pending.slice(offset + 4, offset + 4 + length));
      if (closed) return false;
      offset += 4 + length;
    }
    pending = offset === 0 ? pending : pending.slice(offset);
    return true;
  };

  const run = async () => {
    try {
      const response = await (options.fetchStream ?? ((u, init) => fetch(u, init)))(url, { signal: abort.signal });
      if (closed) return;
      if (!response.ok || !response.body) {
        reset("closed");
        return;
      }
      open = true;
      if (resyncPending) {
        resyncPending = false;
        sendResync();
      }
      const reader = response.body.getReader();
      for (;;) {
        const { done, value } = await reader.read();
        if (closed) return;
        if (done) break;
        if (value && value.byteLength > 0 && !feed(value)) {
          abort.abort();
          return;
        }
      }
      reset("closed");
    } catch {
      // An abort is our own close; anything else is the stream dropping.
      reset("closed");
    }
  };
  void run();

  const sendTouch: DeviceFrameSource["sendTouch"] = (phase, x, y) => {
    // A pointer held across reconnect belongs to the old stream.
    if (phase !== "down" && active === null) return false;
    if (closed || !open) return false;
    request("device.frames.touch", { udid: options.udid, phase, x, y }).catch(() => undefined);
    active = phase === "up" ? null : { x, y };
    return true;
  };

  return {
    requestResync: () => {
      if (closed) return false;
      const at = now();
      if (lastResyncAt !== null && at - lastResyncAt < cooldownMs) return false;
      lastResyncAt = at;
      if (!open) {
        resyncPending = true;
        return false;
      }
      return sendResync();
    },
    sendTouch,
    close: () => {
      if (closed) return;
      // Effect cleanup closes the source before the pane can handle pointer-up.
      if (active !== null) sendTouch("up", active.x, active.y);
      closed = true;
      resyncPending = false;
      abort.abort();
    },
  };
}
