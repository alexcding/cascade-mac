//! Only a visible tab can request an answer. The completion belongs to that
//! request, even if switching tabs closes it while the system picker is open.
use super::*;
use cascade_webkit::dialog::{Answer, Dialog, Kind};
use uuid::Uuid;

pub struct Pending {
    pub id: Uuid,
    pub tab: u64,
    pub request: Dialog,
    pub input: TextEdit,
}

impl State {
    fn dialog_visible(&self, tab: u64) -> bool {
        (self.visible || self.preview)
            && self.viewer.is_none()
            && self.model.form.sheet == Sheet::Closed
            && !self.model.inspector_hidden()
            && self.model.web().is_some_and(|t| t.id == tab && !t.asleep)
            && (self.preview || self.web_views.live.contains_key(&tab))
    }
    pub fn check_web_dialog(&mut self) {
        if self
            .web_views
            .dialog
            .as_ref()
            .is_some_and(|d| !self.dialog_visible(d.tab))
        {
            self.web_views.dialog = None;
        }
    }
    pub(crate) fn show_web_dialog(&mut self, tab: u64, request: Dialog, tx: &mut Tx) {
        if !self.dialog_visible(tab) || self.web_views.dialog.is_some() {
            return;
        }
        self.mute_call(true);
        let input = if let Kind::Prompt(initial) = &request.kind {
            tx.focus_when_shown("web-prompt", false);
            TextEdit::new(initial.clone())
        } else {
            TextEdit::default()
        };
        self.web_views.dialog = Some(Pending {
            id: Uuid::new_v4(),
            tab,
            request,
            input,
        });
    }
    pub fn answer_web_dialog(&mut self, id: Uuid, accept: bool, tx: &mut Tx) {
        self.check_web_dialog();
        let Some(d) = self.web_views.dialog.as_ref().filter(|d| d.id == id) else {
            return;
        };
        if accept
            && let Kind::Files {
                multiple,
                directories,
            } = d.request.kind
        {
            let options = rune::FileDialogOptions::new().allow_directories(directories);
            if multiple {
                tx.open_files(options, move |s: &mut State, paths, _| {
                    s.complete_picker(id, paths.ok().flatten())
                });
            } else {
                tx.open_file(options, move |s: &mut State, path, _| {
                    s.complete_picker(id, path.ok().flatten().map(|p| vec![p]))
                });
            }
            return;
        }
        let response = if accept {
            Answer::Accept(d.input.text.clone())
        } else {
            Answer::Cancel
        };
        self.web_views
            .dialog
            .take()
            .unwrap()
            .request
            .answer(response);
    }
    fn complete_picker(&mut self, id: Uuid, paths: Option<Vec<std::path::PathBuf>>) {
        self.check_web_dialog();
        if let Some(d) = self.web_views.dialog.take_if(|d| d.id == id) {
            d.request.answer(
                paths
                    .filter(|p| !p.is_empty())
                    .map_or(Answer::Cancel, Answer::Files),
            );
        }
    }
}
