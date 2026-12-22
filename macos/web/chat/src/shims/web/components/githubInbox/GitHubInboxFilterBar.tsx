// Shim of apps/web/src/components/githubInbox/GitHubInboxFilterBar.tsx: Synara's file, two changes.
//
// Cascade's page lists pull requests alone, and only those that involve the person. So Synara's
// All / PRs / Issues switch has nothing to pick, and in its place stand chips for how each involves
// them: all, created by them, assigned to them. What the chips say, Synara's filter
// menu and its removable chips no longer do. `kindCounts` and `onKindChange` are taken and not used.
// And it is laid out as Cascade's own pages are (AutomationView, ProjectsHomeView): no title, which is
// the toolbar's, the chips first, drawn as the Dashboard's tabs are (`cascade-tabs`, styles.css), and
// the search under them, at the pages' margins and sizes.
// Take the file again when the vendored one changes.
import { COARSE_HIT_AREA_TALL_CLASS_NAME, FOCUS_RING_CLASS_NAME } from "~/touchTargetStyles";
import type { GitHubInboxSort, ProjectId } from "@synara/contracts";
import { useQuery } from "@tanstack/react-query";
import type { ReactNode } from "react";

import type {
  GitHubInboxInvolvementFilter,
  GitHubInboxStateFilter,
} from "~/appSettings";
import {
  ComposerPickerMenuPopup,
  ComposerPickerMenuSubPopup,
} from "~/components/chat/ComposerPickerMenuPopup";
import { MENU_ICON_CLASS_NAME } from "~/components/chat/composerPickerStyles";
import { GitHubLabelDot } from "~/components/pullRequest/GitHubLabelChips";
import { Badge } from "~/components/ui/badge";
import { Button } from "~/components/ui/button";
import {
  Menu,
  MenuCheckboxItem,
  MenuGroup,
  MenuGroupLabel,
  MenuItem,
  MenuRadioGroup,
  MenuRadioItem,
  MenuSeparator,
  MenuSub,
  MenuSubTrigger,
  MenuTrigger,
} from "~/components/ui/menu";
import { SearchInput } from "~/components/ui/search-input";
import { useRadioGroupKeyboardNav } from "~/hooks/useRadioGroupKeyboardNav";
import {
  EllipsisIcon,
  FilterIcon,
  FoldersIcon,
  GitMergedSimpleIcon,
  IssueClosedIcon,
  IssueOpenedIcon,
  RefreshCwIcon,
  SortIcon,
  TagIcon,
  XIcon,
} from "~/lib/icons";
import { cn } from "~/lib/utils";
import {
  isGitHubInboxLabelSelected,
  selectVisibleInboxItems,
  toggleGitHubInboxLabel,
  type GitHubInboxFilters,
  type GitHubInboxKindCounts,
  type GitHubInboxLabelOption,
} from "~/components/githubInbox/githubInbox.logic";
import { useTranslation } from "~/i18n";
import { githubInboxListQueryOptions } from "~/lib/githubInboxQueryOptions";

const STATE_OPTIONS: ReadonlyArray<{
  value: GitHubInboxStateFilter;
  labelKey: string;
  icon: typeof IssueOpenedIcon;
}> = [
  { value: "open", labelKey: "onboarding:notification_open", icon: IssueOpenedIcon },
  { value: "closed", labelKey: "chat:closed", icon: IssueClosedIcon },
  { value: "merged", labelKey: "git:merged", icon: GitMergedSimpleIcon },
];

const SORT_OPTIONS: ReadonlyArray<{ value: GitHubInboxSort; labelKey: string }> = [
  { value: "created", labelKey: "git:newest" },
  { value: "updated", labelKey: "git:recentlyUpdated" },
];

/** The chips. "Involving me" is not one, as every pull request the page lists does, nor is a review
 *  request: the backend counts it as assigned (`pull_requests.rs`). */
const INVOLVEMENT_OPTIONS: ReadonlyArray<{
  value: GitHubInboxInvolvementFilter;
  labelKey: string;
}> = [
  { value: "everything", labelKey: "workspace:all" },
  { value: "authored", labelKey: "git:authoredByMe" },
  { value: "assigned", labelKey: "git:assignedToMe" },
];
const INVOLVEMENT_VALUES = INVOLVEMENT_OPTIONS.map((option) => option.value);

function InvolvementChips({
  filters,
  sort,
  query,
  onChange,
}: {
  filters: GitHubInboxFilters;
  sort: GitHubInboxSort;
  query: string;
  onChange: (involvement: GitHubInboxInvolvementFilter) => void;
}) {
  const { t } = useTranslation();
  // The list as GitHubInbox reads it, from the cache alone: this never asks for it.
  const { data } = useQuery({
    ...githubInboxListQueryOptions(filters.state === "open" ? "open" : "closed", sort),
    enabled: false,
  });
  const value = INVOLVEMENT_VALUES.includes(filters.involvement)
    ? filters.involvement
    : "everything";
  const chipProps = useRadioGroupKeyboardNav({
    values: INVOLVEMENT_VALUES,
    value,
    onValueChange: onChange,
  });
  return (
    <div
      role="radiogroup"
      aria-label={t("git:involvement")}
      className="cascade-tabs"
    >
      {INVOLVEMENT_OPTIONS.map((option) => {
        const active = option.value === value;
        const label = t(option.labelKey);
        const count =
          data &&
          selectVisibleInboxItems(
            data.items,
            { ...filters, involvement: option.value },
            { viewer: data.viewer, normalizedQuery: query.trim().toLowerCase() },
          ).length;
        return (
          <button
            key={option.value}
            type="button"
            role="radio"
            aria-checked={active}
            aria-label={
              count === undefined ? label : t("workspace:symbol2", { value0: label, value1: count })
            }
            className={cn(
              FOCUS_RING_CLASS_NAME,
              COARSE_HIT_AREA_TALL_CLASS_NAME,
            )}
            onClick={() => onChange(option.value)}
            {...chipProps(option.value)}
          >
            {label}
            {count === undefined ? null : (
              <span>{count}</span>
            )}
          </button>
        );
      })}
    </div>
  );
}

function ActiveFilterChip({
  label,
  icon,
  onRemove,
}: {
  label: string;
  icon?: ReactNode;
  onRemove: () => void;
}) {
  const { t } = useTranslation();

  return (
    <Badge variant="info" className="max-w-full min-w-0 rounded-full pr-0.5 pl-1.5 font-normal">
      {icon}
      <span className="min-w-0 truncate">{label}</span>
      <button
        type="button"
        aria-label={t("git:removeFilter", { value0: label })}
        className="flex size-4 shrink-0 items-center justify-center rounded-full hover:bg-info/16 focus-visible:outline-none focus-visible:ring-1 focus-visible:ring-ring"
        onClick={onRemove}
      >
        <XIcon aria-hidden className="size-2.5" />
      </button>
    </Badge>
  );
}

export function GitHubInboxFilterBar({
  filters,
  sort,
  onSortChange,
  query,
  projectOptions,
  labelOptions,
  refreshing,
  refreshBlockedReason,
  onQueryChange,
  onStateChange,
  onInvolvementChange,
  onProjectIdsChange,
  onLabelsChange,
  onClearFilters,
  onRefresh,
  onPasteReference,
}: {
  filters: GitHubInboxFilters;
  sort: GitHubInboxSort;
  onSortChange: (sort: GitHubInboxSort) => void;
  query: string;
  kindCounts: GitHubInboxKindCounts | null;
  projectOptions: ReadonlyArray<{ id: ProjectId; name: string }>;
  labelOptions: ReadonlyArray<GitHubInboxLabelOption>;
  refreshing: boolean;
  refreshBlockedReason: string | null;
  onQueryChange: (query: string) => void;
  onKindChange: (kind: GitHubInboxFilters["kind"]) => void;
  onStateChange: (state: GitHubInboxStateFilter) => void;
  onInvolvementChange: (involvement: GitHubInboxInvolvementFilter) => void;
  onProjectIdsChange: (projectIds: ProjectId[]) => void;
  onLabelsChange: (labels: string[]) => void;
  onClearFilters: () => void;
  onRefresh: () => void;
  onPasteReference: (text: string) => boolean;
}) {
  const { t } = useTranslation();

  const sortLabel = t(
    (SORT_OPTIONS.find((option) => option.value === sort) ?? SORT_OPTIONS[0]!).labelKey,
  );
  const selectedProjectIds = new Set(filters.projectIds);
  const toggleProject = (projectId: ProjectId) =>
    onProjectIdsChange(
      filters.projectIds.includes(projectId)
        ? filters.projectIds.filter((id) => id !== projectId)
        : [...filters.projectIds, projectId],
    );
  const menuFilterCount =
    (filters.state !== "open" ? 1 : 0) +
    (filters.projectIds.length > 0 ? 1 : 0) +
    (filters.labels.length > 0 ? 1 : 0);
  const labelColor = (name: string) => labelOptions.find((option) => option.name === name)?.color;

  return (
    // The page's name is in the window's toolbar, as every page's is; here it is only said.
    <div className="flex flex-col gap-3 pt-3 pr-4 pb-2 pl-7">
      <h1 className="sr-only">{t("workspace:codeReview")}</h1>
      <InvolvementChips
        filters={filters}
        sort={sort}
        query={query}
        onChange={onInvolvementChange}
      />
      <div className="flex items-center gap-1">
        <SearchInput
          className="min-h-[34px] rounded-lg sm:min-h-[34px]"
          placeholder={t("git:searchOrPasteAPRLink")}
          aria-label={t("git:searchPullRequestsAndIssues")}
          value={query}
          onChange={(event) => onQueryChange(event.target.value)}
          onPaste={(event) => {
            if (onPasteReference(event.clipboardData.getData("text"))) event.preventDefault();
          }}
        />
        <Menu>
          <MenuTrigger
            render={
              <Button
                variant="ghost"
                size="icon-xs"
                aria-label={t("git:sort", { value0: sortLabel })}
                title={t("git:sort", { value0: sortLabel })}
              />
            }
          >
            <SortIcon className="size-3.5" />
          </MenuTrigger>
          <ComposerPickerMenuPopup align="end" className="min-w-44">
            <MenuGroup>
              <MenuGroupLabel>{t("git:sortBy")}</MenuGroupLabel>
              <MenuRadioGroup
                value={sort}
                onValueChange={(value) => onSortChange(value as GitHubInboxSort)}
              >
                {SORT_OPTIONS.map((option) => (
                  <MenuRadioItem key={option.value} value={option.value}>
                    {t(option.labelKey)}
                  </MenuRadioItem>
                ))}
              </MenuRadioGroup>
            </MenuGroup>
          </ComposerPickerMenuPopup>
        </Menu>
        <Menu>
          <MenuTrigger
            render={
              <Button
                variant="ghost"
                size="icon-xs"
                aria-label={
                  menuFilterCount > 0
                    ? t("git:filterActive", { value0: menuFilterCount })
                    : t("git:filter")
                }
                title={t("git:filter")}
                className={cn("relative", menuFilterCount > 0 && "text-[var(--color-text-accent)]")}
              />
            }
          >
            <FilterIcon className="size-3.5" />
            {menuFilterCount > 0 ? (
              <span
                aria-hidden
                className="absolute top-0.5 right-0.5 size-1.5 rounded-full bg-[var(--color-text-accent)]"
              />
            ) : null}
          </MenuTrigger>
          <ComposerPickerMenuPopup align="end" className="min-w-48">
            <MenuGroup>
              <MenuGroupLabel>{t("chat:detail_status")}</MenuGroupLabel>
              <MenuRadioGroup
                value={filters.state}
                onValueChange={(value) => onStateChange(value as GitHubInboxStateFilter)}
              >
                {STATE_OPTIONS.map((option) => (
                  <MenuRadioItem key={option.value} value={option.value}>
                    <option.icon aria-hidden className={MENU_ICON_CLASS_NAME} />
                    {option.value === "open" ? t("git:openItems") : t(option.labelKey)}
                  </MenuRadioItem>
                ))}
              </MenuRadioGroup>
            </MenuGroup>
            <MenuSeparator />
            <MenuSub>
              <MenuSubTrigger>
                <FoldersIcon aria-hidden className={MENU_ICON_CLASS_NAME} />
                {t("workspace:sections_projects")}
                {filters.projectIds.length > 0 ? (
                  <span className="ml-auto tabular-nums text-muted-foreground">
                    {filters.projectIds.length}
                  </span>
                ) : null}
              </MenuSubTrigger>
              <ComposerPickerMenuSubPopup className="max-h-80 min-w-48 overflow-y-auto">
                {projectOptions.length === 0 ? (
                  <MenuItem disabled>{t("git:noProjects")}</MenuItem>
                ) : (
                  projectOptions.map((option) => (
                    <MenuCheckboxItem
                      key={option.id}
                      checked={selectedProjectIds.has(option.id)}
                      onCheckedChange={() => toggleProject(option.id)}
                    >
                      <span className="min-w-0 truncate">{option.name}</span>
                    </MenuCheckboxItem>
                  ))
                )}
              </ComposerPickerMenuSubPopup>
            </MenuSub>
            <MenuSub>
              <MenuSubTrigger>
                <TagIcon aria-hidden className={MENU_ICON_CLASS_NAME} />
                {t("git:labels")}
                {filters.labels.length > 0 ? (
                  <span className="ml-auto tabular-nums text-muted-foreground">
                    {filters.labels.length}
                  </span>
                ) : null}
              </MenuSubTrigger>
              <ComposerPickerMenuSubPopup className="max-h-80 min-w-52 overflow-y-auto">
                {labelOptions.length === 0 ? (
                  <MenuItem disabled>{t("git:noLabelsInThisView")}</MenuItem>
                ) : (
                  labelOptions.map((option) => (
                    <MenuCheckboxItem
                      key={option.name}
                      checked={isGitHubInboxLabelSelected(filters.labels, option.name)}
                      onCheckedChange={() =>
                        onLabelsChange(toggleGitHubInboxLabel(filters.labels, option.name))
                      }
                    >
                      <span className="flex min-w-0 items-center gap-2">
                        <GitHubLabelDot color={option.color} className="size-2" />
                        <span className="min-w-0 truncate">{option.name}</span>
                        <span className="ml-auto shrink-0 tabular-nums text-muted-foreground">
                          {option.count}
                        </span>
                      </span>
                    </MenuCheckboxItem>
                  ))
                )}
              </ComposerPickerMenuSubPopup>
            </MenuSub>
            {menuFilterCount > 0 ? (
              <>
                <MenuSeparator />
                <MenuItem onClick={onClearFilters}>{t("git:clearFilters")}</MenuItem>
              </>
            ) : null}
          </ComposerPickerMenuPopup>
        </Menu>
        <Menu>
          <MenuTrigger
            render={
              <Button
                variant="ghost"
                size="icon-xs"
                aria-label={t("git:moreCodeReviewActions")}
                title={t("common:more")}
              />
            }
          >
            <EllipsisIcon className="size-3.5" />
          </MenuTrigger>
          <ComposerPickerMenuPopup align="end" className="min-w-44">
            <MenuItem
              disabled={refreshBlockedReason !== null}
              title={refreshBlockedReason ?? undefined}
              onClick={onRefresh}
            >
              <RefreshCwIcon
                aria-hidden
                className={cn(MENU_ICON_CLASS_NAME, refreshing && "animate-spin")}
              />
              {refreshing ? t("git:refreshing") : t("chat:list_refreshAriaLabel")}
            </MenuItem>
            {menuFilterCount > 0 ? (
              <MenuItem onClick={onClearFilters}>{t("git:clearFilters")}</MenuItem>
            ) : null}
          </ComposerPickerMenuPopup>
        </Menu>
      </div>
      {menuFilterCount > 0 ? (
        <div className="flex flex-wrap items-center gap-1" aria-label={t("git:activeFilters")}>
          {filters.state !== "open" ? (
            <ActiveFilterChip
              label={filters.state === "merged" ? t("git:merged") : t("chat:closed")}
              onRemove={() => onStateChange("open")}
            />
          ) : null}
          {filters.projectIds.map((projectId) => (
            <ActiveFilterChip
              key={projectId}
              label={
                projectOptions.find((option) => option.id === projectId)?.name ??
                t("chat:detail_project")
              }
              onRemove={() => toggleProject(projectId)}
            />
          ))}
          {filters.labels.map((label) => (
            <ActiveFilterChip
              key={label}
              label={label}
              icon={<GitHubLabelDot color={labelColor(label)} className="size-2" />}
              onRemove={() => onLabelsChange(toggleGitHubInboxLabel(filters.labels, label))}
            />
          ))}
          <button
            type="button"
            className="h-5 rounded-full px-1.5 text-ui-xs text-muted-foreground hover:text-foreground focus-visible:outline-none focus-visible:ring-1 focus-visible:ring-ring"
            onClick={onClearFilters}
          >
            {t("chat:clear")}
          </button>
        </div>
      ) : null}
    </div>
  );
}
