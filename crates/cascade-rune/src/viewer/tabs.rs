//! The host owns a session's tabs. A viewer only picks one. Its status
//! supplies an initial list before a frame arrives and signals closed tabs.
use super::*;

impl Viewer {
    pub(super) fn reset_remote(&mut self) {
        self.pixels = None;
        self.cursor.clear();
        self.document.clear();
        self.queued = None;
        self.pointer = None;
        self.input = false;
        self.zooms = false;
        self.error.clear();
        self.due = 0.;
        self.decoder = Default::default();
        // Keep the one request slot. Discard the result and fetch the
        // latest selection immediately after the old round trip returns.
        self.control = self.pending.map(|_| Control::Refresh);
    }
    fn tabs(&mut self, items: &[Value]) -> bool {
        if items == self.items {
            return false;
        }
        let mut ids = std::collections::HashSet::new();
        let mut next = Vec::new();
        for item in items {
            let id = field(item, "id");
            if !id.is_empty() && id.len() <= 256 && ids.insert(id) {
                next.push(json!({"id":id,"title":field(item,"title"),"kind":field(item,"kind")}));
            }
        }
        if next == self.items {
            return false;
        }
        self.items = next;
        true
    }

    pub(super) fn update_inventory(&mut self, status: &Value) {
        let Some(items) = status["tabs"].as_array() else {
            return;
        };
        if self.tabs(items)
            && ((!self.selected.is_empty() && self.selected_item().is_none())
                || !self.error.is_empty())
        {
            if self.selected_item().is_none() {
                self.selected.clear();
            }
            self.reset_remote();
        }
    }

    pub(super) fn remote_picture(&mut self, data: &Value) -> bool {
        let tab = field(data, "tab");
        if let Some(items) = data["tabs"].as_array() {
            self.tabs(items);
        }
        if tab.is_empty()
            || tab.len() > 256
            || (!self.selected.is_empty() && tab != self.selected)
            || (!self.items.is_empty() && !self.items.iter().any(|item| self.id(item) == tab))
        {
            self.selected.clear();
            self.reset_remote();
            self.error = "That tab is no longer available. Select another tab or refresh.".into();
            return false;
        }
        // Metadata without pixels belongs only to the image on screen.
        if data["unchanged"] == true
            && (self.pixels.is_none()
                || tab != self.selected
                || field(data, "cursor") != self.cursor
                || field(data, "document") != self.document)
        {
            self.reset_remote();
            self.error = "No matching picture. Refresh the shared page.".into();
            return false;
        }
        self.advance(data);
        if data["missedTap"] == true {
            self.error = "The page moved. Refresh before tapping again.".into();
            self.input = false;
            self.zooms = false;
        }
        true
    }
    pub fn tab_symbol(item: &Value) -> &'static str {
        let mut kind = field(item, "kind");
        if kind.is_empty()
            && let Some(tool) = field(item, "id").strip_prefix("tool:")
        {
            kind = tool.split(':').next().unwrap_or_default();
        }
        match kind {
            "file" | "files" => "folder-2",
            "changes" => "difference-modified",
            "terminal" => "tool-terminal",
            "simulator" => "iphone",
            "chat" => "chat-bubbles",
            _ => "globe",
        }
    }
}

impl State {
    pub fn viewer_status(&mut self, peer: &str, tx: &mut Tx) {
        let Some(v) = &mut self.viewer else { return };
        let Page::RemoteTask(p, id) = &v.page else {
            return;
        };
        if p != peer {
            return;
        }
        if let Some(mac) = self.model.macs.get(p) {
            v.update_inventory(&mac.status[id.as_str()]);
            self.poll_viewer(tx);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn viewer() -> Viewer {
        let mut v = Viewer::new(Page::RemoteTask("host".into(), "one".into()));
        v.resize(840., 540.);
        v.update_inventory(&json!({"tabs":[{"id":"a","title":"Page"},{"id":"b","title":"Chat"}]}));
        assert!(v.remote_picture(
            &json!({"tab":"a","cursor":"first","document":"1","acceptsInput":true,"zooms":true})
        ));
        v.pixels = Some(rune::Pixels::from_rgba(1, 1, vec![255; 4]));
        v
    }
    #[test]
    fn viewport_caps_both_dimensions_in_the_same_ratio_and_rejects_unusable_views() {
        let mut v = viewer();
        v.resize(3072., 1536.);
        assert_eq!(v.size, (2048, 1024));
        v.resize(880., 3520.);
        assert_eq!(v.size, (512, 2048));
        v.resize(12., 500.);
        assert_eq!(v.size, (0, 0));
    }
    #[test]
    fn status_removes_the_active_picture_before_the_host_picks_again() {
        let mut v = viewer();
        v.queue((0.1, 0.2), None, None);
        v.update_inventory(&json!({"tabs":[{"id":"b","title":"Page 2"},{"id":"b"},{"id":""}]}));
        assert_eq!(v.items.len(), 1);
        assert!(v.selected.is_empty() && !v.input && !v.zooms);
        assert!(v.pixels.is_none() && v.queued.is_none());
        assert!(!v.remote_picture(
            &json!({"tab":"b","document":"1","cursor":"first","unchanged":true,"acceptsInput":true})
        ));
        assert!(!v.input);
    }
    #[test]
    fn metadata_must_describe_the_exact_image_on_screen() {
        for key in ["cursor", "tab", "document"] {
            let mut v = viewer();
            let mut answer = json!({"tab":"a","cursor":"first","document":"1","unchanged":true,"acceptsInput":true});
            assert!(v.remote_picture(&answer));
            answer[key] = json!("other");
            assert!(!v.remote_picture(&answer));
            assert!(!v.input && v.pixels.is_none());
        }
    }
}
