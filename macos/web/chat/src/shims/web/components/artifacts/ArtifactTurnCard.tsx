// Shim of apps/web/src/components/artifacts/ArtifactTurnCard.tsx.
//
// Synara 2.6.0 draws a card for an artifact or website an agent published to Synara's account
// service, with sharing and billing. Cascade has no such service, so no activity carries one
// (`visual.format` is never "artifact" or "website") and the card draws nothing; the original would
// pull Synara's account, billing and host clients into the page. Same export.
import type { InlineVisualActivityPayload, ThreadId } from "@synara/contracts";

export function ArtifactTurnCard(_props: {
  threadId: ThreadId;
  visual: InlineVisualActivityPayload;
  artifactId: string;
}) {
  return null;
}
