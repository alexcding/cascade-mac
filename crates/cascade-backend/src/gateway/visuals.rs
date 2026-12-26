//! The inline visuals chats' agents showed while a chat was a web page (Synara's
//! `apps/server/src/inlineVisualStore.ts`). The chat view draws none, so no agent is offered the tool any
//! more; what is stored is still read for a paired device of an earlier version, and goes with its chat.
//!
//! They sit in a folder below the chat engine's attachments root,
//! `visuals/<sha256(threadId)>/vis_<32 hex>.html`, which nothing serves as files.

use std::{
    io,
    path::{Path, PathBuf},
};

use sha2::{Digest, Sha256};

const MAX_HTML_BYTES: usize = 256 * 1024;

/// Synara `INLINE_VISUALS_DIRECTORY`.
pub const VISUALS_DIRECTORY: &str = "visuals";

/// Synara `InlineVisualId`: `vis_` and 32 lower-case hex digits.
pub fn is_visual_id(id: &str) -> bool {
    id.len() == 36
        && id.starts_with("vis_")
        && id[4..].bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Synara `toSafeThreadAttachmentSegment` reduced to the question the store asks of it: whether
/// the thread's id names an attachment segment at all (lower-cased, it keeps a letter or digit).
fn has_safe_segment(thread_id: &str) -> bool {
    thread_id.trim().to_lowercase().chars().any(|c| c.is_ascii_alphanumeric())
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// Synara `inlineVisualThreadDirectory`: directory ownership hashes the complete thread id.
pub fn thread_directory(attachments: &Path, thread_id: &str) -> Option<PathBuf> {
    has_safe_segment(thread_id).then(|| attachments.join(VISUALS_DIRECTORY).join(sha256_hex(thread_id.as_bytes())))
}

/// Synara `inlineVisualFilePath`.
pub fn file_path(attachments: &Path, thread_id: &str, visual_id: &str) -> Option<PathBuf> {
    if !is_visual_id(visual_id) {
        return None;
    }
    thread_directory(attachments, thread_id).map(|directory| directory.join(format!("{visual_id}.html")))
}

/// Synara `readInlineVisual`: the stored source, or `None` when it is missing, oversized, or the
/// id is not a visual's.
pub fn read(attachments: &Path, thread_id: &str, visual_id: &str) -> io::Result<Option<String>> {
    let Some(path) = file_path(attachments, thread_id, visual_id) else { return Ok(None) };
    match std::fs::metadata(&path) {
        Ok(meta) if meta.is_file() && meta.len() <= MAX_HTML_BYTES as u64 => std::fs::read_to_string(&path).map(Some),
        Ok(_) => Ok(None),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Synara's thread-deletion side effect (`ProjectionPipeline.ts`): the thread's visuals go with it.
pub fn remove_thread(attachments: &Path, thread_id: &str) -> io::Result<()> {
    let Some(directory) = thread_directory(attachments, thread_id) else { return Ok(()) };
    match std::fs::remove_dir_all(&directory) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "vis_0123456789abcdef0123456789abcdef";

    #[test]
    fn a_stored_visual_is_read_by_its_own_thread_and_goes_with_it() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let store = |thread: &str, source: &str| {
            let path = file_path(root, thread, ID).unwrap();
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, source).unwrap();
            path
        };
        let path = store("thread-1", "<p>hi</p>");
        assert_eq!(path, root.join("visuals").join(sha256_hex(b"thread-1")).join(format!("{ID}.html")));
        assert_eq!(read(root, "thread-1", ID).unwrap().as_deref(), Some("<p>hi</p>"));

        // Another thread's visual, and an id that is not a visual's, read nothing.
        assert_eq!(read(root, "thread-2", ID).unwrap(), None);
        assert_eq!(read(root, "thread-1", "vis_../../etc").unwrap(), None);
        assert_eq!(read(root, "thread-1", "vis_0123456789ABCDEF0123456789ABCDEF").unwrap(), None);
        assert_eq!(file_path(root, " -_ ", ID), None, "an unsafe thread id names no file");

        store("thread-1", &"x".repeat(MAX_HTML_BYTES + 1));
        assert_eq!(read(root, "thread-1", ID).unwrap(), None, "an oversized file is not read");

        store("thread-2", "kept");
        remove_thread(root, "thread-1").unwrap();
        assert!(!path.parent().unwrap().exists());
        remove_thread(root, "thread-1").unwrap();
        assert_eq!(read(root, "thread-2", ID).unwrap().as_deref(), Some("kept"));
    }
}
