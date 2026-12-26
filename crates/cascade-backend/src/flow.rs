//! How far a viewer over the network is behind what it is sent (`remote/browser.rs`, `device/frames.rs`). It says
//! what it has shown; while the oldest it has not is late, nothing more goes. A slow network then shows fewer
//! pictures, never old ones.

use std::{collections::VecDeque, time::{Duration, Instant}};

/// How much longer than the quickest a picture may be on its way before the next waits for it.
const QUEUE: Duration = Duration::from_millis(40);
/// The most on their way at once, however long the way is.
pub(crate) const AWAY: usize = 12;
/// A viewer that shows nothing for so long is gone.
pub(crate) const GONE: Duration = Duration::from_secs(15);

pub(crate) struct Flow<Id> {
    /// Sent and not shown yet, the oldest first.
    away: VecDeque<(Id, Instant)>,
    quickest: Option<Duration>,
}

impl<Id> Default for Flow<Id> {
    fn default() -> Self {
        Self { away: VecDeque::new(), quickest: None }
    }
}

impl<Id: PartialEq> Flow<Id> {
    pub(crate) fn sent(&mut self, id: Id) {
        self.away.push_back((id, Instant::now()));
    }

    /// It has shown `id`, and what came before.
    pub(crate) fn shown(&mut self, id: &Id) {
        let Some(at) = self.away.iter().position(|(sent, _)| sent == id) else { return };
        let took = self.away[at].1.elapsed();
        self.quickest = Some(self.quickest.map_or(took, |quickest| quickest.min(took)));
        self.away.drain(..=at);
    }

    /// What is on its way is of no use any more.
    pub(crate) fn clear(&mut self) {
        self.away.clear();
    }

    pub(crate) fn keeps_up(&self) -> bool {
        self.away.len() < AWAY
            && self.away.front().is_none_or(|(_, sent)| self.quickest.is_some_and(|quickest| sent.elapsed() < quickest + QUEUE))
    }

    pub(crate) fn gone(&self) -> bool {
        self.away.front().is_some_and(|(_, sent)| sent.elapsed() > GONE)
    }
}
