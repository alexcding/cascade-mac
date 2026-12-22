// Shim of apps/web/src/components/githubInbox/githubInbox.logic.ts: Synara's module, two of its
// exports changed. How a pull request involves the person is the app's tab here (PullRequestsView),
// not one of the page's filters: an empty tab offers no "Clear filters" on its account, and clearing
// the filters leaves the tab as it is.
import {
  CLEARED_GITHUB_INBOX_FILTER_SETTINGS as SYNARA_CLEARED,
  countActiveGitHubInboxFilters as synaraCount,
  type GitHubInboxFilters,
} from "~original/components/githubInbox/githubInbox.logic";

export * from "~original/components/githubInbox/githubInbox.logic";

const { githubInboxInvolvement: _tab, ...cleared } = SYNARA_CLEARED;
export const CLEARED_GITHUB_INBOX_FILTER_SETTINGS = cleared;

export function countActiveGitHubInboxFilters(filters: GitHubInboxFilters, query: string): number {
  return synaraCount({ ...filters, involvement: "everything" }, query);
}
