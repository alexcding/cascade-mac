//! The Mac app's translations. `tr` is for words written in this source only:
//! names, prompts and anything a person, a service or a tool wrote is shown as it is.
use std::{collections::HashMap, sync::OnceLock};

static WORDS: OnceLock<HashMap<String, String>> = OnceLock::new();

/// The words in the chosen language, or the English they are written in.
pub fn tr(english: &str) -> &str {
    WORDS
        .get()
        .and_then(|w| w.get(english))
        .map_or(english, String::as_str)
}
/// The backend's own words for a part of an automation, which come in English.
pub fn said<'a>(v: &'a serde_json::Value, key: &str) -> &'a str {
    tr(v[key].as_str().unwrap_or_default())
}
/// `tr` for words with values in them: each `%@` takes the next value, `%2$@` the second.
pub fn trf(english: &str, values: &[&dyn std::fmt::Display]) -> String {
    let words = tr(english);
    let (mut out, mut rest, mut next) = (String::with_capacity(words.len() + 16), words, 0);
    while let Some(at) = rest.find('%') {
        out.push_str(&rest[..at]);
        rest = &rest[at + 1..];
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        let (which, len) = if let Some(tail) = rest.strip_prefix('%') {
            out.push('%');
            rest = tail;
            continue;
        } else if rest.starts_with('@') {
            next += 1;
            (next, 1)
        } else if digits > 0 && rest[digits..].starts_with("$@") {
            (rest[..digits].parse().unwrap_or(0), digits + 2)
        } else {
            out.push('%');
            continue;
        };
        if let Some(value) = values.get(usize::wrapping_sub(which, 1)) {
            out.push_str(&value.to_string())
        }
        rest = &rest[len..];
    }
    out + rest
}
/// The English a translated label stands for.
pub fn english(words: &str) -> Option<&'static str> {
    WORDS
        .get()?
        .iter()
        .find(|(_, w)| *w == words)
        .map(|(e, _)| e.as_str())
}
/// Reads one language of a catalog made by `localize.py`. English and an unknown language read none.
fn catalog(folder: &std::path::Path, language: &str) -> Option<HashMap<String, String>> {
    let plain = |b: u8| b.is_ascii_alphanumeric() || b == b'-';
    if language.is_empty() || !language.bytes().all(plain) {
        return None;
    }
    serde_json::from_slice(&std::fs::read(folder.join(format!("{language}.json"))).ok()?).ok()
}
/// Called once, before the first window or menu is built.
#[cfg(target_os = "macos")]
pub fn load() {
    // Development only: preview one catalog without a bundle.
    if cfg!(debug_assertions)
        && let Ok(file) = std::env::var("CASCADE_RUNE_CATALOG")
        && let Some(words) = std::fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok())
    {
        let _ = WORDS.set(words);
        return;
    }
    let folder = std::env::current_exe()
        .ok()
        .and_then(|p| Some(p.parent()?.parent()?.join("Resources/Localizations")));
    let Some(folder) = folder else { return };
    let available: Vec<String> = std::fs::read_dir(&folder)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| Some(e.path().file_stem()?.to_str()?.to_owned()))
        .collect();
    if let Some(words) = cascade_media::outside::language(&available)
        .and_then(|language| catalog(&folder, &language))
    {
        let _ = WORDS.set(words);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn values_go_where_the_words_put_them() {
        assert_eq!(trf("Delete “%@”?", &[&"100% %@"]), "Delete “100% %@”?");
        assert_eq!(trf("%2$@ of %1$@, %%", &[&1, &"b"]), "b of 1, %");
        assert_eq!(trf("%@ and %@ at 5%", &[&"a"]), "a and  at 5%");
    }
    #[test]
    fn a_catalog_is_read_by_language_and_english_needs_none() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("ja.json"), r#"{"Refresh":"更新"}"#).unwrap();
        assert_eq!(catalog(dir.path(), "ja").unwrap()["Refresh"], "更新");
        for none in ["", "en", "../ja", "xx"] {
            assert!(catalog(dir.path(), none).is_none());
        }
        assert_eq!(tr("Refresh"), "Refresh");
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn the_system_picks_among_the_languages_offered() {
        let offered = ["ja".to_owned(), "fr".to_owned()];
        let pick = cascade_media::outside::language(&offered);
        assert!(pick.is_none_or(|l| offered.contains(&l)));
    }
}
