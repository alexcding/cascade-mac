// A chat as the chat view's items (crates/cascade-chat-view, `item.rs`): what Synara's page would draw for it, in order,
// each a thing to draw and the room under it. Used by the page itself where the app draws the conversation under it
// (nativeTranscript.tsx).
//
// Every decision is Synara's own code: the store, the work log, the timeline's rows, which lines a row folds into, each
// line's words and icon. What is written here is MessagesTimeline.tsx's and TimelineWorkEntryRow.tsx's drawing, said as
// items rather than as elements; the numbers are its classes', in points at a text size of 14.
import { PROVIDER_DISPLAY_NAMES, type ThreadId } from "@synara/contracts";

import { filterSidechatTranscriptMessages, enrichSubagentWorkEntries, isWaitingOnUserWorkingLabel, resolveWorkingLabel } from "~/components/ChatView.logic";
import { createRelevantWorkLogThreadsSelector } from "~/components/ChatView.selectors";
import { deriveAgentActivityTimelineState, isCodexActivityStatusWorkEntry } from "~/components/chat/agentActivity.logic";
import {
  collapsedTurnLines,
  collectInlineVisualEmbedOwners,
  computeStableMessagesTimelineRows,
  deriveMessagesTimelineRowsIncremental,
  deriveTurnDiffSummaryIndex,
  deriveTurnTimingByTurnId,
  foldedTurnItems,
  formatTurnHeaderLabel,
  formatTurnResumedBy,
  inlineWorkLines,
  isPinnedSubagentRunEntry,
  isWorkRowYieldedToLiveToolCall,
  resolveAssistantMessageCopyState,
  resolveAssistantMessageDisplayText,
  resolveLiveTailClaim,
  standaloneWorkGroupListEntries,
  standaloneWorkLines,
  turnHeaderShowsWithoutWork,
  withoutLiveToolCallRun,
  type CollapsedTurnLine,
  type MessagesTimelineRow,
  type MessagesTimelineRowsCache,
  type StableMessagesTimelineRowsState,
  type WorkLine,
} from "~/components/chat/MessagesTimeline.logic";
import { foldSubagentRunWorkEntries } from "~/components/chat/SubagentRunCard.logic";
import { toolCallGroupIcon } from "~/components/chat/ToolCallGroupSummaryRow";
import {
  workEntryDiffStats,
  workEntryDisplayParts,
  workEntryFailureMetaText,
  workEntryHasInlineDetails,
  workEntryLeftIcon,
  workEntryProseText,
} from "~/components/chat/TimelineWorkEntryRow";
import { multiFileEditLabel, type ToolCallGroupSummary } from "~/components/chat/toolCallGroup.logic";
import { toolDetailSections } from "~/components/chat/workDetailSections";
import { basenameOfPath } from "~/file-icons";
import { t } from "~/i18n";
import * as icons from "~/lib/icons";
import { resolveFileDiffStatByChangedPath } from "~/lib/diffTheme";
import { formatLiveActivityMeta } from "~/lib/liveActivityPresentation";
import { deriveDisplayedUserMessageState } from "~/lib/terminalContext";
import { derivePendingApprovals, derivePendingUserInputs } from "~/pendingInteractionDerivation";
import { deriveLatestTurnLiveness, derivePhase, formatClockElapsed, inferCheckpointTurnCountByTurnId, isFileChangeWorkLogEntry, type WorkLogEntry } from "~/session-logic";
import { useStore } from "~/store";
import { createThreadSelector } from "~/storeSelectors";
import { formatDayAwareTimestamp } from "~/timestampFormat";
import type { Thread } from "~/types";
import { deriveTimelineEntries, deriveWorkLogEntries } from "~/workLog";

/** One thing the chat view draws. `gap` is the room under it. */
type Item = { id: string; kind: string; gap: number } & Record<string, unknown>;
/** Words of a line, some in the failure colour. */
type Part = { text: string; failed?: true };

const ICONS = [
  "ArrowUpCircleIcon", "BackgroundTrayIcon", "BookOpenIcon", "BotIcon", "CheckIcon", "CircleAlertIcon", "CircleQuestionIcon", "ContextCompactionIcon",
  "ComputerUseIcon", "EyeIcon", "FileReadIcon", "GitHubIcon", "GlobeIcon", "ToolCallIcon", "HandoffIcon", "HistoryIcon", "McpIcon", "PencilIcon", "SearchIcon",
  "SkillCubeIcon", "TerminalIcon", "WebSearchIcon", "ZapIcon", "ToolGroupMixedIcon",
] as const;
const iconNames = new Map<unknown, string>(ICONS.map((name) => [(icons as Record<string, unknown>)[name], `tool-${name.slice(0, -4).replace(/(?!^)(?=[A-Z])/g, "-").toLowerCase()}`]));
/** The chat view's file for an icon (its `icons/`); Synara's own mark, which is not one of these, is a plain tool here. */
const iconName = (icon: unknown) => iconNames.get(icon) ?? "tool-tool-call";

const WORK_GAP = 14;
const DETAIL_LIMIT = 6_000;

/** What the reader has opened or closed, by the item's `toggle`. */
const opened = new Set<string>();
let threadShown: string | null = null;
let cache: MessagesTimelineRowsCache | null = null;
let stable: StableMessagesTimelineRowsState = { byId: new Map(), result: [] };

/** Never cut within a character: half of one is no JSON to the chat view. */
const clip = (text: string) => (text.length > DETAIL_LIMIT ? `${text.slice(0, DETAIL_LIMIT).replace(/[\uD800-\uDBFF]$/, "")}\n…` : text);

function detailItems(entry: WorkLogEntry, id: string, inset: number): Item[] {
  const box = (key: string, title: string | null, text: string, more: Record<string, unknown> = {}): Item => ({ id: `${id}:${key}`, kind: "detail", gap: 6, inset, title, text: clip(text), ...more });
  return toolDetailSections(entry.toolDetails, entry.nestedToolCalls, t).flatMap((section, at): Item[] => {
    const key = `detail:${at}`;
    switch (section.kind) {
      case "command": return [box(key, null, section.transcript, { note: [section.meta?.exitCode, section.meta?.truncated].filter(Boolean).join(" · ") || undefined })];
      case "files": return [box(key, section.title, section.files.join("\n"))];
      case "diff": return [box(key, section.title, section.diff, { language: "diff" })];
      case "diff-unavailable": return [box(key, section.title, section.text)];
      case "edits": return section.edits.flatMap((edit, n) => [edit.before, edit.after].flatMap((side, s) => (side ? [box(`${key}:${n}:${s}`, [edit.path, side.label].filter(Boolean).join(" · "), side.text)] : [])));
      case "code": return [box(key, section.title, section.text)];
      case "output": return section.blocks.map((block, n) => box(`${key}:${n}`, block.label ?? section.title, block.text, block.tone === "error" ? { failed: true } : {}));
      case "calls": return [box(key, section.title, section.calls.map((call) => String((call as { title?: string; toolName?: string }).title ?? (call as { toolName?: string }).toolName ?? "")).join("\n"))];
      case "fields": return [box(key, section.title, section.fields.map((field) => `${field.label}: ${field.value}`).join("\n"))];
    }
  });
}

/** A tool call, a note or a thought: TimelineWorkEntryRow. */
function entryItems(entry: WorkLogEntry, prefix: string, inset: number, muted: boolean): Item[] {
  const id = `${prefix}:${entry.id}`;
  const parts = workEntryDisplayParts(entry, t);
  const prose = workEntryProseText(entry, parts.displayText);
  if (prose !== null) return [{ id, kind: "text", gap: WORK_GAP, inset, text: prose, ...(muted ? { muted: true } : {}) }];
  const details = workEntryHasInlineDetails(entry, false) && (Boolean(entry.toolDetails) || (entry.nestedToolCalls?.length ?? 0) > 0);
  const open = details && opened.has(id);
  const failed = workEntryFailureMetaText(entry);
  const line = (key: string, icon: string | null, words: Part[], more: Record<string, unknown> = {}): Item => ({
    id: key, kind: "line", gap: open ? 6 : WORK_GAP, inset, ...(icon ? { icon } : {}), parts: words, ...(details ? { toggle: id, open } : {}), ...more,
  });
  const files = isFileChangeWorkLogEntry(entry) ? (entry.changedFiles ?? []) : [];
  if (files.length > 0) {
    const stats = workEntryDiffStats(entry);
    const rows = files.map((path) => {
      const stat = resolveFileDiffStatByChangedPath(stats, path, files.length);
      return line(`${id}:${path}`, "tool-pencil", [{ text: `${t("chat:timeline_edited")} ${basenameOfPath(path)}` }], stat ? { added: stat.additions, removed: stat.deletions } : {});
    });
    return [...rows, ...(open ? closing(detailItems(entry, id, inset)) : [])];
  }
  const live = failed || entry.toolDeclined || !entry.liveActivity ? null : formatLiveActivityMeta(entry.liveActivity, Date.now(), { subagent: entry.itemType === "collab_agent_tool_call" });
  const words: Part[] = [{ text: parts.displayText }, ...(live ? [{ text: ` · ${live}` }] : []), ...(failed ? [{ text: ` · ${failed}`, failed: true as const }] : [])];
  return [line(id, isCodexActivityStatusWorkEntry(entry) ? null : iconName(workEntryLeftIcon(entry)), words), ...(open ? closing(detailItems(entry, id, inset)) : [])];
}

/** The last of some items has the room under all of them. */
function closing(items: Item[], gap = WORK_GAP): Item[] {
  return items.map((item, at) => (at === items.length - 1 ? { ...item, gap } : item));
}

function groupItems(summary: ToolCallGroupSummary, key: string, entries: readonly WorkLogEntry[], inset: number, muted: boolean): Item[] {
  const open = opened.has(key);
  const parts: Part[] = [
    { text: summary.label },
    ...(summary.failedLabel ? [{ text: ", " }, { text: summary.failedLabel, failed: true as const }] : []),
    ...(summary.runningLabel ? [{ text: `, ${summary.runningLabel}` }] : []),
  ];
  return [
    { id: key, kind: "line", gap: WORK_GAP, inset, icon: iconName(toolCallGroupIcon(summary)), parts, toggle: key, open, chevron: true },
    ...(open ? entries.flatMap((entry) => entryItems(entry, key, inset + 1, muted)) : []),
  ];
}

function workLineItems(lines: readonly WorkLine[], prefix: string, groupId: string | null, inline: boolean): Item[] {
  return lines.flatMap((line): Item[] => {
    if (line.kind === "entry") return entryItems(line.entry, prefix, 0, false);
    if (line.kind === "group") return groupItems(line.summary, `${prefix}:${line.id}`, line.entries, 0, false);
    if (groupId === null) return [];
    const key = `more:${groupId}`;
    const open = opened.has(key);
    const text = open ? t("workspace:timeline_showLess") : t(inline ? "chat:moreToolCalls" : "chat:showMore", { value0: line.hiddenCount });
    return [{ id: key, kind: "line", gap: WORK_GAP, inset: 0, parts: [{ text }], toggle: key, open }];
  });
}

/** What a press on a turn's changed files is told as: this, the turn, and after a colon the file. */
export const REVIEW = "review:";

/** The files a turn changed, the first three of them until the rest are asked for. */
function filesItem(id: string, files: readonly { path: string; additions?: number | undefined; deletions?: number | undefined }[], turnId?: string): Item[] {
  if (files.length === 0) return [];
  const key = `files:${id}`;
  const noun = (count: number) => (count === 1 ? "file" : "files");
  const hidden = files.length - 3;
  const open = opened.has(key);
  const sum = (of: "additions" | "deletions") => files.reduce((total, file) => total + (file[of] ?? 0), 0);
  return [{
    id: `${id}:files`, kind: "files", gap: 12, title: t("chat:edited2", { value0: files.length, value1: noun(files.length) }), added: sum("additions"), removed: sum("deletions"),
    files: (open ? files : files.slice(0, 3)).map((file) => ({ path: file.path, added: file.additions ?? 0, removed: file.deletions ?? 0 })),
    ...(turnId ? { review: [t("chat:viewChanges"), `${REVIEW}${turnId}`] } : {}),
    ...(hidden > 0 ? { toggle: key, more: open ? t("workspace:timeline_showLess") : t("chat:showMore2", { value0: hidden, value1: noun(hidden) }) } : {}),
  }];
}

type MessageRow = Extract<MessagesTimelineRow, { kind: "message" }>;

/** The turn's header over its reply, "Worked for 12s", and the work folded under it: renderSettledTurnHeader. */
function headerItems(row: MessageRow, live: ReadonlySet<string>): Item[] {
  const items = foldedTurnItems(row.collapsedTurnItems, live);
  if (!row.turnHeader || (items.length === 0 && !turnHeaderShowsWithoutWork(row.turnHeader))) return [];
  const key = `turn:${row.message.id}`;
  const open = items.length > 0 && opened.has(key);
  const header: Item = {
    id: key, kind: "header", gap: open ? 6 : 12, text: formatTurnHeaderLabel(row.turnHeader, t),
    ...(items.length > 0 ? { toggle: key, open, rule: !open && !row.turnHeader.resumedBy?.length } : {}),
  };
  if (!open) return [header];
  const lines = collapsedTurnLines(items, t).flatMap((line: CollapsedTurnLine): Item[] => {
    if (line.kind === "group") return groupItems(line.summary, `${key}:${line.id}`, line.entries, 0, true);
    if (line.item.kind === "work") return entryItems(line.item.entry, key, 0, true);
    return [{ id: `${key}:${line.item.id}`, kind: "text", gap: WORK_GAP, inset: 0, text: line.item.message.text, muted: true }];
  });
  return [header, ...closing(lines, 10), { id: `${key}:rule`, kind: "rule", gap: 12 }];
}

function userItems(row: MessageRow): Item[] {
  const attachments = row.message.attachments ?? [];
  const shown = deriveDisplayedUserMessageState(row.message.text, { hideImageOnlyBootstrapPrompt: attachments.length > 0, messageId: row.message.id });
  const names = attachments.flatMap((file) => (file.type === "assistant-selection" ? [] : [("name" in file && file.name) || (file.type === "image" ? "Image" : "File")]));
  const extras = shown.pastedTexts.length + shown.fileComments.length + shown.pullRequestContexts.length + shown.browserAnnotations.length;
  return [
    {
      id: row.id, kind: "user", gap: 16, text: shown.visibleText, copy: shown.copyText, time: time(row.message.createdAt),
      ...(names.length > 0 ? { files: names } : {}), ...(extras > 0 ? { extras } : {}),
    },
    ...(row.turnHeader && row.turnHeader.outcome !== "completed" ? [{ id: `${row.id}:end`, kind: "header", gap: 16, text: formatTurnHeaderLabel(row.turnHeader, t) }] : []),
  ];
}

let locale: string | undefined;
export const setLocale = (language: string | undefined) => void (locale = language || undefined);
const time = (at: string) => formatDayAwareTimestamp(at, "locale", undefined, locale);

/** What the page knows of its thread beyond the store: messages on their way, a turn that has not begun yet. */
export interface TranscriptLive {
  messages: Thread["messages"];
  isWorking: boolean;
  activeTurnInProgress: boolean;
  activeTurnId: ThreadId | string | null;
  activeTurnStartedAt: string | null;
  workingLabel: ReturnType<typeof resolveWorkingLabel>;
}

/** The chat's items, given its thread as the page's store holds it. */
function itemsOf(stored: Thread, page?: TranscriptLive): Item[] {
  const thread = page ? { ...stored, messages: page.messages } : stored;
  const activities = thread.activities;
  const turn = thread.latestTurn ?? null;
  const { settled, live, activeTurnId, workStartedAt } = deriveLatestTurnLiveness({ latestTurn: turn, messages: thread.messages, activities, session: thread.session });

  // useChatWorkLog
  const visibleTurnIds = new Set(thread.messages.flatMap((message) => (message.turnId ? [message.turnId] : [])));
  if (turn?.turnId) visibleTurnIds.add(turn.turnId);
  const raw = deriveWorkLogEntries(activities, turn?.turnId ?? undefined, {
    visibleTurnIds, activeTurnId: live ? (turn?.turnId ?? null) : null, activeTurnStartedAt: turn?.startedAt ?? null, latestTurnState: turn?.state ?? null,
    latestTurnCompletedAt: turn?.completedAt ?? null, translate: t, keepMissingCheckpointNotices: true,
  });
  const agents = raw.some((entry) => (entry.subagents?.length ?? 0) > 0);
  const related = createRelevantWorkLogThreadsSelector({ workEntries: raw, parentThreadId: thread.id, enabled: agents })(useStore.getState());
  const work = foldSubagentRunWorkEntries(agents ? enrichSubagentWorkEntries(raw, related, thread.id, activities) : raw);

  // ChatController
  const messages = filterSidechatTranscriptMessages(thread.messages, Boolean(thread.sidechatSourceThreadId));
  const { timelineWorkEntries } = deriveAgentActivityTimelineState(work, thread.session?.provider ?? thread.modelSelection.provider);
  const entries = deriveTimelineEntries(messages, thread.proposedPlans, timelineWorkEntries, { suppressCoordinatorCheckins: false });
  const phase = derivePhase(thread.session);
  const isWorking = page?.isWorking ?? (phase === "running" || phase === "connecting");
  const counts = inferCheckpointTurnCountByTurnId(thread.turnDiffSummaries);
  const input = {
    timelineEntries: entries, isWorking, worktreeSetup: null, worktreeSetupOpen: false, activeTurnInProgress: page?.activeTurnInProgress ?? (isWorking || !settled), collapseFinishedTurns: true,
    activeTurnId: page ? (page.activeTurnId as typeof activeTurnId) : activeTurnId, activeTurnStartedAt: page ? page.activeTurnStartedAt : workStartedAt,
    turnDiffSummaryByAssistantMessageId: deriveTurnDiffSummaryIndex({ threadId: thread.id, turnDiffSummaries: thread.turnDiffSummaries, messages, inferredCheckpointTurnCountByTurnId: counts }).byAssistantMessageId,
    revertTurnCountByUserMessageId: new Map(), turnTimingByTurnId: deriveTurnTimingByTurnId({ turnDiffSummaries: thread.turnDiffSummaries, latestTurn: turn, activities }),
    conversationOnly: false, embeddedVisualOwners: collectInlineVisualEmbedOwners(entries),
  };
  const derived = deriveMessagesTimelineRowsIncremental(input, cache, thread.id);
  cache = derived.cache;
  stable = computeStableMessagesTimelineRows(derived.rows, stable);
  const rows = stable.result;

  const label = page?.workingLabel ?? resolveWorkingLabel({
    isSendBusy: false, turnTakenOver: true, isConnecting: phase === "connecting", providerName: PROVIDER_DISPLAY_NAMES[thread.session?.provider ?? thread.modelSelection.provider],
    awaitingApproval: derivePendingApprovals(activities).length > 0, awaitingUserInput: derivePendingUserInputs(activities).length > 0,
  });
  const claim = resolveLiveTailClaim(rows, label === "Thinking");
  const unclaimed = (list: WorkLogEntry[], group: string | null) => withoutLiveToolCallRun(list, claim && group === claim.groupId ? claim.chunkId : null, claim?.entryOnly);
  const running = new Set<string>();

  const all = rows.flatMap((row): Item[] => {
    const items = ((): Item[] => {
      switch (row.kind) {
        case "work": {
          const notes = row.groupedEntries.flatMap((entry): Item[] =>
            entry.turnFailure ? [{ id: `${row.id}:failure:${entry.id}`, kind: "banner", gap: 14, title: t("chat:taskInterrupted"), text: entry.turnFailure.message }]
              : entry.providerHandoff ? [{ id: `${row.id}:handoff:${entry.id}`, kind: "divider", gap: 14, text: workEntryDisplayParts(entry, t).displayText }] : []);
          if (isWorkRowYieldedToLiveToolCall(row, claim)) return notes;
          const listed = unclaimed(standaloneWorkGroupListEntries(row.groupedEntries), row.id);
          return [...notes, ...workLineItems(standaloneWorkLines(listed, opened.has(`more:${row.id}`)), row.id, row.id, false)];
        }
        case "message-segment": {
          const text = row.message.textSegments?.[row.segmentIndex]?.text ?? row.message.text;
          return text.trim() ? [{ id: row.id, kind: "text", gap: 14, text }] : [];
        }
        case "message": {
          if (row.message.role === "user") return userItems(row);
          const text = resolveAssistantMessageDisplayText(row);
          const folded = foldedTurnItems(row.collapsedTurnItems, running).length > 0;
          const inline = (list: WorkLogEntry[], group: string | null, place: string) => folded ? [] : workLineItems(
            inlineWorkLines(unclaimed(list, group), { expanded: group !== null && opened.has(`more:${group}`), keep: input.activeTurnInProgress ? "last" : "first" }), `${place}:${row.message.id}`, group, true);
          const copy = resolveAssistantMessageCopyState({ text: row.assistantReplyCopyText ?? row.message.text ?? null, showCopyButton: row.showAssistantCopyButton, streaming: row.assistantCopyStreaming });
          const ended = row.showAssistantCopyButton && !row.assistantTurnInProgress && !row.assistantResponseContinues;
          const files = row.assistantTurnInProgress ? [] : (row.assistantTurnDiffSummary?.files ?? []);
          const pinned = (row.collapsedTurnItems ?? []).flatMap((item) => (item.kind === "work" && isPinnedSubagentRunEntry(item.entry, running) ? entryItems(item.entry, row.id, 0, false) : []));
          return [
            ...(row.turnHeaderRowId === undefined ? headerItems(row, running) : []),
            ...inline(row.leadingWorkEntries ?? [], row.leadingWorkGroupId ?? null, "leading"),
            ...(text !== null ? [{ id: row.id, kind: "text", gap: 14, text, ...(row.message.streaming ? { live: true } : {}) }] : []),
            ...inline(row.inlineWorkEntries ?? [], row.inlineWorkGroupId ?? null, "inline"),
            ...filesItem(row.id, files, page ? row.assistantTurnDiffSummary?.turnId : undefined),
            ...pinned,
            ...(copy.visible || ended ? [{ id: `${row.id}:foot`, kind: "foot", gap: 8, ...(copy.visible ? { copy: copy.text } : {}), ...(ended ? { time: time(row.message.createdAt) } : {}) }] : []),
          ];
        }
        case "proposed-plan": return [{ id: row.id, kind: "plan", gap: 16, text: row.proposedPlan.planMarkdown }];
        case "user-input": return row.entry.userInputExchange.flatMap((asked, at): Item[] => {
          const said = asked as unknown as { question?: string; header?: string; answer?: string; answers?: readonly string[] };
          return [{ id: `${row.id}:${at}`, kind: "text", gap: 14, text: `**${said.question ?? said.header ?? ""}**\n\n${said.answer ?? said.answers?.join(", ") ?? ""}` }];
        });
        case "inline-visual": return [...(row.turnHeaderSource ? headerItems(row.turnHeaderSource, running) : []), { id: row.id, kind: "note", gap: 8, text: "Open this chat on your Mac to see this visual." }];
        case "working-header": {
          const back = row.resumedBy?.length ? t("chat:resumed", { value0: formatTurnResumedBy(row.resumedBy, t) }) : t("chat:workingFor");
          return [{ id: row.id, kind: "header", gap: 8, text: back, since: Date.parse(row.createdAt), shown: formatClockElapsed(row.createdAt, new Date().toISOString()) ?? "0s", rule: !row.resumedBy?.length }];
        }
        case "working": {
          const display = claim ? (row.liveToolCall?.display ?? null) : null;
          if (!display) return [{ id: row.id, kind: "line", gap: 4, inset: 0, parts: [{ text: label }], ...(isWaitingOnUserWorkingLabel(label) ? {} : { shimmer: true }) }];
          const failed = display.tone === "failed" ? workEntryFailureMetaText(display.entry) : null;
          return [{
            id: row.id, kind: "line", gap: 4, inset: 0, icon: iconName(workEntryLeftIcon(display.entry)),
            parts: [{ text: multiFileEditLabel(display.entry, t) ?? workEntryDisplayParts(display.entry, t).displayText }, ...(failed ? [{ text: ` · ${failed}`, failed: true as const }] : [])],
            ...(display.tone === "failed" ? {} : { shimmer: true }),
          }];
        }
        case "worktree-setup": return [];
      }
    })();
    const end = "turnEndMarker" in row ? row.turnEndMarker : undefined;
    return end ? [...items, { id: `${row.id}:marker`, kind: "note", gap: 8, text: formatTurnHeaderLabel({ ...end, resumedBy: null }, t) }] : items;
  });
  // What stands right under a reply brings its own room: the files their card's, the buttons theirs.
  return all.map((item, at) => (item.kind === "text" && all[at + 1]?.kind === "foot" ? { ...item, gap: 6 } : item.kind === "text" && all[at + 1]?.kind === "files" ? { ...item, gap: 12 } : item));
}

/** The items of a thread the store holds. A thread shown before keeps what was opened in it. */
export function transcriptItems(threadId: string, page?: TranscriptLive): Item[] {
  if (threadShown !== threadId) {
    threadShown = threadId;
    opened.clear();
    cache = null;
    stable = { byId: new Map(), result: [] };
  }
  const thread = createThreadSelector(threadId as ThreadId)(useStore.getState());
  return thread ? itemsOf(thread, page) : [];
}

/** Opens what `key` names, or closes it if it was open. */
export function toggleItem(key: string): void {
  if (!opened.delete(key)) opened.add(key);
}

/** An item as the view reads it. A label cut in the middle of an emoji is no text to it, and it would read none of the items. */
export function written(item: Item): string {
  const json = JSON.stringify(item);
  // A lone half is the only thing JSON writes so.
  return json.includes("\\ud") ? JSON.stringify(item, (_, value) => (typeof value === "string" ? value.replace(/\p{Surrogate}/gu, "\ufffd") : value)) : json;
}
