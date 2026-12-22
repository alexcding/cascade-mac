// Entry of the Changes page (DiffPage.html): the working changes, or one commit's patch, drawn by
// the library Synara draws its diffs with (@pierre/diffs), in Synara's own styling, file header
// and worker pool. Synara's `FileDiffCard` takes no per-line parts, so the file is drawn here
// (`FileCard`) with that card's options and two things more: each block of changes has a Discard
// button, and a line number opens the file there.
//
// The page only draws what its native owner (DiffViewModel) hands it, and has no network
// (CSP connect-src 'none'). Native calls window.nativeDiff { render, reveal, setTheme, setFont };
// the page posts { type } messages to the `diff` handler: ready, files, open, discard.
import "../storage";
import { FileDiff, type DiffLineAnnotation, type FileDiffMetadata, type FileDiffProps, type SelectedLineRange } from "@pierre/diffs/react";
import { parsePatchFiles } from "@pierre/diffs";
import { StrictMode, memo, useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";

import { DiffWorkerPoolProvider } from "~/components/DiffWorkerPoolProvider";
import { FileDiffHeader } from "~/components/chat/FileDiffHeader";
import { FileDiffSurface } from "~/components/chat/FileDiffView";
import { useTheme } from "~/hooks/useTheme";
import { buildDiffPanelUnsafeCSS, buildPatchCacheKey, resolveDiffThemeName } from "~/lib/diffRendering";
import { ChevronDownIcon } from "~/lib/icons";

import { inGitOrder } from "./gitOrder";
import { blocksOf, parseDiff, splitPatch, type DiffBlock, type DiffFile, type DiffLine } from "./parse";

// Only the rows on screen are drawn, but every file is a card of its own.
const MAX_FILES = 500;
const MAX_UNTRACKED = 200;
/** The app's pane colours (Theme/), which the page stands on. */
const SURFACE = { light: "#ffffff", dark: "#1e1e1e" } as const;
const CODE_FONT_FALLBACK = '"SF Mono", Menlo, Monaco, monospace';

type Labels = Record<string, string>;
interface Snapshot {
  diff: string;
  untracked?: string[];
  revision?: string | null;
  fileLinks?: boolean;
  labels?: Labels;
  language?: string;
}
interface ShownFile {
  /** Its place in the patch: what `reveal` and `discard` name it by. */
  index: number;
  /** What it goes by from one refresh to the next. git lists a file whose type changed twice. */
  key: string;
  path: string;
  file: DiffFile;
  /** The library's reading of the file; null when there are no lines to draw. */
  diff: FileDiffMetadata | null;
  header: FileDiffMetadata;
  blocks: DiffBlock[];
}
interface Shown {
  files: ShownFile[];
  more: number;
  untracked: string[];
  moreUntracked: number;
  /** Set for the working changes, whose blocks can be discarded; null for a commit's patch. */
  revision: string | null;
  fileLinks: boolean;
  labels: Labels;
  /** Counts the documents shown: a refresh of the working changes is the same one. */
  document: number;
}
interface Reveal {
  kind: string;
  index: number;
}

const post = (body: Record<string, unknown>) =>
  (window.webkit?.messageHandlers as { diff?: { postMessage: (body: unknown) => void } } | undefined)?.diff?.postMessage(body);

/** A small store React reads: what is shown, and the theme asked for. */
function cell<T>(value: T) {
  const listeners = new Set<() => void>();
  return {
    get: () => value,
    set(next: T) {
      value = next;
      for (const listener of listeners) listener();
    },
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}
const shownCell = cell<Shown | null>(null);
const themeCell = cell<"system" | "light" | "dark">("system");
let previous: string | null = null;
let reveal: (target: Reveal) => void = () => {};

/** Files read before, by their patch: a refresh draws again only what changed. */
let read = new Map<string, ShownFile>();

function readFile(patch: string, file: DiffFile, index: number, key: string): ShownFile {
  const path = file.newPath || file.oldPath;
  const before = read.get(patch);
  if (before) return before.index === index && before.key === key ? before : { ...before, index, key };
  let diff: FileDiffMetadata | null = null;
  if (!file.binary && file.hunks.length) {
    try {
      const [parsed, ...others] = parsePatchFiles(patch, buildPatchCacheKey(patch, "working-diff")).flatMap((each) => each.files);
      diff = parsed && !others.length ? inGitOrder(parsed, file) : null;
    } catch {
      diff = null;
    }
  }
  // git quotes a path outside ASCII; ours is read back, the library's is not.
  const names = { name: path, ...(file.status === "renamed" ? { prevName: file.oldPath } : {}) };
  if (diff) diff = { ...diff, ...names };
  const header = diff ?? ({
    ...names,
    type: file.status === "renamed" ? "rename-pure" : file.status === "added" ? "new" : file.status === "deleted" ? "deleted" : "change",
    hunks: [],
  } as unknown as FileDiffMetadata);
  return { index, key, path, file, diff, header, blocks: diff ? blocksOf(file) : [] };
}

function show(snapshot: Snapshot): Shown {
  const parsed = parseDiff(snapshot.diff);
  const patches = splitPatch(snapshot.diff);
  const seen = new Map<string, number>();
  const files = parsed.slice(0, MAX_FILES).map((file, index) => {
    const name = `${file.newPath}\n${file.oldPath}`;
    const nth = seen.get(name) ?? 0;
    seen.set(name, nth + 1);
    return readFile(patches[index] ?? "", file, index, `${name}\n${nth}`);
  });
  read = new Map(files.map((file) => [patches[file.index] ?? "", file]));
  const untracked = snapshot.untracked ?? [];
  const revision = snapshot.revision || null;
  const before = shownCell.get();
  return {
    files,
    more: parsed.length - files.length,
    untracked: untracked.slice(0, MAX_UNTRACKED),
    moreUntracked: Math.max(0, untracked.length - MAX_UNTRACKED),
    revision,
    fileLinks: snapshot.fileLinks !== false,
    labels: snapshot.labels ?? {},
    document: before === null ? 0 : before.revision && revision ? before.document : before.document + 1,
  };
}

const sideOf = (line: DiffLine) => (line.t === "-" ? "deletions" : "additions");
const numberOf = (line: DiffLine) => (line.t === "-" ? line.oldNo : line.newNo);

// The button hangs over its block's first row from an annotation row of no height under it, so it
// takes no space and is there for the keyboard and VoiceOver, not for the pointer alone.
const ANNOTATION_CSS = `
[data-line-annotation], [data-gutter-buffer="annotation"] { min-height: 0 !important; height: 0 !important; overflow: visible !important; }
[data-line-annotation] { z-index: 2; }
[data-annotation-content] { overflow: visible !important; }
`;

const FileCard = memo(function FileCard(props: {
  shown: ShownFile;
  theme: "light" | "dark";
  collapsed: boolean;
  discardable: boolean;
  fileLinks: boolean;
  labels: Labels;
  onToggle: (key: string) => void;
}) {
  const { shown, theme, collapsed, discardable, fileLinks, labels, onToggle } = props;
  const { file, blocks, path, index, key } = shown;
  const canOpen = fileLinks && file.status !== "deleted" && !file.binary && file.newPath !== "";
  const [hovered, setHovered] = useState<DiffBlock | null>(null);

  // Which block a line is in, by its number on its side.
  const blockAt = useMemo(() => {
    const at = new Map<string, DiffBlock>();
    if (!discardable) return at;
    for (const block of blocks) {
      let inside = false;
      for (const line of file.hunks[block.hunk]?.lines ?? []) {
        if (line === block.first) inside = true;
        if (inside) at.set(`${sideOf(line)}:${numberOf(line)}`, block);
        if (line === block.last) break;
      }
    }
    return at;
  }, [blocks, discardable, file]);
  const annotations = useMemo<DiffLineAnnotation<DiffBlock>[]>(
    () => (discardable ? blocks.map((block) => ({ side: sideOf(block.first), lineNumber: numberOf(block.first), metadata: block })) : []),
    [blocks, discardable],
  );
  const selected = useMemo<SelectedLineRange | null>(
    () =>
      hovered && blocks.includes(hovered)
        ? { start: numberOf(hovered.first), side: sideOf(hovered.first), end: numberOf(hovered.last), endSide: sideOf(hovered.last) }
        : null,
    [blocks, hovered],
  );
  const options = useMemo<NonNullable<FileDiffProps<DiffBlock>["options"]>>(
    () => ({
      diffStyle: "unified",
      lineDiffType: "word",
      overflow: "wrap",
      theme: resolveDiffThemeName(theme),
      themeType: theme,
      unsafeCSS: buildDiffPanelUnsafeCSS(theme) + ANNOTATION_CSS,
      collapsed,
      ...(discardable ? { onLineEnter: (line) => setHovered(blockAt.get(`${line.annotationSide}:${line.lineNumber}`) ?? null) } : {}),
      ...(canOpen
        ? { onLineNumberClick: (line) => { if (line.annotationSide === "additions") post({ type: "open", path: file.newPath, line: line.lineNumber }); } }
        : {}),
    }),
    [blockAt, canOpen, collapsed, discardable, file.newPath, theme],
  );

  const header = (
    <FileDiffHeader
      fileDiff={shown.header}
      theme={theme}
      trailing={
        <>
          {canOpen ? (
            <button type="button" data-open-path={file.newPath} className="cascade-diff-open" aria-label={`${labels.open ?? ""} ${file.newPath}`}
              onClick={(event) => { event.stopPropagation(); post({ type: "open", path: file.newPath, line: 1 }); }}>
              {labels.openFile}
            </button>
          ) : null}
          <button type="button" className="cascade-diff-chevron" aria-expanded={!collapsed} aria-label={path}
            onClick={(event) => { event.stopPropagation(); onToggle(key); }}>
            <ChevronDownIcon className="size-3.5" />
          </button>
        </>
      }
    />
  );
  const stub = file.binary ? labels.binary : file.hunks.length && !shown.diff ? labels.large : null;

  return (
    <div className="diff-render-file cascade-diff-file" data-diff-file-path={path} data-file-index={index} data-collapsed={collapsed}
      onPointerLeave={() => setHovered(null)}>
      {shown.diff ? (
        <FileDiff<DiffBlock>
          fileDiff={shown.diff}
          options={options}
          lineAnnotations={annotations}
          selectedLines={selected}
          renderCustomHeader={() => <div className="w-full" onClick={() => onToggle(key)}>{header}</div>}
          renderAnnotation={({ metadata: block }) => (
            // Of this patch alone: a button that had the keyboard must not become another block's.
            <button key={shown.diff?.cacheKey} type="button" className="cascade-diff-discard" data-hovered={hovered === block} title={labels.discardHelp}
              onFocus={() => setHovered(block)}
              onBlur={() => setHovered((before) => (before === block ? null : before))}
              onClick={() => {
                // Only for the file as it is shown now: the revision vouches for the patch, not for this card.
                const now = shownCell.get();
                if (now?.files[index] === shown) post({ type: "discard", selection: [index, block.hunk, block.block], revision: now.revision });
              }}>
              {labels.discard}
            </button>
          )}
        />
      ) : (
        <>
          <div className="cascade-diff-plain-header" onClick={() => onToggle(key)}>{header}</div>
          {stub && !collapsed ? <div className="cascade-diff-stub">{stub}</div> : null}
        </>
      )}
    </div>
  );
});

function Untracked({ shown }: { shown: Shown }) {
  const { labels } = shown;
  return (
    <section className="diff-render-file cascade-diff-file cascade-diff-untracked">
      <h2>{labels.untracked}</h2>
      {shown.untracked.map((path) => (
        <div key={path} data-untracked-path={path}>
          {shown.fileLinks ? <button type="button" onClick={() => post({ type: "open", path, line: 1 })}>{path}</button> : path}
        </div>
      ))}
      {shown.moreUntracked ? <div className="cascade-diff-stub">{labels.moreUntracked}: {shown.moreUntracked}</div> : null}
    </section>
  );
}

/** One document: a commit's patch is a new one, from the top with everything open; a refresh of
 *  the working changes is the same one, and keeps its collapsed files and its place. */
function Changes({ shown, theme }: { shown: Shown; theme: "light" | "dark" }) {
  const root = useRef<HTMLDivElement>(null);
  const [collapsed, setCollapsed] = useState<ReadonlySet<string>>(() => new Set());
  const [wanted, setWanted] = useState<Reveal | null>(null);
  const toggle = useCallback((key: string) => {
    setCollapsed((before) => {
      const next = new Set(before);
      if (!next.delete(key)) next.add(key);
      return next;
    });
  }, []);
  useEffect(() => {
    reveal = (target) => {
      const key = target.kind === "file" ? shownCell.get()?.files[target.index]?.key : undefined;
      if (key !== undefined) setCollapsed((before) => (before.has(key) ? new Set([...before].filter((other) => other !== key)) : before));
      setWanted({ ...target });
    };
    return () => { reveal = () => {}; };
  }, []);
  useEffect(() => {
    if (!wanted) return;
    const scroll = () => {
      const target = wanted.kind === "file"
        ? root.current?.querySelector(`[data-file-index="${wanted.index}"]`)
        : root.current?.querySelectorAll("[data-untracked-path]")[wanted.index];
      target?.scrollIntoView?.({ block: wanted.kind === "file" ? "start" : "center" });
    };
    scroll();
    // The rows drawn on the way there can turn out taller than the library took them for.
    const settle = [requestAnimationFrame(() => requestAnimationFrame(scroll))];
    return () => settle.forEach(cancelAnimationFrame);
  }, [wanted]);

  return (
    <div ref={root} className="cascade-diff">
      <FileDiffSurface className="cascade-diff-scroll">
        {shown.files.map((file) => (
          <FileCard key={file.key} shown={file} theme={theme} collapsed={collapsed.has(file.key)}
            discardable={shown.revision !== null} fileLinks={shown.fileLinks} labels={shown.labels} onToggle={toggle} />
        ))}
        {shown.more ? <p className="cascade-diff-note">{shown.labels.moreFiles}: {shown.more}</p> : null}
        {shown.untracked.length ? <Untracked shown={shown} /> : null}
      </FileDiffSurface>
    </div>
  );
}

function Page() {
  const shown = useSyncExternalStore(shownCell.subscribe, shownCell.get);
  const asked = useSyncExternalStore(themeCell.subscribe, themeCell.get);
  const { setTheme, resolvedTheme, themeState, updateThemePack } = useTheme();
  useEffect(() => setTheme(asked), [asked, setTheme]);
  const surface = themeState.chromeThemes[resolvedTheme].surface;
  useEffect(() => {
    if (surface !== SURFACE[resolvedTheme]) updateThemePack(resolvedTheme, { surface: SURFACE[resolvedTheme] });
  }, [resolvedTheme, surface, updateThemePack]);
  if (!shown) return null;
  if (!shown.files.length && !shown.untracked.length) {
    return <p className="cascade-diff-empty">{shown.revision ? shown.labels.empty : shown.labels.emptyCommit}</p>;
  }
  return <Changes key={shown.document} shown={shown} theme={resolvedTheme} />;
}

declare global {
  interface Window {
    nativeDiff?: {
      render: (snapshot: Snapshot) => boolean;
      reveal: (kind: string, index: number) => void;
      setTheme: (theme: "system" | "light" | "dark") => void;
      setFont: (font: { family: string; size: number }) => void;
    };
  }
}

window.nativeDiff = {
  render(snapshot) {
    document.documentElement.lang = snapshot.language || "en";
    const key = JSON.stringify(snapshot);
    if (key === previous) return true;
    const shown = show(snapshot);
    shownCell.set(shown);
    post({ type: "files", files: shown.files.map(({ path, file }) => ({ path, status: file.status })), untracked: shown.untracked });
    previous = key;
    return true;
  },
  // A file of the native list, by its place in the diff or in the untracked list.
  reveal(kind, index) {
    if (Number.isInteger(index) && index >= 0) reveal({ kind, index });
  },
  setTheme(theme) {
    themeCell.set(theme);
  },
  setFont({ family, size }) {
    if (typeof family !== "string" || family.length > 256 || /[\x00-\x1f\x7f"\\]/.test(family) || !Number.isInteger(size) || size < 9 || size > 24) return;
    const style = document.documentElement.style;
    style.setProperty("--font-chat-code-family", family ? `"${family}", ${CODE_FONT_FALLBACK}` : CODE_FONT_FALLBACK);
    style.setProperty("--app-font-size-chat-code", `${size}px`);
  },
};

const root = document.getElementById("chat");
if (!root) throw new Error("The Changes page has no #chat element.");
createRoot(root).render(
  <StrictMode>
    <DiffWorkerPoolProvider>
      <Page />
    </DiffWorkerPoolProvider>
  </StrictMode>,
);
post({ type: "ready" });
