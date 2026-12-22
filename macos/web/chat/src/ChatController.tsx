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
// own page opens with Synara's SubagentThreadIntro. The composer is Synara's single-row composer
// with the status row (permissions, model, context) under it, as on a started thread.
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
  useMemo,
  useRef,
  useState,
  type ClipboardEvent,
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
import { RuntimeUsageControls } from "~/components/BranchToolbar";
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
import { ComposerPromptEditor } from "~/components/ComposerPromptEditor";
import { useNewChatDefault } from "~/hooks/useNewChatDefault";
import { composerFooterPlanForTier } from "~/components/composerFooterLayout";
import { ChatComposerFooter } from "~/components/chat/ChatComposerFooter";
import { ChatTranscriptPane } from "~/components/chat/ChatTranscriptPane";
import { ComposerCapsule, ComposerCapsuleRow } from "~/components/chat/ComposerCapsule";
import { ComposerColumnFrame } from "~/components/chat/ComposerColumnFrame";
import { ComposerCommandMenu, type ComposerCommandItem } from "~/components/chat/ComposerCommandMenu";
import { ComposerExtrasPanel } from "~/components/chat/ComposerExtrasPanel";
import { ComposerExtrasTrigger } from "~/components/chat/ComposerExtrasTrigger";
import { ComposerModelPicker, type ComposerModelSelectionOptions } from "~/components/chat/ComposerModelPicker";
import { ComposerPendingApprovalPanel } from "~/components/chat/ComposerPendingApprovalPanel";
import { ComposerPendingUserInputPanel } from "~/components/chat/ComposerPendingUserInputPanel";
import { ComposerQueuedHeader } from "~/components/chat/ComposerQueuedHeader";
import { ComposerTransportNotice } from "~/components/chat/ComposerTransportNotice";
import { subagentRunPhaseStatusKind, summarizeRunningAgents } from "~/components/chat/SubagentRunCard.logic";
import { ComposerRunningAgentsCapsule } from "~/components/chat/ComposerRunningAgentsCapsule";
import type { SubagentThreadPresentation } from "~/components/chat/SubagentThreadIntro";
import { useSubagentRunControls } from "~/components/chat/useSubagentRunControls";
import { ComposerReferenceAttachments } from "~/components/chat/ComposerReferenceAttachments";
import { ContextWindowMeter } from "~/components/chat/ContextWindowMeter";
import { ExpandedImageOverlay } from "~/components/chat/ExpandedImageOverlay";
import type { MessagesTimelineController } from "~/components/chat/MessagesTimeline";
import { deriveTurnDiffSummaryIndex, deriveTurnTimingByTurnId } from "~/components/chat/MessagesTimeline.logic";
import { deriveAgentActivityTimelineState } from "~/components/chat/agentActivity.logic";
import { buildQueuedComposerPreviewText } from "~/components/chat/queuedComposerPreview";
import { ChatThreadFindHost } from "~/components/chat/ThreadFindBar";
import { createThreadFindHighlightStore, shouldCaptureChatFindShortcut, type ThreadFindMatch } from "~/components/chat/threadFind.logic";
import {
  CHAT_COLUMN_GUTTER_CLASS_NAME,
  COMPOSER_COMMAND_MENU_FLOATING_WRAPPER_CLASS_NAME,
  COMPOSER_EDITOR_PADDING_CLASS_NAME,
  COMPOSER_INPUT_SHELL_CLASS_NAME,
  COMPOSER_INPUT_SURFACE_CLASS_NAME,
  COMPOSER_SINGLE_ROW_EDITOR_CLASS_NAME,
  COMPOSER_SINGLE_ROW_SURFACE_CLASS_NAME,
} from "~/components/chat/composerPickerStyles";
import { composerTranscriptBottomInsetPx, useComposerOverlayHeight } from "~/components/chat/composerOverlay";
import { getComposerTraitSelection } from "~/components/chat/composerTraits";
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
import { useComposerSingleRow } from "~/components/chat/useComposerSingleRow";
import { useExpandedImagePreview } from "~/components/chat/useExpandedImagePreview";
import { toastManager } from "~/components/ui/toast";
import { useComposerCommandMenuItems } from "~/hooks/useComposerCommandMenuItems";
import { splitComposerDropzoneFiles, useComposerDropzone } from "~/hooks/useComposerDropzone";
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

import { emit, onPush, request, type ChatContext } from "./bridge";
import { readNativeFiles } from "./nativeFiles";
import { hasEditorPathTypes, readEditorDropPaths } from "./editorDropPaths";
import { containedPath } from "./filePaths";
import { setRouteThreadId } from "./shims/npm/@tanstack__react-router";
import { readNativeApi } from "./shims/web/nativeApi";
import { relatedThreads, useRelatedThreadSnapshots } from "./relatedThreads";
import { hasSnapshot, refreshSnapshot, setStreamThread } from "./threadStream";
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
const COMPOSER_EXTRAS_PANEL_ID = "composer-extras-panel";
/** The composer's slot: floats above the dock's status row inside the shared chat gutter,
 *  the column centred at Synara's chat max width (ComposerColumnFrame). */
const COMPOSER_SLOT_CLASS_NAME = cn(
  "pointer-events-none absolute inset-x-0 bottom-full z-10 w-full overflow-visible",
  CHAT_COLUMN_GUTTER_CLASS_NAME,
);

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
  const readOnly = context.readOnly;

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
  const { expandedImage, setExpandedImage, closeExpandedImage, navigateExpandedImage } =
    useExpandedImagePreview();

  const [composerCommandPicker, setComposerCommandPicker] = useState<null | "fork-target" | "review-target">(null);
  const [isComposerExtrasPanelOpen, setIsComposerExtrasPanelOpen] = useState(false);
  const [composerHighlightedItemId, setComposerHighlightedItemId] = useState<string | null>(null);
  const [collapsedPendingUserInputKey, setCollapsedPendingUserInputKey] = useState<string | null>(null);
  const [isModelPickerOpen, setIsModelPickerOpen] = useState(false);
  const [isContextWindowMeterOpen, setIsContextWindowMeterOpen] = useState(false);
  const [isRevertingCheckpoint, setIsRevertingCheckpoint] = useState(false);
  const [pendingFileUndo, setPendingFileUndo] = useState<PendingFileUndo | null>(null);
  const [turnDiffSelection, setTurnDiffSelection] = useState<TurnDiffSelection | null>(null);
  const [threadFindOpen, setThreadFindOpen] = useState(false);
  const [threadFindFocusNonce, setThreadFindFocusNonce] = useState(0);
  const [threadFindHighlightStore] = useState(() => createThreadFindHighlightStore());
  const legendListRef = useRef<LegendListRef | null>(null);
  const timelineControllerRef = useRef<MessagesTimelineController | null>(null);
  const composerFormRef = useRef<HTMLFormElement>(null);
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
  const canCollapsePastedTextToDraft = shouldEnableComposerPastedTextCollapse({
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
        windowHasFocus: document.hasFocus(),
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
  // The open panel's files ("+" → Files and folders): the app hands back only images, and pushes
  // the rest as paths.
  const addComposerAttachments = useCallback(
    (files: readonly File[]) => {
      const { imageFiles, genericFiles } = splitComposerDropzoneFiles(files);
      addComposerImages(imageFiles);
      addComposerFiles(genericFiles);
    },
    [addComposerFiles, addComposerImages],
  );
  const removeComposerFile = (fileId: string) => {
    discardPromptHistoryNavigationForComposerMutation();
    removeComposerDraftFile(threadId, fileId);
  };
  const {
    onComposerPaste,
    onComposerDragEnter: onSynaraComposerDragEnter,
    onComposerDragOver: onSynaraComposerDragOver,
    onComposerDragLeave,
    onComposerDrop: onSynaraComposerDrop,
  } = useComposerDropzone({
      disabled: false,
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
  // Files from the app (nativeFiles.ts): picked in its open panel ("+" → Files and folders), or
  // dropped or pasted from Finder. Paths are mentioned; images, only the types the agents take,
  // go into Synara's intake as a pasted image does, which prepares them and holds them to the
  // limit of attachments a message carries.
  useEffect(() => {
    if (readOnly) return;
    return onPush<unknown>("files", (payload) => {
      const { paths, images } = readNativeFiles(payload);
      if (paths.length === 0 && images.length === 0) return;
      setIsComposerExtrasPanelOpen(false);
      if (pendingUserInputs.length > 0) {
        toastManager.add({ type: "error", title: t("chat:attachFilesAfterAnsweringPlanQuestions") });
        return;
      }
      addComposerPathMentions(paths);
      if (images.length > 0) enqueueComposerImages(images);
    });
  }, [addComposerPathMentions, enqueueComposerImages, pendingUserInputs.length, readOnly, t]);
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
    isLocalFolderBrowserOpen,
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
  }, [composerCommandPicker, normalComposerMenuItems, t]);
  const composerMenuOpen = Boolean(composerTrigger || composerCommandPicker);
  const composerExtrasPanelOpen = isComposerExtrasPanelOpen && !composerMenuOpen;
  const composerOverlayOpen = composerMenuOpen || composerExtrasPanelOpen;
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
      if (readOnly || !activeThread || isRevertingCheckpoint) return false;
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
        !queuedChatTurn &&
        hasNoStructuredContext &&
        // `{ prompt }`, a prompt to send in its place, is /design's alone, which is not offered.
        (await handleStandaloneSlashCommand(sendState.trimmedPrompt, { promptOnly: true })) === true
      ) {
        return true;
      }
      if (!sendState.hasSendableContent) return false;

      if (canQueueFollowUp && dispatchMode === "queue" && queuedChatTurn === null) {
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
      readOnly,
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

  const { onSelectComposerItem, onComposerMenuItemHighlighted, onPromptChange, onComposerCommandKey } =
    useChatComposerCommands({
      threadId,
      composerEditorRef,
      composerSelectLockRef,
      setComposerCommandPicker,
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
      isLocalFolderBrowserOpen,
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
    const releaseQueueHold = holdQueuedComposerTurnsForStop(activeThread.id);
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
  }, [activeThread, t]);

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
      setThreadFindOpen(true);
      setThreadFindFocusNonce((current) => current + 1);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, []);

  // ChatView's single-row composer: a started thread's composer is one pill row (+ / text / send)
  // while the draft is one plain line; anything that needs the block's room keeps the block. A
  // pending question keeps the row: its card above holds the choices, and the row only takes an
  // optional typed answer, measured instead of the parked draft.
  const composerSingleRow = useComposerSingleRow({
    formRef: composerFormRef,
    prompt: activePendingProgress ? activePendingProgress.customAnswer : prompt,
    eligible:
      !readOnly &&
      !isComposerApprovalState &&
      !isPreparingComposerImages &&
      composerAssistantSelections.length === 0 &&
      composerBrowserAnnotations.length === 0 &&
      composerFileComments.length === 0 &&
      composerPastedTexts.length === 0 &&
      composerPullRequestContexts.length === 0 &&
      composerFiles.length === 0 &&
      composerImages.length === 0,
  });
  const observedClaudeContextBudget = useMemo(
    () => deriveObservedClaudeContextBudget(threadActivities),
    [threadActivities],
  );
  // Claude reports the speed it actually serves; the selection is only a request.
  const composerFastModeNotice = useMemo(
    () => (selectedProvider === "claudeAgent" ? deriveFastModeNotice(threadActivities, t) : null),
    [selectedProvider, threadActivities, t],
  );

  const toggleComposerExtras = useStableCallback(() => {
    setIsComposerExtrasPanelOpen((open) => !open);
    scheduleComposerFocus();
  });
  const handlePromptChange = useStableCallback(onPromptChange);
  const handleComposerCommandKey = useStableCallback(onComposerCommandKey);
  const handleComposerPaste = useStableCallback(onComposerPaste);
  const handleCollapsePastedText = useStableCallback(addPastedTextToDraft);
  const handleProviderModelChange = useStableCallback(onProviderModelSelect);

  if (!activeThread) {
    return (
      <div className="flex h-full items-center justify-center text-ui text-muted-foreground" data-chat-loading="">
        <LoaderCircleIcon className="size-4 animate-spin" />
      </div>
    );
  }

  const composerTraitSelection = getComposerTraitSelection(
    selectedProvider,
    selectedModel,
    prompt,
    currentProviderModelOptions,
  );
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
  const composerFooterControlsPlan = composerFooterPlanForTier(0, Boolean(activeContextWindow));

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
      workingLabel={resolveWorkingLabel({
        isSettlingTurnDispatch,
        isSendBusy,
        turnTakenOver,
        isConnecting,
        providerName: PROVIDER_DISPLAY_NAMES[activeThread.session?.provider ?? selectedProvider],
        awaitingApproval: activePendingApproval !== null,
        awaitingUserInput: pendingUserInputs.length > 0,
      })}
      worktreeSetup={null}
      activeTurnInProgress={activeTurnInProgress}
      liveSubagentRunEntryIds={subagentCardScan.liveCardEntryIds}
      subagentRun={subagentRunContext}
      // The composer's "N agents running" capsule already counts and scrolls to these agents;
      // one indicator is enough (ChatView).
      // The capsule stands in for the chip only where it is drawn: a read-only page has no
      // composer, so it keeps the chip.
      runningSubagentRun={!readOnly && runningAgents.count > 0 ? null : runningSubagentRun}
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
      threadError={activeThread.error ?? null}
      {...(readOnly
        ? {}
        : {
            recoverableTurnId: activeLatestTurn?.state === "error" ? activeLatestTurnId : null,
            turnRecoveryDisabled:
              isSendBusy || isConnecting || isWorking || pendingApprovals.length > 0 || pendingUserInputs.length > 0,
            onContinueFailedTurn,
            onChangeRecoveryModel: () => setIsModelPickerOpen(true),
          })}
      onDismissThreadError={() => setThreadError(activeThread.id, null)}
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
      scrollButtonVisible={showScrollToBottom}
      onScrollToBottom={onScrollToBottom}
      contentInsetBottomPx={composerTranscriptInsetPx}
      contentInsetBottomClearancePx={composerOverlayBottomClearancePx}
    />
  );

  const composerPickerControls = (
    <ComposerModelPicker
      collapseAccountName={!composerFooterControlsPlan.showAccountName}
      hideContextWindowLabel={!composerFooterControlsPlan.showContextWindowLabel}
      showEffortLabel={settings.composerEffortLabel}
      showEffortBars={settings.composerEffortBars && composerFooterControlsPlan.showEffortBars}
      contextWindowLabel={composerContextWindowLabel}
      fastModeNotice={composerFastModeNotice}
      effortControl={settings.composerEffortSlider ? "slider" : "menu"}
      provider={selectedProvider}
      model={selectedModelForPickerWithCustomFallback}
      lockedProvider={lockedProvider}
      providers={providerStatuses}
      modelOptionsByProvider={modelOptionsByProvider}
      modelOptionsByProviderInstance={modelOptionsByProviderInstance}
      loadingModelProviders={loadingModelProviders}
      onRefreshModels={refreshModels}
      discoveryErrorsByProvider={discoveryErrorsByProvider}
      hiddenProviders={settings.hiddenProviders}
      providerOrder={settings.providerOrder}
      providerInstances={providerInstances}
      selectedProviderInstanceId={selectedProviderInstanceId}
      threadId={threadId}
      runtimeModel={selectedRuntimeModel}
      runtimeModelsByProvider={runtimeModelsByProvider}
      runtimeModelsByProviderInstance={runtimeModelsByProviderInstance}
      runtimeAgents={dynamicAgents}
      modelOptions={currentProviderModelOptions}
      prompt={prompt}
      onPromptChange={setPromptFromTraits}
      onProviderModelChange={handleProviderModelChange}
      onSelectionCommitted={scheduleComposerFocus}
      open={isModelPickerOpen}
      onOpenChange={setIsModelPickerOpen}
    />
  );

  // The request the agent waits on. A read-only host (the terminal session) has no editor, but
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

  const composerExtrasTrigger = (
    <ComposerExtrasTrigger
      open={isComposerExtrasPanelOpen}
      panelId={COMPOSER_EXTRAS_PANEL_ID}
      onToggle={toggleComposerExtras}
    />
  );
  const composerContextMeter =
    activeContextWindow && composerFooterControlsPlan.showContextMeter ? (
      <ContextWindowMeter
        usage={activeContextWindow}
        showClaudeCache={activeThread.session?.provider === "claudeAgent"}
        onOpenChange={setIsContextWindowMeterOpen}
        {...(activeCumulativeCostUsd != null ? { cumulativeCostUsd: activeCumulativeCostUsd } : {})}
        {...(contextWindowSelectionStatus.activeLabel !== undefined
          ? { activeWindowLabel: contextWindowSelectionStatus.activeLabel }
          : {})}
        {...(contextWindowSelectionStatus.pendingSelectedLabel !== undefined
          ? { pendingWindowLabel: contextWindowSelectionStatus.pendingSelectedLabel }
          : {})}
      />
    ) : null;

  // A read-only host (a terminal session's transcript, a subagent's thread) has no editor: what
  // the agent waits on is drawn alone.
  const composer = readOnly ? (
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
      <form
        ref={composerFormRef}
        onSubmit={(event: FormEvent) => void onSend(event)}
        className="pointer-events-auto relative z-10 w-full overflow-visible"
        data-chat-composer-form="true"
        // The input sits in a grey tray; the stacked rail above it takes the tray's tone.
        data-composer-tray-host=""
      >
        <ComposerColumnFrame>
          {/* As ChatView: activity above the input floats as capsules; queued follow-ups keep the
              stacked rail fused onto the input; what the agent waits on floats above it. */}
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
          <div
            className={cn(
              COMPOSER_INPUT_SHELL_CLASS_NAME,
              composerProviderState.composerFrameClassName,
              composerOverlayOpen && !isComposerApprovalState && "overflow-visible",
            )}
            onDragEnter={onComposerDragEnter}
            onDragOver={onComposerDragOver}
            onDragLeave={onComposerDragLeave}
            onDrop={onComposerDrop}
            // Soft grey tray behind the composer and its status row (ChatView).
            data-composer-tray=""
            data-composer-layout={composerSingleRow ? "row" : undefined}
          >
            <div
              data-chat-composer-surface=""
              className={cn(
                COMPOSER_INPUT_SURFACE_CLASS_NAME,
                composerProviderState.composerSurfaceClassName,
                composerSingleRow && COMPOSER_SINGLE_ROW_SURFACE_CLASS_NAME,
                composerOverlayOpen && !isComposerApprovalState && "overflow-visible",
              )}
            >
              <div
                className={cn(
                  composerSingleRow ? COMPOSER_SINGLE_ROW_EDITOR_CLASS_NAME : COMPOSER_EDITOR_PADDING_CLASS_NAME,
                  composerOverlayOpen && !isComposerApprovalState && "overflow-visible",
                )}
              >
                {composerOverlayOpen && !isComposerApprovalState ? (
                  <div className={COMPOSER_COMMAND_MENU_FLOATING_WRAPPER_CLASS_NAME}>
                    {composerExtrasPanelOpen ? (
                      <ComposerExtrasPanel
                        panelId={COMPOSER_EXTRAS_PANEL_ID}
                        interactionMode={interactionMode}
                        supportsFastMode={composerTraitSelection.caps.supportsFastMode}
                        fastModeEnabled={composerTraitSelection.fastModeEnabled}
                        threadId={threadId}
                        onAddAttachments={addComposerAttachments}
                        onToggleFastMode={toggleFastMode}
                        onInteractionModeChange={handleInteractionModeChange}
                        onInsertGoal={() => undefined}
                        onClose={() => {
                          setIsComposerExtrasPanelOpen(false);
                          scheduleComposerFocus();
                        }}
                      />
                    ) : (
                      <ComposerCommandMenu
                        items={composerMenuItems}
                        resolvedTheme={resolvedTheme}
                        isLoading={isComposerMenuLoading}
                        triggerKind={effectiveComposerTriggerKind}
                        activeItemId={activeComposerMenuItem?.id ?? null}
                        onHighlightedItemChange={onComposerMenuItemHighlighted}
                        onSelect={onSelectComposerItem}
                      />
                    )}
                  </div>
                ) : null}
                {!isComposerApprovalState && pendingUserInputs.length === 0 && isPreparingComposerImages ? (
                  <div className="flex items-center gap-1.5 px-1 text-ui leading-snug text-muted-foreground" role="status">
                    <LoaderCircleIcon className="size-3.5 animate-spin" />
                    {t("chat:optimizing")}{" "}
                    {pendingComposerImageCount === 1 ? t("common:image") : t("chat:images")}…
                  </div>
                ) : null}
                {!isComposerApprovalState &&
                pendingUserInputs.length === 0 &&
                (composerAssistantSelections.length > 0 ||
                  composerBrowserAnnotations.length > 0 ||
                  composerFileComments.length > 0 ||
                  composerPastedTexts.length > 0 ||
                  composerPullRequestContexts.length > 0 ||
                  composerFiles.length > 0 ||
                  composerImages.length > 0 ||
                  durablyPersistedComposerImageIds.length > 0) ? (
                  <ComposerReferenceAttachments
                    assistantSelections={composerAssistantSelections}
                    browserAnnotations={composerBrowserAnnotations}
                    fileComments={composerFileComments}
                    pastedTexts={composerPastedTexts}
                    pullRequestContexts={composerPullRequestContexts}
                    files={composerFiles}
                    images={composerImages}
                    persistedImages={durablyPersistedComposerImageIds}
                    nonPersistedImageIdSet={nonPersistedComposerImageIdSet}
                    onExpandImage={setExpandedImage}
                    onRemoveAssistantSelections={clearComposerAssistantSelectionsFromDraft}
                    onRemoveBrowserAnnotation={removeComposerBrowserAnnotationFromDraft}
                    onRemoveFileComments={clearComposerFileCommentsFromDraft}
                    onRemovePastedText={removeComposerPastedTextFromDraft}
                    onShowPastedTextInField={showComposerPastedTextInField}
                    onRemovePullRequestContext={removeComposerPullRequestContextFromDraft}
                    onRemoveFile={removeComposerFile}
                    onRemoveImage={removeComposerImageFromDraft}
                  />
                ) : null}
                <ComposerPromptEditor
                  key={threadId}
                  ref={composerEditorRef}
                  value={isComposerApprovalState ? "" : activePendingProgress ? activePendingProgress.customAnswer : prompt}
                  cursor={composerCursor}
                  terminalContexts={!isComposerApprovalState && pendingUserInputs.length === 0 ? composerTerminalContexts : []}
                  mentionReferences={selectedComposerMentions}
                  onRemoveTerminalContext={removeComposerTerminalContextFromDraft}
                  onChange={handlePromptChange}
                  onCommandKeyDown={handleComposerCommandKey}
                  onPaste={handleComposerPaste}
                  {...(canCollapsePastedTextToDraft ? { onCollapsePastedText: handleCollapsePastedText } : {})}
                  placeholder={
                    isComposerApprovalState
                      ? t("chat:placeholder_resolveApproval")
                      : activePendingProgress
                        ? activePendingProgress.activeQuestion?.allowCustomAnswer === false
                          ? ""
                          : activePendingProgress.activeQuestion?.options.length === 0
                            ? t("chat:placeholder_typeAnswer")
                            : t("chat:orTypeYourOwnAnswer")
                        : hasLiveTurn || steerInFlight
                          ? t("chat:placeholder_followUp")
                          : t("common:placeholder_default")
                  }
                  disabled={
                    isComposerEditorDisabled || activePendingProgress?.activeQuestion?.allowCustomAnswer === false
                  }
                  singleLine={composerSingleRow}
                />
              </div>
              {activePendingApproval ? null : (
                // A started thread's composer keeps to + / text / send: permissions, model and
                // the context ring sit in the status row under it (ChatView's composerStatusBelow).
                <ChatComposerFooter
                  layout={composerSingleRow ? "row" : "block"}
                  isComposerFooterCompact={false}
                  leadingControls={composerExtrasTrigger}
                  composerPickerControls={null}
                  contextMeter={null}
                  interactionMode={interactionMode}
                  resetInteractionMode={resetInteractionMode}
                  sidebarAction={null}
                  voice={NO_VOICE}
                  pendingInput={
                    activePendingProgress
                      ? {
                          progress: activePendingProgress,
                          responding: activePendingIsResponding,
                          answersComplete: Boolean(activePendingResolvedAnswers),
                        }
                      : null
                  }
                  submission={{
                    phase,
                    // Between a steer's interrupt and its new turn the composer still stops it.
                    steerInFlight,
                    // An idle quarantined runtime still offers Stop before recovery (ChatView).
                    recoveryStopAvailable: isProviderDeliveryBlockDetail(activeThread.error),
                    busy: isSendBusy || isRevertingCheckpoint,
                    connecting: isConnecting,
                    expired: false,
                    hasPendingCacheReview: activeThread.claudeCacheReview != null,
                    preparingImages: isPreparingComposerImages,
                    preparingWorktree: false,
                    hasContent: composerSendState.hasSendableContent,
                    hasPendingUserInputs: pendingUserInputs.length > 0,
                    showPlanFollowUp: false,
                    hasPrompt: prompt.trim().length > 0,
                    onInterrupt,
                    onImplementInNewThread: () => undefined,
                    ...(composerResumeTurnId !== null ? { onResume: onResumeFromComposer } : {}),
                  }}
                />
              )}
            </div>
            {/* ChatView's row under the composer card, inside the grey tray: permission, then
                model/effort and the context ring. */}
            <div
              data-chat-composer-status-row=""
              className="@container flex min-h-8 w-full min-w-0 flex-wrap items-center gap-1 px-0.5 pb-0.5 pt-1"
            >
              <RuntimeUsageControls
                provider={selectedProvider}
                runtimeModel={selectedRuntimeModel}
                providerStatus={activeProviderStatus}
                runtimeMode={runtimeMode}
                activeRuntimeMode={
                  activeThread.session?.activeTurnId ? activeThread.session.runtimeMode : undefined
                }
                onRuntimeModeChange={handleRuntimeModeChange}
                contextWindow={activeContextWindow}
                cumulativeCostUsd={activeCumulativeCostUsd}
                activeContextWindowLabel={contextWindowSelectionStatus.activeLabel}
                pendingContextWindowLabel={contextWindowSelectionStatus.pendingSelectedLabel}
                className="shrink-0"
              />
              <div className="min-w-0 flex-1" />
              <div className="ml-auto flex min-w-0 shrink items-center gap-2 pr-0.5">
                {composerPickerControls}
                {composerContextMeter ? <span className="ms-1 flex">{composerContextMeter}</span> : null}
              </div>
            </div>
          </div>
        </ComposerColumnFrame>
      </form>
    </div>
  );

  return (
    <WorkspaceFileOpenerContext.Provider value={fileOpener}>
      <div className="relative flex h-full min-h-0 flex-1 flex-col overflow-hidden" data-chat-root="" data-read-only={readOnly ? "true" : undefined}>
        {transcript}
        {/* As Synara's ChatView lays it out: the composer floats at the top of an in-flow dock
            (`bottom-full`), so the transcript's viewport ends at the composer's bottom edge and
            nothing scrolls through the status row under it. A read-only page has neither; the
            native composer below it keeps its own. */}
        <div className="relative z-10 w-full shrink-0" data-chat-composer-dock="">
          {composer}
          {readOnly ? null : (
            <>
              {/* Gap under the composer tray; its status row lives inside the tray (ChatView). */}
              <div className="pb-1.5" />
            </>
          )}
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

const NO_VOICE = {
  enabled: false,
  recording: false,
  starting: false,
  waitingForAudio: false,
  transcribing: false,
  durationLabel: "",
  waveformLevels: [] as readonly number[],
  onCancel: () => undefined,
  onSubmit: () => undefined,
  onToggle: () => undefined,
};

function composerTraitCapsOf(provider: ProviderKind, model: string | null) {
  return getComposerTraitSelection(provider, model as ModelSlug, "", undefined).caps;
}
