// Shim of apps/web/src/components/pullRequest/PullRequestCommentComposer.tsx: Synara's, whose text outlives
// it (src/pullRequests/drafts.ts). Synara's box keeps it to itself, and here the box goes while a comment is
// being written: signing in to GitHub, from it or anywhere in the app, puts GitHub's page in its place.
import { useEffect, useLayoutEffect, useMemo, useRef, type ComponentProps } from "react";

import { PullRequestCommentComposer as SynaraComposer } from "~original/components/pullRequest/PullRequestCommentComposer";

import { draftKey, keepDraft, readDraft } from "../../../../pullRequests/drafts";

export * from "~original/components/pullRequest/PullRequestCommentComposer";

const setText = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")!.set!;

export function PullRequestCommentComposer({ target, mutation }: ComponentProps<typeof SynaraComposer>) {
  const box = useRef<HTMLDivElement>(null);
  const key = draftKey(target);

  useEffect(() => {
    const text = readDraft(key), field = box.current?.querySelector("textarea");
    if (!text || !field) return;
    // As typed, so that Synara's own state takes it.
    setText.call(field, text);
    field.dispatchEvent(new Event("input", { bubbles: true }));
  }, [key]);
  useLayoutEffect(() => {
    const field = box.current?.querySelector("textarea");
    return () => keepDraft(key, field?.value ?? "");
  }, [key]);

  // One sent as the box went is no draft.
  const sending = useMemo<typeof mutation>(
    () => ({
      isPending: mutation.isPending,
      mutateAsync: async (input) => {
        const answer = await mutation.mutateAsync(input);
        keepDraft(key, "");
        return answer;
      },
    }),
    [key, mutation],
  );
  return (
    <div ref={box}>
      <SynaraComposer key={key} target={target} mutation={sending} />
    </div>
  );
}
