// The chat view's items for an app with no page (the iPhone's): built beside the page as TranscriptRows.js and run in
// JavaScriptCore, with no page, window, network or backend in reach, as modelCatalog.ts is. What they are: transcriptItems.ts.
import "./jscPolyfills";

import { useStore } from "~/store";

import { decodeThreadSnapshot } from "./decode";
import { setLocale, toggleItem, transcriptItems } from "./transcriptItems";

declare const globalThis: { cascadeTranscript?: unknown };

let threadShown = "";

globalThis.cascadeTranscript = {
  /** The items of the thread snapshot `json`, as JSON. A thread shown before keeps what was opened in it. */
  load(json: string, language: string): string {
    const snapshot = decodeThreadSnapshot(JSON.parse(json));
    setLocale(language);
    threadShown = snapshot.thread.id;
    const state = useStore.getState();
    if (!state.projects.some((project) => project.id === snapshot.thread.projectId)) {
      const now = new Date().toISOString();
      state.applyShellEvent({
        kind: "project-upserted", sequence: 0,
        project: { id: snapshot.thread.projectId, kind: "project", title: "Project", workspaceRoot: "/", defaultModelSelection: null, scripts: [], isPinned: false, spaceId: null, createdAt: now, updatedAt: now },
      });
    }
    useStore.getState().syncServerThreadDetailHotPath(snapshot.thread, snapshot.snapshotSequence);
    return JSON.stringify(transcriptItems(threadShown));
  },
  /** The items once what `key` names is opened, or closed if it was open. */
  toggle(key: string): string {
    toggleItem(key);
    return JSON.stringify(transcriptItems(threadShown));
  },
};
