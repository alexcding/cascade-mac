// Shim of apps/web/src/components/pullRequest/PullRequestSummaryTab.tsx: Synara's module, one export
// changed. A pull request's description, comments and checks are GitHub's own Conversation page, with its
// pictures (src/pullRequests/GitHubGap.tsx). Signed out of GitHub's pages they are Synara's own.
import type { PullRequestDetail, PullRequestDetailInput } from "@synara/contracts";

import { PullRequestPageSummary as SynaraSummary } from "~original/components/pullRequest/PullRequestSummaryTab";

import { GitHubGap } from "../../../../pullRequests/GitHubGap";
import { useGitHubPages } from "../../../../pullRequests/gitHubPages";

export * from "~original/components/pullRequest/PullRequestSummaryTab";

export function PullRequestPageSummary({ detail }: { detail: PullRequestDetail | (PullRequestDetailInput & { url: string }) }) {
  if (useGitHubPages()) return <GitHubGap tab="summary" detail={detail} />;
  return "body" in detail ? <SynaraSummary detail={detail} /> : null;
}
