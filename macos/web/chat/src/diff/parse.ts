// Pure unified-diff parser: `git diff` text → files → hunks → numbered lines. The library
// draws the diff (main.tsx); this names what can be discarded in it. Discarding a block is the
// backend's job, addressed by the file/hunk/block indices this parser produces, so it and
// crates/cascade-backend/src/local/patch.rs must split a patch the same way.

export interface DiffLine {
  t: "+" | "-" | " ";
  oldNo: number;
  newNo: number;
}
export interface DiffHunk {
  lines: DiffLine[];
}
export interface DiffFile {
  oldPath: string;
  newPath: string;
  status: "modified" | "added" | "deleted" | "renamed";
  binary: boolean;
  adds: number;
  dels: number;
  hunks: DiffHunk[];
}
/** One discardable run of changes: its place in the patch, and its first and last line. */
export interface DiffBlock {
  hunk: number;
  block: number;
  first: DiffLine;
  last: DiffLine;
}

// Decode a git C-style quoted path body: octal escapes are UTF-8 BYTES (ä → \303\244
// with the default core.quotePath), so collect bytes and decode once at the end.
function unquoteC(s: string): string {
  if (!s.includes('\\')) return s;
  const enc = new TextEncoder(), bytes: number[] = [];
  for (let i = 0; i < s.length; i++) {
    if (s[i] !== '\\') { for (const b of enc.encode(s[i])) bytes.push(b); continue; }
    const n = s[++i] ?? '';
    if (n >= '0' && n <= '7') { bytes.push(parseInt(s.slice(i, i + 3), 8)); i += 2; }
    else bytes.push(({ n: 10, t: 9, r: 13, b: 8, f: 12, v: 11, a: 7 } as Record<string, number>)[n] ?? n.charCodeAt(0));
  }
  return new TextDecoder().decode(new Uint8Array(bytes));
}

// A git path token: drop the quotes git adds for special characters (decoding their
// escapes), then the a/ b/ prefix; /dev/null (the "no file" side) becomes ''. Leading
// and trailing quotes are stripped independently, in case a token arrives with only one.
function cleanPath(p: string | undefined): string {
  let s = (p || '').trim();
  const quoted = s.startsWith('"');
  if (quoted) s = s.slice(1);
  if (s.endsWith('"')) s = s.slice(0, -1);
  if (quoted) s = unquoteC(s);
  if (s === '/dev/null') return '';
  return s.replace(/^[ab]\//, '');
}

// Parse one `git diff` patch. Paths come from the unambiguous per-file lines (`--- a/…`, `+++ b/…`, `rename from/to`);
// the `diff --git a/X b/Y` header is only a fallback (it can't be split reliably when a
// path contains spaces — greedy match on the last ` b/` is the best heuristic).
export function parseDiff(text: string): DiffFile[] {
  const files: DiffFile[] = [];
  if (!text) return files;
  let f: DiffFile | null = null, h: DiffHunk | null = null, oldNo = 0, newNo = 0;
  for (const ln of text.split('\n')) {
    if (ln.startsWith('diff --git ')) {
      // The quotes stay inside the captures: cleanPath only decodes a token it can see was
      // quoted, and for a binary file this header is the only place the path appears.
      const m = ln.match(/^diff --git ("?a\/.*?"?) ("?b\/.*"?)$/);
      f = { oldPath: cleanPath(m ? m[1] : ''), newPath: cleanPath(m ? m[2] : ''),
            status: 'modified', binary: false, adds: 0, dels: 0, hunks: [] };
      files.push(f); h = null;
      continue;
    }
    if (!f) continue; // preamble before the first file header
    if (h) {
      // Inside a hunk: classify by the first character. `\` is the "No newline at end
      // of file" marker — metadata, not content. Anything else ends the hunk and falls
      // through to the per-file header parsing below.
      const c = ln[0];
      if (c === '+') { f.adds++; h.lines.push({ t: '+', oldNo: 0, newNo: newNo++ }); continue; }
      if (c === '-') { f.dels++; h.lines.push({ t: '-', oldNo: oldNo++, newNo: 0 }); continue; }
      if (c === ' ') { h.lines.push({ t: ' ', oldNo: oldNo++, newNo: newNo++ }); continue; }
      if (c === '\\') continue; // "\ No newline at end of file"
      if (ln === '') continue; // blank context line with trailing whitespace stripped (or EOF)
      h = null;
    }
    const at = ln.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
    if (at) {
      oldNo = Number(at[1]); newNo = Number(at[2]);
      h = { lines: [] };
      f.hunks.push(h);
    }
    else if (ln.startsWith('--- '))         { const p = cleanPath(ln.slice(4)); if (p) f.oldPath = p; else f.status = 'added'; }
    else if (ln.startsWith('+++ '))         { const p = cleanPath(ln.slice(4)); if (p) f.newPath = p; else f.status = 'deleted'; }
    else if (ln.startsWith('rename from ')) { f.oldPath = cleanPath(ln.slice(12)); f.status = 'renamed'; }
    else if (ln.startsWith('rename to '))   { f.newPath = cleanPath(ln.slice(10)); f.status = 'renamed'; }
    else if (ln.startsWith('new file mode '))     f.status = 'added';
    else if (ln.startsWith('deleted file mode ')) f.status = 'deleted';
    else if (ln.startsWith('Binary files ') || ln === 'GIT binary patch') f.binary = true;
  }
  return files;
}

/** The patch of each file, where `parseDiff` begins one: a line, ended by `\n` alone, that starts so. */
export function splitPatch(text: string): string[] {
  const starts = text.startsWith('diff --git ') ? [0] : [];
  for (let at = text.indexOf('\ndiff --git '); at >= 0; at = text.indexOf('\ndiff --git ', at + 1)) starts.push(at + 1);
  return starts.map((start, i) => text.slice(start, starts[i + 1]));
}

// Block segmentation: a "block" is a group of changed (+/−) runs separated by at most
// `gap` unchanged lines — bridging context lines belong to the block. This mirrors how
// git itself forms hunks (runs within 2×context = 6 lines share a hunk, which is what
// Fork displays); gap=3 sits one notch finer, so a comment + its code edit act as one
// block while edits further apart stay independently discardable.
export function blocksOf(file: DiffFile, gap = 3): DiffBlock[] {
  return file.hunks.flatMap((h, hunk) => {
    const runs: { first: DiffLine; last: DiffLine }[] = [];
    let lastChanged = -Infinity;
    h.lines.forEach((line, i) => {
      if (line.t === ' ') return;
      const current = runs.at(-1);
      if (current && i - lastChanged - 1 <= gap) current.last = line;
      else runs.push({ first: line, last: line });
      lastChanged = i;
    });
    return runs.map((run, block) => ({ hunk, block, ...run }));
  });
}
