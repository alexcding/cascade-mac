// Shim of apps/web/src/components/pullRequest/PullRequestMarkdown.tsx: Synara's, given each picture as a
// link to it. This page loads nothing from the network, and a private repository's pictures need a sign-in
// it has not; GitHub's own pages show them.
import type { ComponentProps } from "react";

import { PullRequestMarkdown as SynaraMarkdown } from "~original/components/pullRequest/PullRequestMarkdown";

const CODE = /(```[\s\S]*?```|~~~[\s\S]*?~~~|`[^`\n]*`)/;
const named = (name: string | undefined) => `Picture${name?.trim() ? `: ${name.trim()}` : ""}`;
const link = (name: string | undefined, url: string) => `[${named(name)}](${url})`;
/** A reference's name, as Markdown compares them. */
const label = (text: string) => text.trim().replace(/\s+/g, " ").toLowerCase();

export function picturesAsLinks(markdown: string): string {
  const parts = markdown.split(CODE);
  // Addresses written apart from the pictures: `![before][shot]`, with `[shot]: https://…` elsewhere.
  const addresses = new Set<string>();
  for (const [index, part] of parts.entries()) {
    if (index % 2 === 0) for (const [, name] of part.matchAll(/^ {0,3}\[([^\]]+)\]:\s*\S/gm)) addresses.add(label(name!));
  }
  return parts
    .map((part, index) =>
      index % 2 === 1
        ? part
        : part
            // A picture that is itself a link, as a badge is, leaves its name in the link.
            .replace(/\[!\[([^\]]*)\](?:\([^)]*\)|\[[^\]]*\])\](?=[([])/g, (_, name: string) => `[${name.trim() || "Picture"}]`)
            .replace(/!\[([^\]]*)\]\(\s*<?([^\s)>]+)>?[^)]*\)/g, (_, name: string, url: string) => link(name, url))
            .replace(/!\[([^\]]*)\](?:\[([^\]]*)\])?(?!\()/g, (whole, name: string, reference?: string) =>
              addresses.has(label(reference || name)) ? `[${named(name)}][${reference || name}]` : whole,
            )
            .replace(/<img\b[^>]*>/gi, (tag) => {
              const read = (name: string) => new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`, "i").exec(tag);
              const src = read("src"), alt = read("alt");
              const url = src?.[1] ?? src?.[2];
              return url ? link(alt?.[1] ?? alt?.[2], url) : "";
            }),
    )
    .join("");
}

export function PullRequestMarkdown(props: ComponentProps<typeof SynaraMarkdown>) {
  return <SynaraMarkdown {...props} text={picturesAsLinks(props.text)} />;
}
