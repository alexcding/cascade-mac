use std::{fs, path::Path, process::Command};

use serde_json::json;

use super::*;
use crate::{AppState, Database};

fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git").args(["-c", "user.email=t@t", "-c", "user.name=t", "-C"]).arg(dir).args(args).output().unwrap();
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

/// An origin with one commit, cloned twice: this Mac's checkout and the other Mac's.
struct Two {
    _root: tempfile::TempDir,
    here: std::path::PathBuf,
    there: std::path::PathBuf,
}

fn two() -> Two {
    let root = tempfile::tempdir().unwrap();
    let base = root.path().canonicalize().unwrap();
    let origin = base.join("origin");
    fs::create_dir(&origin).unwrap();
    git(&origin, &["init", "-q", "-b", "main"]);
    fs::write(origin.join("keep.txt"), "keep").unwrap();
    fs::write(origin.join("gone.txt"), "gone").unwrap();
    fs::write(origin.join(".gitignore"), "secret.env\n").unwrap();
    git(&origin, &["add", "-A"]);
    git(&origin, &["commit", "-q", "-m", "first"]);
    let (here, there) = (base.join("here"), base.join("there"));
    for dir in [&here, &there] {
        git(&base, &["clone", "-q", origin.to_str().unwrap(), dir.to_str().unwrap()]);
    }
    Two { _root: root, here, there }
}

async fn state() -> (AppState, tempfile::TempDir) {
    let data = tempfile::tempdir().unwrap();
    let db = Database::open(data.path()).unwrap();
    db.set_config(json!({"worktree_location": "sibling"}).as_object().unwrap()).await.unwrap();
    (AppState::new(db, None), data)
}

/// A branch with a commit of its own and uncommitted work of every kind goes over whole: the commit
/// on the branch, the changes uncommitted, the person's staging here untouched, and what git ignores
/// left behind.
#[tokio::test]
async fn a_branch_and_its_uncommitted_work_go_over() {
    let two = two();
    git(&two.here, &["checkout", "-q", "-b", "fix-login"]);
    fs::write(two.here.join("keep.txt"), "committed").unwrap();
    git(&two.here, &["commit", "-qam", "on the branch"]);
    fs::write(two.here.join("keep.txt"), "changed").unwrap();
    fs::remove_file(two.here.join("gone.txt")).unwrap();
    fs::write(two.here.join("new.txt"), "new").unwrap();
    fs::write(two.here.join("staged.txt"), "staged").unwrap();
    git(&two.here, &["add", "staged.txt"]);
    fs::write(two.here.join("secret.env"), "x").unwrap();

    let tips = git(&two.there, &["for-each-ref", "--format=%(objectname)", "refs/heads", "refs/remotes"]);
    let tips: Vec<String> = tips.lines().map(str::to_owned).collect();
    let out = tempfile::tempdir().unwrap();
    let file = out.path().join("h.bundle");
    let id = uuid::Uuid::new_v4().to_string();
    let branch = pack(two.here.to_str().unwrap(), &id, &tips, &file).await.unwrap();
    assert_eq!(branch, "fix-login");
    assert_eq!(git(&two.here, &["status", "--porcelain", "--", "staged.txt"]), "A  staged.txt", "the index here is the person's");
    assert_eq!(git(&two.here, &["for-each-ref", "refs/cascade"]), "", "nothing is left in the repository");
    let prerequisites = git(&two.there, &["bundle", "list-heads", file.to_str().unwrap()]);
    assert_eq!(prerequisites.lines().count(), 1, "{prerequisites}");

    let (state, _data) = state().await;
    let project = state.db.add_project(json!({"name": "App", "workspace": two.there.to_str().unwrap()}).as_object().unwrap()).await.unwrap();
    let incoming = incoming(&state, "client-1", &id).unwrap();
    fs::create_dir_all(incoming.parent().unwrap()).unwrap();
    fs::copy(&file, &incoming).unwrap();
    fs::write(incoming.with_extension("size"), fs::metadata(&file).unwrap().len().to_string()).unwrap();
    let body = Adopt {
        id: id.clone(), project: project.id.clone(), branch: branch.clone(), cli: "claude".into(), name: "Fix the login".into(),
        handoff: format!("<handoff id=\"{id}\">told</handoff>"),
        url: "https://github.com/acme/app/pull/7".into(), title: "Fix the login".into(), kind: "pr".into(), jira_key: "APP-7".into(),
    };
    let answer = take_in(&state, &incoming, &body).await.unwrap();
    assert_eq!(answer["branch"], "fix-login", "{answer}");
    assert!(answer["warning"].is_null(), "{answer}");
    let task = state.db.task(answer["task"].as_str().unwrap()).await.unwrap().unwrap();
    let tree = Path::new(&task.worktree);
    assert_eq!(task.name, "Fix the login");
    assert_eq!((task.url.as_str(), task.kind.as_str(), task.jira_key.as_str()), ("https://github.com/acme/app/pull/7", "pr", "APP-7"), "the page it was started from");
    assert_eq!(git(tree, &["log", "-1", "--format=%s"]), "on the branch");
    assert_eq!(fs::read_to_string(tree.join("keep.txt")).unwrap(), "changed");
    assert!(!tree.join("gone.txt").exists());
    assert_eq!(fs::read_to_string(tree.join("new.txt")).unwrap(), "new");
    assert!(tree.join("staged.txt").exists());
    assert!(!tree.join("secret.env").exists(), "what git ignores stays on the Mac it was on");
    assert_eq!(git(tree, &["diff", "--cached", "--name-only"]), "", "nothing is staged");
    assert_eq!(git(&two.there, &["for-each-ref", "refs/cascade"]), "");
    let stays = state.db.stays(&task.id).await.unwrap();
    assert_eq!(stays.len(), 2, "what was said there, then the stay here");
    assert!(stays[0].content.contains("told") && stays[0].handoff.is_empty(), "{:?}", stays[0]);
    assert_eq!((stays[1].handoff.as_str(), stays[1].told, stays[1].content.as_str()), (id.as_str(), false, ""));
    assert_eq!(fs::read_to_string(handoff::file(&state, &id)).unwrap(), body.handoff, "told as it was sent");
}

/// A branch whose commits the other Mac has already, with only uncommitted work on it, goes over too.
#[tokio::test]
async fn work_on_a_commit_the_other_mac_has_goes_over() {
    let two = two();
    fs::write(two.here.join("keep.txt"), "changed").unwrap();
    let tips = git(&two.there, &["for-each-ref", "--format=%(objectname)", "refs/heads", "refs/remotes"]);
    let tips: Vec<String> = tips.lines().map(str::to_owned).collect();
    let out = tempfile::tempdir().unwrap();
    let file = out.path().join("h.bundle");
    let id = uuid::Uuid::new_v4().to_string();
    let branch = pack(two.here.to_str().unwrap(), &id, &tips, &file).await.unwrap();
    assert_eq!(branch, "main");
    let (state, _data) = state().await;
    let project = state.db.add_project(json!({"name": "App", "workspace": two.there.to_str().unwrap()}).as_object().unwrap()).await.unwrap();
    let incoming = incoming(&state, "client-1", &id).unwrap();
    fs::create_dir_all(incoming.parent().unwrap()).unwrap();
    fs::copy(&file, &incoming).unwrap();
    fs::write(incoming.with_extension("size"), fs::metadata(&file).unwrap().len().to_string()).unwrap();
    let body = Adopt { id, project: project.id, branch, cli: String::new(), name: String::new(), handoff: String::new(), ..Adopt::default() };
    let answer = take_in(&state, &incoming, &body).await.unwrap();
    assert!(answer["warning"].is_null(), "{answer}");
    let task = state.db.task(answer["task"].as_str().unwrap()).await.unwrap().unwrap();
    assert_eq!(fs::read_to_string(Path::new(&task.worktree).join("keep.txt")).unwrap(), "changed");
}

/// A branch of the same name that is something else there keeps its commits: the session's goes
/// under another name. An older copy of it, checked out nowhere, is brought up to it.
#[tokio::test]
async fn a_name_taken_there_is_not_moved() {
    let two = two();
    git(&two.there, &["checkout", "-q", "-b", "fix-login"]);
    fs::write(two.there.join("keep.txt"), "theirs").unwrap();
    git(&two.there, &["commit", "-qam", "there"]);
    git(&two.there, &["checkout", "-q", "main"]);
    git(&two.there, &["branch", "older"]);
    git(&two.here, &["checkout", "-q", "-b", "fix-login"]);
    fs::write(two.here.join("keep.txt"), "committed").unwrap();
    git(&two.here, &["commit", "-qam", "on the branch"]);
    let taken = git(&two.there, &["rev-parse", "fix-login"]);

    let out = tempfile::tempdir().unwrap();
    let file = out.path().join("h.bundle");
    let id = uuid::Uuid::new_v4().to_string();
    pack(two.here.to_str().unwrap(), &id, &[], &file).await.unwrap();
    let (state, _data) = state().await;
    let project = state.db.add_project(json!({"name": "App", "workspace": two.there.to_str().unwrap()}).as_object().unwrap()).await.unwrap();
    let incoming = incoming(&state, "client-1", &id).unwrap();
    fs::create_dir_all(incoming.parent().unwrap()).unwrap();
    fs::copy(&file, &incoming).unwrap();
    fs::write(incoming.with_extension("size"), fs::metadata(&file).unwrap().len().to_string()).unwrap();
    let body = Adopt { id, project: project.id.clone(), branch: "fix-login".into(), cli: String::new(), name: String::new(), handoff: String::new(), ..Adopt::default() };
    let answer = take_in(&state, &incoming, &body).await.unwrap();
    assert_eq!(answer["branch"], "fix-login-2", "{answer}");
    assert_eq!(git(&two.there, &["rev-parse", "fix-login"]), taken);

    git(&two.here, &["branch", "-m", "older"]);
    let id = uuid::Uuid::new_v4().to_string();
    pack(two.here.to_str().unwrap(), &id, &[], &file).await.unwrap();
    let again = super::incoming(&state, "client-1", &id).unwrap();
    fs::copy(&file, &again).unwrap();
    fs::write(again.with_extension("size"), fs::metadata(&file).unwrap().len().to_string()).unwrap();
    let body = Adopt { id, project: project.id, branch: "older".into(), cli: String::new(), name: String::new(), handoff: String::new(), ..Adopt::default() };
    let answer = take_in(&state, &again, &body).await.unwrap();
    assert_eq!(answer["branch"], "older", "{answer}");
    assert_eq!(git(&two.there, &["log", "-1", "--format=%s", "older"]), "on the branch");
}

/// Pieces go in order; one sent again is taken as had, one out of order is refused, and a bundle
/// that did not all come is not taken in.
#[tokio::test]
async fn pieces_follow_on() {
    let (state, _data) = state().await;
    let id = uuid::Uuid::new_v4().to_string();
    let send = |offset: u64, data: &[u8]| Piece { id: id.clone(), offset, size: 6, data: base64::engine::general_purpose::STANDARD.encode(data) };
    let client = || Extension(Client("client-1".into()));
    let _ = piece(State(state.clone()), client(), Json(send(0, b"abc"))).await.unwrap();
    let _ = piece(State(state.clone()), client(), Json(send(0, b"abc"))).await.unwrap();
    assert!(piece(State(state.clone()), client(), Json(send(4, b"ef"))).await.is_err());
    let _ = piece(State(state.clone()), client(), Json(send(3, b"def"))).await.unwrap();
    assert_eq!(fs::read(incoming(&state, "client-1", &id).unwrap()).unwrap(), b"abcdef");
    assert!(incoming(&state, "client-1", "../../etc").is_err());
}

/// An adopt asked again, its answer lost, is given the same answer and makes no second session.
/// A session midway through a rebase is not packed.
#[tokio::test]
async fn an_adopt_asked_again_makes_one_session() {
    let two = two();
    fs::write(two.here.join("keep.txt"), "changed").unwrap();
    let out = tempfile::tempdir().unwrap();
    let file = out.path().join("h.bundle");
    let id = uuid::Uuid::new_v4().to_string();
    pack(two.here.to_str().unwrap(), &id, &[], &file).await.unwrap();
    let (state, _data) = state().await;
    let project = state.db.add_project(json!({"name": "App", "workspace": two.there.to_str().unwrap()}).as_object().unwrap()).await.unwrap();
    let arrived = incoming(&state, "client-1", &id).unwrap();
    fs::create_dir_all(arrived.parent().unwrap()).unwrap();
    fs::copy(&file, &arrived).unwrap();
    fs::write(arrived.with_extension("size"), fs::metadata(&file).unwrap().len().to_string()).unwrap();
    let body = || Adopt { id: id.clone(), project: project.id.clone(), branch: "work".into(), cli: String::new(), name: String::new(), handoff: String::new(), ..Adopt::default() };
    let client = || Extension(Client("client-1".into()));
    let read = |response: Response| async move {
        let status = response.status();
        let bytes = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
        (status, serde_json::from_slice::<Value>(&bytes).unwrap())
    };
    let first = read(adopt(State(state.clone()), client(), Json(body())).await.unwrap()).await;
    let again = read(adopt(State(state.clone()), client(), Json(body())).await.unwrap()).await;
    assert_eq!(first.0, StatusCode::OK, "{first:?}");
    assert_eq!(first, again);
    assert_eq!(state.db.tasks().await.unwrap().len(), 1);

    fs::create_dir(two.here.join(".git/rebase-merge")).unwrap();
    let error = pack(two.here.to_str().unwrap(), &uuid::Uuid::new_v4().to_string(), &[], &file).await.unwrap_err();
    assert!(error.contains("rebase"), "{error}");
}
