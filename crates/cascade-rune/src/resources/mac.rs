//! Read the same footprint and CPU counters as the native System page. Avoid
//! opening every process or requesting any program's arguments or environment.
use super::*;
use libproc::{
    pid_rusage::{RUsageInfoV0, pidrusage},
    proc_pid::{pidinfo, pidpath},
    processes::{ProcFilter, pids_by_type},
    task_info::TaskAllInfo,
};

fn name(bytes: &[std::ffi::c_char]) -> String {
    let raw: Vec<_> = bytes
        .iter()
        .take_while(|v| **v != 0)
        .map(|v| *v as u8)
        .collect();
    String::from_utf8_lossy(&raw).into_owned()
}

fn counter(pid: u32, parent: Option<u32>, group: Group, scale: f64) -> Option<Process> {
    let info = pidinfo::<TaskAllInfo>(pid as i32, 0).ok()?;
    let bsd = info.pbsd;
    if bsd.pbi_pid != pid || parent.is_some_and(|id| id != bsd.pbi_ppid) {
        return None;
    }
    let mut title = name(&bsd.pbi_name);
    if title.is_empty() {
        title = name(&bsd.pbi_comm);
    }
    let task = info.ptinfo;
    let ticks = task.pti_total_user.checked_add(task.pti_total_system)?;
    let bytes = pidrusage::<RUsageInfoV0>(pid as i32)
        .map(|r| r.ri_phys_footprint)
        .unwrap_or(task.pti_resident_size);
    Some(Process {
        pid,
        group,
        bytes,
        cpu: None,
        name: if title.is_empty() {
            "Process".into()
        } else {
            title
        },
        started: bsd.pbi_start_tvsec * 1_000_000 + bsd.pbi_start_tvusec,
        cpu_ns: (ticks as f64 * scale) as u64,
    })
}

fn group_for_helper(name: &str, path: Option<&str>, bundle: Option<&std::path::Path>) -> Group {
    if name.starts_with("com.apple.WebKit.") {
        return Group::WebKit;
    }
    let Some(path) = path else {
        return Group::Helpers;
    };
    if ["/System/", "/Library/Apple/", "/usr/libexec/"]
        .iter()
        .any(|p| path.starts_with(p))
        || bundle.is_some_and(|dir| std::path::Path::new(path).starts_with(dir))
    {
        Group::Helpers
    } else {
        // A terminal job can outlive its parent.
        Group::Terminals
    }
}

// XPC services (including WebKit) have launchd as their parent. Only count
// processes macOS attributes to our instance. No WebKit objects are created.
fn helpers(seen: &HashSet<u32>, scale: f64, sample: &mut Sample) -> Option<bool> {
    let owner = std::process::id() as i32;
    let executable = std::env::current_exe().ok();
    let bundle = executable.as_deref().and_then(|exe| {
        exe.ancestors()
            .find(|p| p.extension().is_some_and(|s| s == "app"))
    });
    for pid in pids_by_type(ProcFilter::All).ok()? {
        if pid <= 1
            || seen.contains(&pid)
            || cascade_media::process::responsible_process(pid)? != owner
        {
            continue;
        }
        if sample.rows.len() >= LIMIT {
            return Some(true);
        }
        if let Some(mut row) = counter(pid, None, Group::Helpers, scale) {
            row.group = group_for_helper(&row.name, pidpath(pid as i32).ok().as_deref(), bundle);
            sample.rows.push(row);
        }
    }
    Some(false)
}

pub(super) fn collect(roots: Roots, sample: &mut Sample) -> Result<(), String> {
    let scale = cascade_media::process::nanoseconds_per_tick()
        .ok_or("Could not read the system CPU time base.")?;
    let mut seen = HashSet::new();
    let mut queue = std::collections::VecDeque::new();
    let mut partial = false;
    for pid in roots.ids() {
        if seen.len() >= LIMIT {
            partial = true;
            break;
        }
        if seen.insert(pid) {
            queue.push_back((pid, None, Group::Backend));
        }
    }
    let mut skipped = 0;
    while let Some((pid, parent, inherited)) = queue.pop_front() {
        let (group, child_group) = roots.group(pid, inherited);
        let Some(row) = counter(pid, parent, group, scale) else {
            skipped += 1;
            continue;
        };
        sample.rows.push(row);
        let Ok(children) = pids_by_type(ProcFilter::ByParentProcess { ppid: pid }) else {
            skipped += 1;
            continue;
        };
        for child in children {
            if child <= 1 || seen.contains(&child) {
                continue;
            }
            if seen.len() >= LIMIT {
                partial = true;
                break;
            }
            seen.insert(child);
            queue.push_back((child, Some(pid), child_group));
        }
    }
    if !partial {
        match helpers(&seen, scale, sample) {
            Some(limit) => partial = limit,
            None => sample.notes.push(
                "macOS helper attribution is unavailable. Totals cover descendants only.".into(),
            ),
        }
    }
    sample.report(skipped, partial);
    Ok(())
}

#[test]
fn apple_helpers_and_detached_terminal_jobs_are_separate() {
    let bundle = Some(std::path::Path::new("/Applications/Cascade.app"));
    assert_eq!(
        group_for_helper("com.apple.WebKit.Networking", None, bundle),
        Group::WebKit
    );
    assert_eq!(
        group_for_helper(
            "worker",
            Some("/Applications/Cascade.app/Contents/worker"),
            bundle
        ),
        Group::Helpers
    );
    assert_eq!(
        group_for_helper("node", Some("/Applications/Cascade.appx/bin/node"), bundle),
        Group::Terminals
    );
    assert_eq!(
        group_for_helper("agent", Some("/usr/libexec/agent"), bundle),
        Group::Helpers
    );
}
