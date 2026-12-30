//! File names, code fence labels and local image sources used by the chat and review views.
use crate::icons::{BY_EXT, BY_NAME};

pub fn file_icon(path: &str) -> &'static str {
    let name = path.rsplit(['/', '\\']).next().unwrap_or(path).to_lowercase();
    if let Some((_, icon)) = BY_NAME.iter().find(|(n, _)| *n == name) {
        return icon;
    }
    let mut rest = name.as_str();
    while let Some(dot) = rest.find('.') {
        rest = &rest[dot + 1..];
        if let Some((_, icon)) = BY_EXT.iter().find(|(n, _)| *n == rest) {
            return icon;
        }
    }
    "code-brackets"
}
pub(crate) struct Fence {
    pub file: Option<(String, String, Option<String>)>,
    pub language: String,
}
pub(crate) fn fence(info: &str) -> Fence {
    let info = info.trim();
    let split = |path: &str, lines: Option<String>| {
        let cut = path.rfind(['/', '\\']).map_or(0, |i| i + 1);
        Fence { file: Some((path[cut..].into(), path[..cut].trim_end_matches(['/', '\\']).into(), lines)), language: String::new() }
    };
    let mut parts = info.splitn(3, ':');
    if let (Some(a), Some(b), Some(path)) = (parts.next(), parts.next(), parts.next())
        && !a.is_empty()
        && !b.is_empty()
        && a.bytes().chain(b.bytes()).all(|b| b.is_ascii_digit())
    {
        return split(path, Some(if a == b { a.into() } else { format!("{a}-{b}") }));
    }
    if info.contains(['/', '\\']) {
        return split(info, None);
    }
    Fence {
        file: None,
        language: if info.is_empty() {
            "text".into()
        } else if info == "gitignore" {
            "ini".into()
        } else {
            info.into()
        },
    }
}

/// A fence's language as people write it.
pub(crate) fn language_name(name: &str) -> String {
    let known = [
        ("js", "JavaScript"),
        ("javascript", "JavaScript"),
        ("ts", "TypeScript"),
        ("typescript", "TypeScript"),
        ("tsx", "TSX"),
        ("jsx", "JSX"),
        ("json", "JSON"),
        ("jsonc", "JSON"),
        ("html", "HTML"),
        ("css", "CSS"),
        ("scss", "SCSS"),
        ("sql", "SQL"),
        ("xml", "XML"),
        ("yaml", "YAML"),
        ("yml", "YAML"),
        ("toml", "TOML"),
        ("ini", "INI"),
        ("csv", "CSV"),
        ("php", "PHP"),
        ("md", "Markdown"),
        ("py", "Python"),
        ("rb", "Ruby"),
        ("rs", "Rust"),
        ("kt", "Kotlin"),
        ("sh", "Shell"),
        ("zsh", "Shell"),
        ("shell", "Shell"),
        ("bash", "Bash"),
        ("cpp", "C++"),
        ("c++", "C++"),
        ("cs", "C#"),
        ("csharp", "C#"),
        ("objc", "Objective-C"),
        ("latex", "LaTeX"),
        ("tex", "LaTeX"),
        ("graphql", "GraphQL"),
    ];
    let lower = name.to_lowercase();
    if let Some((_, shown)) = known.iter().find(|(key, _)| *key == lower) {
        return (*shown).into();
    }
    let mut letters = name.chars();
    letters.next().map_or_else(String::new, |first| first.to_uppercase().chain(letters).collect())
}

/// Where a picture is read from: the message itself, or a file, by its full path or in the chat's folder. One on the web
/// is never fetched, as in Synara's page here, which has no network: an address an agent writes can carry words out.
pub(crate) fn picture(url: &str, folder: Option<&str>) -> Option<std::path::PathBuf> {
    let url = url.split(['?', '#']).next()?;
    if url.is_empty() || (url.starts_with("file://") && !url.starts_with("file:///")) {
        return None;
    }
    let path = url.strip_prefix("file://").unwrap_or(url);
    if url.starts_with("//") || (path == url && url.split(['/', '?', '#']).next().is_some_and(|s| s.contains(':'))) {
        return None;
    }
    let mut bytes = Vec::with_capacity(path.len());
    let mut rest = path.as_bytes();
    while let Some((&b, tail)) = rest.split_first() {
        let hex = (b == b'%').then(|| tail.get(..2)).flatten().and_then(|h| u8::from_str_radix(std::str::from_utf8(h).ok()?, 16).ok());
        bytes.push(hex.unwrap_or(b));
        rest = if hex.is_some() { &tail[2..] } else { tail };
    }
    let path = String::from_utf8(bytes).ok()?;
    if path.starts_with('/') { Some(path.into()) } else { Some(std::path::Path::new(folder?).join(path.strip_prefix("./").unwrap_or(&path))) }
}

/// The table copy action needs the original source, including alignment and
/// escapes. Only offer it on unambiguous top-level tables.
#[cfg(feature = "rune")]
pub(crate) fn tables(source: &str) -> Vec<&str> {
    use markdown::mdast::Node;
    let Ok(Node::Root(root)) = markdown::to_mdast(source, &markdown::ParseOptions::gfm()) else { return vec![] };
    root.children
        .into_iter()
        .filter_map(|node| {
            let Node::Table(table) = node else { return None };
            let p = table.position?;
            source.get(p.start.offset..p.end.offset)
        })
        .collect()
}

/// Rune gives numbers the muted body style. Both chat and PRs use the
/// surrounding ink and semibold numbers. Only chat uses transcript indents.
#[cfg(feature = "rune")]
pub(crate) fn render(md: rune_kit::Markdown, style: &rune_kit::MarkdownStyle, ink: rune::Color, unit: Option<f32>) -> rune::El {
    use rune::{Color, El, el};
    fn contains_list(node: &El) -> bool {
        match node.role_name() {
            "list" => true,
            "table" | "code" | "text" | "heading" => false,
            _ => node.all_children().any(contains_list),
        }
    }
    fn visit(node: &mut El, ink: Color, unit: Option<f32>, mut digits: usize, mut depth: usize) {
        // The runtime can memoise the whole list or individual list items.
        if node.memo_children().is_some() && (depth > 0 || contains_list(node)) {
            node.expand_memo();
        }
        match node.role_name() {
            "list" => {
                if unit.is_some() && depth > 0 {
                    node.style.set_margin_top(0.);
                }
                depth += 1;
                digits = node
                    .all_children()
                    .filter_map(|item| {
                        let marker = item.all_children().next()?;
                        if marker.role_name() != "list-marker" {
                            return None;
                        }
                        marker.text.as_ref()?.content.len().checked_sub(1)
                    })
                    .max()
                    .unwrap_or(1);
            }
            "list-marker" => {
                if let Some(text) = node.text.as_mut() {
                    let font = rune::TextStyle { weight: 600., ..text.style };
                    text.set_shape(None);
                    node.set_font(font);
                    node.set_color(ink);
                    if let Some(u) = unit {
                        let width = ((digits + 2) as f32 * 10.35 + 6.) * u;
                        node.set_w(width).set_align(rune::Align::End).set_pr(10.1 * u);
                    }
                }
            }
            "checkbox" => {
                if let Some(u) = unit {
                    node.style.set_margin_right(6. * u);
                    node.set_border(1., if ink.r > 0.5 { Color::WHITE.alpha(0.20) } else { Color::BLACK.alpha(0.15) });
                }
            }
            "listitem" => {
                if let Some(u) = unit {
                    node.style.set_margin_top(0.);
                    if let Some(content) = node.children.get_mut(1) {
                        for block in content.children.iter_mut().skip(1) {
                            if block.role_name() == "text" {
                                block.style.set_margin_top(16. * u);
                            }
                        }
                    }
                    if let Some(bullet) = node.children.first_mut()
                        && bullet.text.as_ref().is_some_and(|t| &*t.content == "•")
                    {
                        let size = if depth == 2 { 6. } else { 5.5 };
                        let dot = el().ml((12. - size / 2.) * u).mt((13.8 - size / 2.) * u).size(size * u, size * u);
                        let dot = match depth {
                            1 => dot.radius(size * u / 2.).fill(ink),
                            2 => dot.radius(size * u / 2.).border(1., ink),
                            _ => dot.fill(ink),
                        };
                        *bullet = el().w(32. * u).h(26. * u).a11y_hidden().child(dot);
                    }
                }
            }
            _ => {}
        }
        for child in &mut node.children {
            visit(child, ink, unit, digits, depth)
        }
    }
    let mut body = md.render(style);
    if contains_list(&body) {
        visit(&mut body, ink, unit, 0, 0);
    }
    body
}

#[cfg(test)]
mod tests {
    use super::picture;

    #[cfg(feature = "rune")]
    #[test]
    fn numbered_markers_are_semibold_but_their_text_is_regular() {
        use rune::{Color, El, TextStyle};
        use rune_kit::{Markdown, MarkdownStyle};
        fn check(el: &El, ink: Color, markers: &mut Vec<String>) {
            if let Some(text) = &el.text {
                if el.role_name() == "list-marker" {
                    assert_eq!(text.style.weight, 600.);
                    assert_eq!(text.color, ink);
                    markers.push(text.content.to_string());
                } else {
                    assert_eq!(text.style.weight, 400.);
                }
            }
            for child in &el.children {
                check(child, ink, markers)
            }
        }
        for dark in [false, true] {
            let ink = if dark { Color::WHITE } else { Color::BLACK };
            let style = MarkdownStyle::neutral(dark).text(ink).body_font(TextStyle::new(14., 400.));
            let md = Markdown::new("9. First\n10. Second\n    1. Nested\n\n- Bullet\n- [ ] Task").tasks_read_only();
            let mut markers = Vec::new();
            check(&super::render(md, &style, ink, Some(1.)), ink, &mut markers);
            assert_eq!(markers, ["9.", "10.", "1."]);
        }
    }
    #[cfg(feature = "rune")]
    #[test]
    fn breaks_and_alerts_preserve_literals_and_nested_markdown() {
        let md = "a<BR />b `<br>`

> [!NOTE]
> **Read** [this](https://example.org).

```
> [!TIP]
> <br>
```";
        let fixed = super::prepare(md, None).unwrap();
        assert_eq!(fixed, md.replacen("<BR />", "  \n", 1).replace("[!NOTE]\n", "[!NOTE]\n>\n"));
    }
    #[cfg(feature = "rune")]
    #[test]
    fn copy_table_uses_source_without_sibling_blocks() {
        let table = "| A | B |\n|---|---:|\n| `a` | **2** |";
        let md = format!("Before\n\n{table}\n\n```\n{table}\n```\n\nAfter");
        assert_eq!(super::tables(&md), [table]);
        let cell = table.replace("**2**", "a<br>b");
        assert_eq!(super::prepare(&cell, None).unwrap(), cell);
    }
    #[test]
    fn reads_pictures_from_files_alone() {
        let at = |url| picture(url, Some("/work")).map(|p| p.display().to_string());
        assert_eq!(at("a%20b.png").as_deref(), Some("/work/a b.png"));
        assert_eq!(at("./out/a.png").as_deref(), Some("/work/out/a.png"));
        assert_eq!(at("out/a%23b.png?v=2#preview").as_deref(), Some("/work/out/a#b.png"));
        assert_eq!(at("file://host/a.png"), None);
        assert_eq!(at("/tmp/a.png").as_deref(), Some("/tmp/a.png"));
        assert_eq!(at("file:///tmp/a.png").as_deref(), Some("/tmp/a.png"));
        for web in ["https://a.b/c.png", "HTTP://a.b/c.png", "//a.b/c.png", "ftp:a"] {
            assert_eq!(at(web), None, "{web}");
        }
        assert_eq!(picture("a.png", None), None);
    }
}

#[cfg(feature = "rune")]
pub(crate) fn alert(marker: &str) -> Option<(&'static str, &'static str)> {
    match marker {
        "[!NOTE]" => Some(("md-alert-note", "Note")),
        "[!TIP]" => Some(("md-alert-tip", "Tip")),
        "[!IMPORTANT]" => Some(("md-alert-important", "Important")),
        "[!WARNING]" => Some(("md-alert-warning", "Warning")),
        "[!CAUTION]" => Some(("md-alert-caution", "Caution")),
        _ => None,
    }
}

/// Parse only messages with potential Cascade extensions. Source positions
/// keep literal examples, escapes and nested links out of the replacements.
#[cfg(feature = "rune")]
pub(crate) fn prepare(source: &str, folder: Option<&str>) -> Option<String> {
    use crate::synara::{Rules, repair_tables, rewrite};
    use markdown::mdast::Node;
    let fixed = source.contains('|').then(|| repair_tables(source)).flatten();
    let br = source.contains('<') && source.as_bytes().windows(3).any(|s| s.eq_ignore_ascii_case(b"<br"));
    if !source.contains("[[") && !source.contains("[!") && !br {
        return fixed;
    }
    let mut options = markdown::ParseOptions::gfm();
    (options.constructs.html_flow, options.constructs.html_text) = (false, false);
    let Ok(mut root) = markdown::to_mdast(fixed.as_deref().unwrap_or(source), &options) else { return fixed };
    rewrite(&mut root, source, &Rules::Agent { root: folder.map(Into::into) });

    fn apply(node: &Node, text: &mut String, in_table: bool) {
        // A physical newline in a pipe table would terminate the row.
        let in_table = in_table || matches!(node, Node::Table(_));
        if !in_table
            && let Node::Break(b) = node
            && let Some(p) = &b.position
        {
            let range = p.start.offset..p.end.offset;
            if text.get(range.clone()).is_some_and(|tag| tag.starts_with('<')) {
                text.replace_range(range, "  \n");
            }
        } else if let Node::Link(link) = node
            && let Some(p) = &link.position
        {
            let range = p.start.offset..p.end.offset;
            if text.get(range.clone()).is_some_and(|s| s.starts_with("[[") && s.ends_with("]]"))
                && link.url.starts_with("file://")
                && let [Node::Text(label)] = link.children.as_slice()
            {
                let label = label.value.replace('\\', "\\\\").replace('[', "\\[");
                text.replace_range(range, &format!("[{label}](<{}>)", link.url));
            }
        } else if let Some(children) = node.children() {
            for child in children.iter().rev() {
                apply(child, text, in_table)
            }
            // Isolate a GitHub alert's title so its frame can style it without
            // rebuilding the remaining Markdown or losing its link handlers.
            if let Node::Blockquote(q) = node
                && let Some(Node::Paragraph(first)) = q.children.first()
                && let Some(p) = &first.position
                && let Some(line) = text.get(p.start.offset..).and_then(|s| s.lines().next())
                && alert(line.trim_end()).is_some()
            {
                let end = p.start.offset + line.len();
                if p.end.offset > end {
                    text.insert_str(end, "\n>");
                }
            }
        }
    }
    let mut out = fixed.unwrap_or_else(|| source.to_owned());
    apply(&root, &mut out, false);
    Some(out)
}

#[cfg(all(test, feature = "rune"))]
#[test]
fn note_links_respect_code_escapes_and_the_worktree() {
    let text = r"[[Plan B]] `[[example]]` \[[escaped]] [[/src/a.rs|source]]";
    assert_eq!(
        prepare(text, Some("/work")).unwrap(),
        r"[Plan B](<file:///work/Plan%20B.md>) `[[example]]` \[[escaped]] [source](<file:///src/a.rs>)"
    );
}
