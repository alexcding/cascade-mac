//! Which dollar signs are maths, ported from Synara's `protectLiteralMarkdownDollars`
//! (`ChatMarkdown.tsx`): the others are hidden from the parser and put back in its tree, so that
//! "$5 and $10" and `$HOME` neither become maths nor pair up with a formula's dollars.
use markdown::mdast::Node;

/// Stands in for a literal dollar while parsing. One byte, so no source offset moves.
const LITERAL: u8 = 1;

pub(crate) fn protect(source: &str) -> Option<String> {
    if !source.contains('$') || source.as_bytes().contains(&LITERAL) {
        return None;
    }
    let mut out = source.as_bytes().to_vec();
    let v = source.as_bytes();
    let mut at = 0;
    while at < v.len() {
        if let Some(end) = fence_end(v, at) {
            at = end;
        } else if v[at] == b'`' {
            let run = run(v, at, b'`');
            match code_end(v, at + run, run) {
                Some(end) => at = end,
                None => break,
            }
        } else {
            let end = (at..v.len()).find(|&i| v[i] == b'`' || fence_end(v, i).is_some()).unwrap_or(v.len());
            prose(&v[at..end], &mut out[at..end]);
            at = end;
        }
    }
    // Only ASCII bytes were replaced, by an ASCII one.
    String::from_utf8(out).ok()
}

fn run(v: &[u8], at: usize, marker: u8) -> usize {
    v[at..].iter().take_while(|&&b| b == marker).count()
}

fn fence_end(v: &[u8], at: usize) -> Option<usize> {
    let marker = v[at];
    if !(at == 0 || v[at - 1] == b'\n') || !matches!(marker, b'`' | b'~') {
        return None;
    }
    let length = run(v, at, marker);
    if length < 3 {
        return None;
    }
    let line = |from: usize| v[from..].iter().position(|&b| b == b'\n').map(|i| from + i + 1);
    let mut cursor = line(at);
    while let Some(start) = cursor.filter(|&start| start < v.len()) {
        if v[start] == marker && run(v, start, marker) >= length {
            return Some(line(start).unwrap_or(v.len()));
        }
        cursor = line(start);
    }
    Some(v.len())
}

fn code_end(v: &[u8], from: usize, length: usize) -> Option<usize> {
    let mut at = from;
    while at < v.len() {
        let n = run(v, at, b'`');
        if n == length {
            return Some(at + n);
        }
        at += n.max(1);
    }
    None
}

fn bracket_end(v: &[u8], start: usize, open: u8, close: u8) -> Option<usize> {
    let (mut depth, mut at) = (0, start);
    while at < v.len() {
        match v[at] {
            b'\\' => at += 1,
            b if b == open => depth += 1,
            b if b == close => {
                depth -= 1;
                if depth == 0 {
                    return Some(at);
                }
            }
            _ => {}
        }
        at += 1;
    }
    None
}

fn link_end(v: &[u8], at: usize) -> Option<usize> {
    let start = if v[at] == b'!' && v.get(at + 1) == Some(&b'[') { at + 1 } else { at };
    if v[start] != b'[' {
        return None;
    }
    let close = bracket_end(v, start, b'[', b']')?;
    if v.get(close + 1) != Some(&b'(') {
        return None;
    }
    Some(bracket_end(v, close + 1, b'(', b')')? + 1)
}

fn closing(v: &[u8], from: usize) -> Option<usize> {
    let mut at = from;
    while at < v.len() {
        if v[at] == b'\\' {
            at += 2;
        } else if let Some(end) = link_end(v, at) {
            if v[at..end].contains(&b'$') {
                return None;
            }
            at = end;
        } else if v[at] == b'$' {
            return (at > 0 && !v[at - 1].is_ascii_whitespace()).then_some(at);
        } else {
            at += 1;
        }
    }
    None
}

fn looks_like_math(content: &[u8]) -> bool {
    let text = content.trim_ascii();
    if text.is_empty() {
        return false;
    }
    if (2..=32).contains(&text.len())
        && text[0].is_ascii_uppercase()
        && text.iter().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || *b == b'_')
    {
        return false;
    }
    if text.iter().any(|b| b"\\^_=+-*/<>()[]{}".contains(b)) {
        return true;
    }
    let digits = text.iter().take_while(|b| b.is_ascii_digit() || **b == b'.').count();
    let word = &text[digits..];
    word.first().is_some_and(u8::is_ascii_alphabetic) && word.len() <= 16 && word.iter().all(u8::is_ascii_alphanumeric)
}

fn can_open(v: &[u8], at: usize) -> bool {
    match v.get(at + 1) {
        None => false,
        Some(next) if next.is_ascii_whitespace() => false,
        Some(next) if next.is_ascii_digit() => closing(v, at + 1).is_some_and(|end| {
            let content = &v[at + 1..end];
            !v.get(end + 1).is_some_and(u8::is_ascii_digit)
                && !content.contains(&b'\n')
                && looks_like_math(content)
        }),
        Some(_) => true,
    }
}

fn prose(v: &[u8], out: &mut [u8]) {
    let mut at = 0;
    while at < v.len() {
        if v[at] == b'\\' && v.get(at + 1) == Some(&b'$') {
            at += 2;
        } else if let Some(end) = link_end(v, at) {
            out[at..end].iter_mut().filter(|b| **b == b'$').for_each(|b| *b = LITERAL);
            at = end;
        } else if v[at..].starts_with(b"$$") {
            match v[at + 2..].windows(2).position(|pair| pair == b"$$") {
                Some(end) => at += end + 4,
                None => {
                    out[at..at + 2].fill(LITERAL);
                    at += 2;
                }
            }
        } else if v[at] == b'$' {
            match can_open(v, at).then(|| closing(v, at + 1)).flatten() {
                Some(end) => {
                    if !looks_like_math(&v[at + 1..end]) {
                        (out[at], out[end]) = (LITERAL, LITERAL);
                    }
                    at = end + 1;
                }
                None => {
                    out[at] = LITERAL;
                    at += 1;
                }
            }
        } else {
            at += 1;
        }
    }
}

/// Puts the literal dollars back.
pub(crate) fn restore(node: &mut Node) {
    let fix = |text: &mut String| {
        if text.as_bytes().contains(&LITERAL) {
            *text = text.replace(LITERAL as char, "$");
        }
    };
    match node {
        Node::Text(text) => fix(&mut text.value),
        Node::Html(html) => fix(&mut html.value),
        Node::Code(code) => fix(&mut code.value),
        Node::InlineCode(code) => fix(&mut code.value),
        Node::InlineMath(math) => fix(&mut math.value),
        Node::Math(math) => fix(&mut math.value),
        Node::Link(link) => fix(&mut link.url),
        Node::Definition(definition) => fix(&mut definition.url),
        Node::Image(image) => {
            fix(&mut image.url);
            fix(&mut image.alt);
        }
        _ => {}
    }
    for child in node.children_mut().into_iter().flatten() {
        restore(child);
    }
}

#[cfg(test)]
mod tests {
    use super::protect;
    fn shown(source: &str) -> String {
        protect(source).map_or(source.into(), |text| text.replace('\u{1}', "#"))
    }

    #[test]
    fn only_maths_keeps_its_dollars() {
        assert_eq!(shown("Prices are $5 and $10, $HOME, maths $x$ or $\\frac{a}{b}$."), "Prices are #5 and #10, #HOME, maths $x$ or $\\frac{a}{b}$.");
        assert_eq!(shown("`$a` costs $5\n```\n$x\n```\n$$\na\n$$"), "`$a` costs #5\n```\n$x\n```\n$$\na\n$$");
        assert_eq!(shown("[a $x$](b$c) and $PATH$ and $2x$"), "[a #x#](b#c) and #PATH# and $2x$");
        assert_eq!(shown("é $5 ü $"), "é #5 ü #");
    }
}
