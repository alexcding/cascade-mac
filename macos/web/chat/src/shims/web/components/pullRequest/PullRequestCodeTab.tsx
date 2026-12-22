// Shim of apps/web/src/components/pullRequest/PullRequestCodeTab.tsx: the Changes tab is GitHub's own
// "Files changed" page, where a pull request is reviewed (src/pullRequests/GitHubGap.tsx).
import type { PullRequestDetail, PullRequestDetailInput } from "@synara/contracts";

import { GitHubGap } from "../../../../pullRequests/GitHubGap";

export function PullRequestCodeTab({ detail }: { input: PullRequestDetailInput; detail: PullRequestDetail }) {
  return <GitHubGap tab="changes" detail={detail} />;
}

export default PullRequestCodeTab;
