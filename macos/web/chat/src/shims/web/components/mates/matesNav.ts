// Shim of apps/web/src/components/mates/matesNav.ts.
//
// Synara navigates to a mate's page from a mention of it. Cascade has no mates (see
// MatesNoticeRow's shim) and the page no router, so there is nowhere to go. The original would pull
// Synara's sidebar into the page. Same exports.
const nowhere = () => {};

export function useOpenMate(): (mate: unknown) => void {
  return nowhere;
}

export function useOpenTask(): (threadId: unknown) => void {
  return nowhere;
}
