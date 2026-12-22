// The app keeps a page across the chats it shows, and loads it before its first chat: another
// page may have written a chat's drafts since this one read them, so the page reads them again
// for each chat (main.tsx).
import { COMPOSER_DRAFT_STORAGE_KEY } from "~/composerDraftDomain";
import { useComposerDraftStore } from "~/composerDraftStore";
import { flushDeferredStorage } from "~/lib/storage";

import { willReload } from "./storage";

/** The object URLs the drafts and queued follow-ups in the store hold for their images. */
function imageUrls(): Set<string> {
  const urls = new Set<string>();
  const add = (images: ReadonlyArray<{ previewUrl: string }>) => {
    for (const { previewUrl } of images) if (previewUrl.startsWith("blob:")) urls.add(previewUrl);
  };
  for (const draft of Object.values(useComposerDraftStore.getState().draftsByThreadId)) {
    if (!draft) continue;
    add(draft.images);
    if (draft.promptHistorySavedDraft) add(draft.promptHistorySavedDraft.images);
    for (const turn of draft.queuedTurns) if (turn.kind === "chat") add(turn.images);
  }
  return urls;
}

/** Loads the drafts from storage again. Call it before the next chat is drawn. */
export function reloadDrafts() {
  // What this page has still to write goes first, or reading would bring back what it replaced (a
  // queued follow-up already sent). The app has the page write as a chat leaves it; a send that
  // ends after that writes later.
  flushDeferredStorage();
  willReload(COMPOSER_DRAFT_STORAGE_KEY);
  const before = imageUrls();
  void useComposerDraftStore.persist.rehydrate();
  // The saved images are then read from IndexedDB anew, each under a new URL
  // (ComposerImageBlobCoordinator). A URL keeps its image in memory until it is revoked.
  const kept = imageUrls();
  for (const url of before) if (!kept.has(url)) URL.revokeObjectURL(url);
}
