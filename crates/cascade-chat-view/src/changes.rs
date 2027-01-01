//! What the file editor marks in its gutter: where the text differs from the file as committed, by lines. The committed text is
//! not read: it is the file as saved with its part of the working changes undone (`base`), so the marks agree with the Changes tab.

/// A run of lines that differ: `count` lines of the text from `start` (0-based), which were `old`. No lines are removals before `start`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Change {
    pub start: usize,
    pub count: usize,
    pub old: Vec<String>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Added,
    Changed,
    Removed,
}
impl Change {
    pub fn kind(&self) -> Kind {
        match (self.count, self.old.len()) {
            (0, _) => Kind::Removed,
            (_, 0) => Kind::Added,
            _ => Kind::Changed,
        }
    }
    /// The lines it covers, a removal the one it stands before.
    pub fn covers(&self, line: usize) -> bool { line >= self.start && line < self.start + self.count.max(1) }
}

/// Past this many differing lines on both sides the run between the same beginning and end is one change: the walk costs
/// what the square of its differences does.
const MOST: usize = 2_000;

fn split(text: &str) -> Vec<&str> {
    if text.is_empty() { return vec![] }
    let mut lines: Vec<&str> = text.split('\n').collect();
    if text.ends_with('\n') { lines.pop(); }
    lines
}

/// `text` with `patch` undone, `patch` being one file's part of a `git diff`; nil when the two do not agree.
pub fn base(text: &str, patch: &str) -> Option<String> {
    let now = split(text);
    let (mut out, mut at) = (Vec::with_capacity(now.len()), 0usize);
    let mut lines = patch.lines().peekable();
    let mut seen = false;
    while let Some(line) = lines.next() {
        let Some(header) = line.strip_prefix("@@ ") else { continue };
        seen = true;
        // "-a,b +c,d @@": the new side starts at c, or after c when it has no lines.
        let new = header.split(' ').find_map(|p| p.strip_prefix('+'))?;
        let (start, count) = new.split_once(',').map_or((new, "1"), |p| p);
        let (start, count): (usize, usize) = (start.parse().ok()?, count.parse().ok()?);
        let first = if count == 0 { start } else { start.checked_sub(1)? };
        if first < at || first > now.len() { return None }
        out.extend_from_slice(&now[at..first]);
        at = first;
        while let Some(&body) = lines.peek() {
            if body.starts_with("@@ ") || body.starts_with("diff --git ") { break }
            lines.next();
            let body = body.strip_suffix('\r').unwrap_or(body);
            match body.as_bytes().first() {
                Some(b' ') | None => {
                    if now.get(at).copied() != Some(body.get(1..).unwrap_or("")) { return None }
                    out.push(now[at]);
                    at += 1;
                }
                Some(b'-') => out.push(&body[1..]),
                Some(b'+') => {
                    if now.get(at).copied() != Some(&body[1..]) { return None }
                    at += 1;
                }
                _ => {}
            }
        }
    }
    if !seen { return None }
    out.extend_from_slice(&now[at..]);
    let mut base = out.join("\n");
    if !out.is_empty() { base.push('\n') }
    Some(base)
}

/// Where `now` differs from `base`, in the text's order.
pub fn changes(base: &str, now: &str) -> Vec<Change> {
    let (old, new) = (split(base), split(now));
    let head = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
    let tail = old[head..].iter().rev().zip(new[head..].iter().rev()).take_while(|(a, b)| a == b).count();
    let (a, b) = (&old[head..old.len() - tail], &new[head..new.len() - tail]);
    if a.is_empty() && b.is_empty() { return vec![] }
    let mut found = vec![];
    // With nothing on one side, or more lines apart than the walk goes, it is one change: no walk is made for it, as a new
    // file's would take `MOST` rounds at each key before giving up.
    let hopeless = a.is_empty() || b.is_empty() || a.len().abs_diff(b.len()) > MOST;
    match if hopeless { None } else { walk(a, b) } {
        Some(same) => {
            // Between each two lines kept, what was taken out and put in is one change.
            let (mut i, mut j) = (0, 0);
            for (x, y) in same.into_iter().chain([(a.len(), b.len())]) {
                if x > i || y > j {
                    found.push(Change { start: head + j, count: y - j, old: a[i..x].iter().map(|s| s.to_string()).collect() });
                }
                (i, j) = (x + 1, y + 1);
            }
        }
        None => found.push(Change { start: head, count: b.len(), old: a.iter().map(|s| s.to_string()).collect() }),
    }
    found
}

/// The lines the two keep, as pairs of places, by Myers' walk; nil past `MOST` differences.
fn walk(a: &[&str], b: &[&str]) -> Option<Vec<(usize, usize)>> {
    let (n, m) = (a.len() as isize, b.len() as isize);
    let max = (n + m) as usize;
    let offset = max as isize + 1;
    let mut v = vec![0isize; 2 * max + 3];
    let mut trace: Vec<Vec<isize>> = vec![];
    for d in 0..=max.min(MOST) as isize {
        trace.push(v[(offset - d) as usize..=(offset + d) as usize].to_vec());
        let mut k = -d;
        while k <= d {
            let down = k == -d || (k != d && v[(offset + k - 1) as usize] < v[(offset + k + 1) as usize]);
            let mut x = if down { v[(offset + k + 1) as usize] } else { v[(offset + k - 1) as usize] + 1 };
            let mut y = x - k;
            while x < n && y < m && a[x as usize] == b[y as usize] { x += 1; y += 1 }
            v[(offset + k) as usize] = x;
            if x >= n && y >= m {
                // Back from the end, each step's diagonal is lines kept.
                let mut same = vec![];
                let (mut x, mut y) = (n, m);
                for d in (1..=d).rev() {
                    let row = &trace[d as usize];
                    let at = |k: isize| row[(k + d) as usize];
                    let k = x - y;
                    let down = k == -d || (k != d && at(k - 1) < at(k + 1));
                    let prev = if down { k + 1 } else { k - 1 };
                    let px = at(prev);
                    let py = px - prev;
                    while x > px && y > py {
                        x -= 1; y -= 1;
                        same.push((x as usize, y as usize));
                    }
                    (x, y) = (px, py);
                }
                while x > 0 && y > 0 { x -= 1; y -= 1; same.push((x as usize, y as usize)) }
                same.reverse();
                return Some(same);
            }
            k += 2;
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &str = "a\nb\nc\nd\ne\n";

    #[test]
    fn a_new_file_is_one_change_at_once() {
        let now: String = (0..5000).map(|i| format!("line {i}\n")).collect();
        let found = changes("", &now);
        assert_eq!((found.len(), found[0].start, found[0].count, found[0].old.len()), (1, 0, 5000, 0));
    }

    #[test]
    fn marks_what_was_added_changed_and_removed() {
        let now = "a\nB\nc\nnew\nd\n";
        let found = changes(BASE, now);
        assert_eq!(found, vec![
            Change { start: 1, count: 1, old: vec!["b".into()] },
            Change { start: 3, count: 1, old: vec![] },
            Change { start: 5, count: 0, old: vec!["e".into()] },
        ]);
        assert_eq!(found.iter().map(Change::kind).collect::<Vec<_>>(), [Kind::Changed, Kind::Added, Kind::Removed]);
        assert!(changes(BASE, BASE).is_empty());
        assert_eq!(changes("", "x\ny\n"), vec![Change { start: 0, count: 2, old: vec![] }]);
    }

    #[test]
    fn the_committed_text_is_the_saved_text_with_its_patch_undone() {
        let now = "a\nB\nc\nd\nnew\n";
        let patch = "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,5 +1,5 @@\n a\n-b\n+B\n c\n d\n-e\n+new\n";
        assert_eq!(base(now, patch).as_deref(), Some(BASE));
        // A patch of another text is no base.
        assert_eq!(base("x\n", patch), None);
        // Lines put in at the top, and a hunk that is all removal.
        assert_eq!(base("top\na\nb\n", "@@ -0,0 +1 @@\n+top\n").as_deref(), Some("a\nb\n"));
        assert_eq!(base("a\nc\n", "@@ -2 +1,0 @@\n-b\n").as_deref(), Some("a\nb\nc\n"));
    }

    #[test]
    fn a_long_walk_is_one_change() {
        let old: String = (0..3_000).map(|i| format!("{i}\n")).collect();
        let new: String = (0..3_000).map(|i| format!("x{i}\n")).collect();
        let found = changes(&old, &new);
        assert_eq!(found.len(), 1);
        assert_eq!((found[0].start, found[0].count, found[0].old.len()), (0, 3_000, 3_000));
    }
}
