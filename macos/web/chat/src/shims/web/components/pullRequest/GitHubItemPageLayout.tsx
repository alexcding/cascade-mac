// Shim of apps/web/src/components/pullRequest/GitHubItemPageLayout.tsx: Synara's module, two exports
// changed for a Summary that is GitHub's own page. It fills the tab under the title, with no card of
// reviewers, checks and labels, which GitHub's page has; and there is no Timeline tab, which is what
// GitHub's page is. A link in GitHub's page to the other tab opens it (`tab`, bridge.ts).
import { useEffect, type ComponentProps, type ReactNode } from "react";

import { GitHubItemTabs as SynaraTabs, type GitHubItemTabOption } from "~original/components/pullRequest/GitHubItemPageLayout";

import { onPush, type PullRequestsNote } from "../../../../bridge";

export * from "~original/components/pullRequest/GitHubItemPageLayout";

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

export function GitHubItemPageBody({ header, children }: { header: ReactNode; info: ReactNode; children: ReactNode; composer?: ReactNode }) {
  return (
    <div className="flex min-h-0 flex-1 flex-col">
      <div className="shrink-0 px-6 pt-4">{header}</div>
      <div className="min-h-0 flex-1">{children}</div>
    </div>
  );
}
