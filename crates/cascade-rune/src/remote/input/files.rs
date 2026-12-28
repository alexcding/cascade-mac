use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{
    collections::VecDeque,
    io::{Seek, SeekFrom, Write},
    path::PathBuf,
    sync::Arc,
};
const LOST: &str = "The Mac no longer has that attachment. Add it again.";
pub(super) const COUNT: usize = 40;
const LIMIT: usize = 25 * 1024 * 1024;

#[derive(Deserialize)]
pub(super) struct Piece {
    id: String,
    name: String,
    offset: usize,
    size: usize,
    data: String,
}
pub(super) struct Attachment {
    pub path: PathBuf,
    pub directory: Arc<tempfile::TempDir>,
}
struct Entry {
    owner: String,
    attachment: Attachment,
    size: usize,
    had: usize,
}
#[derive(Default)]
pub struct Uploads {
    entries: HashMap<Uuid, Entry>,
    order: VecDeque<Uuid>,
}
fn name(value: &str) -> String {
    let safe: String = value
        .chars()
        .map(|ch| {
            if ch.is_alphanumeric() || "._-".contains(ch) {
                ch
            } else {
                '-'
            }
        })
        .collect();
    let safe = safe.trim_start_matches(['.', '-']);
    if safe.is_empty() {
        return "file".into();
    }
    let (stem, suffix) = safe
        .rsplit_once('.')
        .filter(|(_, ext)| ext.len() <= 12)
        .map_or((safe, String::new()), |(s, e)| (s, format!(".{e}")));
    let mut kept = String::new();
    for ch in stem.chars().take(80) {
        if kept.len() + ch.len_utf8() + suffix.len() > 240 {
            break;
        }
        kept.push(ch);
    }
    kept + &suffix
}
impl Uploads {
    pub(super) fn take(&mut self, owner: &str, piece: Piece) -> Result<String, String> {
        let id = Uuid::parse_str(&piece.id).map_err(|_| LOST)?;
        let bytes = STANDARD.decode(piece.data).map_err(|_| LOST)?;
        let end = piece.offset.checked_add(bytes.len()).ok_or(LOST)?;
        if piece.size > LIMIT || end > piece.size || (bytes.is_empty() && piece.size != 0) {
            return Err("Files can be up to 25 MB each.".into());
        }
        if !self.entries.contains_key(&id) {
            if piece.offset != 0 {
                return Err(LOST.into());
            }
            let directory = tempfile::Builder::new()
                .prefix("cascade-attachment-")
                .tempdir()
                .map_err(|_| LOST)?;
            let path = directory.path().join(name(&piece.name));
            std::fs::File::create_new(&path).map_err(|_| LOST)?;
            self.entries.insert(
                id,
                Entry {
                    owner: owner.into(),
                    attachment: Attachment {
                        path,
                        directory: Arc::new(directory),
                    },
                    size: piece.size,
                    had: 0,
                },
            );
            self.order.push_back(id);
            if self.order.len() > COUNT
                && let Some(first) = self.order.pop_front()
            {
                self.entries.remove(&first);
            }
        }
        let entry = self.entries.get_mut(&id).unwrap();
        if owner != entry.owner || entry.size != piece.size || entry.had < piece.offset {
            return Err(LOST.into());
        }
        // A retry can be acknowledged, never overwrite an earlier piece.
        if end > entry.had {
            if piece.offset != entry.had {
                return Err(LOST.into());
            }
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .open(&entry.attachment.path)
                .map_err(|_| LOST)?;
            file.set_len(entry.had as u64).map_err(|_| LOST)?;
            file.seek(SeekFrom::End(0)).map_err(|_| LOST)?;
            file.write_all(&bytes).map_err(|_| LOST)?;
            entry.had = end;
        }
        Ok(String::new())
    }
    pub(super) fn resolve(&self, owner: &str, ids: &[String]) -> Result<Vec<Attachment>, String> {
        if ids.len() > COUNT {
            return Err(LOST.into());
        }
        ids.iter()
            .map(|id| {
                let f = self
                    .entries
                    .get(&Uuid::parse_str(id).map_err(|_| LOST)?)
                    .ok_or(LOST)?;
                if owner != f.owner || f.had != f.size || !f.attachment.path.is_file() {
                    return Err(LOST.into());
                }
                Ok(Attachment {
                    path: f.attachment.path.clone(),
                    directory: f.attachment.directory.clone(),
                })
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn owner_only_pieces_in_order_retries_and_safe_basename() {
        let mut files = Uploads::default();
        let id = Uuid::new_v4().to_string();
        let ids = vec![id.clone()];
        let part = |offset, bytes: &str| Piece {
            id: id.clone(),
            offset,
            size: 5,
            name: "../../x;echo test.txt".into(),
            data: STANDARD.encode(bytes),
        };
        assert!(files.take("a", part(1, "he")).is_err());
        files.take("a", part(0, "he")).unwrap();
        files.take("a", part(0, "XX")).unwrap();
        assert!(files.take("b", part(2, "lo")).is_err());
        assert!(files.take("a", part(1, "abcd")).is_err());
        assert!(files.take("a", part(2, "xyzx")).is_err());
        assert!(files.resolve("a", &ids).is_err());
        files.take("a", part(2, "llo")).unwrap();
        assert!(files.resolve("b", &ids).is_err());
        let owned = files.resolve("a", &ids).unwrap();
        let path = owned[0].path.clone();
        assert_eq!(path.parent().unwrap(), owned[0].directory.path());
        assert_eq!(path.file_name().unwrap(), "x-echo-test.txt");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "hello");
        drop(files);
        assert!(path.is_file());
        drop(owned);
        assert!(!path.exists());
        assert_eq!(name("....."), "file");
        assert!(name(&"a".repeat(320)).len() <= 80);
    }
}
