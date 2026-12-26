// Entry of the Pull Requests page (PullRequestsPage.html): Synara's own code review page, on the
// pull requests of Cascade's projects. Native pushes the context (light or dark, whether someone
// is looking, the projects) and `pullRequests` notes; the page asks for the list, one pull
// request's detail and diff, and its actions, through the bridge (bridge.ts, SYNARA.md "The Pull
// Requests page"). Synara's route around GitHubInbox is not used: it adds the side chat's dock.
import "../storage";
import "../bridge";
import { QueryClient, QueryClientProvider, focusManager } from "@tanstack/react-query";
import { ProjectId } from "@synara/contracts";
import { StrictMode, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";

import { useAppSettings } from "~/appSettings";
import { GitHubInbox } from "~/components/githubInbox/GitHubInbox";
import {
  CLEARED_GITHUB_INBOX_FILTER_SEARCH,
  CLEARED_GITHUB_INBOX_FILTER_SETTINGS,
  CLEARED_GITHUB_INBOX_SELECTION,
  mergeGitHubInboxSearch,
  type GitHubInboxSearch,
} from "~/components/githubInbox/githubInbox.logic";
import { AnchoredToastProvider, ToastProvider } from "~/components/ui/toast";
import { useAppDensity } from "~/hooks/useAppDensity";
import { useIsMobile } from "~/hooks/useMediaQuery";
import { useAppTypography } from "~/hooks/useAppTypography";
import { useNativeFontSmoothing } from "~/hooks/useNativeFontSmoothing";
import { useTheme } from "~/hooks/useTheme";
import { i18n } from "~/i18n";
import { githubInboxQueryKeys } from "~/lib/githubInboxQueryOptions";
import { pullRequestQueryKeys } from "~/lib/pullRequestReactQuery";
import { useStore } from "~/store";

import { emit, latestPush, onPush, reportError, type PullRequestsContext, type PullRequestsNote } from "../bridge";
import { OpenPullRequest } from "./openPullRequest";
import { asEcho } from "./reading";

// Pull requests only: Synara's page lists issues beside them, and is worded for both.
i18n.addResources("en", "workspace", { codeReview: "Pull Requests" });
i18n.addResources("en", "git", {
  codeReviewList: "Pull request list",
  loadingCodeReview: "Loading pull requests",
  resizeCodeReviewList: "Resize pull request list",
  moreCodeReviewActions: "More pull request actions",
  couldNotRefreshCodeReview: "Could not refresh pull requests",
  codeReviewCouldNotBeRefreshed: "Pull requests could not be refreshed.",
  selectAPullRequestOrIssue: "Select a pull request",
  noFound: "No pull requests found",
  areUnavailable: "Pull requests are unavailable",
  searchPullRequestsAndIssues: "Search pull requests",
  codeReviewListsPullRequestsAndIssuesFromThe: "This page lists pull requests from the GitHub repositories of your projects.",
});

const queryClient = new QueryClient({
  defaultOptions: { queries: { retry: false }, mutations: { retry: false } },
});

// Synara polls while its window is visible. The app knows more: whether it is in front and the
// page on screen. Nothing is read while nobody is looking.
focusManager.setFocused(false);

function subscribeContext(listener: () => void) {
  return onPush("context", listener);
}
function readContext() {
  return latestPush<PullRequestsContext>("context") ?? null;
}

/** What Synara's root route sets up for every screen: theme and type scale, as the chat page does. */
function Appearance({ context }: { context: PullRequestsContext }) {
  const { setTheme, themeState, updateThemePack } = useTheme();
  useAppTypography();
  useAppDensity();
  useNativeFontSmoothing();
  const variant = context.appearance === "dark" ? "dark" : "light";
  useEffect(() => {
    setTheme(variant);
  }, [variant, setTheme]);
  const surface = themeState.chromeThemes[variant].surface;
  useEffect(() => {
    if (context.surface && context.surface.toLowerCase() !== surface) {
      updateThemePack(variant, { surface: context.surface });
    }
  }, [context.surface, surface, variant, updateThemePack]);
  useEffect(() => {
    if (context.locale) document.documentElement.lang = context.locale;
  }, [context.locale]);
  return null;
}

/** Synara's page reads the projects from its store; they come from the context. */
function adoptProjects(projects: PullRequestsContext["projects"]): void {
  const state = useStore.getState();
  const wanted = new Set(projects.map((project) => project.id));
  const now = new Date().toISOString();
  for (const project of projects) {
    state.applyShellEvent({
      kind: "project-upserted",
      sequence: 0,
      project: {
        id: ProjectId.makeUnsafe(project.id),
        kind: "project",
        title: project.name,
        workspaceRoot: project.cwd || "/",
        defaultModelSelection: null,
        scripts: [],
        isPinned: false,
        spaceId: null,
        createdAt: now,
        updatedAt: now,
      },
    });
  }
  for (const project of useStore.getState().projects) {
    if (!wanted.has(project.id)) {
      useStore.getState().applyShellEvent({ kind: "project-removed", sequence: 0, projectId: project.id });
    }
  }
}

function Inbox() {
  const [search, setSearch] = useState<GitHubInboxSearch>({});
  const { settings, updateSettings } = useAppSettings();
  // Narrow, an open pull request stands in place of the list.
  const oneColumn = useIsMobile();
  // The app's tabs show the choice kept here. One they do not offer, saved before they were there,
  // would filter the list unseen.
  const involvement = settings.githubInboxInvolvement;
  useEffect(() => {
    if (involvement === "everything" || involvement === "authored" || involvement === "assigned") {
      emit("involvement", { involvement });
      return;
    }
    updateSettings({ githubInboxInvolvement: involvement === "reviewRequested" ? "assigned" : "everything" });
  }, [involvement, updateSettings]);
  useEffect(
    () =>
      onPush<PullRequestsNote>("pullRequests", (note) => {
        if (note.kind === "show") {
          // A Dashboard total was clicked: those pull requests, whatever was filtered before.
          updateSettings({
            ...CLEARED_GITHUB_INBOX_FILTER_SETTINGS,
            githubInboxInvolvement: note.involvement,
            githubInboxProjectIds: note.projectId ? [note.projectId] : [],
          });
          setSearch((previous) =>
            mergeGitHubInboxSearch(previous, { ...CLEARED_GITHUB_INBOX_FILTER_SEARCH, ...CLEARED_GITHUB_INBOX_SELECTION }),
          );
          return;
        }
        if (note.kind === "involve") {
          updateSettings({ githubInboxInvolvement: note.involvement });
          if (oneColumn) setSearch((previous) => mergeGitHubInboxSearch(previous, CLEARED_GITHUB_INBOX_SELECTION));
          return;
        }
        if (note.kind === "tab") return;
        if (note.kind === "open" || note.kind === "changed") {
          const place = { projectId: ProjectId.makeUnsafe(note.projectId), repository: note.repository, number: note.number };
          if (note.kind === "changed") void queryClient.invalidateQueries({ queryKey: pullRequestQueryKeys.detail(place), exact: true });
          else setSearch((previous) => mergeGitHubInboxSearch(previous, { selectedProjectId: place.projectId, selectedRepo: place.repository, number: place.number }));
          return;
        }
        const read = () => queryClient.invalidateQueries({ queryKey: githubInboxQueryKeys.all });
        void (note.kind === "synced" ? asEcho(read) : read());
      }),
    [oneColumn, updateSettings],
  );
  // The app's tabs stand over the list's column (styles.css leaves the room), and go with it.
  const reading = search.number !== undefined;
  useEffect(() => {
    const list = document.querySelector(".\\@container\\/list")?.closest("section");
    if (!list) return emit("list", { width: 0 });
    const tell = () => emit("list", { width: list.getBoundingClientRect().width });
    const size = new ResizeObserver(tell);
    size.observe(list);
    tell();
    return () => size.disconnect();
  }, [oneColumn, reading]);
  const { selectedProjectId, selectedRepo, number } = search;
  const open = useMemo(
    () => (selectedProjectId && selectedRepo && number !== undefined ? { projectId: selectedProjectId, repository: selectedRepo, number } : null),
    [number, selectedProjectId, selectedRepo],
  );
  return (
    <OpenPullRequest value={open}>
      <GitHubInbox search={search} onSearchChange={(patch) => setSearch((previous) => mergeGitHubInboxSearch(previous, patch))} />
    </OpenPullRequest>
  );
}

function Page() {
  const context = useSyncExternalStore(subscribeContext, readContext, readContext);
  const projects = context?.projects;
  const active = context?.active === true;
  useEffect(() => {
    if (projects) adoptProjects(projects);
  }, [projects]);
  useEffect(() => focusManager.setFocused(active), [active]);
  if (!context) return null;
  return (
    <div className="cascade-pull-requests flex min-h-0 min-w-0 flex-1 flex-col">
      <Appearance context={context} />
      <Inbox />
    </div>
  );
}

try {
  const root = document.getElementById("chat");
  if (!root) throw new Error("The Pull Requests page has no #chat element.");
  createRoot(root).render(
    <StrictMode>
      <QueryClientProvider client={queryClient}>
        <ToastProvider position="top-center">
          <AnchoredToastProvider>
            <Page />
          </AnchoredToastProvider>
        </ToastProvider>
      </QueryClientProvider>
    </StrictMode>,
  );
  emit("ready");
} catch (error) {
  reportError(error);
}
