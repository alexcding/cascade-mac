//! Install data-only VS Code file icon themes. Never run an extension or fetch
//! a Marketplace package. All I/O and manifest parsing runs on a worker.
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use std::{
    collections::HashMap,
    fs,
    io::{self, Read, Write},
    path::{Component, Path, PathBuf},
    time::Duration,
};
use url::Url;

pub const DEFAULT: &str = "vscode-icons-team.vscode-icons/vscode-icons";
const MAX_PACKAGE: u64 = 100 << 20;
const MAX_FILE: u64 = 50 << 20;
const MAX_UNPACKED: u64 = 500 << 20;
const MAX_FILES: usize = 20_000;
const UNSAFE: &str = "The package contains a link or a path outside its folder.";
const LARGE: &str = "The icon theme exceeds the package size limits.";

pub fn extension_id(text: &str) -> Option<String> {
    let text = text.trim();
    let id = if let Some(id) = text.strip_prefix("vscode:extension/") {
        id.into()
    } else if let Ok(url) = Url::parse(text) {
        if !matches!(url.scheme(), "https" | "http") {
            return None;
        }
        match url.host_str()? {
            "marketplace.visualstudio.com" => url
                .query_pairs()
                .find(|(k, _)| k == "itemName")?
                .1
                .into_owned(),
            "open-vsx.org" | "www.open-vsx.org" => {
                let mut path = url.path_segments()?;
                if path.next()? != "extension" {
                    return None;
                }
                format!("{}.{}", path.next()?, path.next()?)
            }
            _ => return None,
        }
    } else {
        text.into()
    };
    valid(&id).then_some(id)
}
fn valid(id: &str) -> bool {
    let Some((publisher, name)) = id.split_once('.') else {
        return false;
    };
    let ok = |s: &str| s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric);
    ok(publisher)
        && ok(name)
        && !id.contains("..")
        && !id.ends_with('.')
        && id.len() <= 240
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
}

// Resolve paths relative to a manifest inside the extension. A manifest can
// legitimately use ../../icons, but cannot climb above the extension root.
fn relative(base: &Path, raw: &str) -> Option<PathBuf> {
    if raw.is_empty() || raw.contains(['\\', ':', '\0']) {
        return None;
    }
    let mut path = base.to_owned();
    for c in Path::new(raw).components() {
        match c {
            Component::Normal(part) => path.push(part),
            Component::CurDir => (),
            Component::ParentDir if path.pop() => (),
            _ => return None,
        }
    }
    Some(path)
}
fn read(root: &Path, relative: &Path, limit: u64) -> Result<Vec<u8>> {
    let path = root.join(relative).canonicalize()?;
    ensure!(path.starts_with(root), UNSAFE);
    let f = fs::File::open(path)?;
    let metadata = f.metadata()?;
    ensure!(metadata.is_file() && metadata.len() <= limit, LARGE);
    let mut bytes = Vec::new();
    f.take(limit + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() as u64 <= limit, LARGE);
    Ok(bytes)
}
type Map = HashMap<String, String>;
#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Rules {
    file: Option<String>,
    file_names: Map,
    file_extensions: Map,
    language_ids: Map,
}
impl Rules {
    fn normalize(&mut self) {
        for map in [&mut self.file_names, &mut self.file_extensions] {
            *map = map
                .drain()
                .map(|(name, id)| (name.to_lowercase(), id))
                .collect();
        }
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Definition {
    icon_path: Option<String>,
    font_character: Option<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    icon_definitions: HashMap<String, Definition>,
    #[serde(flatten)]
    base: Rules,
    #[serde(default)]
    light: Rules,
}
#[derive(Deserialize)]
struct Languages {
    extensions: Map,
    filenames: Map,
}
pub struct Theme {
    root: PathBuf,
    files: HashMap<String, PathBuf>,
    base: Rules,
    light: Rules,
    languages: Languages,
}
impl Theme {
    fn load(root: &Path, manifest: &Path) -> Result<Self> {
        let bytes = read(root, manifest, 8 << 20)?;
        let mut m: Manifest = match serde_json::from_slice(&bytes) {
            Ok(m) => m,
            Err(_) => json5::from_str(std::str::from_utf8(&bytes)?)
                .context("Invalid file icon manifest")?,
        };
        m.base.normalize();
        m.light.normalize();
        let base = manifest.parent().unwrap_or(Path::new(""));
        let font = m
            .icon_definitions
            .values()
            .any(|d| d.font_character.is_some());
        let files: HashMap<_, _> = m
            .icon_definitions
            .into_iter()
            .filter_map(|(id, d)| Some((id, relative(base, &d.icon_path?)?)))
            .collect();
        if files.is_empty() {
            if font {
                bail!("This theme uses a font. Choose an image-based theme.")
            }
            bail!("This theme contains no supported file icons.")
        }
        let languages = serde_json::from_slice(include_bytes!(
            "../../../../macos/Resources/VSCodeLanguages.bundle/languages.json"
        ))?;
        Ok(Self {
            root: root.into(),
            files,
            base: m.base,
            light: m.light,
            languages,
        })
    }
    pub fn icon(&self, filename: &str, light: bool) -> Option<&Path> {
        let name = filename.rsplit(['/', '\\']).next()?.to_lowercase();
        let extensions = || {
            name.match_indices('.')
                .map(|(i, _)| &name[i + 1..])
                .filter(|v| !v.is_empty())
        };
        let language = self
            .languages
            .filenames
            .get(&name)
            .or_else(|| extensions().find_map(|s| self.languages.extensions.get(s)));
        let rules = [light.then_some(&self.light), Some(&self.base)];
        for step in 0..4 {
            for r in rules.into_iter().flatten() {
                let key = match step {
                    0 => r.file_names.get(&name),
                    1 => extensions().find_map(|e| r.file_extensions.get(e)),
                    2 => language.and_then(|l| r.language_ids.get(l)),
                    _ => r.file.as_ref(),
                };
                if let Some(path) = key.and_then(|id| self.files.get(id)) {
                    return Some(path);
                }
            }
        }
        None
    }
    pub fn render(&self, path: &Path) -> Option<rune::Pixels> {
        let bytes = read(&self.root, path, 2 << 20).ok()?;
        let limits = rune::image::ImageLimits::new()
            .with_max_side(1024)
            .with_max_alloc(8 << 20);
        let (w, h, rgba) = if path.extension()?.eq_ignore_ascii_case("svg") {
            let (w, h, _, rgba) =
                rune::image::native_svg::svg_rgba_with_size_and_limits(&bytes, 40, limits).ok()?;
            (w, h, rgba)
        } else {
            rune::image::raster_rgba_contain(&bytes, 40, 40, limits).ok()?
        };
        Some(rune::Pixels::from_rgba(w, h, rgba))
    }
}
#[derive(Clone)]
pub struct Choice {
    pub id: String,
    pub label: String,
    manifest: PathBuf,
}
struct Package {
    id: String,
    choices: Vec<Choice>,
}
fn package(folder: &Path) -> Result<Package> {
    #[derive(Deserialize)]
    struct Info {
        publisher: String,
        name: String,
        contributes: Option<Contributions>,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Contributions {
        icon_themes: Option<Vec<Entry>>,
    }
    #[derive(Deserialize)]
    struct Entry {
        id: String,
        label: Option<String>,
        path: String,
    }
    let info: Info = serde_json::from_slice(&read(folder, Path::new("package.json"), 4 << 20)?)?;
    let id = format!("{}.{}", info.publisher, info.name);
    ensure!(valid(&id), "Invalid extension ID");
    let labels: Map = read(folder, Path::new("package.nls.json"), 1 << 20)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default();
    let mut choices = vec![];
    for e in info
        .contributes
        .and_then(|c| c.icon_themes)
        .unwrap_or_default()
    {
        let Some(manifest) = relative(Path::new(""), &e.path) else {
            continue;
        };
        if e.id.is_empty() || e.id.contains('/') {
            continue;
        }
        let mut label = e.label.unwrap_or_else(|| e.id.clone());
        if let Some(key) = label.strip_prefix('%').and_then(|s| s.strip_suffix('%')) {
            label = labels.get(key).unwrap_or(&e.id).clone();
        }
        choices.push(Choice {
            id: format!("{id}/{}", e.id),
            label,
            manifest,
        });
    }
    ensure!(
        !choices.is_empty(),
        "This extension has no file icon themes."
    );
    Ok(Package { id, choices })
}

pub struct Library(pub PathBuf);
impl Library {
    pub fn prepare(&self, bundle: &Path) -> Result<()> {
        fs::create_dir_all(&self.0)?;
        ensure!(!self.0.is_symlink(), UNSAFE);
        let id = DEFAULT.split_once('/').unwrap().0;
        let marker = self.0.join(format!(".bundled-{id}"));
        if !marker.exists() {
            if !self.0.join(id).exists() {
                self.install_file(bundle, id)?;
            }
            fs::File::create_new(marker)?;
        }
        Ok(())
    }
    pub fn choices(&self) -> Result<Vec<Choice>> {
        ensure!(!self.0.is_symlink(), UNSAFE);
        let mut choices = Vec::new();
        for entry in fs::read_dir(&self.0)?.flatten() {
            let folder = entry.path();
            if !entry.file_type()?.is_dir() {
                continue;
            }
            let Some(id) = folder
                .file_name()
                .and_then(|s| s.to_str())
                .filter(|s| valid(s))
            else {
                continue;
            };
            if let Ok(p) = package(&folder.canonicalize()?)
                && p.id == id
            {
                choices.extend(p.choices)
            }
        }
        choices.sort_by_cached_key(|c| c.label.to_lowercase());
        Ok(choices)
    }
    pub fn theme(&self, choice: &Choice) -> Result<Theme> {
        let (id, _) = choice.id.split_once('/').context("Invalid theme ID")?;
        let folder = self.folder(id)?;
        Theme::load(&folder.canonicalize()?, &choice.manifest)
    }
    fn folder(&self, id: &str) -> Result<PathBuf> {
        ensure!(valid(id) && !self.0.is_symlink(), UNSAFE);
        let path = self.0.join(id);
        ensure!(!path.is_symlink(), UNSAFE);
        Ok(path)
    }
    pub fn remove(&self, choice: &str) -> Result<()> {
        let (id, _) = choice.split_once('/').context("Invalid theme ID")?;
        let folder = self.folder(id)?;
        let p = package(&folder.canonicalize()?)?;
        ensure!(
            p.id == id && p.choices.iter().any(|c| c.id == choice),
            "Theme not installed"
        );
        fs::remove_dir_all(folder)?;
        Ok(())
    }
    fn install_file(&self, path: &Path, expected: &str) -> Result<Vec<Choice>> {
        let f = fs::File::open(path)?;
        ensure!(f.metadata()?.len() <= MAX_PACKAGE, LARGE);
        let mut archive = zip::ZipArchive::new(f).context("Cannot read the VSIX package")?;
        ensure!(archive.len() <= MAX_FILES, LARGE);
        fs::create_dir_all(&self.0)?;
        ensure!(!self.0.is_symlink(), UNSAFE);
        let staging = tempfile::Builder::new()
            .prefix(".incoming-")
            .tempdir_in(&self.0)?;
        let mut total = 0;
        for i in 0..archive.len() {
            let mut file = archive.by_index(i)?;
            let name = file.name()?.into_owned();
            ensure!(
                !file.is_symlink()
                    && !name.contains(['\\', ':', '\0'])
                    && !name.split('/').any(|c| c == ".."),
                UNSAFE
            );
            let relative = file.enclosed_name().context(UNSAFE)?;
            if !relative.starts_with("extension") || file.is_dir() {
                continue;
            }
            let size = file.size();
            ensure!(size <= MAX_FILE, LARGE);
            total += size;
            ensure!(total <= MAX_UNPACKED, LARGE);
            let dest = staging.path().join(relative);
            fs::create_dir_all(dest.parent().context(UNSAFE)?)?;
            let mut out = fs::File::create_new(&dest)?;
            let n = io::copy(&mut file.by_ref().take(size), &mut out)?;
            ensure!(
                n == size && file.read(&mut [0])? == 0,
                "Invalid uncompressed file size"
            );
        }
        let folder = staging.path().join("extension").canonicalize()?;
        let p = package(&folder)?;
        ensure!(
            p.id.eq_ignore_ascii_case(expected),
            "The downloaded package has a different extension ID."
        );
        let mut error = None;
        for choice in &p.choices {
            match Theme::load(&folder, &choice.manifest) {
                Ok(_) => {
                    error = None;
                    break;
                }
                Err(e) => error = Some(e),
            }
        }
        if let Some(e) = error {
            return Err(e);
        }
        let dest = self.folder(&p.id)?;
        let previous = staging.path().join("previous");
        if dest.exists() {
            ensure!(
                package(&dest.canonicalize()?)?.id == p.id,
                "Existing folder is not the expected theme"
            );
            fs::rename(&dest, &previous)?;
        }
        if let Err(e) = fs::rename(&folder, &dest) {
            if previous.exists()
                && let Err(restore) = fs::rename(&previous, &dest)
            {
                let path = staging.keep();
                bail!(
                    "Could not restore the previous theme at {}: {restore}",
                    path.display()
                )
            }
            return Err(e.into());
        }
        Ok(p.choices)
    }
    pub fn download(&self, text: &str) -> Result<Vec<Choice>> {
        let id = extension_id(text)
            .context("Enter an Open VSX or Marketplace link, or publisher.name.")?;
        let (publisher, name) = id.split_once('.').unwrap();
        let agent = ureq::Agent::config_builder()
            .https_only(true)
            .timeout_global(Some(Duration::from_secs(45)))
            .build()
            .new_agent();
        let mut listing = agent
            .get(format!("https://open-vsx.org/api/{publisher}/{name}"))
            .call()
            .with_context(|| format!("Could not find {id} on Open VSX"))?;
        let meta: serde_json::Value = serde_json::from_slice(
            &listing
                .body_mut()
                .with_config()
                .limit(2 << 20)
                .read_to_vec()?,
        )?;
        let url = Url::parse(
            meta["files"]["download"]
                .as_str()
                .context("No package available on Open VSX")?,
        )?;
        ensure!(
            url.scheme() == "https" && url.host_str() == Some("open-vsx.org"),
            "Unexpected Open VSX download address"
        );
        let mut response = agent.get(url.as_str()).call()?;
        let mut file = tempfile::NamedTempFile::new()?;
        let n = io::copy(
            &mut response.body_mut().as_reader().take(MAX_PACKAGE + 1),
            &mut file,
        )?;
        ensure!(n <= MAX_PACKAGE, LARGE);
        file.flush()?;
        self.install_file(file.path(), &id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zip::{ZipWriter, write::SimpleFileOptions};
    #[test]
    fn links_only_identify_open_vsx_extensions() {
        for s in [
            "pub.tools",
            "  pub.tools  ",
            "vscode:extension/pub.tools",
            "https://marketplace.visualstudio.com/items?itemName=pub.tools",
            "https://open-vsx.org/extension/pub/tools/2.0",
        ] {
            assert_eq!(extension_id(s).as_deref(), Some("pub.tools"))
        }
        for s in [
            "../abc",
            "publisher/abc",
            "publisher.name..etc",
            "https://other.org/extension/pub/tools",
            "/tmp/extension.vsix",
            "https://open-vsx.org/extension/pub/..",
            "vscode:extension/x.bad%2fpath",
            "file://open-vsx.org/extension/pub/tools",
        ] {
            assert!(extension_id(s).is_none(), "{s}")
        }
    }
    #[test]
    fn bundled_selection_loads_both_palettes_and_stays_removed() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let lib = Library(tmp.path().join("IconThemes"));
        let bundle = super::super::bundled();
        lib.prepare(&bundle)?;
        let choices = lib.choices()?;
        assert_eq!(choices.len(), 1);
        assert_eq!(choices[0].id, DEFAULT);
        let theme = lib.theme(&choices[0])?;
        for name in super::super::SAMPLES {
            for light in [true, false] {
                let path = theme
                    .icon(name, light)
                    .with_context(|| format!("No icon for {name}"))?;
                let icon = theme
                    .render(path)
                    .with_context(|| format!("Cannot draw {name} from {path:?}"))?;
                assert!(
                    icon.rgba().as_chunks::<4>().0.iter().any(|px| px[3] > 0),
                    "{name}"
                )
            }
        }
        lib.remove(DEFAULT)?;
        lib.prepare(&bundle)?;
        assert!(lib.choices()?.is_empty());
        Ok(())
    }
    fn vsix(path: &Path, manifest: &str, link: bool) -> Result<()> {
        let f = fs::File::create(path)?;
        let mut z = ZipWriter::new(f);
        let opts = SimpleFileOptions::default();
        z.start_file("extension/package.json", opts)?;
        z.write_all(br#"{"publisher":"abc","name":"icons","contributes":{"iconThemes":[{"id":"test","label":"%name%","path":"./dist/manifest.json"}]}}"#)?;
        z.start_file("extension/package.nls.json", opts)?;
        z.write_all(br#"{"name":"Example icons"}"#)?;
        z.start_file("extension/dist/manifest.json", opts)?;
        z.write_all(manifest.as_bytes())?;
        if link {
            z.add_symlink("extension/icons/link", "../other", opts)?;
        }
        z.finish()?;
        Ok(())
    }
    #[test]
    fn manifests_match_swift_order_and_failed_reinstall_preserves_package() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let archive = tmp.path().join("pkg.vsix");
        let lib = Library(tmp.path().join("IconThemes"));
        let manifest = r#"{
          // light gets first choice within each matching step
          "iconDefinitions":{
             "base":{"iconPath":"../base.svg"},"light":{"iconPath":"../sun.svg"},
             "typed":{"iconPath":"../typed.svg"},"lang":{"iconPath":"../lang.svg"},
             "outside":{"iconPath":"../../outside.svg"},
          },
          "file":"base","fileNames":{"EXACT.ts":"typed","bad":"outside"},
          "fileExtensions":{"d.TS":"typed","ts":"base","gitignore":"typed"},
          "languageIds":{"rust":"lang"},
          "light":{"fileExtensions":{"ts":"light"},"file":"light"}
        }"#;
        vsix(&archive, manifest, false)?;
        let installed = lib.install_file(&archive, "ABC.icons")?;
        assert_eq!(installed[0].label, "Example icons");
        let theme = lib.theme(&installed[0])?;
        for (file, light, want) in [
            ("folder/EXACT.TS", true, "typed.svg"),
            ("source.ts", true, "sun.svg"),
            ("x.D.ts", false, "typed.svg"),
            (".gitignore", false, "typed.svg"),
            ("src/main.rs", true, "lang.svg"),
            ("bad", false, "base.svg"),
        ] {
            assert_eq!(theme.icon(file, light), Some(Path::new(want)), "{file}")
        }
        assert!(lib.install_file(&archive, "wrong.id").is_err());
        vsix(&archive, manifest, true)?;
        assert!(lib.install_file(&archive, "abc.icons").is_err());
        for broken in [
            r#"{"iconDefinitions":{"only":{"fontCharacter":"a"}}}"#,
            r#"{"iconDefinitions":{"bad":{"iconPath":"../../x.svg"}}}"#,
            "{}",
        ] {
            vsix(&archive, broken, false)?;
            assert!(lib.install_file(&archive, "abc.icons").is_err());
            assert_eq!(
                lib.theme(&installed[0])?.icon("main.rs", false),
                Some(Path::new("lang.svg"))
            );
        }
        vsix(&archive, &manifest.replace("lang.svg", "new.svg"), false)?;
        lib.install_file(&archive, "abc.icons")?;
        assert_eq!(
            lib.theme(&installed[0])?.icon("main.rs", false),
            Some(Path::new("new.svg"))
        );
        assert!(lib.remove("../abc.icons/test").is_err());
        Ok(())
    }
    #[test]
    #[ignore = "downloads a package from Open VSX into an isolated library"]
    fn download_from_open_vsx() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let lib = Library(tmp.path().join("IconThemes"));
        let choices = lib.download(
            "https://marketplace.visualstudio.com/items?itemName=PKief.material-icon-theme",
        )?;
        let t = lib.theme(&choices[0])?;
        let path = t
            .icon("lib.rs", false)
            .context("Missing Rust association")?;
        ensure!(t.render(path).is_some(), "Missing Rust glyph");
        Ok(())
    }
}
