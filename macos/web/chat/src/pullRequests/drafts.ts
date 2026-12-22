// Comments begun in Summary's own box and not sent, by pull request: the box goes when the tab does, or
// when the tabs turn into GitHub's pages (gitHubPages.ts).
import { useSyncExternalStore } from "react";

const drafts = new Map<string, string>();
const listeners = new Set<() => void>();
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

export const draftKey = (item: { repository: string; number: number }) => `${item.repository.toLowerCase()}#${item.number}`;
export const readDraft = (key: string) => drafts.get(key) ?? "";

export function keepDraft(key: string, text: string) {
  if (readDraft(key) === text) return;
  if (text.trim()) drafts.set(key, text);
  else drafts.delete(key);
  for (const listener of [...listeners]) listener();
}

export function useDraft(key: string | null): string {
  const read = () => (key ? readDraft(key) : "");
  return useSyncExternalStore(subscribe, read, read);
}
