// Shim of apps/web/src/components/canvas/canvasPane.tsx, for the one export the page's modules use:
// `openChatCanvasPane`, with which Synara's `/design` opens the chat's canvas in its right dock.
// Cascade has no canvases and the page no dock: the command is not offered (`canOfferDesignCommand`
// is false in ChatController), and there is no canvas to open. The original would pull the canvas
// library and its PDF export (pdf-lib) into the page.
import type { ThreadId } from "@synara/contracts";

export async function openChatCanvasPane(_threadId: ThreadId): Promise<boolean> {
  return false;
}
