//! How long each step of a request took, told in its answer for the app to log.

use std::time::Instant;

pub(crate) struct Took {
    last: Instant,
    steps: Vec<String>,
}

impl Took {
    pub(crate) fn new() -> Self {
        Self { last: Instant::now(), steps: vec![] }
    }

    /// Ends the step that began at the last one's end.
    pub(crate) fn step(&mut self, name: &str) {
        self.steps.push(format!("{name} {} ms", self.last.elapsed().as_millis()));
        self.last = Instant::now();
    }

    pub(crate) fn told(self) -> String {
        self.steps.join(", ")
    }
}
