// Shim of apps/web/src/components/canvas/CanvasTurnCard.tsx.
//
// Synara draws a card under a turn that touched one of its canvases (its design-board feature),
// read from its canvas service. Cascade has no canvases, so no turn carries one and the card is
// never drawn; the original would pull the canvas editor and its PDF export (pdf-lib) into the
// page. Same export.
import type { ThreadId } from "@synara/contracts";

export function CanvasTurnCard(_props: {
  threadId: ThreadId;
  turnId: string | null;
  workId: string;
  workTitle: string;
  pageId: string;
}) {
  return null;
}
