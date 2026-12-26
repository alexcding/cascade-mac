// The chat for one Synara thread: Synara's transcript and composer, wired the way Synara's
// ChatView wires them, with what Cascade does not have left out.
//
// ChatView.tsx (apps/web/src/components/ChatView.tsx, 6.9k lines) is not vendored: it is the
// whole app's chat surface (sidebar threads, split panes, terminal drawer, git, worktrees,
// automations, voice, computer control, sidechats). This controller keeps its core and calls
// the same vendored hooks in the same order: the composer draft (useChatComposerDraft), the
// model and provider state (useChatProviderModels, useChatProviderStatus), pending approvals
// and questions (useChatPendingInteractions), the work log and timeline (useChatWorkLog,
// useChatTimelineMessages, deriveTimelineEntries), the slash/mention menu
// (useComposerDiscovery, useComposerCommandMenuItems, useComposerSlashCommands,
// useChatComposerEditing, useChatComposerCommands) and the transcript scroll
// (useChatTranscriptScroll), the local dispatch marker (useChatLocalDispatch) and the
// client-side queue of follow-ups (useChatQueuedTurns, ComposerQueuedHeader). Sending follows
// useChatTurnSubmission/useChatTurnExecution without their worktree, handoff and automation
// branches: attachments are saved through the app (`attachments.save`) instead of Synara's
// HTTP upload route. Editing the last message, reverting to a checkpoint and undoing a turn's
// files follow useChatTurnFollowUps and ChatView's handlers; the turn diff opens in a slim
// DiffPanel (TurnDiffPanel.tsx); a flow that makes another thread (fork, review) hands it to
// the app (`openThread`) where Synara would navigate to it. Subagents are Synara's transcript
// run cards (SubagentRunCard through SubagentRunContext), its "N running" chip and the composer's
// "N agents running" capsule (ComposerRunningAgentsCapsule); a subagent's
// own page opens with Synara's SubagentThreadIntro. The message box is the app's own, under the page
// (nativeComposer.tsx): what it does is Synara's hooks here, and the queue, the capsules and what the
// agent waits on stay the page's, over it. A terminal session's transcript is read-only with the same
// box, whose messages the app types into the terminal (terminalComposer.tsx).
import {
  MessageId,
  PROVIDER_DISPLAY_NAMES,
  CHECKPOINT_REVERT_FAILED_ACTIVITY_KIND,
  ThreadId,
  type ChatFileAttachment,
  type TurnId,
  type ChatImageAttachment,
  type ModelSlug,
  type ProviderKind,
  type RuntimeMode,
  type UploadChatAttachment,
} from "@synara/contracts";
import { resolveComputerInvocationMode } from "@synara/shared/computerInvocation";
import {
  resolveLatestTailUserMessageEditTarget,
  resolveTailUserMessageEditTarget,
} from "@synara/shared/conversationEdit";
import { storedModelDisplaySlug } from "@synara/shared/model";
import { isProviderDeliveryBlockDetail } from "@synara/shared/providerDeliveryBlock";
import { resolveTurnResumeTarget } from "@synara/shared/turnResume";
import { providerSupportsNativeTurnSteering } from "@synara/shared/providerMetadata";
import { resolveThreadWorkspaceCwd as resolveSharedThreadWorkspaceCwd } from "@synara/shared/threadEnvironment";
import { type LegendListRef } from "@legendapp/list/react";
import { CircleQuestionIcon, LoaderCircleIcon } from "~/lib/icons";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useSyncExternalStore,
  useMemo,
  useRef,
  useState,
  type DragEvent,
  type FormEvent,
} from "react";

import {
  resolveAppModelSelection,
  resolveAssistantDeliveryMode,
  resolveDefaultProviderInstanceId,
  useAppSettings,
} from "~/appSettings";
import { collapseExpandedComposerCursor, detectComposerTrigger, stripComposerTriggerText } from "~/composer-logic";
import {
  useComposerDraftStore,
  type ComposerImageAttachment,
  type ComposerFileAttachment,
  type QueuedComposerChatTurn,
} from "~/composerDraftStore";
import { stageQueuedComposerImageBlobs } from "~/composerDraftAttachments";
import { cloneComposerImageAttachment, composerDraftHasUnsentContent } from "~/composerDraftDomain";
import { canOfferForkSlashCommand, canOfferReviewSlashCommand } from "~/composerSlashCommands";
import {
  canApplyComposerFocus,
  commitAfterRuntimeModePersistence,
  deriveComposerSendState,
  derivePromptHistoryFromMessages,
  deriveRevertTurnCountIndex,
  editAndResendDispatchFields,
  buildBlockedComposerSendToastCopy,
  hasFileUndoSettled,
  hasServerReceivedSentMessage,
  queuedChatTurnDispatchFields,
  resolveBlockedComposerSendReason,
  resolveCommittedProviderModel,
  resolveComposerHighlightedItemId,
  resolveComposerSendDispatchMode,
  resolveQueuedTurnDispatchSettings,
  resolveWorkingLabel,
  revokeUserMessagePreviewUrls,
  shouldEnableComposerPastedTextCollapse,
  shouldOfferComposerResume,
  threadSettingsDispatchFields,
  turnStartDispatchFields,
  type PendingFileUndo,
  type TurnDispatchSettings,
} from "~/components/ChatView.logic";
import { createRunningChildThreadIdsSelector } from "~/components/ChatView.selectors";
import { useNewChatDefault } from "~/hooks/useNewChatDefault";
import { ChatTranscriptPane } from "~/components/chat/ChatTranscriptPane";
import { ComposerCapsule, ComposerCapsuleRow } from "~/components/chat/ComposerCapsule";
import { ComposerColumnFrame } from "~/components/chat/ComposerColumnFrame";
import type { ComposerCommandItem } from "~/components/chat/ComposerCommandMenu";
import type { ComposerModelSelectionOptions } from "~/components/chat/ComposerModelPicker";
import { composerModelDisplayName } from "~/components/chat/ComposerModelPicker.logic";
import { ComposerPendingApprovalPanel } from "~/components/chat/ComposerPendingApprovalPanel";
import { ComposerPendingUserInputPanel } from "~/components/chat/ComposerPendingUserInputPanel";
import { ComposerQueuedHeader } from "~/components/chat/ComposerQueuedHeader";
import { ComposerTransportNotice } from "~/components/chat/ComposerTransportNotice";
import { subagentRunPhaseStatusKind, summarizeRunningAgents } from "~/components/chat/SubagentRunCard.logic";
import { ComposerRunningAgentsCapsule } from "~/components/chat/ComposerRunningAgentsCapsule";
import type { SubagentThreadPresentation } from "~/components/chat/SubagentThreadIntro";
import { useSubagentRunControls } from "~/components/chat/useSubagentRunControls";
import { ExpandedImageOverlay } from "~/components/chat/ExpandedImageOverlay";
import type { MessagesTimelineController } from "~/components/chat/MessagesTimeline";
import { deriveTurnDiffSummaryIndex, deriveTurnTimingByTurnId } from "~/components/chat/MessagesTimeline.logic";
import { deriveAgentActivityTimelineState } from "~/components/chat/agentActivity.logic";
import { buildQueuedComposerPreviewText } from "~/components/chat/queuedComposerPreview";
import { ChatThreadFindHost } from "~/components/chat/ThreadFindBar";
import { createThreadFindHighlightStore, shouldCaptureChatFindShortcut, type ThreadFindMatch } from "~/components/chat/threadFind.logic";
import { CHAT_COLUMN_GUTTER_CLASS_NAME } from "~/components/chat/composerPickerStyles";
import { composerTranscriptBottomInsetPx, useComposerOverlayHeight } from "~/components/chat/composerOverlay";
import {
  getComposerTraitSelection,
  planComposerEffortChange,
  resolveComposerTraitStatusLabel,
  showsComposerFastModeBadge,
} from "~/components/chat/composerTraits";
import { buildExpandedImagePreview } from "~/components/chat/ExpandedImagePreview";
import { resolveProviderModelLabel } from "~/components/chat/ProviderModelPicker";
import { resolveRuntimeModelDescriptor } from "~/components/chat/runtimeModelCapabilities";
import { useChatComposerCommands } from "~/components/chat/useChatComposerCommands";
import { useChatComposerDraft } from "~/components/chat/useChatComposerDraft";
import { useChatComposerEditing } from "~/components/chat/useChatComposerEditing";
import { useChatLocalDispatch } from "~/components/chat/useChatLocalDispatch";
import { useChatPendingInteractions } from "~/components/chat/useChatPendingInteractions";
import { useChatProviderModels } from "~/components/chat/useChatProviderModels";
import { useChatProviderStatus } from "~/components/chat/useChatProviderStatus";
import { useChatQueuedTurns } from "~/components/chat/useChatQueuedTurns";
import { useChatRuntimeModes } from "~/components/chat/useChatRuntimeModes";
import { useChatTimelineMessages } from "~/components/chat/useChatTimelineMessages";
import { useChatTranscriptScroll } from "~/components/chat/useChatTranscriptScroll";
import { useChatWorkLog } from "~/components/chat/useChatWorkLog";
import { useComposerDiscovery } from "~/components/chat/useComposerDiscovery";
import { useComposerReferences } from "~/components/chat/useComposerReferences";
import { useExpandedImagePreview } from "~/components/chat/useExpandedImagePreview";
import { toastManager } from "~/components/ui/toast";
import { useComposerCommandMenuItems } from "~/hooks/useComposerCommandMenuItems";
import { useComposerDropzone } from "~/hooks/useComposerDropzone";
import { useComposerImageIntake } from "~/hooks/useComposerImageIntake";
import { useComposerSlashCommands } from "~/hooks/useComposerSlashCommands";
import { useStableCallback } from "~/hooks/useStableCallback";
import { useTheme } from "~/hooks/useTheme";
import { useTurnDiffSummaries } from "~/hooks/useTurnDiffSummaries";
import { useTranslation } from "~/i18n";
import { resolveShortcutCommand } from "~/keybindings";
import { appendAssistantSelectionsToPrompt } from "~/lib/assistantSelections";
import { appendBrowserAnnotationsToPrompt } from "~/lib/browserAnnotations";
import { CHAT_FILE_REFERENCE_DRAG_TYPE, appendComposerPromptText } from "~/lib/chatReferences";
import { CODE_FILES_DRAG_TYPE } from "~/lib/composerDropPaths";
import { formatComposerMentionToken } from "~/lib/composerMentions";
import { FORK_THREAD_TARGET_LABELS } from "~/lib/threadFork";
import { filterPromptProviderMentionReferences, filterPromptSkillReferences } from "~/lib/composerMentions";
import { appendPastedTextsToPrompt, createPastedTextDraft } from "~/lib/composerPastedText";
import {
  SAVED_COMPOSER_IMAGE_RESTORE_ERROR,
  effectiveComposerAttachmentCount,
  findPendingBlobComposerAttachments,
  formatOutgoingComposerPrompt,
  hydratePendingBlobComposerAttachments,
} from "~/lib/composerSend";
import {
  deriveComposerContextWindowLabel,
  deriveContextWindowSelectionStatus,
  deriveCumulativeCostUsd,
  deriveLatestContextWindowState,
  deriveObservedClaudeContextBudget,
} from "~/lib/contextWindow";
import { useNowMs } from "~/hooks/useNowMs";
import { useThreadDispatchStore } from "~/lib/chatDispatchStore";
import { deriveFastModeNotice } from "~/lib/fastModeState";
import { appendFileCommentsToPrompt } from "~/lib/fileComments";
import { findProviderStatus } from "~/lib/providerAvailability";
import { appendPullRequestContextsToPrompt } from "~/lib/pullRequestContext";
import {
  armQueuedComposerSteerGate,
  cancelQueuedComposerWorktreeHandoff,
  holdQueuedComposerTurnsForStop,
  prepareQueuedComposerResumeAfterSend,
} from "~/lib/queuedComposerDrain";
import { normalizeRuntimeModeForProvider, providerModelSupportsAutoRuntimeMode } from "~/lib/runtimeMode";
import {
  formatSubagentModelLabel,
  resolveSubagentPresentationForThread,
  resolveSubagentThreadStatusKind,
} from "~/lib/subagentPresentation";
import {
  IMAGE_ONLY_BOOTSTRAP_PROMPT,
  appendOriginalComposerPromptBlocks,
  appendTerminalContextsToPrompt,
} from "~/lib/terminalContext";
import { cn, newCommandId, newMessageId, randomUUID } from "~/lib/utils";
import { WorkspaceFileOpenerContext, type WorkspaceFileOpener } from "~/lib/workspaceFileOpener";
import { setPendingUserInputCustomAnswer } from "~/pendingUserInput";
import { buildModelSelection, buildNextProviderOptions } from "~/providerModelOptions";
import {
  deriveLatestTurnLiveness,
  derivePhase,
  deriveRunningSubagentTasks,
  deriveTimelineEntries,
  isSessionAliveForSubagents,
} from "~/session-logic";
import { useStore } from "~/store";
import { createProjectSelector, createThreadSelector } from "~/storeSelectors";
import { getThreadFromState } from "~/threadDerivation";
import { DEFAULT_INTERACTION_MODE, DEFAULT_RUNTIME_MODE, type ChatMessage } from "~/types";

import { emit, logOnce, onPush, request, type ChatContext } from "./bridge";
import { readNativeFiles } from "./nativeFiles";
import { hasEditorPathTypes, readEditorDropPaths } from "./editorDropPaths";
import { containedPath } from "./filePaths";
import { setRouteThreadId } from "./shims/npm/@tanstack__react-router";
import { readNativeApi } from "./shims/web/nativeApi";
import { relatedThreads, useRelatedThreadSnapshots } from "./relatedThreads";
import { hasSnapshot, refreshSnapshot, renderedSnapshotRevision, setStreamThread, subscribeSnapshot } from "./threadStream";
import {
  NativeComposer,
  NativeComposerBlur,
  NativeComposerRoom,
  PASTE_COLLAPSE,
  composerAction,
  composerAttachments,
  composerContext,
  composerMenu,
  composerModelList,
  composerPermission,
  composerTraits,
  type NativeComposerAttachmentKind,
  type NativeComposerHandlers,
  type NativeComposerState,
} from "./nativeComposer";
import { NativeTranscript, nativeCanDraw } from "./nativeTranscript";
import { askTerminal, terminalMenuItems, useTerminalComposerState } from "./terminalComposer";
import { TurnDiffPanel, type TurnDiffSelection } from "./TurnDiffPanel";

const EMPTY_MESSAGES: ChatMessage[] = [];
/** Synara's LateComposerSendHandlers (chatSendTypes.ts, a types-only module not vendored). */
type LateComposerSendHandlers = NonNullable<
  Parameters<typeof useChatQueuedTurns>[0]["lateComposerSendHandlersRef"]["current"]
>;
const EMPTY_ACTIVITIES: never[] = [];
const NO_REVERT_TURN_COUNTS: Map<MessageId, number> = new Map();
/** useChatTurnSubmission's QUEUED_DRAFT_CONTENT_FIELDS: what a draft holds. One that changed while
 *  its queued copy was being saved is left in the composer. */
const QUEUED_DRAFT_CONTENT_FIELDS = [
  "prompt",
  "promptHistorySavedDraft",
  "images",
  "files",
  "assistantSelections",
  "browserAnnotations",
  "fileComments",
  "terminalContexts",
  "pastedTexts",
  "pullRequestContexts",
  "skills",
  "mentions",
  "restoredSourceProposedPlan",
] as const;
/** What stands over the app's message box: floats at the page's foot inside the shared chat gutter,
 *  the column centred at Synara's chat max width (ComposerColumnFrame), as the box itself is. */
const COMPOSER_SLOT_CLASS_NAME = cn(
  "pointer-events-none absolute inset-x-0 bottom-full z-10 w-full overflow-visible",
  CHAT_COLUMN_GUTTER_CLASS_NAME,
);

/** The box's images while it only answers: hidden, their pictures are told again as they come back. */
const NO_IMAGES: readonly ComposerImageAttachment[] = [];

/** Saves composer images and files through the app; the turn then carries their ids. */
async function saveAttachments(
  threadId: ThreadId,
  attachments: ReadonlyArray<ComposerImageAttachment | ComposerFileAttachment>,
): Promise<Array<ChatImageAttachment | ChatFileAttachment>> {
  const saved: Array<ChatImageAttachment | ChatFileAttachment> = [];
  for (const attachment of attachments) {
    const buffer = await attachment.file.arrayBuffer();
    let binary = "";
    const bytes = new Uint8Array(buffer);
    for (let index = 0; index < bytes.length; index += 0x8000) {
      binary += String.fromCharCode(...bytes.subarray(index, index + 0x8000));
    }
    saved.push(
      await request<ChatImageAttachment | ChatFileAttachment>("attachments.save", {
        threadId,
        type: attachment.type,
        name: attachment.name,
        mimeType: attachment.mimeType,
        dataBase64: btoa(binary),
      }),
    );
  }
  return saved;
}

export function ChatController({ context }: { context: ChatContext }) {
  const { t } = useTranslation();
  const threadId = ThreadId.makeUnsafe(context.threadId);
  // The conversation cannot be changed. `terminal`: it is a terminal session's, whose composer types
  // into the terminal; without, a read-only page has no composer.
  const readOnly = context.readOnly;
  const terminal = context.terminal;
  const noComposer = readOnly && !terminal;
  const terminalState = useTerminalComposerState();

  useEffect(() => {
    setRouteThreadId(threadId);
    setStreamThread(threadId);
    // The app pushes the thread after `ready`; a page that starts without it reads it.
    const timer = window.setTimeout(() => {
      if (!hasSnapshot()) void refreshSnapshot();
    }, 500);
    return () => window.clearTimeout(timer);
  }, [threadId]);

  const { settings } = useAppSettings();
  const assistantDeliveryMode = resolveAssistantDeliveryMode(settings);
  const { resolvedTheme } = useTheme();
  const setComposerDraftModelSelectionAndSticky = useComposerDraftStore(
    (store) => store.setModelSelectionAndSticky,
  );
  const setStoreThreadError = useStore((store) => store.setError);
  const syncStoreShellSnapshot = useStore((store) => store.syncServerShellSnapshot);
  // Synara reads the shell snapshot after a fork or a review so the new thread is in its store
  // before it navigates there. A shell snapshot is authoritative: it prunes every thread it does
  // not list. This page shows one thread and hands the new one to the app, so a snapshot that
  // does not list the thread on screen is not applied rather than let it empty the page.
  const syncServerShellSnapshot = useCallback(
    (snapshot: Parameters<typeof syncStoreShellSnapshot>[0]) => {
      if (snapshot.threads.some((thread) => String(thread.id) === String(threadId))) syncStoreShellSnapshot(snapshot);
    },
    [syncStoreShellSnapshot, threadId],
  );
  const {
    overlayRef: composerOverlayRef,
    overlayHeightPx: composerOverlayHeightPx,
    overlayBottomClearancePx: composerOverlayBottomClearancePx,
  } = useComposerOverlayHeight();
  const composerTranscriptInsetPx = composerTranscriptBottomInsetPx(composerOverlayHeightPx);

  const {
    composerDraft,
    prompt,
    composerImages,
    composerFiles,
    composerAssistantSelections,
    composerBrowserAnnotations,
    composerFileComments,
    composerTerminalContexts,
    composerPastedTexts,
    composerPullRequestContexts,
    composerSkills,
    composerMentions,
    queuedComposerTurns,
    composerSendState,
    nonPersistedComposerImageIds,
    durablyPersistedComposerImageIds,
    setComposerDraftPrompt,
    setComposerDraftPromptHistorySavedDraft,
    restoreComposerDraftPromptHistorySavedDraft,
    setComposerDraftProviderModelOptions,
    setComposerDraftInteractionMode,
    setComposerDraftModelSelection,
    setComposerDraftRuntimeMode,
    setComposerDraftComputerControlMode,
    setComposerDraftComputerControl,
    enqueueQueuedComposerTurn,
    insertQueuedComposerTurn,
    removeQueuedComposerTurnFromDraft,
    setDraftThreadContext,
    removeComposerDraftFile,
    addComposerDraftBrowserAnnotations,
    addComposerDraftPastedTexts,
    setComposerDraftTerminalContexts,
    clearComposerDraftContent,
    promptRef,
    composerCursor,
    setComposerCursor,
    composerTrigger,
    setComposerTrigger,
    composerEditorRef,
    promptHistoryNavigationRef,
    applyingPromptHistoryNavigationRef,
    expectedPromptHistoryPromptRef,
    promptHistoryAppliedPromptRef,
    restoredQueuedSourceProposedPlanRef,
    setRestoredQueuedSourceProposedPlan,
    setPrompt,
    discardPromptHistoryNavigationForComposerMutation,
    addComposerImagesToDraft,
    addComposerFilesToDraft,
    addComposerAssistantSelectionToDraft,
    addComposerTerminalContextsToDraft,
    addComposerPastedTextsToDraft,
    addComposerFileCommentToDraft,
    addComposerPullRequestContextsToDraft,
    removeComposerImageFromDraft,
    clearComposerAssistantSelectionsFromDraft,
    clearComposerFileCommentsFromDraft,
    removeComposerTerminalContextFromDraft,
    removeComposerPastedTextFromDraft,
    removeComposerPullRequestContextFromDraft,
    removeComposerBrowserAnnotationFromDraft,
    showComposerPastedTextInField,
  } = useChatComposerDraft({ threadId });

  const activeThread = useStore(useMemo(() => createThreadSelector(threadId), [threadId]));
  const activeProject = useStore(
    useMemo(() => createProjectSelector(activeThread?.projectId ?? null), [activeThread?.projectId]),
  );
  const isServerThread = activeThread !== undefined;
  const revision = useSyncExternalStore(subscribeSnapshot, renderedSnapshotRevision);
  // React committed the applied snapshot. Wait for a paint opportunity and
  // cancel the acknowledgement if this thread or revision is superseded.
  useEffect(() => {
    if (!revision || !isServerThread) return;
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(() => {
        if (renderedSnapshotRevision() === revision) emit("rendered", { threadId, revision });
      });
    });
    return () => cancelAnimationFrame(frame);
  }, [threadId, revision, isServerThread]);
  const { expandedImage, setExpandedImage, closeExpandedImage, navigateExpandedImage } =
    useExpandedImagePreview();

  const [composerCommandPicker, setComposerCommandPicker] = useState<null | "fork-target" | "review-target">(null);
  const [composerHighlightedItemId, setComposerHighlightedItemId] = useState<string | null>(null);
  const [collapsedPendingUserInputKey, setCollapsedPendingUserInputKey] = useState<string | null>(null);
  const [isContextWindowMeterOpen, setIsContextWindowMeterOpen] = useState(false);
  const [isRevertingCheckpoint, setIsRevertingCheckpoint] = useState(false);
  const [pendingFileUndo, setPendingFileUndo] = useState<PendingFileUndo | null>(null);
  const [turnDiffSelection, setTurnDiffSelection] = useState<TurnDiffSelection | null>(null);
  const [threadFindOpen, setThreadFindOpen] = useState(false);
  const [threadFindFocusNonce, setThreadFindFocusNonce] = useState(0);
  const [threadFindHighlightStore] = useState(() => createThreadFindHighlightStore());
  const legendListRef = useRef<LegendListRef | null>(null);
  const timelineControllerRef = useRef<MessagesTimelineController | null>(null);
  const pendingComposerFocusRef = useRef(false);
  const composerSelectLockRef = useRef(false);
  const composerMenuOpenRef = useRef(false);
  const composerMenuItemsRef = useRef<ComposerCommandItem[]>([]);
  const activeComposerMenuItemRef = useRef<ComposerCommandItem | null>(null);
  const localDirectoryMenuRef = useRef(null);
  const sendInFlightRef = useRef(false);
  const sendPreflightInFlightRef = useRef(false);
  const lateComposerSendHandlersRef = useRef<LateComposerSendHandlers | null>(null);
  // The composer's Resume while it is offered (below), for Enter on an empty draft.
  const composerResumeRef = useRef<(() => Promise<boolean>) | null>(null);
  const dragDepthRef = useRef(0);
  const [, setIsDragOverComposer] = useState(false);

  // ChatView's runtime-mode acknowledgement: a permission choice the server confirmed from this
  // page stands until the thread's projection catches up; a persisted draft does not own an
  // existing thread's permissions.
  const [runtimeModeAcknowledgement, setRuntimeModeAcknowledgement] = useState<{
    threadId: ThreadId;
    baseMode: RuntimeMode;
    baseUpdatedAt: string;
    mode: RuntimeMode;
  } | null>(null);
  const serverRuntimeMode = activeThread?.runtimeMode;
  const serverThreadUpdatedAt = activeThread?.updatedAt;
  const acknowledgeRuntimeModeChange = useCallback(
    (mode: RuntimeMode) => {
      if (serverRuntimeMode === undefined || serverThreadUpdatedAt === undefined) return;
      setRuntimeModeAcknowledgement({ threadId, baseMode: serverRuntimeMode, baseUpdatedAt: serverThreadUpdatedAt, mode });
    },
    [serverRuntimeMode, serverThreadUpdatedAt, threadId],
  );
  const acknowledgedRuntimeMode =
    runtimeModeAcknowledgement?.threadId === threadId &&
    runtimeModeAcknowledgement.baseMode === serverRuntimeMode &&
    runtimeModeAcknowledgement.baseUpdatedAt === serverThreadUpdatedAt
      ? runtimeModeAcknowledgement.mode
      : serverRuntimeMode;
  const runtimeMode =
    acknowledgedRuntimeMode ?? composerDraft.runtimeMode ?? activeThread?.runtimeMode ?? DEFAULT_RUNTIME_MODE;
  const interactionMode =
    composerDraft.interactionMode ?? activeThread?.interactionMode ?? DEFAULT_INTERACTION_MODE;
  const activeLatestTurn = activeThread?.latestTurn ?? null;
  const threadActivities = activeThread?.activities ?? EMPTY_ACTIVITIES;
  const {
    settled: latestTurnSettled,
    live: latestTurnLive,
    activeTurnId: activeTurnIdForTranscript,
    workStartedAt: activeWorkStartedAt,
  } = deriveLatestTurnLiveness({
    latestTurn: activeLatestTurn,
    messages: activeThread?.messages ?? EMPTY_MESSAGES,
    activities: threadActivities,
    session: activeThread?.session ?? null,
  });
  // As Synara's meter: the cache's age moves on while the meter is open.
  const meterNowMs = useNowMs(isContextWindowMeterOpen, 10_000);
  const activeContextWindow = useMemo(
    () => deriveLatestContextWindowState(threadActivities).snapshot,
    [threadActivities],
  );
  const activeCumulativeCostUsd = useMemo(() => deriveCumulativeCostUsd(threadActivities), [threadActivities]);
  const resolvedThreadWorktreePath = activeThread?.worktreePath ?? null;
  const threadWorkspaceCwd = activeProject
    ? resolveSharedThreadWorkspaceCwd({
        projectCwd: activeProject.cwd,
        envMode: activeThread?.envMode ?? null,
        worktreePath: resolvedThreadWorktreePath,
        workingDirectory: activeThread?.workingDirectory ?? null,
      })
    : (context.cwd ?? null);

  const newChatDefault = useNewChatDefault(settings);
  const {
    lockedProvider,
    serverConfigQuery,
    selectedProvider,
    providerInstances,
    selectedProviderInstanceId,
    providerModelDiscoveryCwd,
    customModelsByProvider,
    modelOptionsByProvider,
    modelOptionsByProviderInstance,
    loadingModelProviders,
    refreshModels,
    discoveryErrorsByProvider,
    runtimeModelsByProvider,
    runtimeModelsByProviderInstance,
    dynamicAgents,
    composerModelOptions,
    selectedModel,
    selectedRuntimeModel,
    composerProviderState,
    selectedPromptEffort,
    selectedModelSelection,
    providerOptionsForDispatch,
    selectedModelForPickerWithCustomFallback,
    searchableModelOptions,
  } = useChatProviderModels({
    threadId,
    activeThread,
    activeProject,
    composerDraft,
    settings,
    resolvedThreadWorktreePath,
    allowProviderHandoff: false,
    newChatDefault,
  });
  const {
    selectedComposerSkillsRef,
    selectedComposerMentionsRef,
    selectedComposerSkills,
    selectedComposerMentions,
    updateSelectedComposerSkills,
    updateSelectedComposerMentions,
  } = useComposerReferences({ threadId, selectedProvider, prompt, composerSkills, composerMentions });

  const phase = derivePhase(activeThread?.session ?? null);
  const isConnecting = phase === "connecting";
  const hasLiveTurn = phase === "running";
  // Synara holds its queue while the session is "disconnected": its server reconnects one, and
  // the queue drains when it is back. Here nothing comes back by itself: a stopped (or never
  // started) session is the CLI not running, and a send starts it again. So a queue left by a
  // page that closed, found again with the thread's turn over, drains as it would have when
  // that turn ended.
  const queuePhase = phase === "disconnected" ? "ready" : phase;
  const {
    workLogEntries,
    subagentRunThreads,
    backgroundedSubagentToolUseIds,
    subagentTaskEnds,
    subagentRuntimeRetired,
    subagentRunParentId: runningSubagentRunParentId,
    subagentRunLiveTurnId,
    // The scan of the transcript's subagent cards: the newest card with subagents still at work
    // (the "N running" chip) and every live row, for the composer's "N agents running" capsule.
    subagentCardScan,
    subagentRootSessionStatus,
    subagentThreadRunRow,
    stripSourceThreadId,
  } = useChatWorkLog({
    activeThread,
    latestTurnSettled,
    latestTurnLive,
    keepMissingCheckpointNotices: true,
  });
  // The subagent cards read the threads around this one: its subagents, or its parent and
  // siblings when it is a subagent's. The app pushes only this thread, so the page reads them.
  const parentThreadId = activeThread?.parentThreadId ?? null;
  const parentThread = useStore(useMemo(() => createThreadSelector(parentThreadId), [parentThreadId]));
  const related = useMemo(() => relatedThreads(activeThread, parentThread), [activeThread, parentThread]);
  useRelatedThreadSnapshots(related, activeThread);
  const activeLatestTurnId = activeLatestTurn?.turnId ?? null;
  const runningSubagentRun = subagentCardScan.latestRunningCard;
  // Every agent still at work in the thread, for the capsule. A subagent's own page counts only
  // the agents it launched: its siblings live in the parent's transcript.
  const isSubagentThreadView = Boolean(activeThread?.parentThreadId);
  const runningSubagentTasks = useMemo(
    () =>
      deriveRunningSubagentTasks({
        activities: threadActivities,
        liveTurnId: subagentRunLiveTurnId,
        sessionStatus: subagentRootSessionStatus,
      }),
    [subagentRootSessionStatus, subagentRunLiveTurnId, threadActivities],
  );
  const runningChildParentId = isSessionAliveForSubagents(subagentRootSessionStatus)
    ? runningSubagentRunParentId
    : null;
  // Native descendants share the root parent; source identifies their launcher.
  const runningChildSourceId = isSubagentThreadView ? (activeThread?.id ?? null) : null;
  const runningChildThreadIds = useStore(
    useMemo(
      () => createRunningChildThreadIdsSelector(runningChildParentId, runningChildSourceId),
      [runningChildParentId, runningChildSourceId],
    ),
  );
  const runningAgents = useMemo(
    () =>
      summarizeRunningAgents({
        scan: subagentCardScan,
        tasks: runningSubagentTasks,
        runningChildThreadIds,
        rootThreadId: runningSubagentRunParentId,
        entries: workLogEntries,
        liveTurnId: subagentRunLiveTurnId,
      }),
    [
      runningChildThreadIds,
      runningSubagentRunParentId,
      runningSubagentTasks,
      subagentCardScan,
      subagentRunLiveTurnId,
      workLogEntries,
    ],
  );
  // ChatView's subagent intro on a subagent's own thread: whose subagent it is, its role, model
  // and state. The launching agent is the thread's parent (Cascade threads carry no other origin).
  const subagentParentTitle = parentThread
    ? parentThread.parentThreadId
      ? resolveSubagentPresentationForThread({ thread: parentThread }).primaryLabel
      : parentThread.title
    : null;
  const subagentStartedAt =
    (subagentThreadRunRow?.startedAtMs != null ? new Date(subagentThreadRunRow.startedAtMs).toISOString() : null) ??
    activeThread?.messages.find((message) => message.dispatchOrigin === "agent")?.createdAt ??
    activeThread?.createdAt ??
    null;
  const subagentStatusKind = activeThread?.parentThreadId
    ? subagentThreadRunRow
      ? subagentRunPhaseStatusKind(subagentThreadRunRow.phase)
      : latestTurnLive
        ? "running"
        : resolveSubagentThreadStatusKind({
            error: activeThread.error,
            session: activeThread.session,
            latestTurn: activeThread.latestTurn,
          })
    : null;
  const subagentRole = activeThread?.subagentRole ?? null;
  const subagentModelLabel =
    (activeThread
      ? formatSubagentModelLabel(
          storedModelDisplaySlug(activeThread.modelSelection.model, activeThread.modelSelection.provider),
        )
      : undefined) ?? null;
  const subagentProvider = activeThread?.modelSelection.provider ?? null;
  const subagentEndedAt =
    subagentThreadRunRow?.endedAtMs != null
      ? new Date(subagentThreadRunRow.endedAtMs).toISOString()
      : (activeThread?.latestTurn?.completedAt ?? null);
  const subagentThread = useMemo<SubagentThreadPresentation | null>(
    () =>
      parentThreadId && subagentProvider
        ? {
            parentThreadId,
            parentTitle: subagentParentTitle ?? "the parent thread",
            role: subagentRole,
            modelLabel: subagentModelLabel,
            provider: subagentProvider,
            statusKind: subagentStatusKind,
            startedAt: subagentStartedAt,
            endedAt: subagentEndedAt,
          }
        : null,
    [
      parentThreadId,
      subagentEndedAt,
      subagentModelLabel,
      subagentParentTitle,
      subagentProvider,
      subagentRole,
      subagentStartedAt,
      subagentStatusKind,
    ],
  );
  const [openAgentActivityId, setOpenAgentActivityId] = useState<string | null>(null);
  // The provider names a running tool call in the working indicator (ChatView).
  const threadProvider = activeThread?.session?.provider ?? activeThread?.modelSelection.provider;
  const agentActivityTimelineState = useMemo(
    () => deriveAgentActivityTimelineState(workLogEntries, threadProvider),
    [workLogEntries, threadProvider],
  );
  const openAgentActivityDetail = openAgentActivityId
    ? (agentActivityTimelineState.detailById.get(openAgentActivityId) ?? null)
    : null;
  // The capsule's click brings the newest running agent into view (ChatView's
  // onShowRunningAgents); the timeline is hidden under an open agent detail.
  const runningAgentsTargetEntryId = runningAgents.targetEntryId;
  const onShowRunningAgents = useStableCallback(() => {
    if (!runningAgentsTargetEntryId) return;
    setOpenAgentActivityId(null);
    timelineControllerRef.current?.scrollToWorkEntry(runningAgentsTargetEntryId);
  });

  const {
    respondingRequestKeys,
    pendingApprovals,
    pendingUserInputs,
    pendingUserInputAnswersByRequestIdRef,
    setPendingUserInputAnswersByRequestId,
    activePendingUserInput,
    activePendingUserInputKey,
    activePendingDraftAnswers,
    activePendingQuestionIndex,
    activePendingProgress,
    activePendingQuestion,
    activePendingResolvedAnswers,
    activePendingIsResponding,
    activePendingApproval,
    onRespondToApproval,
    userInputSubmissionVersion,
    onCancelActivePendingUserInput,
    onToggleActivePendingUserInputOption,
    onChangeActivePendingUserInputCustomAnswer,
    onAdvanceActivePendingUserInput,
    onPreviousActivePendingUserInputQuestion,
  } = useChatPendingInteractions({
    threadId,
    activeThread,
    runtimeMode,
    promptRef,
    setPrompt,
    setComposerCursor,
    setComposerTrigger,
    setComposerHighlightedItemId,
  });

  // A question can be put away to read the chat behind it; it waits as a capsule (ChatView).
  const pendingQuestionOpen =
    activePendingUserInputKey !== null && activePendingUserInputKey !== collapsedPendingUserInputKey;

  const {
    localDispatch,
    turnTakenOver,
    isSendBusy,
    isAwaitingTurnStart,
    isSettlingTurnDispatch,
    beginLocalDispatch,
    resetLocalDispatch,
    armLocalDispatchAckFallback,
  } = useChatLocalDispatch({
    threadId,
    phase,
    activeLatestTurn,
    activeThread,
    activePendingApproval,
    activePendingUserInput,
  });
  // A session stuck "running" with no turn would never drain the queue (ChatView's guard). A turn
  // sent and not begun yet takes a follow-up too, rather than refusing the press.
  const canQueueFollowUp =
    (hasLiveTurn && activeThread?.session?.activeTurnId != null) || (isAwaitingTurnStart && !isSendBusy);
  // The edit affordance mirrors the policy the server applies (ChatView's editableUserMessageId).
  const editableUserMessageId = useMemo(() => {
    if (readOnly || !activeThread) return null;
    const editTarget = resolveLatestTailUserMessageEditTarget({
      messages: activeThread.messages,
      activeTurnId:
        activeThread.session?.orchestrationStatus === "running" ? (activeThread.session.activeTurnId ?? null) : null,
    });
    return editTarget.editable ? (editTarget.messageId as MessageId) : null;
  }, [activeThread, readOnly]);

  const { timelineMessages, optimisticUserMessages, setOptimisticUserMessages } = useChatTimelineMessages({
    threadId,
    activeThread,
    pendingAutomationConversation: null,
  });
  // A message typed into the terminal shows as sent until the transcript has it. It is not work under
  // way: a command the CLI answers itself never reaches the transcript.
  const terminalPending = terminal ? (terminalState.pending ?? []).join("\0") : "";
  useEffect(() => {
    if (!terminal) return;
    const texts = terminalPending === "" ? [] : terminalPending.split("\0");
    // One that was up already keeps its place and its id as another joins it or the first goes.
    setOptimisticUserMessages((current) => {
      const left = [...current];
      return texts.map((text) => {
        const at = left.findIndex((message) => message.text === text);
        if (at >= 0) return left.splice(at, 1)[0]!;
        return {
          id: newMessageId(),
          role: "user",
          text,
          createdAt: new Date().toISOString(),
          streaming: false,
          source: "native",
        } as (typeof optimisticUserMessages)[number];
      });
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the messages themselves, not the context object
  }, [terminalPending, Boolean(terminal), setOptimisticUserMessages]);
  // A queued turn being sent already shows as its message; it leaves the queue only once sent.
  const visibleQueuedComposerTurns = useMemo(() => {
    if (optimisticUserMessages.length === 0 || queuedComposerTurns.length === 0) return queuedComposerTurns;
    const sending = new Set(optimisticUserMessages.map((message) => message.queuedTurnId));
    return queuedComposerTurns.filter((turn) => !sending.has(turn.id));
  }, [optimisticUserMessages, queuedComposerTurns]);
  const promptHistory = useMemo(
    () => derivePromptHistoryFromMessages(activeThread?.messages ?? EMPTY_MESSAGES),
    [activeThread?.messages],
  );
  const timelineEntries = useMemo(
    () =>
      deriveTimelineEntries(
        timelineMessages,
        activeThread?.proposedPlans ?? [],
        agentActivityTimelineState.timelineWorkEntries,
        { suppressCoordinatorCheckins: false },
      ),
    [activeThread?.proposedPlans, agentActivityTimelineState.timelineWorkEntries, timelineMessages],
  );
  const enteringUserMessageIds = useMemo<ReadonlySet<MessageId>>(
    () => new Set(optimisticUserMessages.map((message) => message.id)),
    [optimisticUserMessages],
  );

  const isWorking = hasLiveTurn || isSendBusy || isConnecting || isRevertingCheckpoint || isAwaitingTurnStart;
  // From the end, where a streaming message is: a long chat is not walked on every flush.
  const hasStreamingAssistantText = Boolean(
    activeThread?.messages.findLast((message) => message.role === "assistant" && message.streaming),
  );
  const activeTurnInProgress = isWorking || !latestTurnSettled;
  const isComposerApprovalState = activePendingApproval !== null;
  const isComposerEditorDisabled = isConnecting || isComposerApprovalState;
  // A long paste stays text in a terminal's message: what is typed there is what was written here.
  const canCollapsePastedTextToDraft =
    !terminal &&
    shouldEnableComposerPastedTextCollapse({
      isComposerApprovalState,
      hasPendingUserInput: pendingUserInputs.length > 0,
      showPlanFollowUpPrompt: false,
    });

  const { turnDiffSummaries, inferredCheckpointTurnCountByTurnId } = useTurnDiffSummaries(activeThread);
  const turnTimingByTurnId = useMemo(
    () => deriveTurnTimingByTurnId({ turnDiffSummaries, latestTurn: activeLatestTurn, activities: threadActivities }),
    [activeLatestTurn, threadActivities, turnDiffSummaries],
  );
  const turnDiffSummaryByAssistantMessageId = useMemo(
    () =>
      deriveTurnDiffSummaryIndex({
        threadId,
        turnDiffSummaries,
        messages: timelineMessages,
        inferredCheckpointTurnCountByTurnId,
      }).byAssistantMessageId,
    [inferredCheckpointTurnCountByTurnId, threadId, timelineMessages, turnDiffSummaries],
  );
  // The checkpoint each user message reverts to. None on a read-only page.
  const revertTurnCountByUserMessageId = useMemo(
    () =>
      readOnly
        ? NO_REVERT_TURN_COUNTS
        : deriveRevertTurnCountIndex({
            threadId,
            entries: timelineEntries,
            turnDiffSummaryByAssistantMessageId,
            inferredCheckpointTurnCountByTurnId,
          }).byUserMessageId,
    [inferredCheckpointTurnCountByTurnId, readOnly, threadId, timelineEntries, turnDiffSummaryByAssistantMessageId],
  );
  useEffect(() => {
    if (!pendingFileUndo || !hasFileUndoSettled({ pending: pendingFileUndo, thread: activeThread ?? null })) return;
    const settle = window.setTimeout(() => {
      setPendingFileUndo(null);
      setIsRevertingCheckpoint(false);
    }, 0);
    return () => window.clearTimeout(settle);
  }, [activeThread, pendingFileUndo]);

  const setThreadError = useCallback(
    (targetThreadId: ThreadId | null, error: string | null) => {
      if (targetThreadId) setStoreThreadError(targetThreadId, error);
    },
    [setStoreThreadError],
  );

  const openThread = useCallback((nextThreadId: ThreadId) => {
    if (String(nextThreadId) !== String(threadId)) emit("openThread", { threadId: nextThreadId });
  }, [threadId]);

  // What the transcript's subagent cards read from this chat (ChatView's subagentRunContext). A
  // card's row opens the subagent's thread in the app; Stop goes through the interrupt seam on the
  // subagent's thread, which stops that subagent only. "Run in background" is not offered: no
  // adapter here can background a running tool.
  const { stopSubagent: onStopSubagentRunItem } = useSubagentRunControls(stripSourceThreadId);
  const activeThreadIdForSubagentRuns = activeThread?.id ?? null;
  const subagentRunContext = useMemo(
    () =>
      activeThreadIdForSubagentRuns
        ? {
            parentThreadId: runningSubagentRunParentId,
            liveTurnId: subagentRunLiveTurnId,
            threads: subagentRunThreads,
            backgroundedProviderThreadIds: backgroundedSubagentToolUseIds,
            taskEndByToolUseId: subagentTaskEnds,
            runtimeRetired: subagentRuntimeRetired,
            onOpenThread: openThread,
            onStop: onStopSubagentRunItem,
          }
        : null,
    [
      activeThreadIdForSubagentRuns,
      backgroundedSubagentToolUseIds,
      onStopSubagentRunItem,
      openThread,
      runningSubagentRunParentId,
      subagentRunLiveTurnId,
      subagentRunThreads,
      subagentRuntimeRetired,
      subagentTaskEnds,
    ],
  );

  // --- focus ---------------------------------------------------------------------------
  const focusComposer = useCallback(() => {
    // ChatView: a deferred focus request yields to a picker or dialog the person opened since.
    const focused = document.activeElement;
    if (
      focused instanceof HTMLElement &&
      focused.closest('[role="menu"], [role="listbox"], [role="dialog"], [aria-expanded="true"]')
    ) {
      pendingComposerFocusRef.current = false;
      return;
    }
    const editor = composerEditorRef.current;
    if (
      !editor ||
      !canApplyComposerFocus({
        // The keyboard is the app's to give: it takes this only from the page or from nothing.
        windowHasFocus: true,
        editorAvailable: true,
        editorDisabled: isComposerEditorDisabled,
      })
    ) {
      pendingComposerFocusRef.current = true;
      return;
    }
    pendingComposerFocusRef.current = false;
    editor.focusAtEnd();
  }, [composerEditorRef, isComposerEditorDisabled]);
  const scheduleComposerFocus = useCallback(() => {
    pendingComposerFocusRef.current = true;
    window.requestAnimationFrame(() => focusComposer());
  }, [focusComposer]);
  // --- provider status, runtime modes ----------------------------------------------------
  const { providerStatuses } = useChatProviderStatus({
    activeThread,
    settings,
    configuredProviderStatuses: serverConfigQuery.data?.providers,
  });
  const activeProviderStatus = useMemo(
    () => findProviderStatus(providerStatuses, selectedProvider, selectedProviderInstanceId),
    [selectedProvider, selectedProviderInstanceId, providerStatuses],
  );
  const {
    persistRuntimeModeChange,
    persistThreadSettingsForNextTurn,
    handleRuntimeModeChange,
    handleInteractionModeChange,
    resetInteractionMode,
  } =
    useChatRuntimeModes({
      onRuntimeModePersisted: acknowledgeRuntimeModeChange,
      threadId,
      activeThread,
      serverThread: activeThread,
      isLocalDraftThread: false,
      runtimeMode,
      interactionMode,
      selectedProvider,
      selectedRuntimeModel,
      selectedModelSelection,
      activeProviderStatus,
      scheduleComposerFocus,
    });

  // --- attachments ---------------------------------------------------------------------
  const commitPreparedComposerImages = useCallback(
    (images: ComposerImageAttachment[]) => addComposerImagesToDraft(images),
    [addComposerImagesToDraft],
  );
  const setComposerImagePreparationError = useCallback(
    (error: string | null) => setThreadError(threadId, error),
    [setThreadError, threadId],
  );
  const composerImageAttachmentCount = useCallback(
    () => effectiveComposerAttachmentCount(useComposerDraftStore.getState().draftsByThreadId[threadId]),
    [threadId],
  );
  const {
    addImages: enqueueComposerImages,
    isPreparingImages: isPreparingComposerImages,
    pendingImageCount: pendingComposerImageCount,
    waitForPending: waitForPendingComposerImages,
  } = useComposerImageIntake({
    threadId,
    existingAttachmentCount: composerImageAttachmentCount,
    commitImages: commitPreparedComposerImages,
    onError: setComposerImagePreparationError,
  });
  // Any file but an image goes to the agent by its path, as an `@path` mention, never uploaded:
  // the agent reads it where it is. A drop or paste of Finder files is the app's whole: WebKit would
  // give the page those files with no path, so the app takes the gesture, reads its images and
  // pushes them with the other files' paths on "files" (below), and the page never sees it. What
  // still reaches the page is a drop or paste with no Finder files in it: an image goes Synara's
  // way, prepared and uploaded, and a file with no path cannot be mentioned and is refused.
  const addComposerPathMentions = useCallback(
    (paths: readonly string[]) => {
      for (const absolutePath of paths) {
        appendComposerPromptText(threadId, formatComposerMentionToken(absolutePath));
      }
    },
    [threadId],
  );
  const addComposerImages = useCallback(
    (files: readonly File[]) => {
      if (files.length === 0) return;
      if (pendingUserInputs.length > 0) {
        toastManager.add({ type: "error", title: t("chat:attachImagesAfterAnsweringPlanQuestions") });
        return;
      }
      enqueueComposerImages(files);
    },
    [enqueueComposerImages, pendingUserInputs.length, t],
  );
  const addComposerFiles = useCallback(
    (files: readonly File[]) => {
      if (files.length === 0) return;
      if (pendingUserInputs.length > 0) {
        toastManager.add({ type: "error", title: t("chat:attachFilesAfterAnsweringPlanQuestions") });
        return;
      }
      const names = files.map((file) => file.name || "the file").join(", ");
      const one = files.length === 1;
      setThreadError(
        threadId,
        `Couldn't tell where ${names} ${one ? "is" : "are"} on disk, so ${one ? "it" : "they"} can't be mentioned by path. Save ${one ? "it" : "them"} to a folder and add ${one ? "it" : "them"} from there.`,
      );
    },
    [pendingUserInputs.length, setThreadError, t, threadId],
  );
  const removeComposerFile = (fileId: string) => {
    discardPromptHistoryNavigationForComposerMutation();
    removeComposerDraftFile(threadId, fileId);
  };
  const {
    onComposerDragEnter: onSynaraComposerDragEnter,
    onComposerDragOver: onSynaraComposerDragOver,
    onComposerDragLeave,
    onComposerDrop: onSynaraComposerDrop,
  } = useComposerDropzone({
      disabled: terminal?.takesFiles === false,
      addImages: addComposerImages,
      fileSupport: { genericFiles: "accept", addFiles: addComposerFiles },
      appendReferenceText: (referenceText) => appendComposerPromptText(threadId, referenceText),
      appendPathMentions: addComposerPathMentions,
      dragDepthRef,
      // After the drop: focused during it, the editor writes back the prompt it holds, from
      // before the drop's mentions reach it, over them.
      focusComposer: () => window.requestAnimationFrame(() => focusComposer()),
      setIsDragOverComposer,
    });
  // A folder dragged from an editor's file tree (editorDropPaths.ts): Synara's desktop takes its
  // paths as mentions; its hook reads them only under that shell, so the page reads them first.
  // A drag of files (Finder's, or an editor's with file URLs) is the app's and does not get here.
  const claimEditorDrag = (event: DragEvent<HTMLDivElement>): boolean => {
    const types = Array.from(event.dataTransfer.types);
    if (types.includes("Files") || types.includes(CHAT_FILE_REFERENCE_DRAG_TYPE) || !hasEditorPathTypes(types)) {
      return false;
    }
    // Let the drop through; a `text/uri-list` may be a web link, so only `codefiles` claims the hover.
    event.preventDefault();
    if (types.includes(CODE_FILES_DRAG_TYPE)) event.dataTransfer.dropEffect = "copy";
    return true;
  };
  const onComposerDragEnter = (event: DragEvent<HTMLDivElement>) => {
    if (!claimEditorDrag(event)) onSynaraComposerDragEnter(event);
  };
  const onComposerDragOver = (event: DragEvent<HTMLDivElement>) => {
    if (!claimEditorDrag(event)) onSynaraComposerDragOver(event);
  };
  const onComposerDrop = (event: DragEvent<HTMLDivElement>) => {
    const types = Array.from(event.dataTransfer.types);
    const editorPaths = types.includes(CHAT_FILE_REFERENCE_DRAG_TYPE) ? [] : readEditorDropPaths(event.dataTransfer);
    if (editorPaths.length === 0) {
      onSynaraComposerDrop(event);
      return;
    }
    // Paths that arrive with pathless Files (an editor's mixed drag) stand for them: a File here has
    // no path to mention, and the paths name the same files.
    event.preventDefault();
    dragDepthRef.current = 0;
    setIsDragOverComposer(false);
    addComposerPathMentions(editorPaths);
    window.requestAnimationFrame(() => focusComposer());
  };
  // Files from the app (nativeFiles.ts): picked with the box's "+", or dropped or pasted from Finder. Paths are mentioned; images, only the types the agents take,
  // go into Synara's intake as a pasted image does, which prepares them and holds them to the
  // limit of attachments a message carries.
  useEffect(() => {
    if (noComposer) return;
    return onPush<unknown>("files", (payload) => {
      const { paths, images } = readNativeFiles(payload);
      if (paths.length === 0 && images.length === 0) return;
      if (pendingUserInputs.length > 0) {
        toastManager.add({ type: "error", title: t("chat:attachFilesAfterAnsweringPlanQuestions") });
        return;
      }
      addComposerPathMentions(paths);
      if (images.length > 0) enqueueComposerImages(images);
    });
  }, [addComposerPathMentions, enqueueComposerImages, pendingUserInputs.length, noComposer, t]);
  const addPastedTextToDraft = useCallback(
    (text: string) => {
      discardPromptHistoryNavigationForComposerMutation();
      addComposerDraftPastedTexts(threadId, [
        createPastedTextDraft({ id: randomUUID(), createdAt: new Date().toISOString(), text }),
      ]);
    },
    [addComposerDraftPastedTexts, discardPromptHistoryNavigationForComposerMutation, threadId],
  );

  // --- discovery and the slash / mention menu -------------------------------------------
  const {
    providerPlugins,
    providerNativeCommands,
    providerArtifacts,
    providerSkills,
    workspaceEntries,
    effectiveComposerTrigger,
    effectiveComposerTriggerKind,
    supportsTextNativeReviewCommand,
    isComposerMenuLoading,
    canCompactThread,
  } = useComposerDiscovery({
    threadId,
    selectedProvider,
    selectedProviderInstanceId,
    composerTrigger,
    composerCommandPicker,
    providerModelDiscoveryCwd,
    providerOptionsForDispatch,
    gitCwd: threadWorkspaceCwd,
    piAgentDir: settings.piAgentDir,
    ompAgentDir: settings.ompAgentDir,
    discoverNativeCompaction:
      selectedProvider === "claudeAgent" && (isContextWindowMeterOpen || activeThread?.claudeCacheReview != null),
  });
  const selectedModelCaps = composerTraitCapsOf(selectedProvider, selectedModel);
  const supportsFastSlashCommand = selectedModelCaps.supportsFastMode;
  const currentProviderModelOptions = composerModelOptions?.[selectedProvider];
  const fastModeEnabled =
    supportsFastSlashCommand &&
    (currentProviderModelOptions as { fastMode?: boolean } | undefined)?.fastMode === true;
  const canOfferCompactCommand =
    canCompactThread &&
    isServerThread &&
    activeThread?.session !== null &&
    activeThread?.session?.status !== "closed";
  // ChatView's /review and /fork offers. Neither is offered on a read-only page (no composer).
  const composerPromptWithoutActiveSlashTrigger =
    composerTrigger?.kind === "slash-command" ? stripComposerTriggerText(prompt, composerTrigger) : prompt;
  const canOfferReviewCommand =
    !readOnly &&
    canOfferReviewSlashCommand({
      prompt: composerPromptWithoutActiveSlashTrigger,
      imageCount: composerImages.length,
      terminalContextCount: composerTerminalContexts.length,
      selectedSkillCount: selectedComposerSkills.length,
      selectedMentionCount: selectedComposerMentions.length,
    });
  const canOfferForkCommand =
    !readOnly &&
    isServerThread &&
    canOfferForkSlashCommand({
      prompt: composerPromptWithoutActiveSlashTrigger,
      imageCount: composerImages.length,
      terminalContextCount: composerTerminalContexts.length,
      selectedSkillCount: selectedComposerSkills.length,
      selectedMentionCount: selectedComposerMentions.length,
      interactionMode,
    });
  const composerThreadSummaries = useMemo(() => [], []);
  const composerThreadProjects = useStore((state) => state.projects);
  const normalComposerMenuItems = useComposerCommandMenuItems({
    composerTrigger: effectiveComposerTrigger,
    provider: selectedProvider,
    providerPlugins,
    providerNativeCommands,
    providerSkills,
    workspaceEntries,
    searchableModelOptions,
    supportsFastSlashCommand,
    canOfferCompactCommand,
    canOfferReviewCommand,
    canOfferForkCommand,
    canOfferSideCommand: false,
    canOfferExportCommand: false,
    canOfferDesignCommand: false,
    providerArtifacts,
    dynamicAgents,
    threadMentionSources: {
      threads: composerThreadSummaries,
      projects: composerThreadProjects,
      currentThreadId: threadId,
    },
  });
  // ChatView's pickers for /fork and /review (ChatView.tsx composerMenuItems). The page offers
  // only the targets this app can carry out: a fork stays in the chat's own folder (Cascade
  // makes no worktree for a chat, and the engine refuses one), and a review covers the
  // uncommitted changes (the page knows no base branch: Synara reads it from the root checkout).
  const composerMenuItems = useMemo((): typeof normalComposerMenuItems => {
    if (terminal) {
      return terminalMenuItems({
        trigger: effectiveComposerTrigger,
        prompt,
        provider: selectedProvider,
        commands: providerNativeCommands,
        items: normalComposerMenuItems,
      });
    }
    if (composerCommandPicker === "fork-target") {
      return [
        {
          id: "fork-target:local",
          type: "fork-target" as const,
          target: "local" as const,
          label: FORK_THREAD_TARGET_LABELS.local,
          description: t("chat:continueInTheCurrentLocalThread"),
        },
      ];
    }
    if (composerCommandPicker === "review-target") {
      return [
        {
          id: "review-target:changes",
          type: "review-target" as const,
          target: "changes" as const,
          label: t("chat:reviewUncommittedChanges"),
          description: t("chat:reviewLocalUncommittedChanges"),
        },
      ];
    }
    return normalComposerMenuItems;
  }, [
    composerCommandPicker,
    effectiveComposerTrigger,
    normalComposerMenuItems,
    prompt,
    providerNativeCommands,
    selectedProvider,
    t,
    terminal,
  ]);
  // A terminal's message may hold a `/` or `@` that lists nothing, which is then only text.
  const composerMenuOpen = terminal
    ? composerMenuItems.length > 0
    : Boolean(composerTrigger || composerCommandPicker);
  const activeComposerMenuItem = useMemo(
    () => composerMenuItems.find((item) => item.id === composerHighlightedItemId) ?? composerMenuItems[0] ?? null,
    [composerHighlightedItemId, composerMenuItems],
  );
  // ChatView keeps the highlighted item valid as the menu changes: none while it is closed, the
  // same item while it is listed, the first otherwise. It depends on the resolved id, not on the
  // items array, so a commit that rebuilds the array schedules no state update (Synara 7bc83a935).
  const resolvedComposerHighlightedItemId = useMemo(
    () =>
      resolveComposerHighlightedItemId({
        menuOpen: composerMenuOpen,
        highlightedItemId: composerHighlightedItemId,
        items: composerMenuItems,
      }),
    [composerHighlightedItemId, composerMenuItems, composerMenuOpen],
  );
  // Menu arrays can change without changing the highlight. Adjusted during render (ChatView), so a
  // stale highlight never reaches a commit.
  if (resolvedComposerHighlightedItemId !== composerHighlightedItemId) {
    setComposerHighlightedItemId(resolvedComposerHighlightedItemId);
  }
  useLayoutEffect(() => {
    composerMenuOpenRef.current = composerMenuOpen;
    composerMenuItemsRef.current = composerMenuItems;
    activeComposerMenuItemRef.current = activeComposerMenuItem;
  }, [composerMenuOpen, composerMenuItems, activeComposerMenuItem]);
  const nonPersistedComposerImageIdSet = useMemo(() => {
    const durableBlobIds = new Set(
      durablyPersistedComposerImageIds.filter((attachment) => Boolean(attachment.blobKey)).map((a) => a.id),
    );
    return new Set(nonPersistedComposerImageIds.filter((id) => !durableBlobIds.has(id)));
  }, [durablyPersistedComposerImageIds, nonPersistedComposerImageIds]);

  // --- model selection -----------------------------------------------------------------
  const onProviderModelSelect = useCallback(
    async (provider: ProviderKind, model: ModelSlug, selectionOptions?: ComposerModelSelectionOptions) => {
      if (!activeThread) return;
      if (lockedProvider !== null && provider !== lockedProvider) {
        scheduleComposerFocus();
        return;
      }
      const resolvedInstanceId = selectionOptions?.instanceId ?? resolveDefaultProviderInstanceId(settings, provider);
      // A thread that cannot hand off stays on its own account (ChatView).
      const lockedInstanceId =
        lockedProvider !== null
          ? (activeThread.session?.providerInstanceId ?? activeThread.modelSelection.instanceId ?? selectedProviderInstanceId)
          : undefined;
      if (lockedInstanceId && resolvedInstanceId !== lockedInstanceId) {
        scheduleComposerFocus();
        return;
      }
      const resolvedModel = resolveCommittedProviderModel({
        selectedModel: model,
        availableOptions: modelOptionsByProviderInstance[resolvedInstanceId] ?? modelOptionsByProvider[provider],
        fallback: () => resolveAppModelSelection(provider, customModelsByProvider, model),
      });
      const runtimeModel = resolveRuntimeModelDescriptor({
        provider,
        model: resolvedModel,
        runtimeModels: runtimeModelsByProviderInstance[resolvedInstanceId] ?? runtimeModelsByProvider[provider],
      });
      const nextModelSelection = buildModelSelection(
        provider,
        resolvedModel,
        selectionOptions?.modelOptions,
        provider === "claudeAgent" ? runtimeModel?.supportsAutoMode : undefined,
        { instanceId: resolvedInstanceId },
      );
      const providerStatus = findProviderStatus(providerStatuses, provider, resolvedInstanceId);
      const nextRuntimeMode =
        runtimeMode === "auto" && !providerModelSupportsAutoRuntimeMode(provider, runtimeModel, providerStatus)
          ? "approval-required"
          : normalizeRuntimeModeForProvider(runtimeMode, provider);
      await commitAfterRuntimeModePersistence({
        currentRuntimeMode: runtimeMode,
        nextRuntimeMode,
        persistRuntimeMode: persistRuntimeModeChange,
        commit: () => {
          setComposerDraftModelSelectionAndSticky(activeThread.id, nextModelSelection);
        },
      });
      scheduleComposerFocus();
    },
    [
      activeThread,
      customModelsByProvider,
      lockedProvider,
      modelOptionsByProvider,
      modelOptionsByProviderInstance,
      persistRuntimeModeChange,
      providerStatuses,
      runtimeMode,
      runtimeModelsByProvider,
      runtimeModelsByProviderInstance,
      scheduleComposerFocus,
      selectedProviderInstanceId,
      setComposerDraftModelSelectionAndSticky,
      settings,
    ],
  );

  // --- editing, slash commands, menu commands -------------------------------------------
  const {
    applyPromptReplacement,
    resolveActiveComposerTrigger,
    applyComposerTriggerReplacement,
    handleNavigateLocalFolder,
    setComposerPromptValue,
    clearComposerSlashDraft,
  } = useChatComposerEditing({
    threadId,
    promptRef,
    activePendingProgress,
    activePendingUserInputKey,
    pendingUserInputAnswersByRequestIdRef,
    setPendingUserInputAnswersByRequestId,
    setPrompt,
    setComposerCursor,
    setComposerTrigger,
    composerEditorRef,
    composerCursor,
    composerTerminalContexts,
    setComposerHighlightedItemId,
    setRestoredQueuedSourceProposedPlan,
    clearComposerDraftContent,
    scheduleComposerFocus,
  });
  const slashEditorActions = useMemo(
    () => ({
      resolveActiveComposerTrigger,
      applyPromptReplacement,
      clearComposerSlashDraft,
      setComposerPromptValue,
      scheduleComposerFocus,
      setComposerHighlightedItemId,
    }),
    [applyPromptReplacement, clearComposerSlashDraft, resolveActiveComposerTrigger, scheduleComposerFocus, setComposerPromptValue],
  );
  const {
    handleForkTargetSelection,
    handleReviewTargetSelection,
    handleForkFromMessage,
    handleStandaloneSlashCommand,
    handleSlashCommandSelection,
  } = useComposerSlashCommands({
      activeProject,
      activeThread,
      activeRootBranch: null,
      isServerThread,
      isLocalDraftThread: false,
      supportsFastSlashCommand,
      canOfferCompactCommand,
      canExecuteSideCommand: false,
      sidechatTargetProviders: [],
      canOfferExportCommand: false,
      // Synara's design canvas is a pane of its app; the page has none.
      canOfferDesignCommand: false,
      designCanvasLocked: false,
      openDesignLibrary: () => undefined,
      supportsTextNativeReviewCommand,
      fastModeEnabled,
      providerNativeCommands,
      providerCommandDiscoveryCwd: providerModelDiscoveryCwd,
      selectedProvider,
      currentProviderModelOptions,
      selectedModelSelection,
      runtimeMode,
      interactionMode,
      threadId,
      syncServerShellSnapshot,
      // Synara navigates to a thread it made (a fork, a review); the page shows one thread, so
      // the app is asked to show it.
      navigateToThread: async (nextThreadId) => openThread(nextThreadId),
      handleClearConversation: () => {
        toastManager.add({ type: "warning", title: t("chat:clearIsUnavailable"), description: "Start a new session instead." });
      },
      handleInteractionModeChange,
      openForkTargetPicker: () => {
        setComposerCommandPicker("fork-target");
        // Staying in the chat's folder is the only target offered (composerMenuItems above).
        setComposerHighlightedItemId("fork-target:local");
      },
      openReviewTargetPicker: () => {
        setComposerCommandPicker("review-target");
        setComposerHighlightedItemId("review-target:changes");
      },
      setComposerDraftProviderModelOptions,
      editorActions: slashEditorActions,
    });

  // --- send ----------------------------------------------------------------------------
  const turnDispatchSettings = useMemo<TurnDispatchSettings>(
    () => ({
      modelSelection: selectedModelSelection,
      providerOptions: providerOptionsForDispatch,
      enableComputerControl: false,
      computerControlMode: "off",
      computerControlGeneration: 0,
      assistantDeliveryMode,
      runtimeMode,
      interactionMode,
      envMode: activeThread?.envMode ?? "local",
    }),
    [activeThread?.envMode, assistantDeliveryMode, interactionMode, providerOptionsForDispatch, runtimeMode, selectedModelSelection],
  );

  const queuedTurns = useChatQueuedTurns({
    threadId,
    queuedComposerTurns,
    activeThread,
    promptRef,
    clearComposerDraftContent,
    setComposerDraftPrompt,
    setDraftThreadContext,
    addComposerImagesToDraft,
    addComposerFilesToDraft,
    addComposerAssistantSelectionToDraft,
    addComposerDraftBrowserAnnotations,
    addComposerFileCommentToDraft,
    addComposerTerminalContextsToDraft,
    addComposerPastedTextsToDraft,
    addComposerPullRequestContextsToDraft,
    updateSelectedComposerSkills,
    updateSelectedComposerMentions,
    setRestoredQueuedSourceProposedPlan,
    setComposerDraftModelSelection,
    setComposerDraftRuntimeMode,
    setComposerDraftInteractionMode,
    setComposerDraftComputerControlMode,
    setComposerDraftComputerControl,
    setComposerCursor,
    setComposerTrigger,
    scheduleComposerFocus,
    removeQueuedComposerTurnFromDraft,
    lateComposerSendHandlersRef,
    insertQueuedComposerTurn,
    phase: queuePhase,
    localDispatch,
    isLocalDraftThread: false,
    activeLatestTurn,
    isConnecting,
    activePendingApproval,
    activePendingProgress,
    pendingUserInputs,
    hasPendingCacheReview: activeThread?.claudeCacheReview != null,
    sendInFlightRef,
    sendPreflightInFlightRef,
  });
  const { setQueuedSteerGate } = queuedTurns;

  // Leaving a chat whose send has not become a turn, useChatQueuedTurns hands it to Synara's drain of
  // the chats off screen, which holds its queue until that turn starts. The page has no such drain (it
  // hears only the thread on screen), so nothing would ever let the queue go. Taken back as the chat is
  // left: declared after the hook, this runs after its cleanup. Back on the chat, the send itself
  // (`localDispatch`) still holds the queue until the engine has it.
  useLayoutEffect(
    () => () => {
      const sent = useThreadDispatchStore.getState().threads[threadId]?.localDispatch?.expectedUserMessageId;
      if (sent) cancelQueuedComposerWorktreeHandoff(threadId, sent);
    },
    [threadId],
  );

  // A message the terminal was not given comes back into the composer, ahead of what was written since.
  const terminalImagesRef = useRef<ReadonlyMap<string, ComposerImageAttachment>>(new Map());
  const giveBackToComposer = useCallback(
    (text: string, images: readonly ComposerImageAttachment[]) => {
      setComposerPromptValue([text, promptRef.current].filter((part) => part.length > 0).join("\n"));
      if (images.length > 0) addComposerImagesToDraft(images.map(cloneComposerImageAttachment));
    },
    [addComposerImagesToDraft, promptRef, setComposerPromptValue],
  );
  const terminalReturned = terminal ? terminalState.returned : undefined;
  const takenReturnedIdRef = useRef<string | null>(null);
  useEffect(() => {
    if (!terminalReturned || takenReturnedIdRef.current === terminalReturned.id) return;
    takenReturnedIdRef.current = terminalReturned.id;
    // An image this page no longer has (the page was loaded again) is mentioned where the app saved it.
    const images = terminalReturned.files.flatMap((file) => terminalImagesRef.current.get(file.id) ?? []);
    const paths = terminalReturned.files.filter((file) => !terminalImagesRef.current.has(file.id));
    giveBackToComposer(
      [terminalReturned.text, ...paths.map((file) => formatComposerMentionToken(file.path))].filter(Boolean).join(" "),
      images,
    );
    askTerminal("terminal.returnedTaken", { id: terminalReturned.id });
  }, [giveBackToComposer, terminalReturned]);

  // useChatTurnSubmission's onSend: the composer's content, or a queued turn when the queue
  // drains (`queuedTurn`). A follow-up while a turn runs in "queue" mode goes into Synara's
  // client-side queue (ComposerQueuedHeader) and is sent when the turn ends; "steer" sends it now.
  const onSend = useCallback(
    async (
      event?: { preventDefault: () => void },
      requestedDispatchMode?: "queue" | "steer",
      queuedTurn?: QueuedComposerChatTurn,
    ): Promise<boolean> => {
      event?.preventDefault();
      if (noComposer || !activeThread || isRevertingCheckpoint) return false;
      if (activeThread.claudeCacheReview != null) return false;
      // ChatView: an empty composer's Send is Resume, and Enter on that empty draft resumes too.
      if (queuedTurn === undefined && composerResumeRef.current) return composerResumeRef.current();
      // useChatTurnSubmission's blocked-send notice: a refused press says why, once per chat;
      // queue drains retry on their own.
      const sendInFlight = isSendBusy || sendInFlightRef.current || sendPreflightInFlightRef.current;
      if (sendInFlight || isConnecting) {
        const blockedReason = resolveBlockedComposerSendReason({
          sendInFlight,
          sessionStarting: isConnecting,
          hasComposerContent:
            (composerEditorRef.current?.readSnapshot()?.value ?? promptRef.current).trim().length > 0 ||
            composerImages.length > 0 ||
            composerFiles.length > 0,
        });
        if (blockedReason !== null && !queuedTurn) {
          const copy = buildBlockedComposerSendToastCopy(blockedReason);
          toastManager.add({
            id: `composer-send-blocked:${activeThread.id}`,
            type: copy.type,
            title: copy.title,
            description: copy.description,
          });
        }
        return false;
      }
      const dispatchMode = resolveComposerSendDispatchMode({
        mateFollowUpMode: null,
        requestedDispatchMode,
        isQueuedTurn: queuedTurn !== undefined,
        hasLiveTurn,
        turnStarting: isAwaitingTurnStart,
        behavior: settings.followUpBehavior,
      });
      const queuedChatTurn = queuedTurn ?? null;
      // A message sent by hand (or steered from the queue) resumes a queue paused by Stop: it goes
      // first and the queue follows once its turn ends.
      const resumeQueueAfterSend =
        !queuedTurn || dispatchMode === "steer" ? prepareQueuedComposerResumeAfterSend(activeThread.id) : undefined;
      if (!queuedChatTurn) {
        sendPreflightInFlightRef.current = true;
        const imagesReady = await waitForPendingComposerImages();
        sendPreflightInFlightRef.current = false;
        // An image that could not be prepared has said so; the message is not sent without it.
        if (!imagesReady) return false;
      }
      if (activePendingProgress && !queuedChatTurn) {
        const activeQuestion = activePendingProgress.activeQuestion;
        const liveText = composerEditorRef.current?.readSnapshot()?.value ?? promptRef.current;
        const currentDraftAnswer =
          activePendingUserInputKey && activeQuestion
            ? pendingUserInputAnswersByRequestIdRef.current[activePendingUserInputKey]?.[activeQuestion.id]
            : undefined;
        const answerOverrides =
          activeQuestion && liveText.trim().length > 0
            ? { [activeQuestion.id]: setPendingUserInputCustomAnswer(currentDraftAnswer, liveText) }
            : undefined;
        if (activePendingUserInputKey && answerOverrides) {
          const next = {
            ...pendingUserInputAnswersByRequestIdRef.current[activePendingUserInputKey],
            ...answerOverrides,
          };
          pendingUserInputAnswersByRequestIdRef.current = {
            ...pendingUserInputAnswersByRequestIdRef.current,
            [activePendingUserInputKey]: next,
          };
          setPendingUserInputAnswersByRequestId((existing) => ({ ...existing, [activePendingUserInputKey]: next }));
        }
        return onAdvanceActivePendingUserInput(answerOverrides);
      }

      const dispatchSettingsBase = resolveQueuedTurnDispatchSettings(turnDispatchSettings, queuedChatTurn);
      const promptForSend =
        queuedChatTurn?.prompt ?? composerEditorRef.current?.readSnapshot()?.value ?? promptRef.current;
      const draft = useComposerDraftStore.getState().draftsByThreadId[activeThread.id];
      let imagesForSend = queuedChatTurn?.images ?? draft?.images ?? composerImages;
      if (!queuedChatTurn) {
        // A draft's saved images come back after its text does; a send before that waits for them
        // rather than go without them.
        const pendingBlobAttachments = findPendingBlobComposerAttachments({
          persistedAttachments: draft?.persistedAttachments ?? [],
          images: imagesForSend,
        });
        if (pendingBlobAttachments.length > 0) {
          sendPreflightInFlightRef.current = true;
          const hydrated = await hydratePendingBlobComposerAttachments(pendingBlobAttachments).finally(() => {
            sendPreflightInFlightRef.current = false;
          });
          if (hydrated.length !== pendingBlobAttachments.length) {
            for (const image of hydrated) URL.revokeObjectURL(image.previewUrl);
            setThreadError(activeThread.id, SAVED_COMPOSER_IMAGE_RESTORE_ERROR);
            return false;
          }
          imagesForSend = [...imagesForSend, ...hydrated];
        }
      }
      const filesForSend = queuedChatTurn?.files ?? composerFiles;
      const assistantSelectionsForSend = queuedChatTurn?.assistantSelections ?? composerAssistantSelections;
      const browserAnnotationsForSend = queuedChatTurn?.browserAnnotations ?? composerBrowserAnnotations;
      const fileCommentsForSend = queuedChatTurn?.fileComments ?? composerFileComments;
      const terminalContextsForSend = queuedChatTurn?.terminalContexts ?? composerTerminalContexts;
      const pastedTextsForSend = queuedChatTurn?.pastedTexts ?? composerPastedTexts;
      const pullRequestContextsForSend = queuedChatTurn?.pullRequestContexts ?? composerPullRequestContexts;
      const skillsForSend = queuedChatTurn?.skills ?? selectedComposerSkillsRef.current;
      const mentionsForSend = queuedChatTurn?.mentions ?? selectedComposerMentionsRef.current;
      const providerForSend = queuedChatTurn?.selectedProvider ?? selectedProvider;
      const modelForSend = queuedChatTurn?.selectedModel ?? selectedModel;
      const effortForSend = queuedChatTurn?.selectedPromptEffort ?? selectedPromptEffort;
      const sendState = deriveComposerSendState({
        prompt: promptForSend,
        imageCount: imagesForSend.length,
        fileCount: filesForSend.length,
        assistantSelectionCount: assistantSelectionsForSend.length,
        browserAnnotationCount: browserAnnotationsForSend.length,
        fileCommentCount: fileCommentsForSend.length,
        terminalContexts: terminalContextsForSend,
        pastedTexts: pastedTextsForSend,
        pullRequestContexts: pullRequestContextsForSend,
      });
      const hasNoStructuredContext =
        imagesForSend.length === 0 &&
        filesForSend.length === 0 &&
        assistantSelectionsForSend.length === 0 &&
        browserAnnotationsForSend.length === 0 &&
        fileCommentsForSend.length === 0 &&
        sendState.sendableTerminalContexts.length === 0 &&
        sendState.sendablePastedTexts.length === 0 &&
        mentionsForSend.length === 0;
      if (
        !terminal &&
        !queuedChatTurn &&
        hasNoStructuredContext &&
        // `{ prompt }`, a prompt to send in its place, is /design's alone, which is not offered.
        (await handleStandaloneSlashCommand(sendState.trimmedPrompt, { promptOnly: true })) === true
      ) {
        return true;
      }
      if (!sendState.hasSendableContent) return false;

      if (!terminal && canQueueFollowUp && dispatchMode === "queue" && queuedChatTurn === null) {
        const queuedTurnId = randomUUID();
        // The queue outlives the page, so its images are saved before the draft is let go.
        sendPreflightInFlightRef.current = true;
        const queuedImages = await stageQueuedComposerImageBlobs({
          threadId: activeThread.id,
          queuedTurnId,
          images: imagesForSend,
        })
          .catch(() => null)
          .finally(() => {
            sendPreflightInFlightRef.current = false;
          });
        if (queuedImages === null) {
          setThreadError(activeThread.id, "Could not save queued images. Your draft is still available.");
          return false;
        }
        const currentDraft = useComposerDraftStore.getState().draftsByThreadId[activeThread.id];
        const draftIsUnchanged = QUEUED_DRAFT_CONTENT_FIELDS.every((field) => draft?.[field] === currentDraft?.[field]);
        enqueueQueuedComposerTurn(activeThread.id, {
          id: queuedTurnId,
          kind: "chat",
          createdAt: new Date().toISOString(),
          previewText: buildQueuedComposerPreviewText({
            trimmedPrompt: sendState.trimmedPrompt,
            images: queuedImages,
            files: filesForSend,
            assistantSelections: assistantSelectionsForSend,
            browserAnnotations: browserAnnotationsForSend,
            terminalContexts: sendState.sendableTerminalContexts,
            fileComments: fileCommentsForSend,
            pastedTexts: sendState.sendablePastedTexts,
            pullRequestContexts: sendState.sendablePullRequestContexts,
          }),
          prompt: promptForSend,
          images: queuedImages,
          files: filesForSend,
          assistantSelections: assistantSelectionsForSend,
          browserAnnotations: browserAnnotationsForSend,
          fileComments: fileCommentsForSend,
          terminalContexts: sendState.sendableTerminalContexts,
          pastedTexts: sendState.sendablePastedTexts,
          pullRequestContexts: sendState.sendablePullRequestContexts,
          skills: skillsForSend,
          mentions: mentionsForSend,
          selectedProvider: providerForSend,
          selectedModel: modelForSend,
          selectedPromptEffort: effortForSend,
          ...queuedChatTurnDispatchFields(dispatchSettingsBase, undefined),
          envMode: dispatchSettingsBase.envMode,
        });
        setThreadError(activeThread.id, null);
        if (draftIsUnchanged) {
          promptRef.current = "";
          clearComposerDraftContent(activeThread.id);
          setComposerHighlightedItemId(null);
          setComposerCursor(0);
          setComposerTrigger(null);
          scheduleComposerFocus();
        }
        return true;
      }

      const messageId = newMessageId();
      const messageText = appendBrowserAnnotationsToPrompt(
        appendPullRequestContextsToPrompt(
          appendPastedTextsToPrompt(
            appendFileCommentsToPrompt(
              appendTerminalContextsToPrompt(
                appendAssistantSelectionsToPrompt(promptForSend, assistantSelectionsForSend),
                terminalContextsForSend,
              ),
              fileCommentsForSend,
            ),
            pastedTextsForSend,
          ),
          pullRequestContextsForSend,
        ),
        browserAnnotationsForSend,
        messageId,
      );
      const createdAt = new Date().toISOString();
      if (terminal) {
        // Typed as written: the CLI reads it at its own prompt. What becomes of it comes back on
        // "terminal"; refused, it goes back into the composer.
        sendInFlightRef.current = true;
        setThreadError(activeThread.id, null);
        promptHistoryNavigationRef.current = null;
        applyingPromptHistoryNavigationRef.current = false;
        expectedPromptHistoryPromptRef.current = null;
        promptRef.current = "";
        clearComposerDraftContent(activeThread.id, { preservePreviewUrls: true });
        setComposerHighlightedItemId(null);
        setComposerCursor(0);
        setComposerTrigger(null);
        scheduleComposerFocus();
        try {
          const attachments = await saveAttachments(activeThread.id, imagesForSend);
          // Beside those of the messages before it that may still come back.
          terminalImagesRef.current = new Map([
            ...(terminalPending === "" ? [] : terminalImagesRef.current),
            ...attachments.map((saved, index) => [String(saved.id), imagesForSend[index]!] as const),
          ]);
          await request("orchestration.dispatchCommand", {
            command: {
              type: "thread.turn.start",
              commandId: newCommandId(),
              threadId: activeThread.id,
              message: { messageId, role: "user", text: messageText, attachments },
              createdAt,
            },
          });
          return true;
        } catch (error) {
          giveBackToComposer(messageText, imagesForSend);
          setThreadError(activeThread.id, error instanceof Error ? error.message : "The message could not be sent.");
          return false;
        } finally {
          sendInFlightRef.current = false;
        }
      }
      const outgoingText = formatOutgoingComposerPrompt({
        provider: providerForSend,
        model: modelForSend,
        effort: effortForSend,
        text: messageText || (imagesForSend.length > 0 ? IMAGE_ONLY_BOOTSTRAP_PROMPT : ""),
      });
      const skills = filterPromptSkillReferences(outgoingText, skillsForSend, providerForSend);
      const mentions = filterPromptProviderMentionReferences(outgoingText, mentionsForSend);
      const computerMode = queuedChatTurn
        ? dispatchSettingsBase.computerControlMode
        : resolveComputerInvocationMode({ messageText: outgoingText, enableComputerControl: false });
      const dispatchSettings = { ...dispatchSettingsBase, computerControlMode: computerMode };

      sendInFlightRef.current = true;
      beginLocalDispatch({ expectedUserMessageId: messageId });
      setOptimisticUserMessages((existing) => [
        ...existing,
        {
          id: messageId,
          role: "user",
          text: outgoingText,
          dispatchMode,
          ...(queuedChatTurn ? { queuedTurnId: queuedChatTurn.id } : {}),
          ...(imagesForSend.length + filesForSend.length > 0
            ? {
                attachments: [
                  ...imagesForSend.map((image) => {
                    // A queued image's preview goes with its queue entry, so the message has its own.
                    const preview = queuedChatTurn ? cloneComposerImageAttachment(image) : image;
                    const sharesQueuedBlob =
                      queuedChatTurn !== null &&
                      preview.previewUrl === image.previewUrl &&
                      image.previewUrl.startsWith("blob:");
                    return {
                      type: "image" as const,
                      id: image.id,
                      name: image.name,
                      mimeType: image.mimeType,
                      sizeBytes: image.sizeBytes,
                      ...(sharesQueuedBlob ? {} : { previewUrl: preview.previewUrl }),
                    };
                  }),
                  ...filesForSend.map((file) => ({
                    type: "file" as const,
                    id: file.id,
                    name: file.name,
                    mimeType: file.mimeType,
                    sizeBytes: file.sizeBytes,
                  })),
                ],
              }
            : {}),
          ...(skills.length > 0 ? { skills } : {}),
          ...(mentions.length > 0 ? { mentions } : {}),
          createdAt,
          streaming: false,
          source: "native",
        } as (typeof existing)[number],
      ]);
      setThreadError(activeThread.id, null);
      if (!queuedChatTurn) {
        promptHistoryNavigationRef.current = null;
        applyingPromptHistoryNavigationRef.current = false;
        expectedPromptHistoryPromptRef.current = null;
        promptRef.current = "";
        clearComposerDraftContent(activeThread.id, { preservePreviewUrls: true });
        setComposerHighlightedItemId(null);
        setComposerCursor(0);
        setComposerTrigger(null);
        scheduleComposerFocus();
      }
      try {
        const attachments: UploadChatAttachment[] = [
          ...assistantSelectionsForSend.map((selection) => ({
            type: "assistant-selection" as const,
            assistantMessageId: MessageId.makeUnsafe(selection.assistantMessageId),
            text: selection.text,
          })),
          ...(await saveAttachments(activeThread.id, [...imagesForSend, ...filesForSend])),
        ];
        await request("orchestration.dispatchCommand", {
          command: {
            type: "thread.turn.start",
            commandId: newCommandId(),
            threadId: activeThread.id,
            message: {
              messageId,
              role: "user",
              text: outgoingText,
              attachments,
              ...(skills.length > 0 ? { skills } : {}),
              ...(mentions.length > 0 ? { mentions } : {}),
            },
            ...turnStartDispatchFields(dispatchSettings, dispatchMode),
            createdAt,
          },
        });
        armLocalDispatchAckFallback(activeThread.id);
        // A steer on a provider without native steering interrupts the turn and sends again:
        // hold the queue through that gap (useChatTurnExecution).
        const liveProvider = activeThread.session?.provider ?? dispatchSettings.modelSelection.provider;
        if (dispatchMode === "steer" && !providerSupportsNativeTurnSteering(liveProvider)) {
          const gate = {
            sawInterruptGap: false,
            gapStartedAt: null,
            armedActiveTurnId: activeThread.session?.activeTurnId ?? null,
          };
          setQueuedSteerGate(gate);
          armQueuedComposerSteerGate(threadId, gate);
        }
        resumeQueueAfterSend?.();
        return true;
      } catch (error) {
        // The message goes back into the composer whole (a queued turn stays in the queue), as
        // Synara's failed send does. A draft begun meanwhile is not written over: the message then
        // stays in the transcript, over the error, to be copied from.
        // One the engine has already recorded (its answer was lost) was sent: it is in the transcript,
        // and putting it back would send it twice.
        if (hasServerReceivedSentMessage(getThreadFromState(useStore.getState(), activeThread.id), messageId)) {
          armLocalDispatchAckFallback(activeThread.id);
          setThreadError(activeThread.id, error instanceof Error ? error.message : "The message could not be sent.");
          return true;
        }
        resetLocalDispatch();
        const retryDraft = useComposerDraftStore.getState().draftsByThreadId[activeThread.id];
        const composerIsEmpty = !retryDraft || !composerDraftHasUnsentContent(retryDraft);
        if (queuedChatTurn || composerIsEmpty) {
          setOptimisticUserMessages((existing) => {
            for (const message of existing) {
              if (message.id === messageId) revokeUserMessagePreviewUrls(message);
            }
            return existing.filter((message) => message.id !== messageId);
          });
        }
        if (!queuedChatTurn && composerIsEmpty) {
          const store = useComposerDraftStore.getState();
          discardPromptHistoryNavigationForComposerMutation();
          promptRef.current = promptForSend;
          store.setPrompt(activeThread.id, promptForSend);
          setComposerCursor(collapseExpandedComposerCursor(promptForSend, promptForSend.length));
          store.addImages(activeThread.id, imagesForSend.map(cloneComposerImageAttachment));
          store.addFiles(activeThread.id, filesForSend);
          for (const selection of assistantSelectionsForSend) store.addAssistantSelection(activeThread.id, selection);
          store.addBrowserAnnotations(activeThread.id, browserAnnotationsForSend);
          for (const comment of fileCommentsForSend) store.addFileComment(activeThread.id, comment);
          store.addTerminalContexts(activeThread.id, sendState.sendableTerminalContexts);
          store.addPastedTexts(activeThread.id, sendState.sendablePastedTexts);
          for (const pullRequest of pullRequestContextsForSend) {
            store.addPullRequestContext(activeThread.id, pullRequest);
          }
          updateSelectedComposerSkills(skillsForSend);
          updateSelectedComposerMentions(mentionsForSend);
          setComposerTrigger(detectComposerTrigger(promptForSend, promptForSend.length));
        }
        setThreadError(activeThread.id, error instanceof Error ? error.message : "The message could not be sent.");
        return false;
      } finally {
        sendInFlightRef.current = false;
      }
    },
    [
      activePendingProgress,
      activePendingUserInputKey,
      activeThread,
      applyingPromptHistoryNavigationRef,
      armLocalDispatchAckFallback,
      beginLocalDispatch,
      canQueueFollowUp,
      clearComposerDraftContent,
      composerAssistantSelections,
      composerBrowserAnnotations,
      composerEditorRef,
      composerFileComments,
      composerFiles,
      composerImages,
      composerPastedTexts,
      composerPullRequestContexts,
      composerTerminalContexts,
      discardPromptHistoryNavigationForComposerMutation,
      enqueueQueuedComposerTurn,
      expectedPromptHistoryPromptRef,
      giveBackToComposer,
      handleStandaloneSlashCommand,
      hasLiveTurn,
      isAwaitingTurnStart,
      isConnecting,
      isRevertingCheckpoint,
      isSendBusy,
      onAdvanceActivePendingUserInput,
      pendingUserInputAnswersByRequestIdRef,
      promptHistoryNavigationRef,
      promptRef,
      noComposer,
      resetLocalDispatch,
      scheduleComposerFocus,
      selectedComposerMentionsRef,
      selectedComposerSkillsRef,
      selectedModel,
      selectedPromptEffort,
      selectedProvider,
      setComposerCursor,
      setComposerTrigger,
      setOptimisticUserMessages,
      setPendingUserInputAnswersByRequestId,
      setQueuedSteerGate,
      setThreadError,
      settings.followUpBehavior,
      terminal,
      terminalPending,
      threadId,
      turnDispatchSettings,
      updateSelectedComposerMentions,
      updateSelectedComposerSkills,
      waitForPendingComposerImages,
    ],
  );
  useLayoutEffect(() => {
    lateComposerSendHandlersRef.current = {
      send: onSend,
      // Plan follow-ups are queued only from Synara's plan card, which this page does not draw.
      submitPlanFollowUp: async () => false,
      advanceActivePendingUserInput: onAdvanceActivePendingUserInput,
      handleStandaloneSlashCommand,
    };
  }, [handleStandaloneSlashCommand, onAdvanceActivePendingUserInput, onSend]);

  // A visual's follow-up choice is the reader's next message (ChatView's onSendVisualChoice): sent
  // as is on an empty composer, added under a draft (and left for the reader) otherwise.
  const [composerAutoSendRequest, setComposerAutoSendRequest] = useState(0);
  const onSendVisualChoice = useCallback(
    (message: string) => {
      const draft = (composerEditorRef.current?.readSnapshot()?.value ?? promptRef.current).trimEnd();
      const stagedDraft = useComposerDraftStore.getState().draftsByThreadId[threadId];
      const hasStagedContext =
        isPreparingComposerImages ||
        (stagedDraft !== undefined &&
          (composerDraftHasUnsentContent({ ...stagedDraft, prompt: "" }) ||
            stagedDraft.skills.length > 0 ||
            stagedDraft.mentions.length > 0));
      if (draft.length > 0 || hasStagedContext) {
        setComposerPromptValue(draft.length > 0 ? `${draft}\n\n${message}` : message);
        return;
      }
      setComposerPromptValue(message);
      setComposerAutoSendRequest((current) => current + 1);
    },
    [composerEditorRef, promptRef, setComposerPromptValue, threadId, isPreparingComposerImages],
  );
  // Runs after the choice has committed, so the send guard and the live editor snapshot see it.
  useEffect(() => {
    if (composerAutoSendRequest === 0) return;
    void lateComposerSendHandlersRef.current?.send();
  }, [composerAutoSendRequest]);

  const {
    removeQueuedComposerTurn,
    onSteerQueuedComposerTurn,
    onEditQueuedComposerTurn,
    queuePause,
    steerInFlight,
    onResumeQueuedComposerTurns,
    onEditPausedQueuedComposerTurn,
  } = queuedTurns;

  // --- edit and resend, checkpoint revert, file undo -----------------------------------
  // useChatTurnFollowUps' onEditUserMessage: the latest rollbackable user message is replaced
  // and the conversation resent from it.
  const onEditUserMessage = useCallback(
    async (messageId: MessageId, text: string): Promise<boolean> => {
      if (readOnly || !activeThread || isRevertingCheckpoint) return false;
      const editTarget = resolveTailUserMessageEditTarget({
        messages: activeThread.messages,
        messageId,
        activeTurnId:
          activeThread.session?.orchestrationStatus === "running" ? (activeThread.session.activeTurnId ?? null) : null,
      });
      const originalMessage = editTarget.editable ? activeThread.messages[editTarget.messageIndex] : undefined;
      if (!originalMessage || originalMessage.role !== "user") {
        setThreadError(activeThread.id, "Only the latest rollbackable user message can be edited.");
        return false;
      }
      if (isSendBusy || isConnecting || sendInFlightRef.current) {
        setThreadError(activeThread.id, "Wait for the current send to start before editing.");
        return false;
      }
      setIsRevertingCheckpoint(true);
      setThreadError(activeThread.id, null);
      const createdAt = new Date().toISOString();
      const outgoingText = formatOutgoingComposerPrompt({
        provider: selectedProvider,
        model: selectedModel,
        effort: selectedPromptEffort,
        text: appendOriginalComposerPromptBlocks({ editedPrompt: text, originalPrompt: originalMessage.text, messageId }),
      });
      try {
        await persistThreadSettingsForNextTurn({
          ...threadSettingsDispatchFields(turnDispatchSettings),
          threadId: activeThread.id,
          createdAt,
        });
        await request("orchestration.dispatchCommand", {
          command: {
            type: "thread.message.edit-and-resend",
            commandId: newCommandId(),
            threadId: activeThread.id,
            messageId,
            text: outgoingText,
            ...editAndResendDispatchFields(turnDispatchSettings),
            createdAt,
          },
        });
        return true;
      } catch (error) {
        setThreadError(activeThread.id, error instanceof Error ? error.message : "Failed to edit message.");
        return false;
      } finally {
        setIsRevertingCheckpoint(false);
      }
    },
    [
      activeThread,
      isConnecting,
      isRevertingCheckpoint,
      isSendBusy,
      persistThreadSettingsForNextTurn,
      readOnly,
      selectedModel,
      selectedPromptEffort,
      selectedProvider,
      setThreadError,
      turnDispatchSettings,
    ],
  );

  // ChatView's onRevertToTurnCount: asks first (Synara's confirm dialog), then rolls the thread
  // back to the checkpoint, dropping newer messages and their file changes.
  const onRevertToTurnCount = useCallback(
    async (turnCount: number) => {
      if (readOnly || !activeThread || isRevertingCheckpoint) return;
      if (hasLiveTurn || isSendBusy || isConnecting) {
        setThreadError(activeThread.id, "Interrupt the current turn before reverting checkpoints.");
        return;
      }
      const confirmed = await readNativeApi()?.dialogs.confirm(
        [
          `Revert this thread to checkpoint ${turnCount}?`,
          "This will discard newer messages and turn diffs in this thread.",
          "This action cannot be undone.",
        ].join("\n"),
      );
      if (!confirmed) return;
      setIsRevertingCheckpoint(true);
      setThreadError(activeThread.id, null);
      try {
        await request("orchestration.dispatchCommand", {
          command: {
            type: "thread.checkpoint.revert",
            commandId: newCommandId(),
            threadId: activeThread.id,
            turnCount,
            scope: "thread",
            createdAt: new Date().toISOString(),
          },
        });
      } catch (error) {
        setThreadError(activeThread.id, error instanceof Error ? error.message : "Failed to revert thread state.");
      }
      setIsRevertingCheckpoint(false);
    },
    [activeThread, hasLiveTurn, isConnecting, isRevertingCheckpoint, isSendBusy, readOnly, setThreadError],
  );
  const onRevertUserMessage = useCallback(
    (messageId: MessageId) => {
      const turnCount = revertTurnCountByUserMessageId.get(messageId);
      if (typeof turnCount === "number") void onRevertToTurnCount(turnCount);
    },
    [onRevertToTurnCount, revertTurnCountByUserMessageId],
  );
  // ChatView's onUndoTurnFiles: the card's turns' file changes are undone newest first, keeping
  // the messages; the revert holds until the thread shows them undone (hasFileUndoSettled).
  const onUndoTurnFiles = useCallback(
    async (turnCounts: readonly number[]) => {
      if (readOnly || !activeThread || isRevertingCheckpoint || turnCounts.length === 0) return;
      if (hasLiveTurn || isSendBusy || isConnecting) {
        setThreadError(activeThread.id, "Interrupt the current turn before undoing file changes.");
        return;
      }
      const confirmed = await readNativeApi()?.dialogs.confirm(
        [
          "Undo the file changes shown in this card?",
          "Earlier file changes will remain available to undo.",
          "Messages and provider conversation history will be kept.",
          "This action cannot be undone.",
        ].join("\n"),
      );
      if (!confirmed) return;
      setIsRevertingCheckpoint(true);
      setThreadError(activeThread.id, null);
      const ordered = [...new Set(turnCounts)].toSorted((left, right) => right - left);
      const requestedAt = new Date().toISOString();
      setPendingFileUndo({
        threadId: activeThread.id,
        turnCounts: ordered,
        existingFailureActivityIds: activeThread.activities
          .filter((activity) => activity.kind === CHECKPOINT_REVERT_FAILED_ACTIVITY_KIND)
          .map((activity) => activity.id),
      });
      try {
        for (const turnCount of ordered) {
          await request("orchestration.dispatchCommand", {
            command: {
              type: "thread.checkpoint.revert",
              commandId: newCommandId(),
              threadId: activeThread.id,
              turnCount,
              scope: "files",
              createdAt: requestedAt,
            },
          });
        }
      } catch (error) {
        setPendingFileUndo(null);
        setIsRevertingCheckpoint(false);
        setThreadError(activeThread.id, error instanceof Error ? error.message : "Failed to undo file changes.");
      }
    },
    [activeThread, hasLiveTurn, isConnecting, isRevertingCheckpoint, isSendBusy, readOnly, setThreadError],
  );

  // useChatTurnFollowUps' onResumeTurn, as Synara had it before 1.7.5: the failed turn's
  // "Continue" (and the composer's Resume on an interrupted one) sends Synara's resume prompt as a
  // turn of its own, with the composer's current settings. Synara 1.7.5 asks its server instead
  // (`thread.turn.resume`), which continues the turn without a chat message; the engine here has
  // no such command, so the prompt shows as the person's message.
  const onContinueFailedTurn = useCallback(
    async (turnId: TurnId): Promise<boolean> => {
      const current = getThreadFromState(useStore.getState(), threadId);
      const handlers = lateComposerSendHandlersRef.current;
      if (
        readOnly ||
        !handlers ||
        !current ||
        current.latestTurn?.turnId !== turnId ||
        (current.latestTurn.state !== "error" && current.latestTurn.state !== "interrupted") ||
        current.session?.status === "running" ||
        current.hasPendingApprovals ||
        current.hasPendingUserInput
      )
        return false;
      const prompt =
        "Continue the interrupted task from the existing conversation and working state. First verify which operations have already completed; avoid repeating them and resume the remaining work.";
      return handlers.send(undefined, "queue", {
        id: randomUUID(),
        kind: "chat",
        createdAt: new Date().toISOString(),
        previewText: prompt,
        prompt,
        images: [],
        files: [],
        assistantSelections: [],
        browserAnnotations: [],
        terminalContexts: [],
        fileComments: [],
        pastedTexts: [],
        pullRequestContexts: [],
        skills: [],
        mentions: [],
        selectedProvider,
        selectedModel,
        selectedPromptEffort,
        ...queuedChatTurnDispatchFields(turnDispatchSettings, undefined),
      });
    },
    [readOnly, selectedModel, selectedPromptEffort, selectedProvider, threadId, turnDispatchSettings],
  );
  // ChatView's showComposerResume: an idle thread whose latest turn was interrupted offers Resume in
  // place of an empty composer's Send. Synara also offers it to resend a request that never reached
  // the provider; that needs its server's resend, so it is not offered here.
  const composerResumeTarget = activeThread ? resolveTurnResumeTarget(activeThread) : null;
  const composerResumeTurnId =
    !readOnly &&
    !composerSendState.hasSendableContent &&
    composerResumeTarget?.kind === "continue" &&
    shouldOfferComposerResume({
      isServerThread,
      messages: activeThread?.messages ?? EMPTY_MESSAGES,
      latestTurn: activeLatestTurn,
      hasLiveWork: isWorking,
      hasPendingRequests: pendingApprovals.length > 0 || pendingUserInputs.length > 0,
      hasUsageLimitRecovery: activeThread?.usageLimitRecovery != null,
      hasQueuedTurns: visibleQueuedComposerTurns.length > 0,
      hasCacheReview: activeThread?.claudeCacheReview != null,
      deliveryBlocked: isProviderDeliveryBlockDetail(activeThread?.error),
    })
      ? composerResumeTarget.turnId
      : null;
  const onResumeFromComposer = useCallback(() => {
    if (composerResumeTurnId !== null) void onContinueFailedTurn(composerResumeTurnId);
  }, [composerResumeTurnId, onContinueFailedTurn]);
  useLayoutEffect(() => {
    composerResumeRef.current =
      composerResumeTurnId !== null ? () => onContinueFailedTurn(composerResumeTurnId) : null;
  }, [composerResumeTurnId, onContinueFailedTurn]);

  // Synara opens a picker of its own for Codex's /review. In a terminal the CLI has its own, so there
  // the command is written as any other is.
  const pickInTerminal = useCallback<typeof setComposerCommandPicker>(
    (picker) => {
      if (picker !== "review-target") return;
      const { snapshot, trigger } = resolveActiveComposerTrigger();
      if (trigger) applyComposerTriggerReplacement({ snapshot, trigger, base: "/review " });
    },
    [applyComposerTriggerReplacement, resolveActiveComposerTrigger],
  );
  const { onSelectComposerItem, onComposerMenuItemHighlighted, onPromptChange, onComposerCommandKey } =
    useChatComposerCommands({
      threadId,
      composerEditorRef,
      composerSelectLockRef,
      setComposerCommandPicker: terminal ? pickInTerminal : setComposerCommandPicker,
      setComposerHighlightedItemId,
      handleForkTargetSelection,
      handleReviewTargetSelection,
      resolveActiveComposerTrigger,
      applyComposerTriggerReplacement,
      handleNavigateLocalFolder,
      localFolderBrowseRootPath: null,
      handleSlashCommandSelection,
      selectedProvider,
      scheduleComposerFocus,
      updateSelectedComposerSkills,
      updateSelectedComposerMentions,
      onProviderModelSelect,
      composerMenuItems,
      composerHighlightedItemId,
      activePendingQuestion,
      activePendingUserInput,
      promptHistoryNavigationRef,
      restoreComposerDraftPromptHistorySavedDraft,
      promptRef,
      setPrompt,
      expectedPromptHistoryPromptRef,
      onChangeActivePendingUserInputCustomAnswer,
      setComposerDraftPromptHistorySavedDraft,
      applyingPromptHistoryNavigationRef,
      promptHistory,
      promptHistoryAppliedPromptRef,
      restoredQueuedSourceProposedPlanRef,
      setRestoredQueuedSourceProposedPlan,
      composerCommandPicker,
      composerTerminalContexts,
      setComposerDraftTerminalContexts,
      setComposerCursor,
      setComposerTrigger,
      clearComposerSlashDraft,
      composerMenuOpenRef,
      onSend,
      settings,
      hasLiveTurn,
      isAwaitingTurnStart,
      // Synara's browser of local folders is not drawn here, so no key is its to take.
      isLocalFolderBrowserOpen: false,
      localDirectoryMenuRef,
      composerMenuItemsRef,
      activeComposerMenuItemRef,
      activePendingProgress,
      isComposerApprovalState,
      pendingUserInputs,
      composerDraft,
    });

  const onInterrupt = useCallback(() => {
    if (!activeThread) return;
    // A user Stop pauses the waiting queue instead of sending it after the turn (ChatView).
    const releaseQueueHold = terminal ? () => undefined : holdQueuedComposerTurnsForStop(activeThread.id);
    void request("orchestration.dispatchCommand", {
      command: {
        type: "thread.turn.interrupt",
        requestedBy: "user",
        commandId: newCommandId(),
        threadId: activeThread.id,
        createdAt: new Date().toISOString(),
      },
    }).catch((error: unknown) => {
      releaseQueueHold();
      toastManager.add({
        type: "error",
        title: t("chat:couldNotStopTheCurrentResponse"),
        description: error instanceof Error ? error.message : t("chat:theInterruptRequestFailedTryAgainInAMoment"),
      });
    });
  }, [activeThread, t, terminal]);

  const setPromptFromTraits = useCallback(
    (nextPrompt: string) => {
      if (nextPrompt === promptRef.current) {
        scheduleComposerFocus();
        return;
      }
      promptRef.current = nextPrompt;
      setPrompt(nextPrompt);
      setComposerCursor(collapseExpandedComposerCursor(nextPrompt, nextPrompt.length));
      setComposerTrigger(detectComposerTrigger(nextPrompt, nextPrompt.length));
      scheduleComposerFocus();
    },
    [promptRef, scheduleComposerFocus, setComposerCursor, setComposerTrigger, setPrompt],
  );
  const toggleFastMode = useCallback(() => {
    const selection = getComposerTraitSelection(selectedProvider, selectedModel, prompt, currentProviderModelOptions);
    if (!selection.caps.supportsFastMode) {
      scheduleComposerFocus();
      return;
    }
    setComposerDraftProviderModelOptions(
      threadId,
      selectedProvider,
      buildNextProviderOptions(selectedProvider, currentProviderModelOptions, {
        fastMode: !selection.fastModeEnabled,
      }),
      { instanceId: selectedProviderInstanceId, persistSticky: true },
    );
    scheduleComposerFocus();
  }, [
    currentProviderModelOptions,
    prompt,
    scheduleComposerFocus,
    selectedModel,
    selectedProvider,
    selectedProviderInstanceId,
    setComposerDraftProviderModelOptions,
    threadId,
  ]);

  // --- transcript scroll ---------------------------------------------------------------
  const {
    showScrollToBottom,
    isUserScrollDetached,
    onTranscriptNavigate,
    onIsAtEndChange,
    onScrollToBottom,
    onMessagesClickCaptureBase,
    onMessagesPointerDownBase,
    onMessagesPointerUpBase,
    onMessagesPointerCancelBase,
    onMessagesScrollBase,
    onMessagesTouchEndBase,
    onMessagesTouchMoveBase,
    onMessagesTouchStartBase,
    onMessagesWheelBase,
    onEmbeddedScrollIntent,
  } = useChatTranscriptScroll({
    activeThreadId: activeThread?.id ?? null,
    legendListRef,
    timelineEntries,
    hasStreamingAssistantText,
    composerTranscriptInsetPx,
    isInactiveSplitPane: false,
  });
  // The app's own button in place of Synara's, which is not shown over an agent's activity either.
  const nativeScrollButton = context.nativeScrollButton === true;
  const scrollButtonWanted = showScrollToBottom && !openAgentActivityDetail;
  useEffect(() => {
    if (nativeScrollButton) emit("scrollToEnd", { visible: scrollButtonWanted });
  }, [nativeScrollButton, scrollButtonWanted, threadId]);
  useEffect(
    () => (nativeScrollButton ? onPush("scrollToEnd", onScrollToBottom) : undefined),
    [nativeScrollButton, onScrollToBottom],
  );

  const fileOpener = useMemo<WorkspaceFileOpener>(
    () => ({
      openFile: (path, beforeOpen) => {
        const match = /^(.*?):(\d+)(?::\d+)?$/.exec(path);
        const file = containedPath(match ? match[1]! : path, context);
        // A file outside the workspace and the home folder is not handed to the app.
        if (!file) return false;
        // Synara's opener runs it once the request is accepted, just before the file opens.
        beforeOpen?.();
        emit("openFile", match ? { path: file, line: Number(match[2]) } : { path: file });
        return true;
      },
    }),
    [context],
  );

  // --- thread find (ChatView's Cmd-F and ChatThreadFindHost) --------------------------
  const handleThreadFindJump = (match: ThreadFindMatch) => {
    timelineControllerRef.current?.scrollToMessage(match.messageId, {
      ...(match.segmentIndex === undefined ? {} : { segmentIndex: match.segmentIndex }),
      fineScrollFind: true,
    });
  };
  const handleThreadFindActiveMatchChange = (match: ThreadFindMatch | null) => {
    threadFindHighlightStore.setActiveMatch(match);
    timelineControllerRef.current?.setActiveFindMatch(match);
  };
  const openThreadFind = useCallback(() => {
    setThreadFindOpen(true);
    setThreadFindFocusNonce((current) => current + 1);
  }, []);
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented) return;
      const command = resolveShortcutCommand(event, [], {
        context: { terminalFocus: false, terminalOpen: false },
      });
      if (command !== "chat.find") return;
      if (
        !shouldCaptureChatFindShortcut({
          shouldRenderChatPaneContent: true,
          terminalWorkspaceTerminalTabActive: false,
          inAppBrowserFocused: false,
        })
      ) {
        return;
      }
      event.preventDefault();
      event.stopPropagation();
      openThreadFind();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [openThreadFind]);

  const observedClaudeContextBudget = useMemo(
    () => deriveObservedClaudeContextBudget(threadActivities),
    [threadActivities],
  );
  // Claude reports the speed it actually serves; the selection is only a request.
  const composerFastModeNotice = useMemo(
    () => (selectedProvider === "claudeAgent" ? deriveFastModeNotice(threadActivities, t) : null),
    [selectedProvider, threadActivities, t],
  );

  // The models the app's panel lists, each with the efforts it can run at.
  const composerAgents = useMemo(
    () =>
      (lockedProvider !== null
        ? [lockedProvider]
        : providerStatuses
            .filter((status) => status.enabled !== false)
            .map((status) => status.provider as ProviderKind)
            .filter((provider, index, all) => all.indexOf(provider) === index && !settings.hiddenProviders.includes(provider))
      ).map((provider) => {
        const current = provider === selectedProvider;
        return {
          provider,
          loading: loadingModelProviders[provider] ?? false,
          models: composerModelList({
            provider,
            options:
              (current ? modelOptionsByProviderInstance[selectedProviderInstanceId] : undefined) ??
              modelOptionsByProvider[provider] ??
              [],
            runtimeModels:
              (current ? runtimeModelsByProviderInstance[selectedProviderInstanceId] : undefined) ??
              runtimeModelsByProvider[provider],
          }),
        };
      }),
    [
      loadingModelProviders,
      lockedProvider,
      modelOptionsByProvider,
      modelOptionsByProviderInstance,
      providerStatuses,
      runtimeModelsByProvider,
      runtimeModelsByProviderInstance,
      selectedProvider,
      selectedProviderInstanceId,
      settings.hiddenProviders,
    ],
  );
  const composerTraitSelection = getComposerTraitSelection(
    selectedProvider,
    selectedModel,
    prompt,
    currentProviderModelOptions,
    selectedRuntimeModel,
    t,
  );

  if (!activeThread) {
    return (
      <div className="flex h-full items-center justify-center text-ui text-muted-foreground" data-chat-loading="">
        <LoaderCircleIcon className="size-4 animate-spin" />
      </div>
    );
  }

  const contextWindowSelectionStatus = deriveContextWindowSelectionStatus({
    activeSnapshot: activeContextWindow,
    selectedValue: selectedProvider === "claudeAgent" ? composerTraitSelection.contextWindow : null,
  });
  const composerContextWindowLabel = deriveComposerContextWindowLabel({
    provider: selectedProvider,
    model: selectedModel,
    snapshot: activeContextWindow,
    status: contextWindowSelectionStatus,
    observedBudget: observedClaudeContextBudget,
  });

  const workingLabel = resolveWorkingLabel({
    isSettlingTurnDispatch,
    isSendBusy,
    turnTakenOver,
    isConnecting,
    providerName: PROVIDER_DISPLAY_NAMES[activeThread.session?.provider ?? selectedProvider],
    awaitingApproval: activePendingApproval !== null,
    awaitingUserInput: pendingUserInputs.length > 0,
  });
  const onDismissThreadError = () => {
    setThreadError(activeThread.id, null);
    if (terminal) askTerminal("terminal.dismissError");
  };
  // The app's drawing has no find and no subagent's page, nor all that a chat may hold (nativeCanDraw): such a chat is the page's to draw.
  const nativeDraws =
    context.nativeTranscript === true && !threadFindOpen && !openAgentActivityDetail && !subagentThread && nativeCanDraw(timelineEntries, Boolean(activeThread.forkSourceThreadId));

  const transcript = (
    <ChatTranscriptPane
      // The timeline memoizes its rows on what Synara changes while a thread is open; the
      // conversation actions (edit, revert, undo, fork) come and go with read-only, so a switch
      // draws it again.
      key={readOnly ? "read-only" : "conversation"}
      activeThreadId={activeThread.id}
      // Only while the latest turn is unsettled: a follow-up send can be busy before its new
      // turn exists, and must not reopen the previous turn's work (ChatView).
      activeTurnId={activeTurnIdForTranscript}
      agentActivityDetail={openAgentActivityDetail}
      hasMessages={timelineEntries.length > 0}
      isWorking={isWorking}
      workingLabel={workingLabel}
      worktreeSetup={null}
      activeTurnInProgress={activeTurnInProgress}
      liveSubagentRunEntryIds={subagentCardScan.liveCardEntryIds}
      subagentRun={subagentRunContext}
      // The composer's "N agents running" capsule already counts and scrolls to these agents;
      // one indicator is enough (ChatView).
      // The capsule stands in for the chip only where it is drawn: a read-only page has no
      // composer, so it keeps the chip.
      runningSubagentRun={!noComposer && runningAgents.count > 0 ? null : runningSubagentRun}
      subagentThread={subagentThread}
      collapseFinishedTurns={settings.collapseFinishedTurns}
      activeTurnStartedAt={activeWorkStartedAt}
      listRef={legendListRef}
      timelineControllerRef={timelineControllerRef}
      enteringUserMessageIds={enteringUserMessageIds}
      timelineEntries={timelineEntries}
      messageChangeSignal={timelineMessages}
      turnDiffSummaryByAssistantMessageId={turnDiffSummaryByAssistantMessageId}
      turnTimingByTurnId={turnTimingByTurnId}
      threadError={(terminal ? terminalState.error : undefined) ?? activeThread.error ?? null}
      {...(readOnly
        ? {}
        : {
            recoverableTurnId: activeLatestTurn?.state === "error" ? activeLatestTurnId : null,
            turnRecoveryDisabled:
              isSendBusy || isConnecting || isWorking || pendingApprovals.length > 0 || pendingUserInputs.length > 0,
            onContinueFailedTurn,
            onChangeRecoveryModel: () => emit("composerModelPanel", { threadId }),
          })}
      onDismissThreadError={onDismissThreadError}
      onOpenTurnDiff={(turnId, filePath) => setTurnDiffSelection({ turnId, filePath: filePath ?? null })}
      onOpenThread={openThread}
      revertTurnCountByUserMessageId={revertTurnCountByUserMessageId}
      onRevertUserMessage={onRevertUserMessage}
      isRevertingCheckpoint={isRevertingCheckpoint}
      {...(readOnly
        ? {}
        : {
            onEditUserMessage,
            editableUserMessageId,
            onUndoTurnFiles: (turnCounts: readonly number[]) => void onUndoTurnFiles(turnCounts),
            onForkFromMessage: handleForkFromMessage,
          })}
      findHighlightStore={threadFindHighlightStore}
      messageTrailAudioSource={settings.messageTrailAudioSource}
      onExpandTimelineImage={setExpandedImage}
      // End-follow belongs to the reader, including the gaps between assistant text and the
      // tool and layout updates after it (ChatView).
      followLiveOutput={!isUserScrollDetached}
      animateTailAnchorSlide={!hasStreamingAssistantText}
      onIsAtEndChange={onIsAtEndChange}
      onNavigate={onTranscriptNavigate}
      markdownCwd={threadWorkspaceCwd ?? undefined}
      resolvedTheme={resolvedTheme}
      chatFontSizePx={context.chatFontSizePx ?? settings.chatFontSizePx}
      timestampFormat={settings.timestampFormat}
      workspaceRoot={threadWorkspaceCwd ?? undefined}
      emptyStateProjectName={activeProject?.name ?? context.projectName}
      terminalWorkspaceTerminalTabActive={false}
      onMessagesScroll={onMessagesScrollBase}
      onMessagesClickCapture={onMessagesClickCaptureBase}
      onMessagesMouseUp={() => undefined}
      onMessagesWheel={onMessagesWheelBase}
      onEmbeddedScrollIntent={onEmbeddedScrollIntent}
      {...(readOnly ? {} : { onSendVisualChoice })}
      onMessagesPointerDown={onMessagesPointerDownBase}
      onMessagesPointerUp={onMessagesPointerUpBase}
      onMessagesPointerCancel={onMessagesPointerCancelBase}
      onMessagesTouchStart={onMessagesTouchStartBase}
      onMessagesTouchMove={onMessagesTouchMoveBase}
      onMessagesTouchEnd={onMessagesTouchEndBase}
      onOpenAgentActivity={setOpenAgentActivityId}
      onCloseAgentActivityDetail={() => setOpenAgentActivityId(null)}
      scrollButtonVisible={showScrollToBottom && !nativeScrollButton}
      onScrollToBottom={onScrollToBottom}
      contentInsetBottomPx={composerTranscriptInsetPx}
      contentInsetBottomClearancePx={composerOverlayBottomClearancePx}
    />
  );

  // The request the agent waits on. A read-only host (a subagent's thread) has no editor, but
  // the agent still waits on this answer, so the panel is drawn there too, without the editor.
  const pendingPanel = activePendingApproval ? (
    <div className="pb-2">
      <ComposerPendingApprovalPanel
        approval={activePendingApproval}
        pendingCount={pendingApprovals.length}
        isResponding={respondingRequestKeys.includes(
          `${activePendingApproval.requestId}:${activePendingApproval.lifecycleGeneration ?? ""}`,
        ) || respondingRequestKeys.some((key) => key.startsWith(activePendingApproval.requestId))}
        onRespond={onRespondToApproval}
      />
    </div>
  ) : pendingUserInputs.length > 0 && pendingQuestionOpen ? (
    <div className="pb-2">
      <ComposerPendingUserInputPanel
        pendingUserInputs={pendingUserInputs}
        submissionVersion={userInputSubmissionVersion}
        isResponding={activePendingIsResponding}
        answers={activePendingDraftAnswers}
        questionIndex={activePendingQuestionIndex}
        onToggleOption={onToggleActivePendingUserInputOption}
        onAdvance={onAdvanceActivePendingUserInput}
        onPrevious={onPreviousActivePendingUserInputQuestion}
        onCancel={onCancelActivePendingUserInput}
        onHide={() => setCollapsedPendingUserInputKey(activePendingUserInputKey)}
      />
    </div>
  ) : null;
  const pendingQuestionCapsule =
    !activePendingApproval &&
    pendingUserInputs.length > 0 &&
    activePendingUserInputKey !== null &&
    !pendingQuestionOpen ? (
      <ComposerCapsule
        icon={<CircleQuestionIcon aria-hidden="true" className="size-3.5 shrink-0" />}
        onClick={() => setCollapsedPendingUserInputKey(null)}
        ariaLabel={t("chat:composerPendingUserInputPanel_showQuestion")}
        title={activePendingQuestion?.question}
        contentDir="auto"
        testId="composer-pending-question-capsule"
      >
        {activePendingQuestion?.question ?? t("chat:composerPendingUserInputPanel_questionPending")}
      </ComposerCapsule>
    ) : null;

  // --- the app's message box (nativeComposer.tsx) -----------------------------------------
  const composerText = isComposerApprovalState ? "" : activePendingProgress ? activePendingProgress.customAnswer : prompt;
  const composerAnswersOnly = isComposerApprovalState || pendingUserInputs.length > 0;
  const refusesTypedAnswer = activePendingProgress?.activeQuestion?.allowCustomAnswer === false;
  const commitComposerTraits = (patch: Record<string, unknown>) =>
    setComposerDraftProviderModelOptions(
      threadId,
      selectedProvider,
      buildNextProviderOptions(selectedProvider, currentProviderModelOptions, patch),
      { instanceId: selectedProviderInstanceId, persistSticky: true },
    );
  const composerState: NativeComposerState = {
    inputContext: composerAnswersOnly
      ? JSON.stringify([isComposerApprovalState, activePendingUserInputKey, activePendingProgress?.activeQuestion?.id])
      : "",
    placeholder: isComposerApprovalState
      ? t("chat:placeholder_resolveApproval")
      : activePendingProgress
        ? refusesTypedAnswer
          ? ""
          : activePendingProgress.activeQuestion?.options.length === 0
            ? t("chat:placeholder_typeAnswer")
            : t("chat:orTypeYourOwnAnswer")
        : hasLiveTurn || steerInFlight
          ? t("chat:placeholder_followUp")
          : (terminal?.placeholder ?? t("common:placeholder_default")),
    disabled: isComposerEditorDisabled || refusesTypedAnswer,
    collapsesPaste: canCollapsePastedTextToDraft ? PASTE_COLLAPSE : null,
    takesFiles: terminal?.takesFiles !== false && !composerAnswersOnly,
    filesLabel: t("chat:filesAndFolders"),
    action: composerAction({
      approvalWaits: isComposerApprovalState,
      question: activePendingProgress
        ? {
            responding: activePendingIsResponding,
            last: activePendingProgress.isLastQuestion,
            complete: Boolean(activePendingResolvedAnswers),
            canAdvance: activePendingProgress.canAdvance,
          }
        : null,
      // Between a steer's interrupt and its new turn the box still stops it, and an idle quarantined
      // runtime still offers Stop before recovery (ChatView).
      running: phase === "running" || steerInFlight || isProviderDeliveryBlockDetail(activeThread.error),
      sendsWhileRunning: terminal !== undefined,
      hasContent: composerSendState.hasSendableContent,
      hasPendingQuestions: pendingUserInputs.length > 0,
      canResume: composerResumeTurnId !== null,
      busy: isSendBusy || isRevertingCheckpoint,
      connecting: isConnecting,
      preparingImages: isPreparingComposerImages,
      cacheReviewWaits: activeThread.claudeCacheReview != null,
      t,
    }),
    mode:
      interactionMode === "default" || isComposerApprovalState
        ? null
        : {
            id: interactionMode,
            label: interactionMode === "plan" ? t("workspace:plan_badge") : t("chat:debug"),
            help: t("chat:modeClickToReturnToNormalBuildMode", {
              value0: interactionMode === "plan" ? t("workspace:plan_badge") : t("chat:debug"),
            }),
          },
    extras: terminal
      ? []
      : [
          { id: "plan", label: t("chat:composerExtras_planMode"), on: interactionMode === "plan" },
          { id: "debug", label: t("chat:debugMode2"), on: interactionMode === "debug" },
          ...(composerTraitSelection.caps.supportsFastMode
            ? [{ id: "fast" as const, label: t("chat:fastMode"), on: composerTraitSelection.fastModeEnabled }]
            : []),
        ],
    attachments: composerAnswersOnly
      ? []
      : composerAttachments({
          selections: composerAssistantSelections.length,
          annotations: composerBrowserAnnotations,
          comments: composerFileComments.length,
          pastedTexts: composerPastedTexts,
          pullRequests: composerPullRequestContexts,
          files: composerFiles,
          images: composerImages,
          storedImages: durablyPersistedComposerImageIds,
          unsavedImageIds: nonPersistedComposerImageIdSet,
          t,
        }),
    preparing:
      isPreparingComposerImages && !composerAnswersOnly
        ? `${t("chat:optimizing")} ${pendingComposerImageCount === 1 ? t("common:image") : t("chat:images")}…`
        : null,
    menu:
      composerMenuOpen && !isComposerApprovalState
        ? composerMenu({
            items: composerMenuItems,
            triggerKind: effectiveComposerTriggerKind,
            activeId: activeComposerMenuItem?.id ?? null,
            loading: isComposerMenuLoading,
            t,
          })
        : null,
    // A terminal's agent, its model and how full it is are the app's to know.
    permission: terminal
      ? null
      : composerPermission({
          mode: runtimeMode,
          activeMode: activeThread.session?.activeTurnId ? activeThread.session.runtimeMode : undefined,
          provider: selectedProvider,
          runtimeModel: selectedRuntimeModel,
          providerStatus: activeProviderStatus,
          t,
        }),
    model: terminal
      ? null
      : {
          provider: selectedProvider,
          model: selectedModelForPickerWithCustomFallback,
          label: composerModelDisplayName(
            selectedProvider,
            resolveProviderModelLabel({
              provider: selectedProvider,
              lockedProvider,
              model: selectedModelForPickerWithCustomFallback,
              modelOptionsByProvider,
              modelOptionsByProviderInstance,
              selectedProviderInstanceId,
            }),
          ),
          status: resolveComposerTraitStatusLabel(composerTraitSelection, t),
          contextLabel: selectedProvider === "claudeAgent" ? composerContextWindowLabel : null,
          fastNotice:
            composerFastModeNotice && showsComposerFastModeBadge(composerTraitSelection)
              ? { label: composerFastModeNotice.label, detail: composerFastModeNotice.detail }
              : null,
          traits: composerTraits(composerTraitSelection, t),
          agents: composerAgents,
        },
    context: terminal
      ? null
      : composerContext({
          usage: activeContextWindow,
          costUsd: activeCumulativeCostUsd,
          activeLabel: contextWindowSelectionStatus.activeLabel,
          pendingLabel: contextWindowSelectionStatus.pendingSelectedLabel,
          showClaudeCache: selectedProvider === "claudeAgent",
          nowMs: meterNowMs,
          t,
        }),
  };
  const removeComposerAttachment = (kind: NativeComposerAttachmentKind, id: string) => {
    switch (kind) {
      case "selections":
        return clearComposerAssistantSelectionsFromDraft();
      case "annotation":
        return removeComposerBrowserAnnotationFromDraft(id);
      case "comments":
        return clearComposerFileCommentsFromDraft();
      case "pastedText":
        return removeComposerPastedTextFromDraft(id);
      case "pullRequest":
        return removeComposerPullRequestContextFromDraft(id);
      case "file":
        return removeComposerFile(id);
      case "image":
        return removeComposerImageFromDraft(id);
    }
  };
  const composerHandlers: NativeComposerHandlers = {
    onEdit: (text, cursor, expandedCursor, adjacentToToken) =>
      onPromptChange(text, cursor, expandedCursor, adjacentToToken, composerTerminalContexts.map((each) => each.id)),
    onKey: onComposerCommandKey,
    onSend: () => void onSend(),
    onStop: onInterrupt,
    onResume: onResumeFromComposer,
    onCloseMenu: () => {
      setComposerCommandPicker(null);
      setComposerTrigger(null);
    },
    onFind: openThreadFind,
    onToggleFast: toggleFastMode,
    // As Synara's own picker does when it opens (ModelCatalogRefresh).
    onModelsOpen: () => {
      for (const instance of providerInstances) {
        if (!composerAgents.some((agent) => agent.provider === instance.provider)) continue;
        refreshModels(instance.provider, instance.instanceId, "if-stale").catch((error: unknown) =>
          logOnce(`models:${instance.provider}`, `models failed: ${error instanceof Error ? error.message : String(error)}`),
        );
      }
    },
    // The panel's reset: the model's own effort and standard speed.
    onResetTraits: () => {
      const { defaultEffort } = composerTraitSelection;
      const plan =
        defaultEffort && defaultEffort !== composerTraitSelection.effort
          ? planComposerEffortChange({
              provider: selectedProvider,
              selection: composerTraitSelection,
              prompt,
              value: defaultEffort,
            })
          : null;
      const patch = {
        ...(plan?.kind === "options" ? plan.patch : {}),
        ...(composerTraitSelection.fastModeEnabled ? { fastMode: false } : {}),
      };
      if (Object.keys(patch).length > 0) commitComposerTraits(patch);
    },
    onPick: (id) => {
      const item = composerMenuItems.find((each) => each.id === id);
      if (item) onSelectComposerItem(item);
    },
    onHighlight: onComposerMenuItemHighlighted,
    onPermission: (mode) => {
      if (mode !== runtimeMode) handleRuntimeModeChange(mode);
    },
    onInteraction: (mode) => (mode === "default" ? resetInteractionMode() : handleInteractionModeChange(mode)),
    onModel: (provider, model, effort) => {
      const current = provider === selectedProvider;
      const options = current ? currentProviderModelOptions : undefined;
      const selection = getComposerTraitSelection(
        provider,
        model,
        current ? prompt : "",
        options,
        resolveRuntimeModelDescriptor({
          provider,
          model,
          runtimeModels:
            (current ? runtimeModelsByProviderInstance[selectedProviderInstanceId] : undefined) ??
            runtimeModelsByProvider[provider],
        }),
        t,
      );
      const plan =
        effort && effort !== selection.effort
          ? planComposerEffortChange({ provider, selection, prompt: current ? prompt : "", value: effort })
          : null;
      void onProviderModelSelect(provider, model, {
        ...(plan?.kind === "options" ? { modelOptions: buildNextProviderOptions(provider, options, plan.patch) } : {}),
        ...(current ? { instanceId: selectedProviderInstanceId } : {}),
      });
    },
    onEffort: (value) => {
      const plan = planComposerEffortChange({
        provider: selectedProvider,
        selection: composerTraitSelection,
        prompt,
        value,
      });
      if (plan?.kind === "prompt") setPromptFromTraits(plan.prompt);
      else if (plan) commitComposerTraits(plan.patch);
    },
    onTrait: (trait) =>
      commitComposerTraits(
        "context" in trait
          ? { [composerTraitSelection.contextWindowDescriptor?.id ?? "contextWindow"]: trait.context }
          : trait,
      ),
    onMeterOpen: setIsContextWindowMeterOpen,
    onRemove: removeComposerAttachment,
    onExpandImage: (id) => {
      const preview = buildExpandedImagePreview(composerImages, id);
      if (preview) setExpandedImage(preview);
    },
    onShowPastedText: showComposerPastedTextInField,
    onPasteText: addPastedTextToDraft,
  };

  // A read-only host with no terminal to type into (a subagent's thread) has no editor: what
  // the agent waits on is drawn alone.
  const composer = noComposer ? (
    pendingPanel || pendingQuestionCapsule ? (
      <div ref={composerOverlayRef} className={COMPOSER_SLOT_CLASS_NAME} data-chat-composer-slot="" data-chat-pending-only="">
        <div className="pointer-events-auto relative z-10 w-full overflow-visible">
          <ComposerColumnFrame>
            {pendingQuestionCapsule ? <ComposerCapsuleRow>{pendingQuestionCapsule}</ComposerCapsuleRow> : null}
            {pendingPanel}
          </ComposerColumnFrame>
        </div>
      </div>
    ) : null
  ) : (
    <div ref={composerOverlayRef} className={COMPOSER_SLOT_CLASS_NAME} data-chat-composer-slot="">
      <NativeComposerBlur />
      <form
        onSubmit={(event: FormEvent) => void onSend(event)}
        className="pointer-events-auto relative z-10 w-full overflow-visible"
        data-chat-composer-form="true"
        // The app's box is a sheet of glass; the stacked rail above it takes a quiet tone of its own.
        data-composer-tray-host=""
      >
        <ComposerColumnFrame>
          {/* As ChatView: activity above the box floats as capsules; queued follow-ups keep the
              stacked rail fused onto it; what the agent waits on floats above it. */}
          <div>
            <ComposerCapsuleRow>
              <ComposerTransportNotice />
              {runningAgents.count > 0 ? (
                <ComposerRunningAgentsCapsule
                  count={runningAgents.count}
                  onShow={runningAgentsTargetEntryId ? onShowRunningAgents : undefined}
                />
              ) : null}
              {pendingQuestionCapsule}
            </ComposerCapsuleRow>
            <ComposerQueuedHeader
              queuedTurns={visibleQueuedComposerTurns}
              onSteer={onSteerQueuedComposerTurn}
              onRemove={removeQueuedComposerTurn}
              onEdit={onEditQueuedComposerTurn}
              pause={queuePause}
              onResume={onResumeQueuedComposerTurns}
              onEditPaused={onEditPausedQueuedComposerTurn}
              cwd={threadWorkspaceCwd ?? undefined}
            />
            {pendingPanel}
          </div>
          {/* The app's box stands over the page's foot, on glass the conversation scrolls behind. */}
          <NativeComposerRoom />
        </ComposerColumnFrame>
      </form>
      <NativeComposer
        threadId={context.threadId}
        text={composerText}
        cursor={composerCursor}
        state={composerState}
        handlers={composerHandlers}
        terminalContextIds={composerTerminalContexts.map((each) => each.id)}
        images={composerAnswersOnly ? NO_IMAGES : composerImages}
        editorRef={composerEditorRef}
      />
    </div>
  );

  return (
    <WorkspaceFileOpenerContext.Provider value={fileOpener}>
      <div
        className="relative flex h-full min-h-0 flex-1 flex-col overflow-hidden"
        data-chat-root=""
        data-read-only={readOnly ? "true" : undefined}
        // What the app does not take itself: an editor's folders, an image dragged out of a page.
        {...(noComposer
          ? {}
          : {
              onDragEnter: onComposerDragEnter,
              onDragOver: onComposerDragOver,
              onDragLeave: onComposerDragLeave,
              onDrop: onComposerDrop,
            })}
      >
        {nativeDraws ? (
          <NativeTranscript
            thread={activeThread}
            page={{
              messages: timelineMessages,
              isWorking,
              activeTurnInProgress,
              activeTurnId: activeTurnIdForTranscript,
              activeTurnStartedAt: activeWorkStartedAt,
              workingLabel,
            }}
            foot={composerTranscriptInsetPx}
            covered={turnDiffSelection !== null || expandedImage !== null}
            surface={context.surface}
            error={(terminal ? terminalState.error : undefined) ?? activeThread.error ?? null}
            onDismissError={onDismissThreadError}
            onOpenFile={(path) => fileOpener.openFile(path)}
            onReview={(turnId, filePath) => setTurnDiffSelection({ turnId: turnId as TurnId, filePath: filePath ?? null })}
            cwd={threadWorkspaceCwd ?? undefined}
          />
        ) : (
          transcript
        )}
        {/* As Synara's ChatView lays it out: what stands over the box floats at the top of an in-flow
            dock (`bottom-full`), which here has no height: the box itself is the app's. */}
        <div className="relative z-10 w-full shrink-0" data-chat-composer-dock="">
          {composer}
        </div>
        <ChatThreadFindHost
          open={threadFindOpen}
          focusNonce={threadFindFocusNonce}
          timelineEntries={timelineEntries}
          threadId={threadId}
          onClose={() => setThreadFindOpen(false)}
          onJump={handleThreadFindJump}
          onHighlightChange={threadFindHighlightStore.set}
          onActiveMatchChange={handleThreadFindActiveMatchChange}
        />
        {turnDiffSelection ? (
          <TurnDiffPanel
            threadId={activeThread.id}
            workspaceRoot={threadWorkspaceCwd}
            readOnly={readOnly}
            turnDiffSummaries={turnDiffSummaries}
            inferredCheckpointTurnCountByTurnId={inferredCheckpointTurnCountByTurnId}
            selection={turnDiffSelection}
            onSelect={setTurnDiffSelection}
            onClose={() => setTurnDiffSelection(null)}
          />
        ) : null}
      </div>
      {expandedImage ? (
        <ExpandedImageOverlay
          expandedImage={expandedImage}
          onClose={closeExpandedImage}
          onNavigate={navigateExpandedImage}
        />
      ) : null}
    </WorkspaceFileOpenerContext.Provider>
  );
}

function composerTraitCapsOf(provider: ProviderKind, model: string | null) {
  return getComposerTraitSelection(provider, model as ModelSlug, "", undefined).caps;
}
