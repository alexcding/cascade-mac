// The library reads a patch and then moves its rows about: it pairs changed lines by how alike
// they are, and slides an added or removed blank line up its run (realignChangeContent.js). A block
// is discarded by its place in git's order, so its rows have to stand where git put them.
import type { FileDiffMetadata } from "@pierre/diffs/react";

import type { DiffFile } from "./parse";

type Content = FileDiffMetadata["hunks"][number]["hunkContent"][number];

/** The file with its rows in git's order; null when the library did not read what we read. */
export function inGitOrder(diff: FileDiffMetadata, file: DiffFile): FileDiffMetadata | null {
  if (diff.hunks.length !== file.hunks.length) return null;
  const hunks: FileDiffMetadata["hunks"] = [];
  for (const [index, hunk] of diff.hunks.entries()) {
    const lines = file.hunks[index]?.lines ?? [];
    const first = lines[0];
    const oldFirst = lines.find((line) => line.oldNo)?.oldNo;
    const newFirst = lines.find((line) => line.newNo)?.newNo;
    if (!first || (oldFirst ?? hunk.deletionStart) !== hunk.deletionStart || (newFirst ?? hunk.additionStart) !== hunk.additionStart) return null;
    const hunkContent: Content[] = [];
    let deletionLineIndex = hunk.deletionLineIndex, additionLineIndex = hunk.additionLineIndex;
    let before = "";
    for (const { t } of lines) {
      let content = hunkContent.at(-1);
      if (t === " ") {
        if (content?.type !== "context") hunkContent.push((content = { type: "context", lines: 0, deletionLineIndex, additionLineIndex }));
        content.lines++;
        deletionLineIndex++;
        additionLineIndex++;
      } else {
        // The library draws a change's deletions before its additions.
        if (content?.type !== "change" || (t === "-" && before === "+")) {
          hunkContent.push((content = { type: "change", deletions: 0, additions: 0, deletionLineIndex, additionLineIndex }));
        }
        if (t === "-") { content.deletions++; deletionLineIndex++; } else { content.additions++; additionLineIndex++; }
      }
      before = t;
    }
    const count = (kind: string) => lines.filter((line) => line.t === kind).length;
    if (count("-") !== hunk.deletionLines || count("+") !== hunk.additionLines) return null;
    if (count(" ") !== hunk.hunkContent.reduce((sum, content) => sum + (content.type === "context" ? content.lines : 0), 0)) return null;
    hunks.push({ ...hunk, hunkContent });
  }
  return { ...diff, hunks };
}
