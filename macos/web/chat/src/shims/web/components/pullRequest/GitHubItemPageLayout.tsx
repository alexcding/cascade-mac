// Shim of apps/web/src/components/pullRequest/GitHubItemPageLayout.tsx: Synara's module, four exports
// changed for tabs that are GitHub's own pages (src/pullRequests/GitHubGap.tsx).
// - A pull request opens with what the list knows of it, its title over GitHub's page, while its detail is
//   read for the buttons. Signed out of GitHub's pages, Synara's own stand there under an offer to sign in.
// - While Changes' own code is fetched GitHub's page is already up: a tab with no gap is one left.
// - Summary fills the tab under the title, with no card of reviewers, checks and labels: GitHub's has it.
// - There is no Timeline tab, which is what GitHub's page is. A link in GitHub's page to the other tab
//   opens it (`tab`, bridge.ts).
import type { PullRequestDetailInput } from "@synara/contracts";
import { isValidElement, useContext, useEffect, type ComponentProps, type ReactNode } from "react";

import { Button } from "~/components/ui/button";
import { GitHubItemHeader } from "~/components/pullRequest/GitHubItemHeader";
import { PullRequestStateGlyph } from "~/components/pullRequest/PullRequestStateGlyph";
import { PullRequestPageSummary } from "~/components/pullRequest/PullRequestSummaryTab";
import {
  GitHubItemDetailPage as SynaraDetailPage,
  GitHubItemPageBody as SynaraPageBody,
  GitHubItemTabBody,
  GitHubItemTabs as SynaraTabs,
  PullRequestDetailSkeleton as SynaraSkeleton,
  type GitHubItemTabOption,
} from "~original/components/pullRequest/GitHubItemPageLayout";

import { emit, onPush, type PullRequestsNote } from "../../../../bridge";
import { draftKey, keepDraft, useDraft } from "../../../../pullRequests/drafts";
import { GitHubGap } from "../../../../pullRequests/GitHubGap";
import { OpenPullRequest, useGitHubPages, useListedPullRequest, useOpenPullRequestPage } from "../../../../pullRequests/gitHubPages";

export * from "~original/components/pullRequest/GitHubItemPageLayout";

function SignInBar() {
  return (
    <div data-github-sign-in className="flex shrink-0 items-center gap-3 border-b border-border px-6 py-2 text-ui-sm text-muted-foreground">
      <span className="min-w-0 flex-1">Sign in to GitHub to see pictures and comment on lines.</span>
      <Button size="xs" variant="outline" onClick={() => emit("signIn")}>
        Sign In
      </Button>
    </div>
  );
}

/** A comment begun in Synara's box before GitHub's page took its place, to put in GitHub's own. */
function DraftBar() {
  const open = useContext(OpenPullRequest);
  const key = open && draftKey(open);
  const draft = useDraft(key);
  if (!key || !draft) return null;
  return (
    <div data-github-draft className="flex shrink-0 items-center gap-3 border-b border-border px-6 py-2 text-ui-sm text-muted-foreground">
      <span className="min-w-0 flex-1 truncate">Your unsent comment: {draft}</span>
      <Button size="xs" variant="outline" onClick={() => void navigator.clipboard.writeText(draft)}>
        Copy
      </Button>
      <Button size="xs" variant="ghost" onClick={() => keepDraft(key, "")}>
        Discard
      </Button>
    </div>
  );
}

/** What stands in Changes while its code is fetched, the first time it is opened. */
export function PullRequestDetailSkeleton() {
  const pages = useGitHubPages();
  const detail = useOpenPullRequestPage();
  return pages && detail ? <GitHubGap tab="changes" detail={detail} /> : <SynaraSkeleton />;
}

export function GitHubItemDetailPage(given: ComponentProps<typeof SynaraDetailPage>) {
  const pages = useGitHubPages();
  const listed = useListedPullRequest();
  const props = { ...given, banners: <>{pages ? <DraftBar /> : <SignInBar />}{given.banners}</> };
  const { query, tabs } = props;
  if (!pages) return <SynaraDetailPage {...props} />;
  if (!query.isPending || !listed) return <SynaraDetailPage {...props} />;
  const detail: PullRequestDetailInput & { url: string } = listed;
  const changes = isValidElement<{ value?: string }>(tabs) && tabs.props.value === "code";
  return (
    <SynaraDetailPage {...props} query={{ ...query, isPending: false, loaded: true }}>
      {changes ? (
        <GitHubItemTabBody
          glyph={<PullRequestStateGlyph state={listed.state} isDraft={listed.isDraft} mergeability={listed.mergeability} />}
          title={listed.title}
        >
          <GitHubGap tab="changes" detail={detail} />
        </GitHubItemTabBody>
      ) : (
        <GitHubItemPageBody header={<GitHubItemHeader item={listed} />} info={null}>
          <PullRequestPageSummary detail={detail} />
        </GitHubItemPageBody>
      )}
    </SynaraDetailPage>
  );
}

export function GitHubItemTabs<T extends string>(
  props: Omit<ComponentProps<typeof SynaraTabs<T>>, "tabs"> & { tabs: ReadonlyArray<GitHubItemTabOption<T>> },
) {
  const { tabs, onChange } = props;
  useEffect(
    () =>
      onPush<PullRequestsNote>("pullRequests", (note) => {
        if (note.kind !== "tab") return;
        const tab = tabs.find(({ value }) => value === (note.tab === "changes" ? "code" : "summary"));
        if (tab) onChange(tab.value);
      }),
    [onChange, tabs],
  );
  return <SynaraTabs {...props} tabs={tabs.filter(({ value }) => value !== "timeline")} />;
}

export function GitHubItemPageBody(props: ComponentProps<typeof SynaraPageBody> & { info: ReactNode }) {
  if (!useGitHubPages()) return <SynaraPageBody {...props} />;
  return (
    <div className="flex min-h-0 flex-1 flex-col">
      <div className="shrink-0 px-6 pt-4">{props.header}</div>
      <div className="min-h-0 flex-1">{props.children}</div>
    </div>
  );
}
