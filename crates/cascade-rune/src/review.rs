//! The review shares the workspace's Rune runtime and backend request queue.
//! A new visit gets a new attempt even when returning to the very same PR.
use super::*;
pub mod agent;
pub mod header;
use base64::Engine as _;
use cascade_chat_view::review::{Review, ReviewHost};
use rune::machine::Attempt;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Pull {
    pub project: String,
    pub repo: String,
    pub number: u64,
}
impl Pull {
    /// Resolve an ordinary GitHub permalink against configured repositories.
    /// Never use arbitrary pasted text as a backend repository argument.
    pub fn from_url(model: &Model, raw: &str) -> Option<Self> {
        let url = url::Url::parse(raw.trim()).ok()?;
        if url.scheme() != "https"
            || url.host_str() != Some("github.com")
            || !url.username().is_empty()
            || url.password().is_some()
            || url.port().is_some()
        {
            return None;
        }
        let mut pieces = url.path_segments()?;
        let repo = format!("{}/{}", pieces.next()?, pieces.next()?);
        if pieces.next()? != "pull" {
            return None;
        }
        let number = pieces.next()?.parse::<u64>().ok().filter(|v| *v > 0)?;
        let project = &model
            .library
            .projects
            .iter()
            .find(|p| p.info.repo.eq_ignore_ascii_case(&repo))?
            .info;
        Some(Self {
            project: project.id.clone(),
            repo: project.repo.clone(),
            number,
        })
    }
}

pub enum Response {
    Call(u64),
    Picture(String),
}

impl ReviewHost for State {
    fn review(&self) -> &Review {
        &self.review
    }
    fn review_mut(&mut self) -> &mut Review {
        &mut self.review
    }
}

impl State {
    pub fn switch_review(&mut self, tx: &mut Tx) {
        self.header = header::Header::default();
        tx.cancel_wake(wakes::REVIEW_NOTICE);
        #[cfg(target_os = "macos")]
        {
            self.pictures = None;
        }
        if self.visit.take().is_some() {
            // A stable empty receiver remains for focus loss during unmount.
            *self.review = Review::with_images(false, "", |_| {}, self.chat.image_cache());
        }
        if !matches!(self.model.page, Page::Review(_)) {
            return;
        }
        let visit = self.model.requests.serial.next();
        self.visit = Some(visit);
        let send = self.send.clone();
        let notify = self.wake.clone();
        *self.review = Review::with_images(
            self.dark,
            &self.model.prefs.review.to_string(),
            move |msg| {
                let _ = send.send(Interaction::Review(visit, msg));
                if let Some(wake) = notify.get() {
                    wake()
                }
            },
            self.chat.image_cache(),
        );
        self.review.visit(true);
        self.review.changed(tx);
    }
    pub fn review_message(&mut self, visit: Attempt, mut msg: Value, tx: &mut Tx) {
        if self.visit != Some(visit) {
            return;
        }
        let Page::Review(pull) = &self.model.page else {
            return;
        };
        match field(&msg, "type") {
            "prefs" if msg["prefs"].is_object() => {
                self.model.prefs.review = msg["prefs"].take();
                self.save_preferences();
            }
            "call" if msg["method"] == "files.pick" => {
                let Some(id) = msg["id"].as_u64() else { return };
                let types = rune::FileDialogOptions::new().filter(
                    "Images and videos",
                    &[
                        "png", "jpg", "jpeg", "gif", "webp", "svg", "mp4", "mov", "webm",
                    ],
                );
                tx.open_files(types, move |s: &mut State, files, tx| {
                    let response = files
                        .map(|paths| json!({"paths":paths.unwrap_or_default()}))
                        .map_err(|e| e.to_string());
                    s.review_reply(visit, Response::Call(id), response, tx)
                });
            }
            "call" | "picture" => {
                let (target, method, mut params) = if msg["type"] == "picture" {
                    let key = field(&msg, "key").to_owned();
                    if !msg["path"].is_string() || !msg["head"].is_string() {
                        #[cfg(target_os = "macos")]
                        if !self.preview
                            && let Some(url) = picture_address(msg["url"].as_str().unwrap_or(&key))
                            && let Some(handle) = self.menu_handle.clone()
                        {
                            if self.pictures.is_none() {
                                self.pictures = cascade_media::Pictures::new()
                            }
                            if let Some(pictures) = &self.pictures {
                                pictures.load(url.as_str(), move |bytes| {
                                    let key = key.clone();
                                    handle.update(move |s, tx| {
                                        if s.visit == Some(visit) {
                                            s.review.picture(&key, &bytes);
                                            s.review.changed(tx)
                                        }
                                    });
                                });
                                return;
                            }
                        }
                        self.review.picture(&key, &[]);
                        self.review.changed(tx);
                        return;
                    }
                    (
                        Response::Picture(key),
                        "pullRequests.blob".into(),
                        json!({"head":msg["head"],"path":msg["path"]}),
                    )
                } else {
                    let Some(id) = msg["id"].as_u64() else { return };
                    (
                        Response::Call(id),
                        field(&msg, "method").to_string(),
                        msg["params"].take(),
                    )
                };
                if self.preview && self.api.is_none() {
                    let reply = match method.as_str() {
                        "pullRequests.changes" => Ok(preview::changes()),
                        "pullRequests.conversation" => Ok(preview::conversation()),
                        _ => Err("Unavailable in preview".to_string()),
                    };
                    return self.review_reply(visit, target, reply, tx);
                }
                params["projectId"] = json!(pull.project);
                params["repository"] = json!(pull.repo);
                params["number"] = json!(pull.number);
                self.issue(api::Request {
                    method: "POST",
                    path: "/api/pull-requests/rpc".into(),
                    body: json!({"method":method,"params":params}),
                    target: Target::Review(visit, target),
                });
            }
            "wake" => tx.wake_at(tx.clock() + msg["delay"].as_f64().unwrap_or_default() + 0.01),
            "copy" => tx.copy(field(&msg, "text").to_string()),
            "open" if field(&msg, "url").starts_with("https://") => {
                let _ = tx.open_url(field(&msg, "url"));
            }
            "pull" => {
                if let Some(number) = msg["number"].as_u64() {
                    self.act(
                        Action::Select(Page::Review(Pull {
                            number,
                            ..pull.clone()
                        })),
                        tx,
                    );
                }
            }
            _ => {}
        }
    }
    pub fn review_reply(
        &mut self,
        visit: Attempt,
        target: Response,
        result: Result<Value, String>,
        tx: &mut Tx,
    ) {
        if self.visit != Some(visit) {
            return;
        }
        match target {
            Response::Picture(key) => {
                let bytes = result
                    .ok()
                    .and_then(|v| {
                        base64::engine::general_purpose::STANDARD
                            .decode(field(&v, "base64"))
                            .ok()
                    })
                    .unwrap_or_default();
                self.review.picture(&key, &bytes);
            }
            Response::Call(id) => match result {
                Ok(value) => self.review.reply(id, true, &value.to_string()),
                Err(error) => self.review.reply(id, false, &error),
            },
        }
        self.review.changed(tx);
    }
}

#[cfg(any(target_os = "macos", test))]
fn picture_address(value: &str) -> Option<url::Url> {
    let url = url::Url::parse(value).ok()?;
    (url.scheme() == "https"
        && url.host_str()?.ends_with(".githubusercontent.com")
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none())
    .then_some(url)
}

#[test]
fn only_github_hosts_may_serve_review_pictures() {
    for url in [
        "https://avatars.githubusercontent.com/u/1",
        "https://private-user-images.githubusercontent.com/1.png?jwt=x",
    ] {
        assert_eq!(picture_address(url).unwrap().as_str(), url);
    }
    for url in [
        "https://githubusercontent.com/",
        "http://avatars.githubusercontent.com/",
        "https://evilgithubusercontent.com/u/1",
        "https://avatars.githubusercontent.com.evil.example/",
        "https://evil.example@avatars.githubusercontent.com/",
        "https://avatars.githubusercontent.com:444/",
        "file:///etc/hosts",
    ] {
        assert!(picture_address(url).is_none());
    }
}

#[test]
fn review_preferences_picker_and_upload_follow_the_current_visit() {
    let mut s = State::new();
    preview::workspace(&mut s);
    let mut tx = Tx::default();
    let (client, requests) = api::test_client();
    s.api = Some(client);
    s.act(Action::Select(preview::pull()), &mut tx);
    let visit = s.visit.unwrap();
    s.poll(0., &mut tx);
    let _ = requests.try_iter().count();
    s.review_message(
        visit,
        json!({"type":"call","method":"files.pick","id":102,"params":{}}),
        &mut tx,
    );
    assert!(requests.try_recv().is_err());
    s.review_message(
        visit,
        json!({"type":"prefs","prefs":{"tree":false,"width":301}}),
        &mut tx,
    );
    assert_eq!(s.model.prefs.review["width"], 301);
    let upload = json!({"type":"call","method":"pullRequests.upload","id":103,"params":{"projectId":"wrong","number":1,"name":"example.png","path":"/fixture/example.png"}});
    s.review_message(visit, upload.clone(), &mut tx);
    let request = requests.try_recv().unwrap();
    assert_eq!(request.path, "/api/pull-requests/rpc");
    assert_eq!(
        request.body["params"],
        json!({"projectId":"Atlas","repository":"atlas/maps","number":42,"name":"example.png","path":"/fixture/example.png"})
    );
    s.act(Action::Select(Page::Dashboard), &mut tx);
    s.review_message(visit, upload, &mut tx);
    assert!(
        !requests
            .try_iter()
            .any(|r| r.body["method"] == "pullRequests.upload")
    );
}
