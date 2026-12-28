use super::*;
use std::path::PathBuf;

pub enum Kind {
    Alert,
    Confirm,
    Prompt(String),
    Files { multiple: bool, directories: bool },
}

pub enum Answer {
    Cancel,
    Accept(String),
    Files(Vec<PathBuf>),
}

/// WebKit requires an answer even when the requesting tab has disappeared.
pub struct Dialog {
    pub origin: String,
    pub message: String,
    pub kind: Kind,
    reply: Option<Box<dyn FnOnce(Answer)>>,
}

impl Dialog {
    pub fn new(
        origin: String,
        message: &str,
        kind: Kind,
        reply: impl FnOnce(Answer) + 'static,
    ) -> Self {
        Self {
            origin,
            message: message.chars().take(4096).collect(),
            kind,
            reply: Some(Box::new(reply)),
        }
    }
    pub fn answer(mut self, response: Answer) {
        if let Some(reply) = self.reply.take() {
            reply(response);
        }
    }
}

impl Drop for Dialog {
    fn drop(&mut self) {
        if let Some(reply) = self.reply.take() {
            reply(Answer::Cancel);
        }
    }
}

impl Delegate {
    pub(super) fn dialog(
        &self,
        frame: &WKFrameInfo,
        message: &str,
        kind: Kind,
        reply: impl FnOnce(Answer) + 'static,
    ) {
        // SAFETY: WebKit lends the initiating frame during this delegate callback.
        let origin = unsafe { frame.request() }
            .URL()
            .and_then(|url| url.host())
            .map_or_else(|| "Web page".to_owned(), |host| host.to_string());
        self.ivars()
            .send(Event::Dialog(Dialog::new(origin, message, kind, reply)));
    }
}
