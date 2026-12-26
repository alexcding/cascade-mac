// Shim of apps/web/src/components/pullRequest/GitHubItemPageLayout.tsx: Synara's module, four exports
// changed for tabs that the app fills (src/pullRequests/PullRequestGap.tsx).
// - A pull request opens with what the list knows of it, its title over the app's Summary, while its detail is
//   read for the buttons.
// - While Changes' own code is fetched the changes are already up: a tab with no gap is one left.
// - Summary fills the tab under the title, with no card of reviewers, checks and labels: the app's has them.
// - There is no Timeline tab, which is in Summary. A link in one tab to the other opens it (`tab`, bridge.ts).
import type { PullRequestDetailInput } from "@synara/contracts";
import { isValidElement, useEffect, type ComponentProps, type ReactNode } from "react";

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

import { onPush, type PullRequestsNote } from "../../../../bridge";
import { PullRequestGap } from "../../../../pullRequests/PullRequestGap";
import { useListedPullRequest, useOpenPullRequestPage } from "../../../../pullRequests/openPullRequest";

export * from "~original/components/pullRequest/GitHubItemPageLayout";

/** What stands in Changes while its code is fetched, the first time it is opened. */
export function PullRequestDetailSkeleton() {
  const detail = useOpenPullRequestPage();
  return detail ? <PullRequestGap tab="changes" detail={detail} /> : <SynaraSkeleton />;
}

export function GitHubItemDetailPage(props: ComponentProps<typeof SynaraDetailPage>) {
  const listed = useListedPullRequest();
  const changes = isValidElement<{ value?: string }>(props.tabs) && props.tabs.props.value === "code";
  const { query } = props;
  if (!query.isPending || !listed) return <SynaraDetailPage {...props} />;
  const detail: PullRequestDetailInput & { url: string } = listed;
  return (
    <SynaraDetailPage {...props} query={{ ...query, isPending: false, loaded: true }}>
      {changes ? (
        <GitHubItemTabBody
          glyph={<PullRequestStateGlyph state={listed.state} isDraft={listed.isDraft} mergeability={listed.mergeability} />}
          title={listed.title}
        >
          <PullRequestGap tab="changes" detail={detail} />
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
  return (
    <div className="flex min-h-0 flex-1 flex-col">
      <div className="shrink-0 px-6 pt-4">{props.header}</div>
      <div className="min-h-0 flex-1">{props.children}</div>
    </div>
  );
}
