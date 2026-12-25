// The composer of a terminal session's transcript. The conversation belongs to an agent CLI in a
// terminal, so the thread stays read-only, but a message written here is the app's to type into
// that terminal (TranscriptChatModel.swift): it is sent through `thread.turn.start` as a chat's is, from
// the app's box (nativeComposer.tsx), where the app itself shows the agent, its model and how full it
// is. What only an engine's thread has (the permission mode, the queue: the CLI has its own) is left
// out, and what became of a message is what the app pushes on "terminal".
import type { ProviderKind } from "@synara/contracts";
import { useSyncExternalStore } from "react";

import type { ComposerCommandItem } from "~/components/chat/ComposerCommandMenu";
import type { ComposerTrigger } from "~/composer-logic";
import { buildCommandSearchFields, rankProviderDiscoveryItems } from "~/lib/providerDiscovery";

import { latestPush, logOnce, onPush, request } from "./bridge";

/** What the session's composer offers for as long as it is up (ChatContext's `terminal`). */
export interface TerminalComposerContext {
  /** Files can go with a message: not into another Mac's session. */
  takesFiles: boolean;
  /** Instead of Synara's, where there are no files or commands to offer. */
  placeholder?: string;
}

/** The "terminal" push: whole each time, a field left out being none. */
export interface TerminalComposerState {
  /** Messages on their way into the terminal, or typed there and not in the transcript yet. */
  pending?: ReadonlyArray<string>;
  error?: string;
  /** A message that was not sent, for the composer to take back (`terminal.returnedTaken`). */
  returned?: { id: string; text: string; files: ReadonlyArray<{ id: string; name: string; path: string }> };
}

const NOTHING_YET: TerminalComposerState = {};
const subscribe = (listener: () => void) => onPush("terminal", listener);
const read = () => latestPush<TerminalComposerState>("terminal") ?? NOTHING_YET;

export function useTerminalComposerState(): TerminalComposerState {
  return useSyncExternalStore(subscribe, read, read);
}

/** Asks the app for something whose outcome comes back as a push. */
export function askTerminal(method: string, params: Record<string, unknown> = {}): void {
  request(method, params).catch((error: unknown) => {
    logOnce(`terminal:${method}`, `${method} failed: ${error instanceof Error ? error.message : String(error)}`);
  });
}

/**
 * The menu over a terminal's composer: the worktree's files for `@`, and for a `/` that starts the
 * message all of the CLI's own commands, `/review` and the others Synara keeps for itself
 * included. A choice only writes text: the CLI reads the message as typed at its prompt.
 */
export function terminalMenuItems(input: {
  trigger: ComposerTrigger | null;
  prompt: string;
  provider: ProviderKind;
  commands: ReadonlyArray<{ name: string; description?: string | undefined }>;
  items: readonly ComposerCommandItem[];
}): ComposerCommandItem[] {
  const { trigger } = input;
  if (trigger?.kind === "mention") return input.items.filter((item) => item.type === "path");
  if (trigger?.kind !== "slash-command" || input.prompt.slice(0, trigger.rangeStart).trim() !== "") return [];
  return rankProviderDiscoveryItems(input.commands, trigger.query, (command) =>
    buildCommandSearchFields(command as Parameters<typeof buildCommandSearchFields>[0]),
  ).map((command) => ({
    id: `provider-command:${input.provider}:${command.name}`,
    type: "provider-native-command" as const,
    provider: input.provider,
    command: command.name,
    label: `/${command.name}`,
    description: command.description ?? "",
  }));
}
