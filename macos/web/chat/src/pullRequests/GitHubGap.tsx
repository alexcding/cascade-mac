// Where the app shows one of GitHub's own pages of a pull request, in Summary and in Changes. GitHub lets
// no page frame it, so it is a web view of the app's under this page, which draws no ground there: the tab
// is a gap, and the app is told where it is and whether something is open over it (bridge.ts, `gap`;
// macos/Scenes/PullRequests/PullRequestsViewModel.swift).
import type { PullRequestDetail } from "@synara/contracts";
import { useQueryClient } from "@tanstack/react-query";
import { useLayoutEffect, useRef } from "react";

import { pullRequestQueryKeys } from "~/lib/pullRequestReactQuery";

import { emit, type PullRequestTab } from "../bridge";

/** What opens over the tab and takes the clicks while it is up. */
const OVER = ["menu", "popover", "select", "combobox", "autocomplete", "dialog", "alert-dialog", "command-dialog"]
  .map((name) => `[data-slot="${name}-popup"]`)
  .join(",");

export function GitHubGap({ tab, detail }: { tab: PullRequestTab; detail: PullRequestDetail }) {
  const gap = useRef<HTMLDivElement>(null);
  const queryClient = useQueryClient();
  const { url, projectId, repository, number } = detail;

  useLayoutEffect(() => {
    const element = gap.current;
    if (!element) return;
    let told = "";
    const tell = () => {
      const { x, y, width, height } = element.getBoundingClientRect();
      const place = { tab, url, x, y, width, height, covered: document.querySelector(OVER) !== null };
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
      emit("gap", {});
    };
  }, [tab, url]);

  // What was done on GitHub's page shows in the title and the buttons over it once the tab is left.
  useLayoutEffect(
    () => () => {
      void queryClient.invalidateQueries({ queryKey: pullRequestQueryKeys.detail({ projectId, repository, number }), exact: true });
    },
    [number, projectId, queryClient, repository],
  );

  return <div ref={gap} data-github-gap={tab} className="h-full" />;
}
