// Where the app shows an open pull request: GitHub's Conversation in Summary and its Files changed in Changes, both
// drawn in the app and read through `gh`, in a view under this page, which draws no ground there. The tab is a gap, and the app is told where it is and whether something is open over it (bridge.ts, `gap`;
// macos/Scenes/PullRequests/PullRequestsViewModel.swift).
import type { PullRequestDetailInput } from "@synara/contracts";
import { useQueryClient } from "@tanstack/react-query";
import { useLayoutEffect, useRef } from "react";

import { pullRequestQueryKeys } from "~/lib/pullRequestReactQuery";

import { emit, type PullRequestTab } from "../bridge";

/** What opens over the tab and takes the clicks while it is up. */
const OVER = ["menu", "popover", "select", "combobox", "autocomplete", "dialog", "alert-dialog", "command-dialog"]
  .map((name) => `[data-slot="${name}-popup"]`)
  .join(",");

/** The gap on the page now. One often takes another's place, a tab for a tab, and is then no leaving. */
let shown: { tab: PullRequestTab; url: string } | null = null;

export function PullRequestGap({ tab, detail }: { tab: PullRequestTab; detail: PullRequestDetailInput & { url: string } }) {
  const gap = useRef<HTMLDivElement>(null);
  const queryClient = useQueryClient();
  const { url, projectId, repository, number } = detail;

  useLayoutEffect(() => {
    const element = gap.current;
    if (!element) return;
    const self = (shown = { tab, url });
    let told = "";
    const tell = () => {
      const { x, y, width, height } = element.getBoundingClientRect();
      const place = { tab, url, projectId, repository, number, x, y, width, height, covered: document.querySelector(OVER) !== null };
      const now = JSON.stringify(place);
      if (now === told) return;
      told = now;
      emit("gap", place);
    };
    const size = new ResizeObserver(tell);
    size.observe(element);
    const over = new MutationObserver(tell);
    over.observe(document.body, { childList: true, subtree: true });
    window.addEventListener("resize", tell);
    tell();
    return () => {
      size.disconnect();
      over.disconnect();
      window.removeEventListener("resize", tell);
      if (shown === self) shown = null;
      setTimeout(() => {
        if (!shown) emit("gap", {});
        if (shown?.tab === tab && shown.url === url) return;
        // What was done there shows in the title and the buttons over it once the tab is left.
        void queryClient.invalidateQueries({ queryKey: pullRequestQueryKeys.detail({ projectId, repository, number }), exact: true });
      });
    };
  }, [number, projectId, queryClient, repository, tab, url]);

  return <div ref={gap} data-pull-request-gap={tab} className="h-full" />;
}
