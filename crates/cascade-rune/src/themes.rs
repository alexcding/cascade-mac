//! The reference app's colour tables. Palettes stay in read-only memory.
//! The terminal has the same choices for both appearances, the editor does not.
mod catalog;
use crate::settings::Preferences;
use rune::Color;
use rune_kit::syntax::{Syntax, SyntaxTheme};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Surface {
    Terminal,
    Editor,
}
#[derive(Default, Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct Pair {
    pub dark: String,
    pub light: String,
}

impl Preferences {
    fn pair(&self, surface: Surface) -> &Pair {
        match surface {
            Surface::Editor => &self.editor_theme,
            Surface::Terminal => &self.terminal_theme,
        }
    }
    pub fn select_theme(&mut self, surface: Surface, dark: bool, name: String) -> bool {
        if !name.is_empty() && !surface.names(dark).any(|n| n == name) {
            return false;
        }
        let pair = match surface {
            Surface::Editor => &mut self.editor_theme,
            Surface::Terminal => &mut self.terminal_theme,
        };
        if dark {
            pair.dark = name
        } else {
            pair.light = name
        }
        true
    }
    pub fn terminal_colors(&self, dark: bool) -> &'static Terminal {
        terminal(self.terminal_theme.get(dark))
            .unwrap_or_else(|| terminal(if dark { "Afterglow" } else { "Alabaster" }).unwrap())
    }
    pub fn code_colors(&self, dark: bool) -> &'static Code {
        code(self.editor_theme.get(dark), dark).unwrap_or(if dark { &DARK } else { &LIGHT })
    }
}
impl Pair {
    fn get(&self, dark: bool) -> &str {
        if dark { &self.dark } else { &self.light }
    }
}
impl Surface {
    pub fn names(self, dark: bool) -> impl Iterator<Item = &'static str> {
        let (codes, shells): (&[Code], &[Terminal]) = match self {
            Self::Terminal => (&[], catalog::SHELL),
            Self::Editor => (catalog::CODE, &[]),
        };
        codes
            .iter()
            .filter(move |c| c.1 == dark)
            .map(|c| c.0)
            .chain(shells.iter().map(|t| t.0))
    }
    pub fn selected(self, p: &Preferences, dark: bool) -> &'static str {
        let name = p.pair(self).get(dark);
        match self {
            Self::Editor => code(name, dark).map(|c| c.0),
            Self::Terminal => terminal(name).map(|t| t.0),
        }
        .unwrap_or("")
    }
}
fn terminal(name: &str) -> Option<&'static Terminal> {
    catalog::SHELL
        .binary_search_by_key(&name, |t| t.0)
        .ok()
        .map(|i| &catalog::SHELL[i])
}
fn code(name: &str, dark: bool) -> Option<&'static Code> {
    catalog::CODE.iter().find(|c| c.1 == dark && c.0 == name)
}

// Foreground, background, cursor, then the 16 indexed ANSI colours.
pub struct Terminal(&'static str, [u32; 19]);
impl Terminal {
    pub fn ink(&self) -> Color {
        Color::srgb(self.1[0])
    }
    pub fn background(&self) -> Color {
        Color::srgb(self.1[1])
    }
    pub fn cursor(&self) -> Color {
        Color::srgb(self.1[2])
    }
    pub fn slot(&self, index: u8) -> Color {
        Color::srgb(self.1[3 + usize::from(index)])
    }
}

// Background, text, selection, keyword, string, comment, number, function, type.
pub struct Code(&'static str, bool, [u32; 9]);
const LIGHT: Code = Code(
    "",
    false,
    [
        0xffffff, 0x16181d, 0xc9dcff, 0xcf222e, 0x0a3069, 0x6e7781, 0x0550ae, 0x8250df, 0x8250df,
    ],
);
const DARK: Code = Code(
    "",
    true,
    [
        0x1e1e1e, 0xe6e6e6, 0x3a4a66, 0xff7b72, 0xa5d6ff, 0x8b949e, 0x79c0ff, 0xd2a8ff, 0xd2a8ff,
    ],
);
impl Code {
    pub fn look(&self, family: &str, size: u8) -> cascade_chat_view::editor::Look {
        let [
            background,
            text,
            selection,
            keyword,
            string,
            comment,
            number,
            function,
            kind,
        ] = self.2;
        cascade_chat_view::editor::Look {
            dark: self.1,
            family: match family {
                "System Mono" | "Default" => String::new(),
                name => name.to_string(),
            },
            size: size as f32,
            background,
            text,
            selection,
            keyword,
            string,
            comment,
            number,
            function,
            kind,
        }
    }
    pub fn background(&self) -> Color {
        Color::srgb(self.2[0])
    }
    #[cfg(test)]
    pub fn selection(&self) -> Color {
        Color::srgb(self.2[2])
    }
    pub fn syntax(&self, kit: &rune_kit::Kit) -> SyntaxTheme {
        use Syntax::*;
        static BASE: [std::sync::OnceLock<SyntaxTheme>; 2] =
            [const { std::sync::OnceLock::new() }; 2];
        let mut theme = *BASE[self.1 as usize].get_or_init(|| SyntaxTheme::from_kit(kit));
        for (kind, index) in [
            (Keyword, 3),
            (String, 4),
            (Link, 4),
            (Regex, 4),
            (Comment, 5),
            (Number, 6),
            (Function, 7),
            (Type, 8),
            (Punctuation, 1),
            (Operator, 1),
            (Variable, 1),
            (Attribute, 7),
            (Property, 1),
            (Heading, 3),
        ] {
            theme = theme.with(kind, Color::srgb(self.2[index]))
        }
        theme
    }
}
