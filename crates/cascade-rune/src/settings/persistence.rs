//! Keep slider drags and divider resizes off the file system. The Rune poll
//! batches edits, and the existing client worker serializes one snapshot at a time.
use super::*;
use std::io;

#[derive(Default)]
pub struct Persistence {
    pub(super) tray_agent: Agent,
    edited: bool,
    deadline: Option<f64>,
    latest: Option<f64>,
    saving: bool,
    failed: bool,
}

#[derive(Debug, PartialEq)]
enum Step {
    Idle,
    Wait(f64),
    Save,
}

impl Persistence {
    fn step(&mut self, now: f64) -> Step {
        if std::mem::take(&mut self.edited) {
            // Bound the delay even if a control continuously generates events.
            let limit = *self.latest.get_or_insert(now + 1.);
            self.deadline = Some((now + 0.12).min(limit));
        }
        let Some(due) = self.deadline else {
            return Step::Idle;
        };
        if due > now {
            return Step::Wait(due);
        }
        if self.saving {
            return Step::Idle;
        }
        self.saving = true;
        self.deadline = None;
        self.latest = None;
        Step::Save
    }

    fn needs_flush(&self) -> bool {
        self.edited || self.deadline.is_some() || self.saving || self.failed
    }
}

impl State {
    pub fn save_preferences(&mut self) {
        let p = &mut self.preferences;
        let agent = self.model.prefs.usage_agent;
        if p.tray_agent != agent {
            p.tray_agent = agent;
            self.update_tray();
        }
        if !self.preview && self.menu_handle.is_some() {
            self.preferences.edited = true;
            if let Some(wake) = self.wake.get() {
                wake();
            }
        }
    }

    pub fn poll_preferences(&mut self, now: f64, tx: &mut Tx) -> bool {
        match self.preferences.step(now) {
            Step::Idle => {}
            Step::Wait(due) => tx.wake_at_key(wakes::PREFERENCES, due),
            Step::Save => {
                if !self
                    .api
                    .as_ref()
                    .is_some_and(|a| a.save_preferences(&self.model.prefs))
                {
                    return self.preferences_saved(Err(io::Error::other(
                        "The settings worker is offline.",
                    )));
                }
            }
        }
        false
    }

    pub fn preferences_saved(&mut self, result: io::Result<()>) -> bool {
        self.preferences.saving = false;
        self.preferences.failed = result.is_err();
        if self.preferences.deadline.is_some()
            && let Some(wake) = self.wake.get()
        {
            wake();
        }
        if let Err(e) = result {
            self.model.error = trf("Could not save preferences. %@", &[&e]);
            return true;
        }
        false
    }

    pub fn finish_preferences(&self, dir: &Path) -> io::Result<()> {
        if self.preferences.needs_flush() {
            self.model.prefs.save(dir)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesces_drags_and_bounds_a_continuous_edit() {
        let mut p = Persistence::default();
        for i in 0..100 {
            p.edited = true;
            assert!(matches!(p.step(i as f64 * 0.01), Step::Wait(_)));
        }
        p.edited = true;
        assert_eq!(p.step(1.), Step::Save);
        for i in 100..170 {
            p.edited = true;
            assert!(matches!(p.step(i as f64 * 0.01), Step::Wait(_)));
        }
        // An elapsed deadline during a slow write must not spin or enqueue stale snapshots.
        assert_eq!(p.step(1.99), Step::Idle);
        p.saving = false;
        assert_eq!(p.step(2.), Step::Save);
        p.saving = false;
        assert!(!p.needs_flush());
        assert_eq!(p.step(3.), Step::Idle);
    }

    #[test]
    fn flushed_snapshot_is_newer_than_the_worker_on_immediate_quit() {
        let dir = tempfile::tempdir().unwrap();
        let mut s = State::new();
        let (client, rx) = api::test_client();
        s.model.prefs.editor_size = Some(10);
        s.preferences.edited = true;
        assert!(matches!(s.preferences.step(0.), Step::Wait(_)));
        assert_eq!(s.preferences.step(0.2), Step::Save);
        assert!(client.save_preferences(&s.model.prefs));
        s.model.prefs.editor_size = Some(18);
        s.preferences.edited = true;
        client.stop();
        let Target::Preferences(sent) = rx.recv().unwrap().target else {
            panic!()
        };
        assert_eq!(sent.editor_size, Some(10));
        sent.save(dir.path()).unwrap();
        s.finish_preferences(dir.path()).unwrap();
        assert_eq!(Preferences::load(dir.path()).unwrap().editor_size, Some(18));
    }

    #[test]
    fn failure_is_visible_without_a_retry_loop_and_final_flush_retries() {
        let dir = tempfile::tempdir().unwrap();
        let mut s = State::new();
        let path = dir.path().join("preferences.json");
        fs::write(&path, "unreadable preferences").unwrap();
        s.finish_preferences(dir.path()).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "unreadable preferences");
        s.preferences.saving = true;
        s.model.prefs.editor_size = Some(15);
        assert!(s.preferences_saved(s.model.prefs.save(&path)));
        assert!(s.model.error.contains("Could not save preferences"));
        assert_eq!(fs::read_to_string(&path).unwrap(), "unreadable preferences");
        assert_eq!(s.preferences.step(5.), Step::Idle);
        s.finish_preferences(dir.path()).unwrap();
        assert_eq!(Preferences::load(dir.path()).unwrap().editor_size, Some(15));
    }

    #[test]
    fn previews_never_write_and_atomic_replacement_leaves_no_scratch_file() {
        let dir = tempfile::tempdir().unwrap();
        let mut s = State::new();
        s.preview = true;
        s.save_preferences();
        s.finish_preferences(dir.path()).unwrap();
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
        for size in 9..20 {
            s.model.prefs.editor_size = Some(size);
            s.model.prefs.save(dir.path()).unwrap();
            assert_eq!(
                Preferences::load(dir.path()).unwrap().editor_size,
                Some(size)
            );
        }
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }
}
