//! Who has a file open in a folder, asked of the kernel. `lsof +D` answers the same by first
//! looking at every file under the folder, about a second in a worktree that was built, and the
//! Remove dialog waits for it.

use std::{
    ffi::{CStr, OsStr},
    mem::{size_of, zeroed},
    os::{raw::{c_int, c_void}, unix::ffi::OsStrExt},
    path::Path,
};

/// From `<sys/proc_info.h>`; `libc` has neither.
const PROC_UID_ONLY: u32 = 4;
const PROC_PIDFDVNODEPATHINFO: c_int = 2;

/// `struct vnode_fdinfowithpath`: a `struct proc_fileinfo`, then the file and its path.
#[repr(C)]
struct OpenFile {
    open_flags: u32,
    status: u32,
    offset: i64,
    kind: i32,
    guard_flags: u32,
    file: libc::vnode_info_path,
}

/// The processes of this user with a regular file open under `folder`, by PID, with their names.
/// Another user's cannot be read, as `lsof` cannot without being root. Blocks: call it off the
/// runtime's workers.
pub(super) fn of(folder: &Path) -> Vec<(i32, String)> {
    // The kernel names files by their real path.
    let Ok(folder) = folder.canonicalize() else { return vec![] };
    pids().into_iter().filter(|pid| holds(*pid, &folder)).map(|pid| (pid, name(pid))).collect()
}

fn pids() -> Vec<i32> {
    let mut pids = grown(|buffer, size| unsafe { libc::proc_listpids(PROC_UID_ONLY, libc::getuid(), buffer, size) }, 0_i32);
    pids.retain(|pid| *pid > 0);
    pids.sort_unstable();
    pids
}

fn holds(pid: i32, folder: &Path) -> bool {
    let empty = libc::proc_fdinfo { proc_fd: 0, proc_fdtype: 0 };
    grown(|buffer, size| unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, buffer, size) }, empty)
        .iter()
        .filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_VNODE as u32)
        .any(|fd| {
            // SAFETY: plain numbers and bytes, for which all zeros is a value.
            let mut open: OpenFile = unsafe { zeroed() };
            let size = size_of::<OpenFile>() as c_int;
            // SAFETY: the kernel writes at most `size` bytes into `open`.
            let read = unsafe {
                libc::proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, (&raw mut open).cast(), size)
            };
            read == size && open.file.vip_vi.vi_stat.vst_mode & libc::S_IFMT == libc::S_IFREG && {
                // SAFETY: the kernel ends the path with a NUL within the field.
                let path = unsafe { CStr::from_ptr(open.file.vip_path.as_ptr().cast()) };
                Path::new(OsStr::from_bytes(path.to_bytes())).starts_with(folder)
            }
        })
}

fn name(pid: i32) -> String {
    let mut buffer = [0_u8; 256];
    // SAFETY: the kernel writes at most the buffer's size.
    let read = unsafe { libc::proc_name(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    String::from_utf8_lossy(&buffer[..read.max(0) as usize]).into_owned()
}

/// A list the kernel fills, read again into more room while it comes back full: it says how much
/// it wrote, never that there was more.
fn grown<T: Copy>(read: impl Fn(*mut c_void, c_int) -> c_int, empty: T) -> Vec<T> {
    let mut list = vec![empty; 1024];
    loop {
        let size = (list.len() * size_of::<T>()) as c_int;
        let count = read(list.as_mut_ptr().cast(), size).max(0) as usize / size_of::<T>();
        if count < list.len() {
            list.truncate(count);
            return list;
        }
        list = vec![empty; list.len() * 2];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_process_with_a_file_open_in_the_folder_is_named() {
        let folder = tempfile::tempdir().unwrap();
        let deep = folder.path().join("a/b");
        std::fs::create_dir_all(&deep).unwrap();
        let me = std::process::id() as i32;
        // A folder open is no file held.
        let _directory = std::fs::File::open(&deep).unwrap();
        assert!(!of(folder.path()).iter().any(|(pid, _)| *pid == me));

        let file = std::fs::File::create(deep.join("held.txt")).unwrap();
        // `/var` is a link to `/private/var`: found however the folder is written.
        let holder = of(folder.path()).into_iter().find(|(pid, _)| *pid == me).unwrap();
        assert!(!holder.1.is_empty());
        // Another folder's file is not this one's, though its name begins the same.
        let beside = folder.path().join("a/b2");
        std::fs::create_dir(&beside).unwrap();
        let other = std::fs::File::create(beside.join("held.txt")).unwrap();
        drop(file);
        assert!(!of(&deep).iter().any(|(pid, _)| *pid == me));
        assert!(of(&beside).iter().any(|(pid, _)| *pid == me));
        drop(other);
        assert!(!of(folder.path()).iter().any(|(pid, _)| *pid == me));
    }

    #[test]
    fn a_long_list_is_read_whole() {
        let all: Vec<i32> = (1..=5000).collect();
        let read = grown(|buffer, size| {
            let count = all.len().min(size as usize / size_of::<i32>());
            // SAFETY: `count` numbers fit both lists.
            unsafe { std::ptr::copy_nonoverlapping(all.as_ptr(), buffer.cast(), count) };
            (count * size_of::<i32>()) as c_int
        }, 0_i32);
        assert_eq!(read, all);
    }
}
