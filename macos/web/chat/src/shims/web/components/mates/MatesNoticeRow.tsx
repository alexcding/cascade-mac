// Shim of apps/web/src/components/mates/MatesNoticeRow.tsx.
//
// The transcript rows of Synara 2.6.0's mates (its long-lived assistants with a hub of their own).
// Cascade has none: no thread is a mate's and no activity is a mates notice, so MessagesTimeline
// never asks for a row, and these draw nothing. The original would pull the mates' own chat (its
// cards, mascots and styles) into the page. Same exports.
export function MatesNoticeRow(_props: object) {
  return null;
}

export function MatesMessageFromRow(_props: object) {
  return null;
}

export function MatesHubBriefRow(_props: object) {
  return null;
}
