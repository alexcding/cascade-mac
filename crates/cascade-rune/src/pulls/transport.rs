use super::*;

/// Read windows are independent. A refresh waits behind the current read;
/// an echo never requests a further GitHub sync.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Window {
    Open,
    History,
}
impl Window {
    fn key(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::History => "closed",
        }
    }
}

impl Slot {
    fn start(&mut self, serial: &mut rune::machine::Seq, reason: Reason) -> Option<Attempt> {
        if let Some((_, current)) = self.pending {
            if reason != Reason::Look || current == Reason::Echo {
                self.queued = Some(match (self.queued, reason) {
                    (Some(Reason::Refresh), _) | (_, Reason::Refresh) => Reason::Refresh,
                    (Some(Reason::Look), _) | (_, Reason::Look) => Reason::Look,
                    _ => Reason::Echo,
                });
            }
            return None;
        }
        let id = serial.next();
        self.pending = Some((id, reason));
        Some(id)
    }
}

/// Decode the typed list directly in the backend completion, before enqueuing
/// a Rune update. Large snapshots need no persistent serde_json::Value tree.
pub fn decode(status: i32, bytes: &[u8]) -> Result<Listing, String> {
    if !(200..300).contains(&status) {
        let value: Value = serde_json::from_slice(bytes).unwrap_or_default();
        let code = field(&value["error"], "code");
        if matches!(
            code,
            "gh-not-installed" | "gh-not-authenticated" | "rate-limited"
        ) {
            return Err(code.to_owned());
        }
        return Err(api::decode(status, bytes, false)
            .err()
            .unwrap_or_else(|| "Request failed".into()));
    }
    serde_json::from_slice::<Listing>(bytes)
        .map(Listing::indexed)
        .map_err(|e| trf("Could not read pull requests. %@", &[&e]))
}

pub struct Pin {
    item: (String, u64),
    contexts: Vec<String>,
    pinned: bool,
}
impl State {
    pub fn read_pulls(&mut self, why: Reason) {
        let window = self.model.prefs.pulls.scope.window();
        self.read_window(window, why)
    }

    fn read_window(&mut self, window: Window, why: Reason) {
        if !self.watching() || !self.model.page.pulls() || self.api.is_none() {
            return;
        }
        let slot = &mut self.model.inbox.slots[window as usize];
        let Some(id) = slot.start(&mut self.model.requests.serial, why) else {
            return;
        };
        self.issue(api::Request{
            method:"POST",
            path:"/api/pull-requests/rpc".into(),
            body:json!({"method":"githubInbox.list","params":{"state":window.key(),"look":why!=Reason::Echo,"forceRefresh":why==Reason::Refresh}}),
            target: Target::Inbox(window,id)
        })
    }

    pub fn inbox_received(
        &mut self,
        window: Window,
        id: Attempt,
        result: Result<Listing, String>,
    ) -> bool {
        let slot = &mut self.model.inbox.slots[window as usize];
        let Some((pending, why)) = slot.pending else {
            return false;
        };
        if pending != id {
            return false;
        }
        slot.pending = None;
        let changed = match result {
            Ok(list) => {
                let different = slot.listing.as_ref() != Some(&list);
                if different {
                    slot.listing = Some(list);
                }
                slot.error.take().is_some() || different
            }
            Err(e) => slot.error.replace(e.clone()).as_ref() != Some(&e),
        };
        if let Some(next) = slot.queued.take()
            && (window == self.model.prefs.pulls.scope.window() || next == Reason::Refresh)
        {
            self.read_window(window, next);
        }
        self.model.page.pulls() && (changed || why == Reason::Refresh)
    }

    pub fn pin_pull(&mut self, pull: review::Pull, pinned: bool) {
        if !self.model.page.pulls() || !self.watching() || self.api.is_none() {
            return;
        }
        let Some(item) = self
            .model
            .pull_listing()
            .and_then(|l| l.items.iter().find(|i| i.same(&pull)))
        else {
            return;
        };
        let chosen = self.model.pull_selection();
        // Revalidate a possibly recycled row and its scope before writing.
        let valid = |c: &Context| {
            self.model
                .pull_projects()
                .any(|p| p.info.id == c.project_id && p.info.repo.eq_ignore_ascii_case(&pull.repo))
        };
        if !item
            .contexts(&chosen)
            .any(|c| c.project_id == pull.project && valid(c))
        {
            return;
        }
        let contexts: Vec<_> = item
            .contexts(&chosen)
            .filter(|c| c.is_pinned != pinned && valid(c))
            .map(|c| c.project_id.clone())
            .collect();
        let key = (item.repository.clone(), item.number);
        if contexts.is_empty() || !self.model.inbox.pinning.insert(key.clone()) {
            return;
        }
        self.next_pin(Pin {
            item: key,
            contexts,
            pinned,
        });
    }
    fn next_pin(&mut self, mut pin: Pin) {
        let Some(project) = pin.contexts.pop() else {
            return;
        };
        self.issue(api::Request{
            method:"POST",path:"/api/pull-requests/rpc".into(),
            body:json!({"method":"pullRequests.setPinned","params":{"projectId":project,"repository":pin.item.0,"number":pin.item.1,"isPinned":pin.pinned}}),
            target:Target::Pin(pin)
        });
    }
    pub fn pin_received(&mut self, pin: Pin, result: Result<Value, String>) -> bool {
        if !self.model.inbox.pinning.contains(&pin.item) {
            return false;
        }
        if let Err(e) = result {
            self.model.error = trf("Could not update the pinned pull request. %@", &[&e]);
        } else if !pin.contexts.is_empty() {
            self.next_pin(pin);
            return false;
        }
        self.model.inbox.pinning.remove(&pin.item);
        for window in [Window::Open, Window::History] {
            if self.model.inbox.slots[window as usize].listing.is_some() {
                self.read_window(window, Reason::Echo)
            }
        }
        true
    }
}
