//! What Synara does to a message's Markdown around the parser, ported from its remark plugins:
//! `lib/markdownTableRepair.ts`, `lib/remarkWikiLinks.ts`, `lib/remarkHtmlBreaks.ts` and
//! `lib/remarkImageRows.ts` for an agent's words, and `remark-breaks` for the person's own.
use super::SharedString;
use markdown::mdast::{Break, Link, Node, Text};
use markdown::unist::{Point, Position};

/// Whose words are read. Neither is the default: the kit's own reading.
#[derive(Clone, Debug, PartialEq)]
pub enum Rules {
    /// An agent's. A `[[note]]` is a file in this folder; with none, only a full path is one.
    Agent { root: Option<SharedString> },
    /// The person's: a line break is one.
    User,
}

fn fence(line: &str) -> Option<(u8, usize, &str)> {
    let rest = line.trim_start_matches(' ');
    let marker = *rest.as_bytes().first()?;
    let length = rest.bytes().take_while(|&b| b == marker).count();
    (line.len() - rest.len() <= 3 && matches!(marker, b'`' | b'~') && length >= 3).then(|| (marker, length, rest[length..].trim()))
}

fn indent(line: &str) -> usize {
    line.bytes().map_while(|b| match b { b' ' => Some(1), b'\t' => Some(4), _ => None }).sum()
}

fn cells(line: &str) -> Option<Vec<&str>> {
    let line = line.trim();
    let bytes = line.as_bytes();
    let (mut out, mut from, mut at) = (Vec::new(), 0, 0);
    while at < bytes.len() {
        match bytes[at] {
            b'\\' if bytes.get(at + 1) == Some(&b'|') => at += 1,
            b'|' => {
                out.push(&line[from..at]);
                from = at + 1;
            }
            _ => {}
        }
        at += 1;
    }
    if out.is_empty() {
        return None;
    }
    out.push(&line[from..]);
    if line.starts_with('|') {
        out.remove(0);
    }
    if out.len() > 1 && out.last() == Some(&"") {
        out.pop();
    }
    (!out.is_empty()).then_some(out)
}

fn is_delimiter(cell: &str) -> bool {
    let cell = cell.trim();
    let cell = cell.strip_prefix(':').unwrap_or(cell);
    let cell = cell.strip_suffix(':').unwrap_or(cell);
    !cell.is_empty() && cell.bytes().all(|b| b == b'-')
}

/// A table whose dashed row has more or fewer cells than its head is no table to the parser, and models write
/// them often. The row is written again **in as many bytes**, so no source offset moves; one with no room for the
/// cells it lacks (a head of more than twice its cells) is left as it is.
pub(crate) fn repair_tables(source: &str) -> Option<String> {
    if !source.contains('|') || !source.contains('-') {
        return None;
    }
    let lines: Vec<&str> = source.split('\n').collect();
    let mut out: Option<String> = None;
    let mut open: Option<(u8, usize)> = None;
    let mut start = 0;
    for (ix, line) in lines.iter().enumerate() {
        let at = start;
        start += line.len() + 1;
        let mark = fence(line);
        if let Some((marker, length)) = open {
            if mark.is_some_and(|(m, l, info)| m == marker && l >= length && info.is_empty()) {
                open = None;
            }
            continue;
        }
        if let Some((marker, length, _)) = mark {
            open = Some((marker, length));
            continue;
        }
        if ix == 0 || indent(line) >= 4 {
            continue;
        }
        let Some(row) = cells(line).filter(|row| row.iter().all(|cell| is_delimiter(cell))) else { continue };
        let head_line = lines[ix - 1];
        if indent(head_line) >= 4 || head_line.trim_start().starts_with('>') {
            continue;
        }
        let Some(head) = cells(head_line) else { continue };
        if head.len() == row.len() || head.iter().all(|cell| is_delimiter(cell)) {
            continue;
        }
        if ix >= 2 && !lines[ix - 2].trim().is_empty() && lines[ix - 2].contains('|') {
            continue;
        }
        let mut new = line[..line.len() - line.trim_start().len()].to_string();
        for n in 0..head.len() {
            let cell = row.get(n).map_or("", |cell| cell.trim());
            new.push('|');
            if cell.starts_with(':') { new.push(':') }
            new.push('-');
            if cell.len() > 1 && cell.ends_with(':') { new.push(':') }
        }
        new.push('|');
        if new.len() <= line.len() {
            new.extend(std::iter::repeat_n(' ', line.len() - new.len()));
            out.get_or_insert_with(|| source.to_string()).replace_range(at..at + line.len(), &new);
        }
    }
    out
}

/// The tree after the plugins.
pub(crate) fn rewrite(node: &mut Node, source: &str, rules: &Rules) {
    let blocks = matches!(node, Node::Root(_) | Node::Blockquote(_) | Node::ListItem(_));
    let linked = matches!(node, Node::Link(_) | Node::LinkReference(_));
    let Some(children) = node.children_mut() else { return };
    let mut next = Vec::with_capacity(children.len());
    for mut child in std::mem::take(children) {
        match &child {
            Node::Text(text) => split(text, source, rules, linked, &mut next),
            _ => {
                rewrite(&mut child, source, rules);
                // A `<br>` by itself is no block.
                let only_breaks = |node: &Node| node.children().is_some_and(|c| !c.is_empty() && c.iter().all(|c| matches!(c, Node::Break(_))));
                if !(blocks && matches!(child, Node::Paragraph(_)) && only_breaks(&child)) {
                    next.push(child);
                }
            }
        }
    }
    *children = next;
    if matches!(rules, Rules::Agent { .. }) && matches!(node, Node::Paragraph(_)) {
        image_rows(node.children_mut().unwrap());
    }
}

/// What a text turns into where it has something to say to these rules.
enum Token<'a> {
    Break,
    Wiki { path: String, label: &'a str, label_at: usize },
}

fn token<'a>(text: &'a str, before: Option<u8>, rules: &Rules, linked: bool) -> Option<(usize, Token<'a>)> {
    match rules {
        Rules::User => text.starts_with('\n').then_some((1, Token::Break)),
        Rules::Agent { root } => {
            if text.get(..3).is_some_and(|tag| tag.eq_ignore_ascii_case("<br")) {
                let rest = text[3..].trim_start();
                let rest = rest.strip_prefix('/').unwrap_or(rest).strip_prefix('>')?;
                return Some((text.len() - rest.len(), Token::Break));
            }
            let inner = text.strip_prefix("[[").filter(|_| !linked && before != Some(b'!'))?;
            let inner = &inner[..inner.find("]]")?];
            let (target, label, label_at) = match inner.split_once('|') {
                Some((target, label)) => (target, label, target.len() + 3),
                None => (inner, inner, 2),
            };
            if target.is_empty() || label.is_empty() || inner.contains([']', '\n']) {
                return None;
            }
            let target = target.trim();
            let absolute = target.starts_with('/');
            let scheme = target.split_once(':').is_some_and(|(s, _)| s.starts_with(|c: char| c.is_ascii_alphabetic()) && s.chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c)));
            if target.is_empty() || target.contains('#') || (!absolute && scheme) {
                return None;
            }
            let name = target.rsplit(['/', '\\']).next().unwrap_or(target);
            let target = if name.rfind('.').is_some_and(|dot| dot + 1 < name.len()) { target.to_string() } else { format!("{target}.md") };
            let path = if absolute { target } else { format!("{}/{target}", root.as_ref()?.trim_end_matches('/')) };
            Some((inner.len() + 4, Token::Wiki { path, label, label_at }))
        }
    }
}

fn split(text: &Text, source: &str, rules: &Rules, linked: bool, out: &mut Vec<Node>) {
    let whole = || Node::Text(text.clone());
    let marks: &[char] = if *rules == Rules::User { &['\n'] } else { &['<', '['] };
    let Some(place) = text.position.as_ref().filter(|_| text.value.contains(marks)) else { return out.push(whole()) };
    let base = place.start.offset;
    let Some(raw) = source.get(base..place.end.offset) else { return out.push(whole()) };
    let position = |from: usize, to: usize| {
        let point = |offset| Point { offset: base + offset, ..place.start.clone() };
        Some(Position { start: point(from), end: point(to) })
    };
    let piece = |value: &str, from: usize, to: usize| Node::Text(Text { value: value.into(), position: position(from, to) });
    // The value has what the source's escapes and entities stand for, so a token is found again in the source.
    let (value, mut done, mut raw_done) = (text.value.as_str(), 0, 0);
    let mut at = 0;
    while let Some(next) = value[at..].find(marks).map(|i| at + i) {
        let before = next.checked_sub(1).map(|i| value.as_bytes()[i]);
        let Some((length, token)) = token(&value[next..], before, rules, linked) else {
            at = next + 1;
            continue;
        };
        let words = &value[next..next + length];
        let Some(raw_at) = raw[raw_done..].find(words).map(|i| raw_done + i) else { break };
        at = next + length;
        let escape = source.as_bytes()[..base + raw_at].iter().rev().take_while(|&&b| b == b'\\').count();
        if escape % 2 == 1 && !words.starts_with('\n') {
            continue;
        }
        if next > done {
            out.push(piece(&value[done..next], raw_done, raw_at));
        }
        out.push(match token {
            Token::Break => Node::Break(Break { position: position(raw_at, raw_at + length) }),
            Token::Wiki { path, label, label_at } => Node::Link(Link {
                url: href(&path),
                title: None,
                children: vec![piece(label, raw_at + label_at, raw_at + label_at + label.len())],
                position: position(raw_at, raw_at + length),
            }),
        });
        (done, raw_done) = (at, raw_at + length);
    }
    if done == 0 {
        out.push(whole());
    } else if done < value.len() {
        out.push(piece(&value[done..], raw_done, raw.len()));
    }
}

fn href(path: &str) -> String {
    let mut out = String::from("file://");
    for b in path.replace('\\', "/").bytes() {
        if b.is_ascii_alphanumeric() || b"/-_.!~*'()".contains(&b) { out.push(b as char) } else { out.push_str(&format!("%{b:02X}")) }
    }
    out
}

fn is_blank(node: &Node) -> bool { matches!(node, Node::Break(_)) || matches!(node, Node::Text(text) if text.value.trim().is_empty()) }
fn is_image(node: &Node) -> bool {
    match node {
        Node::Image(_) | Node::ImageReference(_) => true,
        Node::Link(_) | Node::LinkReference(_) => {
            let mut rest = node.children().into_iter().flatten().filter(|child| !is_blank(child)).peekable();
            rest.peek().is_some() && rest.all(is_image)
        }
        _ => false,
    }
}

/// Pictures among words stand on lines of their own.
fn image_rows(children: &mut Vec<Node>) {
    if !children.iter().any(is_image) || children.iter().all(|child| is_image(child) || is_blank(child)) {
        return;
    }
    let gap = || Node::Break(Break { position: None });
    let mut next: Vec<Node> = Vec::with_capacity(children.len() + 2);
    let mut rest = std::mem::take(children).into_iter().peekable();
    while let Some(child) = rest.next() {
        if !is_image(&child) {
            next.push(child);
            continue;
        }
        while next.last().is_some_and(is_blank) {
            next.pop();
        }
        if !next.is_empty() { next.push(gap()) }
        next.push(child);
        let mut held = Vec::new();
        while let Some(more) = rest.next_if(|node| is_image(node) || is_blank(node)) {
            if is_image(&more) {
                next.append(&mut held);
                next.push(more);
            } else {
                held.push(more);
            }
        }
        if rest.peek().is_some() { next.push(gap()) }
    }
    *children = next;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(source: &str, rules: Rules) -> String {
        let fixed = if matches!(rules, Rules::Agent { .. }) { repair_tables(source) } else { None };
        if let Some(fixed) = &fixed { assert_eq!(fixed.len(), source.len()) }
        let mut options = markdown::ParseOptions::gfm();
        (options.constructs.html_flow, options.constructs.html_text) = (false, false);
        let mut root = markdown::to_mdast(fixed.as_deref().unwrap_or(source), &options).unwrap();
        rewrite(&mut root, source, &rules);
        show(&root, source)
    }
    fn agent(source: &str) -> String { read(source, Rules::Agent { root: Some("/work/".into()) }) }
    /// The tree in short; a text is checked against the source it says it is from.
    fn show(node: &Node, source: &str) -> String {
        let inner = || node.children().into_iter().flatten().map(|child| show(child, source)).collect::<Vec<_>>().join("");
        match node {
            Node::Text(text) => {
                let place = text.position.as_ref().unwrap();
                let raw = &source[place.start.offset..place.end.offset];
                if !raw.contains(['\\', '&', '>']) { assert_eq!(raw.trim_start(), text.value.trim_start()) }
                text.value.clone()
            }
            Node::Break(_) => "⏎".into(),
            Node::Image(image) => format!("<img {}>", image.url),
            Node::Link(link) => format!("({} {})", inner(), link.url),
            Node::TableCell(_) => format!("[{}]", inner()),
            Node::TableRow(_) | Node::Paragraph(_) => format!("{}/", inner()),
            Node::InlineCode(code) => format!("`{}`", code.value),
            Node::Code(code) => format!("```{}```", code.value),
            _ => inner(),
        }
    }

    #[test]
    fn repairs_the_dashed_row_as_synara_does() {
        assert_eq!(agent("| a | b | c |\n|---|---|\n| 1 | 2 | 3 |"), "[a][b][c]/[1][2][3]/");
        assert_eq!(agent("| a | b |\n|---|:-:|---|\n| 1 | 2 |"), "[a][b]/[1][2]/");
        assert_eq!(repair_tables("| a | b |\n|---|:-:|---|").unwrap(), "| a | b |\n|-|:-:|      ");
        assert_eq!(repair_tables("| a | b |\n|---|---|"), None);
        assert_eq!(repair_tables("```\n| a | b | c |\n|---|---|\n```"), None);
        assert_eq!(repair_tables("> | a | b | c |\n|---|---|"), None);
        assert_eq!(repair_tables("| a | b |\n| c | d | e |\n|---|---|"), None);
    }

    #[test]
    fn links_notes_as_synara_does() {
        assert_eq!(agent("see [[Plan B]] now"), "see (Plan B file:///work/Plan%20B.md) now/");
        assert_eq!(agent("[[src/main.rs|the start]]"), "(the start file:///work/src/main.rs)/");
        assert_eq!(agent("*in [[a]]* and [[/b.txt]]"), "in (a file:///work/a.md) and (/b.txt file:///b.txt)/");
        assert_eq!(agent("a\\* &amp; [[x]] y"), "a* & (x file:///work/x.md) y/");
        for plain in ["\\[[a]]", "![[a]]", "[[a#b]]", "[[https://x.y]]", "[[a\nb]]"] {
            assert!(!agent(plain).contains("file:"), "{plain}");
        }
        assert_eq!(agent("`[[a]]`"), "`[[a]]`/");
        assert_eq!(read("[[a]]", Rules::Agent { root: None }), "[[a]]/");
    }

    #[test]
    fn breaks_lines_as_synara_does() {
        assert_eq!(agent("a<br>b<BR />c"), "a⏎b⏎c/");
        assert_eq!(agent("| a |\n|---|\n| x<br/>y |"), "[a]/[x⏎y]/");
        assert_eq!(agent("a\n\n<br>\n\nb"), "a/b/");
        assert_eq!(agent("a <brick> b"), "a <brick> b/");
        assert_eq!(agent("a\nb"), "a\nb/");
        assert_eq!(read("a\nb\n> c\n> d", Rules::User), "a⏎b/c⏎d/");
        assert_eq!(read("a<br>b [[c]]", Rules::User), "a<br>b [[c]]/");
    }

    #[test]
    fn gives_pictures_lines_of_their_own() {
        assert_eq!(agent("see ![](a.png) ![](b.png) here"), "see⏎<img a.png> <img b.png>⏎ here/".replace("see⏎", "see ⏎"));
        assert_eq!(agent("![](a.png) ![](b.png)"), "<img a.png> <img b.png>/");
    }
}
