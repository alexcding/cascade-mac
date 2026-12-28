use super::*;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System};

pub(super) fn collect(roots: Roots, sample: &mut Sample) -> Result<(), String> {
    let mut sys = System::new().map_err(|e| e.to_string())?;
    sys.refresh_processes_specifics(
        ProcessesToUpdate::All,
        true,
        ProcessRefreshKind::nothing()
            .with_cpu()
            .with_memory()
            .without_tasks(),
    );
    let mut children = HashMap::new();
    for (pid, p) in sys.processes() {
        if let Some(parent) = p.parent() {
            children
                .entry(parent.as_u32())
                .or_insert_with(Vec::new)
                .push(pid.as_u32())
        }
    }
    let mut queue: Vec<_> = roots.ids().map(|p| (p, Group::Backend)).collect();
    let mut seen = HashSet::new();
    let mut skipped = 0;
    let mut partial = false;
    while let Some((pid, inherited)) = queue.pop() {
        if !seen.insert(pid) {
            continue;
        }
        if sample.rows.len() >= LIMIT {
            partial = true;
            break;
        }
        let Some(p) = sys.process(Pid::from_u32(pid)) else {
            skipped += 1;
            continue;
        };
        let (group, child_group) = roots.group(pid, inherited);
        if let Some(kids) = children.remove(&pid) {
            queue.extend(kids.into_iter().map(|id| (id, child_group)))
        }
        sample.rows.push(Process {
            pid,
            name: p.name().to_string_lossy().into_owned(),
            group,
            bytes: p.memory(),
            cpu: None,
            started: p.start_time(),
            cpu_ns: p.accumulated_cpu_time().saturating_mul(1_000_000),
        });
    }
    sample.report(skipped, partial);
    Ok(())
}
