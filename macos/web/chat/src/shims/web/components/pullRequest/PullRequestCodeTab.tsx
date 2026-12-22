// Shim of apps/web/src/components/pullRequest/PullRequestCodeTab.tsx: the Changes tab is GitHub's own
// "Files changed" page, where a pull request is reviewed (src/pullRequests/GitHubGap.tsx). Signed out of
// GitHub's pages it is Synara's own, the diff `gh` gives.
import type { PullRequestDetail, PullRequestDetailInput } from "@synara/contracts";
import { lazy } from "react";

import { GitHubGap } from "../../../../pullRequests/GitHubGap";
import { useGitHubPages } from "../../../../pullRequests/gitHubPages";

const SynaraCodeTab = lazy(() => import("~original/components/pullRequest/PullRequestCodeTab"));

export function PullRequestCodeTab({ input, detail }: { input: PullRequestDetailInput; detail: PullRequestDetail }) {
  return useGitHubPages() ? <GitHubGap tab="changes" detail={detail} /> : <SynaraCodeTab input={input} detail={detail} />;
}

export default PullRequestCodeTab;
