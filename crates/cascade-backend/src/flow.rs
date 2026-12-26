//! How far a viewer over the network is behind what it is sent (`remote/browser.rs`, `device/frames.rs`). It says
//! what it has shown; while the oldest it has not is late, nothing more goes. A slow network then shows fewer
//! pictures, never old ones.

use std::{collections::VecDeque, time::{Duration, Instant}};

/// How much longer than the quickest a picture may be on its way before the next waits for it.
const QUEUE: Duration = Duration::from_millis(40);
/// So many late in a row and the way itself may have grown longer: one is then sent alone, to measure it again.
const LATE: u32 = 30;
/// The most on their way at once, however long the way is.
pub(crate) const AWAY: usize = 12;
/// A viewer that shows nothing for so long is gone.
pub(crate) const GONE: Duration = Duration::from_secs(15);

pub(crate) struct Flow<Id> {
    /// Sent and not shown yet, the oldest first.
    away: VecDeque<(Id, Instant)>,
    quickest: Option<Duration>,
    late: u32,
    /// The one on its way was sent alone.
    alone: bool,
}

impl<Id> Default for Flow<Id> {
    fn default() -> Self {
        Self { away: VecDeque::new(), quickest: None, late: 0, alone: false }
    }
}

impl<Id: PartialEq> Flow<Id> {
    pub(crate) fn sent(&mut self, id: Id) {
        self.alone = self.late >= LATE && self.away.is_empty();
        self.away.push_back((id, Instant::now()));
    }

    /// It has shown `id`, and what came before.
    pub(crate) fn shown(&mut self, id: &Id) {
        let Some(at) = self.away.iter().position(|(sent, _)| sent == id) else { return };
        let took = self.away[at].1.elapsed();
        let quickest = self.quickest.filter(|_| !self.alone).map_or(took, |quickest| quickest.min(took));
        self.late = if took > quickest + QUEUE / 2 { self.late.saturating_add(1) } else { 0 };
        (self.quickest, self.alone) = (Some(quickest), false);
        self.away.drain(..=at);
    }

    /// What is on its way is of no use any more.
    pub(crate) fn clear(&mut self) {
        self.away.clear();
        self.alone = false;
    }

    pub(crate) fn keeps_up(&self) -> bool {
        self.away.len() < if self.late < LATE { AWAY } else { 1 }
            && self.away.front().is_none_or(|(_, sent)| self.quickest.is_some_and(|quickest| sent.elapsed() < quickest + QUEUE))
    }

    pub(crate) fn gone(&self) -> bool {
        self.away.front().is_some_and(|(_, sent)| sent.elapsed() > GONE)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One sent, and shown `took` later.
    fn trip(flow: &mut Flow<u32>, took: Duration) {
        flow.sent(1);
        flow.away.back_mut().unwrap().1 -= took;
        flow.shown(&1);
    }

    #[test]
    fn a_way_that_grew_longer_is_measured_again() {
        let mut flow = Flow::default();
        trip(&mut flow, Duration::from_millis(30));
        for _ in 0..LATE { trip(&mut flow, Duration::from_millis(150)) }
        flow.sent(2);
        assert!(!flow.keeps_up(), "the one that measures goes alone");
        flow.away.back_mut().unwrap().1 -= Duration::from_millis(150);
        flow.shown(&2);
        flow.sent(3);
        flow.away.back_mut().unwrap().1 -= Duration::from_millis(120);
        assert!(flow.keeps_up(), "120 ms is no longer late");
    }
}
