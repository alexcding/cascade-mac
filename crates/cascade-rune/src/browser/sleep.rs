//! One deadline across workspaces. No polling while every WebKit page is visible.
use super::*;
const SETTLE: f64 = 5.;
const KEPT: usize = 3;
const AGE: f64 = 20. * 60.;
const RETRY: f64 = 60.;

struct Hidden {
    since: f64,
    retry: f64,
    token: Option<u64>,
}
#[derive(Default)]
pub(super) struct Sleeper {
    hidden: HashMap<u64, Hidden>,
    next: Option<f64>,
    serial: u64,
}
impl Sleeper {
    pub(super) fn invalidate(&mut self, id: u64) {
        self.hidden.remove(&id);
    }
    fn register(&mut self, id: u64, now: f64) {
        if let std::collections::hash_map::Entry::Vacant(entry) = self.hidden.entry(id) {
            entry.insert(Hidden {
                since: now,
                retry: now + SETTLE,
                token: None,
            });
            self.next = Some(self.next.unwrap_or(f64::INFINITY).min(now + SETTLE));
        }
    }
    fn due(&mut self, now: f64) -> Vec<(u64, u64)> {
        let mut pages = self.hidden.iter_mut().collect::<Vec<_>>();
        pages.sort_by(|(id, a), (other, b)| b.since.total_cmp(&a.since).then(other.cmp(id)));
        let mut due = vec![];
        self.next = None;
        for (place, (&id, page)) in pages.into_iter().enumerate() {
            let at = if place < KEPT {
                page.retry.max(page.since + AGE)
            } else {
                page.retry
            };
            let next = if now >= at {
                self.serial += 1;
                page.token = Some(self.serial);
                due.push((id, self.serial));
                page.retry = now + RETRY;
                page.retry
            } else {
                at
            };
            self.next = Some(self.next.unwrap_or(f64::INFINITY).min(next))
        }
        due
    }
    fn current(&self, id: u64, token: u64) -> bool {
        self.hidden.get(&id).is_some_and(|p| p.token == Some(token))
    }
}
impl Model {
    fn shown_web(&self) -> Option<u64> {
        if self.inspector_hidden() {
            return None;
        }
        self.web().map(|tab| tab.id)
    }
    fn can_sleep(&self, id: u64) -> bool {
        if !self.prefs.sleep_tabs || self.prefs.share_pages || self.shown_web() == Some(id) {
            return false;
        }
        let mut found = false;
        for t in self.browser.workspaces.values().flat_map(|tabs| &tabs.list) {
            if t.opener == Some(id) {
                return false;
            }
            if t.id == id {
                found = !t.downloading()
                    && !t.shell
                    && !t.asleep
                    && !t.loading
                    && t.opener.is_none()
                    && t.find.is_none()
                    && t.error.is_empty()
                    && t.url == t.address.text
                    && restorable(&t.url);
            }
        }
        found
    }
}
impl State {
    pub fn schedule_sleep(&mut self, tx: &mut Tx) {
        if self.model.web().is_some_and(|t| t.asleep && t.auto_sleep)
            && !self.model.inspector_hidden()
        {
            for effect in self.model.browse(Command::Resume) {
                if let Effect::Web(id, c) = effect {
                    self.web_command(id, c, tx);
                }
            }
        }
        let views = &mut self.web_views;
        let sleeper = &mut views.sleeper;
        if !self.model.prefs.sleep_tabs || self.model.prefs.share_pages || views.live.is_empty() {
            sleeper.hidden.clear();
            if sleeper.next.take().is_some() {
                tx.cancel_wake(crate::wakes::TAB_SLEEP);
            }
            return;
        }
        // Keep navigation and typing cheap. Only inspect a URL and its popup
        // links when the tab is due, and again when WebKit answers.
        let shown = self.model.shown_web();
        sleeper
            .hidden
            .retain(|&id, _| views.live.contains_key(&id) && Some(id) != shown);
        for &id in views.live.keys() {
            if Some(id) != shown {
                sleeper.register(id, tx.clock());
            }
        }
        if sleeper.hidden.is_empty() {
            if sleeper.next.take().is_some() {
                tx.cancel_wake(crate::wakes::TAB_SLEEP);
            }
        }
        if let Some(at) = sleeper.next {
            tx.wake_at_key(crate::wakes::TAB_SLEEP, at)
        }
    }
    pub fn poll_sleep(&mut self, now: f64, tx: &mut Tx) {
        if self.web_views.sleeper.next.is_none_or(|t| now < t) {
            return;
        }
        for (id, token) in self.web_views.sleeper.due(now) {
            if self.model.can_sleep(id)
                && let Some(view) = self.web_views.live.get(&id)
            {
                view.prepare_sleep(token)
            } else if !self.web_views.live.contains_key(&id) || self.model.shown_web() == Some(id) {
                self.web_views.sleeper.invalidate(id);
            }
        }
        if let Some(at) = self.web_views.sleeper.next {
            tx.wake_at_key(crate::wakes::TAB_SLEEP, at)
        }
    }
    pub(super) fn finish_sleep(&mut self, id: u64, token: u64, storage: cascade_webkit::Storage) {
        if !self.web_views.sleeper.current(id, token) || !self.model.can_sleep(id) {
            return;
        }
        let Some(view) = self.web_views.live.get(&id) else {
            return;
        };
        let Some(tab) = self
            .model
            .browser
            .workspaces
            .values_mut()
            .flat_map(|tabs| &mut tabs.list)
            .find(|tab| tab.id == id)
        else {
            return;
        };
        let (url, _, _, _, loading) = view.status();
        if loading || url != tab.url || view.downloads().iter().any(|d| d.running()) {
            return;
        }
        let Some(history) = view.history() else {
            return;
        };
        self.web_views
            .sleeping
            .insert(id, history.with_storage(storage));
        self.web_views.live.remove(&id);
        self.web_views.sleeper.invalidate(id);
        tab.asleep = true;
        tab.auto_sleep = true;
    }
}
#[test]
fn hidden_pages_settle_expire_and_reject_stale_callbacks() {
    let mut sleeper = Sleeper::default();
    for id in 1..=4 {
        sleeper.register(id, id as f64);
    }
    assert!(sleeper.due(5.).is_empty());
    let due = sleeper.due(6.);
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].0, 1);
    assert!(sleeper.current(1, due[0].1));
    assert!(sleeper.due(65.).is_empty());
    let retry = sleeper.due(66.);
    assert_eq!(retry.len(), 1);
    assert!(!sleeper.current(1, due[0].1));
    sleeper.invalidate(1);
    assert!(!sleeper.current(1, retry[0].1));
    assert!(sleeper.due(1201.).is_empty());
    assert_eq!(sleeper.due(1202.)[0].0, 2);
}
#[test]
fn tab_sleep_excludes_visible_shared_and_login_pages() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let m = &mut s.model;
    m.prefs.sleep_tabs = true;
    m.browse(Command::Link("https://example.org/path".into()));
    let id = m.web().unwrap().id;
    m.web_mut().unwrap().loading = false;
    assert!(!m.can_sleep(id));
    m.browse(Command::New);
    assert!(m.can_sleep(id));
    m.prefs.share_pages = true;
    assert!(!m.can_sleep(id));
    m.prefs.share_pages = false;
    let popup = m.browser.add(m.page.clone(), Some(id));
    assert!(!m.can_sleep(id));
    assert!(!m.can_sleep(popup));
}
