// Shim of apps/web/src/components/pullRequest/PullRequestCodeTab.tsx: the Changes tab is the app's, GitHub's
// "Files changed" drawn there and read through `gh` (src/pullRequests/PullRequestGap.tsx).
import type { PullRequestDetail, PullRequestDetailInput } from "@synara/contracts";

import { PullRequestGap } from "../../../../pullRequests/PullRequestGap";

export function PullRequestCodeTab({ detail }: { input: PullRequestDetailInput; detail: PullRequestDetail }) {
  return <PullRequestGap tab="changes" detail={detail} />;
}

export default PullRequestCodeTab;
