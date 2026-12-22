// Shim of apps/web/src/components/pullRequest/PullRequestSummaryTab.tsx: Synara's module, one export
// changed. A pull request's description, comments and checks are GitHub's own Conversation page, with its
// pictures, which this page has no sign-in to load (src/pullRequests/GitHubGap.tsx).
import type { PullRequestDetail } from "@synara/contracts";

import { GitHubGap } from "../../../../pullRequests/GitHubGap";

export * from "~original/components/pullRequest/PullRequestSummaryTab";

export function PullRequestPageSummary({ detail }: { detail: PullRequestDetail }) {
  return <GitHubGap tab="summary" detail={detail} />;
}
