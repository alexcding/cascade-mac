// The message box is the app's own (ChatPageComposer.swift), the one New Task has, under the page.
// What it does stays here, in Synara's hooks: the draft, the `/` and `@` menus, prompt history, the
// queue, sending. The page tells the app what to draw as the "composer" event, and the app tells the
// page what the person did there on the "composer" push. This file is that exchange and nothing else.
import type {
  ModelSlug,
  ProviderInteractionMode,
  ProviderKind,
  ProviderModelDescriptor,
  RuntimeMode,
  ServerProviderStatus,
} from "@synara/contracts";
import { useEffect, useImperativeHandle, useLayoutEffect, useRef, useSyncExternalStore, type RefObject } from "react";
import { flushSync } from "react-dom";

import {
  collapseExpandedComposerCursor,
  expandCollapsedComposerCursor,
  isCollapsedCursorAdjacentToInlineToken,
  type ComposerCommandKey,
  type ComposerTriggerKind,
} from "~/composer-logic";
import type { ComposerFileAttachment, ComposerImageAttachment } from "~/composerDraftStore";
import type { ComposerPromptEditorHandle } from "~/components/ComposerPromptEditor";
import { groupCommandItems, type ComposerCommandItem } from "~/components/chat/ComposerCommandMenu";
import {
  getComposerTraitSelection,
  resolveComposerEffortLadderIndex,
  resolveComposerTraitStatusLabel,
  supportsComposerFastModeControl,
} from "~/components/chat/composerTraits";
import { DRAFT_ATTACHMENT_WARNING_DESCRIPTION } from "~/components/chat/DraftAttachmentWarning";
import { resolveRuntimeModelDescriptor } from "~/components/chat/runtimeModelCapabilities";
import type { t as translate } from "~/i18n";
import { pluralize } from "~/i18n/pluralize";
import { formatBrowserAnnotationLabel, type BrowserAnnotationDraft } from "~/lib/browserAnnotations";
import {
  PASTED_TEXT_MIN_CHARS,
  PASTED_TEXT_MIN_LINES,
  pastedTextTitle,
  type PastedTextDraft,
} from "~/lib/composerPastedText";
import type { ClaudeCacheObservation } from "@synara/contracts";
import { assessClaudeCache } from "@synara/shared/claudeCache";
import { formatCacheDuration } from "~/components/chat/ClaudeCacheDetails";
import {
  type ContextWindowSnapshot,
  deriveContextWindowMeterDisplay,
  formatContextWindowSelectionLabel,
  formatContextWindowTokens,
  formatCostUsd,
  inferContextWindowSelectionValue,
} from "~/lib/contextWindow";
import type { PullRequestContextDraft } from "~/lib/pullRequestContext";
import { providerModelSupportsAutoRuntimeMode, runtimeModePresentation } from "~/lib/runtimeMode";

import { emit, latestPush, onPush } from "./bridge";

type Translate = typeof translate;

/** What the box is told, part by part: only the parts that changed are sent. */
export interface NativeComposerState {
  inputContext: string;
  placeholder: string;
  disabled: boolean;
  /** A paste at least this long goes to `paste` instead of into the text; none where it stays text. */
  collapsesPaste: { lines: number; characters: number } | null;
  takesFiles: boolean;
  filesLabel: string;
  /** The round button; none while an approval waits. */
  action: NativeComposerAction | null;
  /** The mode the next message goes in, when it is not the usual one: a click goes back. */
  mode: { id: string; label: string; help: string } | null;
  /** The rows of "+" under Files and folders. */
  extras: ReadonlyArray<{ id: "plan" | "debug" | "fast"; label: string; on: boolean }>;
  attachments: readonly NativeComposerAttachment[];
  /** Images still being prepared, in words. */
  preparing: string | null;
  menu: NativeComposerMenu | null;
  permission: NativeComposerPermission | null;
  model: NativeComposerModel | null;
  context: { percent: number | null; label: string; title: string; lines: readonly string[] } | null;
}

export interface NativeComposerAction {
  kind: "send" | "stop" | "resume" | "next";
  enabled: boolean;
  busy: boolean;
  label: string;
}

export type NativeComposerAttachmentKind =
  | "selections"
  | "annotation"
  | "comments"
  | "pastedText"
  | "pullRequest"
  | "file"
  | "image";

export interface NativeComposerAttachment {
  kind: NativeComposerAttachmentKind;
  id: string;
  label: string;
  detail?: string;
  /** "Show in text field", for a pasted text. */
  show?: string;
  warning?: string;
}

export interface NativeComposerMenu {
  groups: ReadonlyArray<{ id: string; label: string | null; rows: readonly NativeComposerMenuRow[] }>;
  activeId: string | null;
  /** Said when there are no rows: still searching, or nothing found. */
  status: string | null;
  footer: string | null;
}

export interface NativeComposerMenuRow {
  id: string;
  kind: ComposerCommandItem["type"];
  title: string;
  detail?: string;
  trailing?: string;
  notice?: string;
  /** What the row's icon is drawn from: a path's name, a command's. */
  name?: string;
  folder?: boolean;
}

export interface NativeComposerPermission {
  label: string;
  help: string;
  fullAccess: boolean;
  rows: ReadonlyArray<{ id: RuntimeMode; label: string; detail: string; selected: boolean }>;
}

export interface NativeComposerModel {
  provider: ProviderKind;
  model: string;
  label: string;
  status: string | null;
  contextLabel: string | null;
  fastNotice: { label: string; detail: string } | null;
  traits: Record<string, unknown>;
  agents: ReadonlyArray<{
    provider: ProviderKind;
    loading: boolean;
    models: ReadonlyArray<{
      slug: string;
      name: string;
      levels: ReadonlyArray<{ value: string; label: string }>;
      defaultEffort: string | null;
    }>;
  }>;
}

/** What the person did in the box. */
type NativeComposerNote = { threadId: string; inputContext?: string } & (
  | { type: "edit"; seq: number; text: string; cursor: number; collapsed: boolean }
  | { type: "key"; key: ComposerCommandKey; shift?: boolean; meta?: boolean; ctrl?: boolean; alt?: boolean }
  | { type: "send" | "stop" | "resume" | "closeMenu" | "find" | "fast" | "reset" | "models" }
  | { type: "pick" | "highlight"; id: string }
  | { type: "permission"; mode: RuntimeMode }
  | { type: "interaction"; mode: ProviderInteractionMode }
  | { type: "model"; provider: ProviderKind; model: ModelSlug; effort?: string | null }
  | { type: "effort" | "context"; value: string }
  | { type: "thinking" | "fastMode"; on: boolean }
  | { type: "meter"; open: boolean }
  | { type: "remove"; kind: NativeComposerAttachmentKind; id: string }
  | { type: "expand" | "show"; id: string }
  | { type: "paste"; text: string }
);

export interface NativeComposerHandlers {
  onEdit: (text: string, cursor: number, expandedCursor: number, adjacentToToken: boolean) => void;
  /** Whether the key was taken; one that was not does in the box what it does in any text. */
  onKey: (key: ComposerCommandKey, event: KeyboardEvent) => boolean;
  onSend: () => void;
  onStop: () => void;
  onResume: () => void;
  onCloseMenu: () => void;
  onFind: () => void;
  onToggleFast: () => void;
  onResetTraits: () => void;
  /** The model panel was opened. */
  onModelsOpen: () => void;
  onPick: (id: string) => void;
  onHighlight: (id: string) => void;
  onPermission: (mode: RuntimeMode) => void;
  onInteraction: (mode: ProviderInteractionMode) => void;
  onModel: (provider: ProviderKind, model: ModelSlug, effort: string | null) => void;
  onEffort: (value: string) => void;
  /** Thinking, speed or the context window. */
  onTrait: (trait: { thinking: boolean } | { fastMode: boolean } | { context: string }) => void;
  onMeterOpen: (open: boolean) => void;
  onRemove: (kind: NativeComposerAttachmentKind, id: string) => void;
  onExpandImage: (id: string) => void;
  onShowPastedText: (id: string) => void;
  onPasteText: (text: string) => void;
}

/** Resume takes Stop's place; a second click on Stop must not resume (Synara's ChatComposerFooter). */
const STOP_LANDED_RESUME_GUARD_MS = 500;

/**
 * The box's other half: draws nothing, tells the app what the box shows, and does what the person
 * does in it. `text` is what the box holds (the draft, or the answer to a question), and `cursor`
 * the caret in it as Synara counts it, where a mention is one character.
 */
export function NativeComposer(props: {
  threadId: string;
  text: string;
  cursor: number;
  state: NativeComposerState;
  handlers: NativeComposerHandlers;
  terminalContextIds: readonly string[];
  images: readonly ComposerImageAttachment[];
  editorRef: RefObject<ComposerPromptEditorHandle | null>;
}) {
  const { threadId, text, state } = props;
  const snapshot = useRef({ value: text, expandedCursor: text.length, collapsed: true });
  /** The last edit taken from the box: text sent back with an older one is not newer than what it holds. */
  const seq = useRef(0);
  const sent = useRef(new Map<string, string>());
  const latest = useRef(props);
  const stopLeftAt = useRef<number | null>(null);
  const showedStop = useRef(false);

  useLayoutEffect(() => {
    latest.current = props;
    const shown = snapshot.current;
    if (shown.value !== text) {
      snapshot.current = { value: text, expandedCursor: expandCollapsedComposerCursor(text, props.cursor), collapsed: true };
    }
    const stops = state.action?.kind === "stop";
    if (showedStop.current && !stops) stopLeftAt.current = performance.now();
    showedStop.current = stops;

    const parts: Record<string, unknown> = {
      text: { value: text, cursor: snapshot.current.expandedCursor, seq: seq.current },
      ...state,
    };
    const changed: Record<string, unknown> = {};
    for (const [name, value] of Object.entries(parts)) {
      const json = JSON.stringify(value);
      if (sent.current.get(name) === json) continue;
      sent.current.set(name, json);
      changed[name] = value;
    }
    // A new answer field can have exactly the previous field's text and caret.
    if ("inputContext" in changed) changed.text = parts.text;
    if (Object.keys(changed).length > 0) emit("composer", { threadId, state: changed });
  });

  useLayoutEffect(() => {
    const told = sent.current;
    return () => {
      told.clear();
      emit("composer", { threadId, state: null });
    };
  }, [threadId]);

  useImperativeHandle(props.editorRef, (): ComposerPromptEditorHandle => {
    const focusAt = (collapsedCursor: number) => {
      const value = latest.current.text;
      const cursor = expandCollapsedComposerCursor(value, collapsedCursor);
      snapshot.current = { value, expandedCursor: cursor, collapsed: true };
      emit("composerFocus", { threadId, cursor });
    };
    const focus = () => emit("composerFocus", { threadId });
    const focusAtEnd = () => {
      const value = latest.current.text;
      focusAt(collapseExpandedComposerCursor(value, value.length));
    };
    return {
      blur: () => undefined,
      focus,
      focusAt,
      focusAtEnd,
      claimFocusAtEnd: focusAtEnd,
      // The keyboard is the app's to know; Synara asks only for its predictions, which are not offered.
      isFocused: () => false,
      readSnapshot: () => {
        const { value, expandedCursor, collapsed } = snapshot.current;
        return {
          value,
          cursor: collapseExpandedComposerCursor(value, expandedCursor),
          expandedCursor,
          selectionCollapsed: collapsed,
          terminalContextIds: [...latest.current.terminalContextIds],
        };
      },
    };
  }, [threadId]);

  useEffect(
    () =>
      onPush<NativeComposerNote>("composer", (note) => {
        if (note?.threadId !== threadId) return;
        const { handlers, state } = latest.current;
        // A pending question can arrive after native queued an edit or Send.
        if (note.inputContext !== undefined && note.inputContext !== state.inputContext) return;
        // Each is drawn before the next is read: a Return right behind the last letter sends it too.
        flushSync(() => {
          switch (note.type) {
            case "edit": {
              seq.current = note.seq;
              const expanded = Math.max(0, Math.min(note.text.length, note.cursor));
              snapshot.current = { value: note.text, expandedCursor: expanded, collapsed: note.collapsed };
              const cursor = collapseExpandedComposerCursor(note.text, expanded);
              const adjacent =
                isCollapsedCursorAdjacentToInlineToken(note.text, cursor, "left") ||
                isCollapsedCursorAdjacentToInlineToken(note.text, cursor, "right");
              handlers.onEdit(note.text, cursor, expanded, adjacent);
              return;
            }
            case "key": {
              const event = {
                key: note.key === "Slash" ? "/" : note.key,
                shiftKey: note.shift === true,
                metaKey: note.meta === true,
                ctrlKey: note.ctrl === true,
                altKey: note.alt === true,
              } as KeyboardEvent;
              if (!handlers.onKey(note.key, event)) emit("composerKey", { threadId, key: note.key, shift: note.shift === true });
              return;
            }
            case "send":
              return handlers.onSend();
            case "stop":
              return handlers.onStop();
            case "resume":
              if (stopLeftAt.current !== null && performance.now() - stopLeftAt.current < STOP_LANDED_RESUME_GUARD_MS) return;
              return handlers.onResume();
            case "closeMenu":
              return handlers.onCloseMenu();
            case "find":
              return handlers.onFind();
            case "fast":
              return handlers.onToggleFast();
            case "reset":
              return handlers.onResetTraits();
            case "models":
              return handlers.onModelsOpen();
            case "pick":
              return handlers.onPick(note.id);
            case "highlight":
              return handlers.onHighlight(note.id);
            case "permission":
              return handlers.onPermission(note.mode);
            case "interaction":
              return handlers.onInteraction(note.mode);
            case "model":
              return handlers.onModel(note.provider, note.model, note.effort ?? null);
            case "effort":
              return handlers.onEffort(note.value);
            case "context":
              return handlers.onTrait({ context: note.value });
            case "thinking":
              return handlers.onTrait({ thinking: note.on });
            case "fastMode":
              return handlers.onTrait({ fastMode: note.on });
            case "meter":
              return handlers.onMeterOpen(note.open);
            case "remove":
              return handlers.onRemove(note.kind, note.id);
            case "expand":
              return handlers.onExpandImage(note.id);
            case "show":
              return handlers.onShowPastedText(note.id);
            case "paste":
              return handlers.onPasteText(note.text);
          }
        });
      }),
    [threadId],
  );

  useThumbnails(threadId, props.images);
  return null;
}

const subscribeHeight = (listener: () => void) => onPush("composerHeight", listener);
const readHeight = () => latestPush<number>("composerHeight") ?? 0;

/** The page's foot the app's box covers, kept in the slot Synara's own box had: the conversation scrolls
 * behind it, and its last message, the queue and what the agent waits on stay above it. */
export function NativeComposerRoom() {
  const height = useSyncExternalStore(subscribeHeight, readHeight, readHeight);
  return <div data-native-composer-room="" style={{ height }} />;
}

/** The page's foot from the box's top edge down: the conversation blurs as it passes behind the glass, more
 * the lower it is. Each layer blurs what the ones before it left, over a stretch that starts lower (styles.css). */
export function NativeComposerBlur() {
  const height = useSyncExternalStore(subscribeHeight, readHeight, readHeight);
  // The conversation's own mask, on another branch of the page, fades it from the same edge.
  useLayoutEffect(() => {
    const root = document.documentElement.style;
    root.setProperty("--native-composer-room", `${height}px`);
    return () => void root.removeProperty("--native-composer-room");
  }, [height]);
  return (
    <div data-native-composer-blur="" aria-hidden="true" style={{ height }}>
      <i />
      <i />
      <i />
      <i />
    </div>
  );
}

/** Each image once, drawn small: the box shows a picture of what is attached, not the file. */
const THUMBNAIL_PX = 128;
function useThumbnails(threadId: string, images: readonly ComposerImageAttachment[]): void {
  const told = useRef(new Set<string>());
  useEffect(() => {
    // The app forgets the picture of an image that leaves; one that comes back is told again.
    for (const id of told.current) if (!images.some((image) => image.id === id)) told.current.delete(id);
    for (const image of images) {
      if (!image.previewUrl || told.current.has(image.id)) continue;
      told.current.add(image.id);
      const element = new Image();
      element.onload = () => {
        const scale = Math.min(1, THUMBNAIL_PX / Math.min(element.naturalWidth || 1, element.naturalHeight || 1));
        const canvas = document.createElement("canvas");
        canvas.width = Math.max(1, Math.round(element.naturalWidth * scale));
        canvas.height = Math.max(1, Math.round(element.naturalHeight * scale));
        const drawing = canvas.getContext?.("2d");
        if (!drawing) return;
        drawing.drawImage(element, 0, 0, canvas.width, canvas.height);
        emit("composerThumbnail", { threadId, id: image.id, dataUrl: canvas.toDataURL("image/png") });
      };
      element.src = image.previewUrl;
    }
  }, [images, threadId]);
}

// --- what each part of the box shows ------------------------------------------------------------

export const PASTE_COLLAPSE = { lines: PASTED_TEXT_MIN_LINES, characters: PASTED_TEXT_MIN_CHARS };

/** Which round button, by the rules of Synara's ChatComposerFooter. */
export function composerAction(input: {
  approvalWaits: boolean;
  question: { responding: boolean; last: boolean; complete: boolean; canAdvance: boolean } | null;
  running: boolean;
  /** A terminal takes a message mid-turn: Send stands in Stop's place while there is one. */
  sendsWhileRunning: boolean;
  hasContent: boolean;
  hasPendingQuestions: boolean;
  canResume: boolean;
  busy: boolean;
  connecting: boolean;
  preparingImages: boolean;
  cacheReviewWaits: boolean;
  t: Translate;
}): NativeComposerAction | null {
  const { t, question } = input;
  if (input.approvalWaits) return null;
  if (question) {
    return {
      kind: question.last ? "send" : "next",
      enabled: !question.responding && (question.last ? question.complete : question.canAdvance),
      busy: question.responding,
      label: question.responding
        ? t("chat:submitting2")
        : question.last
          ? t("chat:submitAnswers")
          : t("chat:composerPendingUserInputPanel_nextQuestion"),
    };
  }
  if ((input.running || input.connecting) && !(input.sendsWhileRunning && input.hasContent)) {
    return {
      kind: "stop",
      enabled: true,
      busy: false,
      label: t("chat:stopGeneration_ariaLabel"),
    };
  }
  if (input.hasPendingQuestions) return null;
  const resumes = input.canResume && !input.hasContent;
  const busy = input.connecting || input.busy || input.preparingImages;
  return {
    kind: resumes ? "resume" : "send",
    enabled: !busy && !input.cacheReviewWaits && (input.hasContent || resumes),
    busy,
    label: input.connecting
      ? t("chat:composer_connecting")
      : input.preparingImages
        ? t("chat:optimizingImage")
        : input.busy
          ? t("chat:sending")
          : input.cacheReviewWaits
            ? t("chat:chooseHowToResumeTheHeldMessageAbove")
            : resumes
              ? t("chat:composer_resumeTask")
              : t("chat:composer_sendMessage"),
  };
}

/** What goes with the message, in the order Synara's ComposerReferenceAttachments shows it. */
export function composerAttachments(input: {
  selections: number;
  annotations: readonly BrowserAnnotationDraft[];
  comments: number;
  pastedTexts: readonly PastedTextDraft[];
  pullRequests: readonly PullRequestContextDraft[];
  files: readonly ComposerFileAttachment[];
  images: readonly ComposerImageAttachment[];
  /** Images of the draft not read back from the page's storage yet. */
  storedImages: ReadonlyArray<{ id: string; name: string; blobKey?: string | undefined }>;
  unsavedImageIds: ReadonlySet<string>;
  t: Translate;
}): NativeComposerAttachment[] {
  const { t } = input;
  const count = (value: number, noun: string) => t("chat:symbol7", { value0: value, value1: pluralize(value, noun) });
  const live = new Set(input.images.map((image) => image.id));
  const images = [...input.images, ...input.storedImages.filter((image) => image.blobKey && !live.has(image.id))];
  return [
    ...(input.selections > 0
      ? [{ kind: "selections" as const, id: "selections", label: count(input.selections, "selection") }]
      : []),
    ...input.annotations.map((annotation) => ({
      kind: "annotation" as const,
      id: annotation.id,
      label: formatBrowserAnnotationLabel(annotation),
      detail: annotation.source.pageTitle || annotation.source.url,
    })),
    ...(input.comments > 0 ? [{ kind: "comments" as const, id: "comments", label: count(input.comments, "comment") }] : []),
    ...input.pastedTexts.map((pasted) => ({
      kind: "pastedText" as const,
      id: pasted.id,
      label: pastedTextTitle(pasted.text, t("chat:pastedText")),
      show: t("chat:showInTextField"),
    })),
    ...input.pullRequests.map((context) => ({
      kind: "pullRequest" as const,
      id: context.id,
      label: context.title,
      ...(context.subtitle ? { detail: context.subtitle } : {}),
    })),
    ...input.files.map((file) => ({ kind: "file" as const, id: file.id, label: file.name })),
    ...images.map((image) => ({
      kind: "image" as const,
      id: image.id,
      label: image.name,
      ...(input.unsavedImageIds.has(image.id) ? { warning: DRAFT_ATTACHMENT_WARNING_DESCRIPTION } : {}),
    })),
  ];
}

/** ComposerCommandMenu's own titles, which it does not export. */
const COMMAND_TITLE_KEYS: Readonly<Record<string, string>> = {
  clear: "chat:clear",
  compact: "chat:compactContext",
  model: "chat:detail_model",
  fast: "chat:fastMode",
  plan: "chat:planMode",
  debug: "chat:debugMode",
  default: "chat:defaultMode",
  review: "chat:codeReview",
  fork: "workspace:fork",
  side: "chat:sidechat",
  status: "chat:detail_status",
  subagents: "chat:subagents",
};

function commandTitle(command: string, t: Translate): string {
  const key = COMMAND_TITLE_KEYS[command];
  if (key) return t(key);
  return command
    .split(/[-_]/g)
    .filter((part) => part.length > 0)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
}

function menuRow(item: ComposerCommandItem, t: Translate): NativeComposerMenuRow {
  if (item.type === "path") {
    return {
      id: item.id,
      kind: item.type,
      title: item.label,
      ...(item.description ? { trailing: item.description } : {}),
      name: item.path,
      folder: item.pathKind === "directory",
    };
  }
  if (item.type === "slash-command" || item.type === "provider-native-command") {
    const notice = item.type === "provider-native-command" ? item.notice : null;
    const detail = notice?.summary ?? item.description;
    return {
      id: item.id,
      kind: item.type,
      title: commandTitle(item.command, t),
      ...(detail ? { detail } : {}),
      trailing: `/${item.command}`,
      ...(notice ? { notice: notice.detail } : {}),
      name: item.command,
    };
  }
  const detail = item.type === "model" ? "" : item.description;
  return {
    id: item.id,
    kind: item.type,
    title: item.label,
    ...(detail ? { detail } : {}),
    ...(item.type === "fork-target" || item.type === "review-target" ? { name: item.target } : {}),
  };
}

export function composerMenu(input: {
  items: ComposerCommandItem[];
  triggerKind: ComposerTriggerKind | null;
  activeId: string | null;
  loading: boolean;
  t: Translate;
}): NativeComposerMenu {
  const { t, triggerKind, items } = input;
  const mention = triggerKind === "mention";
  const status =
    items.length > 0
      ? null
      : input.loading
        ? t(mention ? "chat:searchingMentions" : triggerKind === "skill" ? "chat:loadingSkills" : "chat:loadingCommands")
        : t(mention ? "chat:noMatchingPluginChatOrFile" : triggerKind === "skill" ? "chat:noMatchingSkill" : "chat:noMatchingCommand");
  return {
    groups: groupCommandItems(items, triggerKind, true)
      .filter((group) => group.items.length > 0)
      .map((group) => ({ id: group.id, label: group.label, rows: group.items.map((item) => menuRow(item, t)) })),
    activeId: input.activeId,
    status,
    footer: mention ? t("workspace:typeToSearchForFiles") : null,
  };
}

export function composerPermission(input: {
  mode: RuntimeMode;
  /** What the turn under way runs with, when one is. */
  activeMode: RuntimeMode | undefined;
  provider: ProviderKind;
  runtimeModel: ProviderModelDescriptor | undefined;
  providerStatus: ServerProviderStatus | null | undefined;
  t: Translate;
}): NativeComposerPermission {
  const { t, mode, provider } = input;
  const present = (each: RuntimeMode) => runtimeModePresentation(each, provider, t);
  const pending = input.activeMode !== undefined && input.activeMode !== mode;
  const modes: RuntimeMode[] = [
    "approval-required",
    ...(providerModelSupportsAutoRuntimeMode(provider, input.runtimeModel, input.providerStatus) ? (["auto"] as const) : []),
    "full-access",
  ];
  return {
    label: `${present(mode).label}${pending ? t("common:nextTurn") : ""}`,
    help: t("common:clickToChangePermissions", {
      value0: present(mode).label,
      value1: present(mode).description,
      value2: pending ? t("common:appliesNextTurnThisTurnStillUses", { value0: present(input.activeMode!).label }) : "",
    }),
    fullAccess: mode === "full-access",
    rows: modes.map((id) => ({ id, label: present(id).label, detail: present(id).description, selected: id === mode })),
  };
}

/** A provider's models with the effort ladder each would be offered, for the app's model panel. */
export function composerModelList(input: {
  provider: ProviderKind;
  options: ReadonlyArray<{ slug: string; name: string }>;
  runtimeModels: ReadonlyArray<ProviderModelDescriptor> | null | undefined;
}): NativeComposerModel["agents"][number]["models"] {
  return input.options.map(({ slug, name }) => {
    const traits = getComposerTraitSelection(
      input.provider,
      slug,
      "",
      undefined,
      resolveRuntimeModelDescriptor({ provider: input.provider, model: slug, runtimeModels: input.runtimeModels ?? [] }),
    );
    return {
      slug,
      name,
      levels: traits.effortLevels.map((level) => ({ value: level.value, label: level.label })),
      defaultEffort: traits.defaultEffort,
    };
  });
}

/** The current model's traits, as modelCatalog.ts gives them to the app's own forms. */
export function composerTraits(traits: ReturnType<typeof getComposerTraitSelection>, t: Translate): Record<string, unknown> {
  return {
    effortLevels: traits.effortLevels.map((level) => ({ value: level.value, label: level.label })),
    effort: traits.effort,
    defaultEffort: traits.defaultEffort,
    ladderIndex: resolveComposerEffortLadderIndex(traits),
    statusLabel: resolveComposerTraitStatusLabel(traits, t),
    locked: traits.ultrathinkPromptControlled,
    supportsFastMode: supportsComposerFastModeControl(traits),
    fastModeEnabled: traits.fastModeEnabled,
    thinkingEnabled: traits.thinkingEnabled,
    contextId: traits.contextWindowDescriptor?.id ?? null,
    contextLabel: traits.contextWindowDescriptor?.label ?? null,
    contextOptions: traits.contextWindowOptions.map((option) => ({ value: option.value, label: option.label })),
    contextWindow: traits.contextWindow,
    defaultContextWindow: traits.defaultContextWindow,
  };
}

/** The lines of Synara's ClaudeCacheDetails, in its words. */
function claudeCacheLines(observation: ClaudeCacheObservation | undefined, nowMs: number, t: Translate): string[] {
  const { state, idleSeconds } = assessClaudeCache(observation, nowMs);
  const label =
    state === "likely-warm" ? t("chat:likelyWarm") : state === "likely-expired" ? t("chat:likelyExpired") : t("common:common_unknown");
  const lines = [`${t("chat:claudePromptCache")} ${label}`];
  if (observation?.ttlSeconds !== undefined) {
    const partial =
      observation.partialTtlSeconds !== undefined ? t("chat:to2", { value0: formatCacheDuration(observation.partialTtlSeconds) }) : "";
    lines.push(`${t("chat:observedLifetime")} ${partial}${formatCacheDuration(observation.ttlSeconds)}`);
  } else {
    lines.push(t("chat:cacheLifetimeIsUnavailable"));
  }
  if (idleSeconds !== undefined) lines.push(t("chat:lastResponseAgo", { duration: formatCacheDuration(idleSeconds) }));
  if (state === "likely-expired" && observation?.contextTokens !== undefined) {
    lines.push(`${t("chat:theNextRequestMayReprocessAbout")} ${formatContextWindowTokens(observation.contextTokens)} ${t("chat:tokens2")}`);
  }
  const usage = observation?.lastRequest;
  if (usage) {
    const count = (value: number | undefined) =>
      value === undefined ? t("chat:providerModelPicker_unavailable") : t("chat:tokens3", { count: formatContextWindowTokens(value) });
    lines.push(`${t("chat:lastRequestCacheRead")}: ${count(usage.cacheReadInputTokens)}`);
    lines.push(`${t("chat:cacheWritten")}: ${count(usage.cacheCreationInputTokens)}`);
    lines.push(`${t("chat:inputOutsideCache")}: ${count(usage.inputTokens)}`);
  }
  lines.push(t("chat:cacheStateIsEstimatedItDoesNotMeasureYour"));
  return lines;
}

/** How full the conversation is: the lines of Synara's ContextWindowMeter, in its words. */
export function composerContext(input: {
  usage: ContextWindowSnapshot | null | undefined;
  costUsd: number | null | undefined;
  activeLabel: string | null | undefined;
  pendingLabel: string | null | undefined;
  /** Claude's: its prompt cache as of `nowMs`, and what it compacts to. */
  showClaudeCache: boolean;
  nowMs: number;
  t: Translate;
}): NativeComposerState["context"] {
  const { usage, t } = input;
  if (!usage) return null;
  const display = deriveContextWindowMeterDisplay(usage);
  const lines: string[] = [];
  if (display.usedPercentageLabel) {
    lines.push(
      display.hasReliableTokenRatio
        ? `${display.usedPercentageLabel} ⋅ ${display.tokenUsageLabel}/${formatContextWindowTokens(usage.maxTokens)} ${t("chat:contextUsed")}`
        : `${display.usedPercentageLabel} ${t("chat:contextUsed")}`,
    );
  } else {
    lines.push(`${display.tokenUsageLabel} ${t("chat:tokensUsedSoFar")}`);
  }
  if (input.pendingLabel) lines.push(`${t("chat:sessionStatus_currentSessionLabel")} ${input.activeLabel ?? t("common:common_unknown")}`);
  if (usage.maxTokens !== null && !display.hasReliableTokenRatio) {
    lines.push(`${t("chat:activeContextLimit")} ${formatContextWindowTokens(usage.maxTokens)} ${t("chat:tokens")}`);
  }
  if (input.showClaudeCache && input.activeLabel) {
    const target =
      input.activeLabel === "Auto"
        ? (formatContextWindowSelectionLabel(inferContextWindowSelectionValue(usage.maxTokens)) ?? input.activeLabel)
        : input.activeLabel;
    lines.push(`${t("chat:autoCompactTarget")} ${target}`);
  }
  if (input.pendingLabel) lines.push(`${t("chat:sessionStatus_nextTurn")} ${input.pendingLabel}`);
  if ((usage.totalProcessedTokens ?? 0) > usage.usedTokens) {
    const title = usage.tokenAccountingVersion === 1 ? t("chat:estimatedTotalProcessed") : t("chat:totalProcessed");
    lines.push(`${title}: ${formatContextWindowTokens(usage.totalProcessedTokens ?? null)} ${t("chat:tokens")}`);
  }
  if (usage.compactsAutomatically) lines.push(t("chat:automaticallyCompactsItsContextWhenNeeded"));
  if (input.costUsd != null) lines.push(`${t("chat:sessionCost")} ${formatCostUsd(input.costUsd)}`);
  if (usage.claudeCache || input.showClaudeCache) lines.push(...claudeCacheLines(usage.claudeCache ?? undefined, input.nowMs, t));
  return {
    percent: usage.usedPercentage === null ? null : display.normalizedPercentage,
    label: display.ariaLabel,
    title: t("chat:sessionStatus_contextWindow"),
    lines,
  };
}
