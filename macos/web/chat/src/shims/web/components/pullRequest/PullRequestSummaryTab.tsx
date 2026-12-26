// Shim of apps/web/src/components/pullRequest/PullRequestSummaryTab.tsx: a pull request's description, comments and
// checks are the app's, GitHub's Conversation page drawn there and read through `gh` (src/pullRequests/PullRequestGap.tsx).
import type { PullRequestDetailInput } from "@synara/contracts";

import { PullRequestGap } from "../../../../pullRequests/PullRequestGap";

export function PullRequestPageSummary({ detail }: { detail: PullRequestDetailInput & { url: string } }) {
  return <PullRequestGap tab="summary" detail={detail} />;
}
