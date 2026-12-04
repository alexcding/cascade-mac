// Shim of apps/web/src/wsTransport.ts, for the one export the device page's vendored modules use:
// `makeSocketUrl`, which `lib/binaryFrameSource.ts` calls for the frame socket's URL. Synara resolves
// it against its own server; here the backend's loopback origin and the token that admits a socket
// come in the page's context (`DeviceContext.frameSocket`), and the rest of Synara's transport, the
// JSON RPC socket, is not used: requests go through the bridge (`nativeApi.ts`).
//
// Without a context yet the URL names no server, so the socket fails and Synara's reconnect backoff
// tries again; by then the context is there.
import { latestPush, type DeviceContext } from "../../bridge";

export function makeSocketUrl(explicitUrl: string | null, path: string): string {
  const socket = latestPush<DeviceContext>("context")?.frameSocket;
  const url = new URL(path, explicitUrl ?? socket?.origin ?? "ws://127.0.0.1:0");
  if (socket?.token) url.searchParams.set("token", socket.token);
  return url.toString();
}
