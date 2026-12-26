// The conversation drawn by the app (crates/cascade-chat-view), under this page: the page keeps everything else of a chat,
// says what the conversation is (transcriptItems.ts) and where it goes, and draws no ground there. Only with the context's
// `nativeTranscript`, and only for a chat the app can draw whole; any other is Synara's timeline, as without it.
import { useEffect, useLayoutEffect, useRef, useState } from "react";

import { ScrollToBottomButton } from "~/components/chat/ScrollToBottomButton";
import { composerOverlayAffordanceBottomPx } from "~/components/chat/composerOverlay";
import { ThreadErrorBanner } from "~/components/chat/ThreadErrorBanner";
import { resolveMarkdownFileLinkTarget } from "~/markdown-links";
import type { Thread } from "~/types";
import type { TimelineEntry } from "~/workLog";

import { emit, onPush } from "./bridge";
import { REVIEW, setLocale, toggleItem, transcriptItems, type TranscriptLive } from "./transcriptItems";

/** What the reader did in the app's drawing. */
export type TranscriptNote = { kind: "toggle"; key: string } | { kind: "link"; url: string } | { kind: "atEnd"; atEnd: boolean };

/** What opens over the conversation and takes the clicks while it is up. */
const OVER = ["menu", "popover", "select", "combobox", "autocomplete", "dialog", "alert-dialog", "command-dialog"]
  .map((name) => `[data-slot="${name}-popup"]`)
  .join(",");

/** The page's notices, over the conversation's top. */
const TOAST = '[data-slot="toast-viewport"] > *';

/** Whether the app's drawing has all of this conversation: it has no pictures, no visuals and no subagents' cards, does not
 * lead to the chat this one was forked from, and offers no way on from a turn that just failed. An empty chat is the page's. */
export function nativeCanDraw(entries: readonly TimelineEntry[], forked: boolean): boolean {
  if (forked || entries.length === 0) return false;
  const asked = entries.findLastIndex((entry) => entry.kind === "message" && entry.message.role === "user");
  return !entries.some((entry, at) =>
    entry.kind === "work"
      ? Boolean(entry.entry.inlineVisual) || (entry.entry.subagents?.length ?? 0) > 0 || (at > asked && Boolean(entry.entry.turnFailure))
      : entry.kind === "message" && entry.message.attachments?.some((file) => file.type === "image"));
}

/** The page's dock at its foot: the box, and what stands on it. */
const slot = () => document.querySelector("[data-chat-composer-slot]");

export function NativeTranscript({ thread, page, foot, covered, surface, error, onDismissError, onOpenFile, onReview, cwd }: {
  thread: Thread;
  page: TranscriptLive;
  /** What the message box and what stands on it cover of the conversation. */
  foot: number;
  covered: boolean;
  surface: string | undefined;
  error: string | null;
  onDismissError: () => void;
  onOpenFile: (path: string) => void;
  /** The changes of a turn, of one file or of all. */
  onReview: (turnId: string, path?: string) => void;
  cwd: string | undefined;
}) {
  const threadId = thread.id;
  const place = useRef<HTMLDivElement>(null);
  const button = useRef<HTMLDivElement>(null);
  const [atEnd, setAtEnd] = useState(true);
  /** The items the app has, each as it was told. */
  const said = useRef<string[]>([]);
  const now = useRef({ page, onOpenFile, onReview, cwd, foot, covered });
  now.current = { page, onOpenFile, onReview, cwd, foot, covered };

  // At most once a frame, however many events a reply comes in.
  const frame = useRef(0);
  const send = useRef(() => {});
  send.current = () => {
    cancelAnimationFrame(frame.current);
    frame.current = requestAnimationFrame(() => {
      // Only what follows the items that are as they were: a reply grows many times a second, under a long conversation.
      const items = transcriptItems(threadId, now.current.page).map((item) => JSON.stringify(item));
      const had = said.current;
      let keep = 0;
      while (keep < items.length && items[keep] === had[keep]) keep += 1;
      if (keep === items.length && keep === had.length && keep > 0) return;
      said.current = items;
      emit("transcript", { threadId, keep, items: `[${items.slice(keep).join()}]` });
    });
  };
  useEffect(() => {
    setLocale(navigator.language);
    said.current = [];
    setAtEnd(true);
    return () => cancelAnimationFrame(frame.current);
  }, [threadId]);
  useEffect(() => send.current(), [thread, page.messages, page.isWorking, page.activeTurnInProgress, page.activeTurnId, page.activeTurnStartedAt, page.workingLabel]);

  useEffect(() => onPush<TranscriptNote>("transcript", (note) => {
    switch (note.kind) {
      case "toggle":
        if (note.key.startsWith(REVIEW)) {
          const [turn, ...path] = note.key.slice(REVIEW.length).split(":");
          return now.current.onReview(turn!, path.length > 0 ? path.join(":") : undefined);
        }
        toggleItem(note.key);
        return send.current();
      case "atEnd":
        return setAtEnd(note.atEnd);
      case "link": {
        const file = resolveMarkdownFileLinkTarget(note.url, now.current.cwd);
        if (file) now.current.onOpenFile(file);
        else emit("openLink", { url: note.url });
      }
    }
  }), []);

  const tell = useRef(() => {});
  const told = useRef("");
  useLayoutEffect(() => {
    tell.current = () => {
      const element = place.current;
      if (!element) return;
      const box = (each: Element) => { const { x, y, width, height } = each.getBoundingClientRect(); return [x, y, width, height]; };
      const [x, y, width, height] = box(element);
      const over = [slot(), button.current?.querySelector('button[aria-hidden="false"]'), ...document.querySelectorAll(TOAST)].flatMap((each) => (each ? [box(each)] : []));
      const what = { threadId, x, y, width, height, foot: now.current.foot, over, covered: now.current.covered || document.querySelector(OVER) !== null };
      const json = JSON.stringify(what);
      if (json === told.current) return;
      told.current = json;
      emit("transcriptPlace", what);
    };
    const size = new ResizeObserver(() => tell.current());
    if (place.current) size.observe(place.current);
    const standing = slot();
    if (standing) size.observe(standing);
    // Menus and dialogs come in at the document's own level.
    const over = new MutationObserver(() => { watch(); tell.current(); });
    over.observe(document.body, { childList: true });
    // A notice slides in: where it is is asked again once it stands.
    let later = 0;
    const notices = new MutationObserver(() => {
      tell.current();
      clearTimeout(later);
      later = window.setTimeout(() => tell.current(), 600);
    });
    const watch = () => document.querySelectorAll('[data-slot="toast-portal"]').forEach((each) => notices.observe(each, { childList: true, subtree: true }));
    watch();
    return () => { size.disconnect(); over.disconnect(); notices.disconnect(); clearTimeout(later); told.current = ""; emit("transcriptPlace", {}); };
  }, [threadId]);
  useLayoutEffect(() => tell.current());

  return (
    <div className="flex min-h-0 flex-1 flex-col" data-native-transcript="">
      {error && !thread.activities.some((activity) => activity.summary === error) ? (
        <div className="flex shrink-0 justify-center px-3 pt-2">
          <ThreadErrorBanner error={error} unblocking={false} onDismiss={onDismissError} />
        </div>
      ) : null}
      <div ref={place} className="relative min-h-0 flex-1">
        {/* The conversation goes faint behind the message box's glass, as Synara's is masked to (styles.css). */}
        <div aria-hidden="true" data-native-transcript-fade="" style={{ "--surface": surface } as React.CSSProperties} />
        <div ref={button}>
          <ScrollToBottomButton visible={!atEnd} onClick={() => emit("transcriptEnd", { threadId })} frameStyle={{ bottom: composerOverlayAffordanceBottomPx(foot) }} />
        </div>
      </div>
    </div>
  );
}
