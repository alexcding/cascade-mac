use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use cascade_backend::{build_app, AppState, Database};
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tempfile::TempDir;
use tower::ServiceExt;

/// Beside the checkout rather than the default `~/.cascade/worktrees`, so a test never writes into
/// the home folder of whoever runs it.
async fn app() -> (axum::Router, TempDir) {
    let directory = tempfile::tempdir().unwrap();
    let db = Database::open(directory.path()).unwrap();
    let sibling = json!({"worktree_location": "sibling"});
    db.set_config(sibling.as_object().unwrap()).await.unwrap();
    (build_app(AppState::new(db, None)), directory)
}

async fn post(app: &axum::Router, path: &str, body: Value) -> (StatusCode, Value) {
    send(app, "POST", path, body).await
}

async fn put(app: &axum::Router, path: &str, body: Value) -> (StatusCode, Value) {
    send(app, "PUT", path, body).await
}

async fn send(app: &axum::Router, method: &str, path: &str, body: Value) -> (StatusCode, Value) {
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap())
}

async fn get(app: &axum::Router, path: &str) -> (StatusCode, Value) {
    let response = app
        .clone()
        .oneshot(Request::builder().method("GET").uri(path).body(Body::empty()).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap())
}

fn git(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .args(["-c", "user.email=t@t", "-c", "user.name=t", "-C"])
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_owned()
}

/// A checkout with tracked, ignored and merely untracked files, so a copy can be checked for
/// taking exactly the ignored files the patterns name.
fn repo(parent: &Path) -> PathBuf {
    let dir = parent.join("app");
    fs::create_dir_all(dir.join("config")).unwrap();
    git(&dir, &["init", "-q", "-b", "main"]);
    fs::write(dir.join(".gitignore"), ".env*\nconfig/*.local\nnode_modules/\n").unwrap();
    fs::write(dir.join(".env.example"), "tracked").unwrap();
    git(&dir, &["add", "-A"]);
    git(&dir, &["add", "-f", ".env.example"]);
    git(&dir, &["commit", "-qm", "init"]);
    fs::write(dir.join(".env"), "secret").unwrap();
    fs::write(dir.join(".env.local"), "local").unwrap();
    fs::write(dir.join("config/app.local"), "local config").unwrap();
    fs::create_dir_all(dir.join("node_modules/pkg")).unwrap();
    fs::write(dir.join("node_modules/pkg/.env"), "dependency").unwrap();
    fs::write(dir.join("notes.env"), "untracked, not ignored").unwrap();
    dir
}

#[tokio::test]
async fn new_worktrees_follow_the_location_setting_and_copy_included_ignored_files() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    // Worktrees are recorded by their real path, and /var is a link to /private/var.
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();

    // Beside the checkout, as `app()` sets, with `.env*` as the default patterns.
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"feat/one","create":true})).await;
    let one = root.join("app.worktrees/one");
    assert_eq!(made["path"], one.to_str().unwrap(), "{made}");
    assert_eq!(fs::read_to_string(one.join(".env")).unwrap(), "secret");
    assert!(one.join(".env.local").exists());
    // Ignored only: an untracked file that no .gitignore names never follows.
    assert!(!one.join("notes.env").exists());
    assert!(!one.join("config/app.local").exists());

    // Inside the checkout, excluded through info/exclude so the main checkout stays clean.
    let custom = root.join("elsewhere");
    post(&app, "/api/config", json!({"worktree_location":"inside","worktree_include":"config/*.local\n.env\n!.env.local"})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"two","create":true})).await;
    let two = dir.join(".worktrees/two");
    assert_eq!(made["path"], two.to_str().unwrap(), "{made}");
    assert!(!git(&dir, &["status", "--porcelain"]).contains(".worktrees"));
    assert!(two.join("config/app.local").exists());
    assert!(two.join(".env").exists());
    assert!(!two.join(".env.local").exists(), "a later ! pattern re-includes");

    // A committed .worktreeinclude wins over Settings outright.
    fs::write(dir.join(".worktreeinclude"), "node_modules/pkg/.env\n").unwrap();
    post(&app, "/api/config", json!({"worktree_location":"custom","worktree_root":custom.to_str().unwrap()})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"three","create":true})).await;
    let three = PathBuf::from(made["path"].as_str().unwrap());
    // `<folder>/<checkout folder>-<hash>/<branch>`.
    assert_eq!(three.parent().unwrap().parent().unwrap(), custom, "{made}");
    assert!(three.parent().unwrap().file_name().unwrap().to_str().unwrap().starts_with("app-"));
    assert!(three.ends_with("three"));
    assert!(three.join("node_modules/pkg/.env").exists());
    assert!(!three.join(".env").exists());
}

#[tokio::test]
async fn fetch_before_create_is_opt_in_and_cuts_from_the_fetched_tip() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let upstream = repo(&root);
    let clone = root.join("clone");
    git(&root, &["clone", "-q", upstream.to_str().unwrap(), clone.to_str().unwrap()]);
    fs::write(upstream.join("new.txt"), "new").unwrap();
    git(&upstream, &["add", "new.txt"]);
    git(&upstream, &["commit", "-qm", "upstream moved"]);
    let tip = git(&upstream, &["rev-parse", "HEAD"]);
    let path = clone.to_str().unwrap();

    // Off by default: cut from what the clone already has.
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"stale","create":true})).await;
    assert_ne!(git(Path::new(made["path"].as_str().unwrap()), &["rev-parse", "HEAD"]), tip);

    post(&app, "/api/config", json!({"worktree_fetch":"true"})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"fresh","create":true})).await;
    assert_eq!(git(Path::new(made["path"].as_str().unwrap()), &["rev-parse", "HEAD"]), tip);
}

#[tokio::test]
async fn tracked_reports_what_a_new_worktree_will_check_out() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    fs::create_dir_all(dir.join("scripts")).unwrap();
    for name in ["run.sh", "plain.sh", "new.sh"] {
        fs::write(dir.join("scripts").join(name), "echo hi\n").unwrap();
    }
    git(&dir, &["add", "scripts/run.sh", "scripts/plain.sh"]);
    git(&dir, &["update-index", "--chmod=+x", "scripts/run.sh"]);
    git(&dir, &["commit", "-qm", "scripts"]);
    // Executable on disk only: git still records 644, and that is what a worktree gets.
    let mut mode = fs::metadata(dir.join("scripts/plain.sh")).unwrap().permissions();
    std::os::unix::fs::PermissionsExt::set_mode(&mut mode, 0o755);
    fs::set_permissions(dir.join("scripts/plain.sh"), mode).unwrap();
    let get = |rel: &str| {
        let uri = format!("/api/git/tracked?path={}&rel={rel}", dir.display());
        let app = app.clone();
        async move {
            let response = app.oneshot(Request::builder().uri(uri).body(Body::empty()).unwrap()).await.unwrap();
            let bytes = response.into_body().collect().await.unwrap().to_bytes();
            serde_json::from_slice::<Value>(&bytes).unwrap()
        }
    };
    assert_eq!(get("scripts/run.sh").await, json!({"tracked":true,"executable":true}));
    assert_eq!(get("scripts/plain.sh").await, json!({"tracked":true,"executable":false}));
    assert_eq!(get("scripts/new.sh").await, json!({"tracked":false,"executable":false}));
}

#[tokio::test]
async fn project_patterns_beat_the_default_and_a_worktreeinclude_beats_both() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    post(&app, "/api/config", json!({"worktree_include":".env"})).await;
    let (status, _) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":path,"worktreeInclude":"config/*.local"})).await;
    assert_eq!(status, StatusCode::OK);
    // Another project's patterns never apply here.
    post(&app, "/api/projects", json!({"name":"Other","repo":"example/other","workspace":root.join("other").to_str().unwrap(),"worktreeInclude":".env.local"})).await;

    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"project","create":true})).await;
    let tree = PathBuf::from(made["path"].as_str().unwrap());
    assert!(tree.join("config/app.local").exists());
    assert!(!tree.join(".env").exists() && !tree.join(".env.local").exists());

    fs::write(dir.join(".worktreeinclude"), ".env.local\n").unwrap();
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"repo-file","create":true})).await;
    let tree = PathBuf::from(made["path"].as_str().unwrap());
    assert!(tree.join(".env.local").exists());
    assert!(!tree.join("config/app.local").exists());
}

/// Enough paths to fill both pipes of `check-ignore --stdin` many times over: a write that has
/// to finish before the output is read would hang New Session here.
#[tokio::test]
async fn a_large_include_set_copies_without_wedging_the_create() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let many = dir.join("node_modules/pkg");
    for i in 0..20_000 {
        fs::write(many.join(format!("file-with-a-longish-name-{i:05}.js")), "").unwrap();
    }
    fs::write(dir.join(".worktreeinclude"), "node_modules/\n").unwrap();
    let request = post(&app, "/api/worktree", json!({"path":dir.to_str().unwrap(),"branch":"many","create":true}));
    let (_, made) = tokio::time::timeout(Duration::from_secs(90), request).await.expect("create wedged");
    let tree = PathBuf::from(made["path"].as_str().unwrap());
    assert_eq!(fs::read_dir(tree.join("node_modules/pkg")).unwrap().count(), 20_001);
}

#[tokio::test]
async fn existing_files_are_never_overwritten() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    // Worktrees are recorded by their real path, and /var is a link to /private/var.
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    // The branch already carries its own .env as a tracked file.
    git(&dir, &["switch", "-qc", "carries-env"]);
    fs::write(dir.join(".env"), "branch").unwrap();
    git(&dir, &["add", "-f", ".env"]);
    git(&dir, &["commit", "-qm", "env"]);
    git(&dir, &["switch", "-q", "main"]);
    fs::write(dir.join(".env"), "secret").unwrap();

    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"carries-env"})).await;
    let tree = PathBuf::from(made["path"].as_str().unwrap());
    assert_eq!(fs::read_to_string(tree.join(".env")).unwrap(), "branch");
    assert!(tree.join(".env.local").exists());
}

#[tokio::test]
async fn setup_runs_in_the_new_worktree_and_removal_deletes_only_merged_branches() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    // Worktrees are recorded by their real path, and /var is a link to /private/var.
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    // The setup script is the project's own.
    let (status, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":format!("{path}/"),"worktreeSetup":"printf %s \"$CASCADE_ROOT_PATH\" > setup-ran"})).await;
    assert_eq!(status, StatusCode::OK, "{project}");

    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"merged","create":true})).await;
    let merged = PathBuf::from(made["path"].as_str().unwrap());
    let marker = merged.join("setup-ran");
    let deadline = Instant::now() + Duration::from_secs(20);
    // On the content, not the file: the file appears before the shell writes into it.
    while fs::read_to_string(&marker).unwrap_or_default() != path && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(fs::read_to_string(&marker).unwrap(), path);

    // Removing a worktree removes its branch, with no setting to ask.
    let (_, removed) = post(&app, "/api/worktree/remove", json!({"path":path,"worktree":merged,"force":true})).await;
    assert_eq!(removed["branchDeleted"], true, "{removed}");
    assert_eq!(git(&dir, &["branch", "--list", "merged"]), "");

    // Unmerged work keeps its branch: removal is a cleanup, never a discard.
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"unmerged","create":true})).await;
    let unmerged = PathBuf::from(made["path"].as_str().unwrap());
    fs::write(unmerged.join("work.txt"), "work").unwrap();
    git(&unmerged, &["add", "work.txt"]);
    git(&unmerged, &["commit", "-qm", "work"]);
    let (_, removed) = post(&app, "/api/worktree/remove", json!({"path":path,"worktree":unmerged,"force":true})).await;
    assert_eq!(removed["branchDeleted"], false, "{removed}");
    assert_ne!(git(&dir, &["branch", "--list", "unmerged"]), "");
}

#[tokio::test]
async fn history_lists_the_branch_on_its_base_and_the_whole_history_on_request() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let dir = repo(parent.path());
    let log = |query: &str| {
        let uri = format!("/api/git/log?path={}&{query}", dir.to_str().unwrap());
        let app = app.clone();
        async move {
            let response = app.oneshot(Request::builder().uri(uri).body(Body::empty()).unwrap()).await.unwrap();
            let bytes = response.into_body().collect().await.unwrap().to_bytes();
            let page = serde_json::from_slice::<Value>(&bytes).unwrap();
            let subjects = page["commits"].as_array().unwrap().iter().map(|c| c["subject"].as_str().unwrap().to_owned()).collect::<Vec<_>>();
            (subjects, page["base"].clone(), page["viewing"].clone(), page["historyRevision"].as_str().unwrap().to_owned(), page["older"].clone())
        }
    };
    let ahead = "aheadOnly=1&base=main&ref=";
    let whole = "aheadOnly=0&base=&ref=HEAD";

    // On the base itself there is nothing to measure against: the whole history, no base.
    let page = log(ahead).await;
    assert_eq!((page.0, page.1, page.2), (vec!["init".to_owned()], Value::Null, json!("HEAD")));

    // A new branch has added nothing yet, and says so rather than listing its base's commits.
    git(&dir, &["checkout", "-qb", "feature"]);
    let page = log(ahead).await;
    assert_eq!((page.0, page.1, page.2, page.4), (vec![], json!("main"), json!("HEAD"), json!(true)));
    let before = log(whole).await;
    assert_eq!(before.0, ["init"]);

    for name in ["one", "two"] {
        fs::write(dir.join(name), name).unwrap();
        git(&dir, &["add", name]);
        git(&dir, &["commit", "-qm", name]);
    }
    assert_eq!(log(ahead).await.0, ["two", "one"]);
    // The branch moved, so its history is another list: paging on across that is caught.
    assert_ne!(log(whole).await.3, before.3);
    assert_eq!(log(whole).await.3, log(&format!("{whole}&skip=1")).await.3);
    assert_eq!(log(&format!("{ahead}&skip=1&limit=1")).await.0, ["one"]);
    assert_eq!(log(&format!("{ahead}&skip=2&limit=1")).await.0, Vec::<String>::new());
    assert_eq!(log(&format!("{whole}&skip=1")).await.0, ["one", "init"]);

    // A folder named like the base leaves the base a revision: still only the branch's commits, and
    // still a list that moves when the branch does.
    let moved = log(ahead).await.3;
    fs::create_dir_all(dir.join("main")).unwrap();
    fs::write(dir.join("main/three"), "three").unwrap();
    git(&dir, &["add", "main/three"]);
    git(&dir, &["commit", "-qm", "three"]);
    let page = log(ahead).await;
    assert_eq!(page.0, ["three", "two", "one"]);
    assert_ne!(page.3, moved);

    // A branch sharing nothing with its base has no older history to offer.
    git(&dir, &["checkout", "-q", "--orphan", "lone"]);
    git(&dir, &["commit", "-qm", "lone"]);
    let page = log(ahead).await;
    assert_eq!((page.0, page.4), (vec!["lone".to_owned()], json!(false)));
    git(&dir, &["checkout", "-q", "feature"]);

    // Detached, there is no branch to have added anything: the whole history again.
    git(&dir, &["checkout", "-q", "--detach"]);
    let page = log(ahead).await;
    assert_eq!((page.0, page.1, page.2), (vec!["three".to_owned(), "two".to_owned(), "one".to_owned(), "init".to_owned()], Value::Null, json!("HEAD")));
}

#[tokio::test]
async fn a_fork_numbers_itself_after_its_family_and_carries_uncommitted_work() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    fs::write(dir.join("staged.txt"), "one").unwrap();
    fs::write(dir.join("edited.txt"), "one").unwrap();
    fs::write(dir.join("gone.txt"), "one").unwrap();
    git(&dir, &["add", "-A"]);
    git(&dir, &["commit", "-qm", "files"]);
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"feat/fix","create":true})).await;
    let source = PathBuf::from(made["path"].as_str().unwrap());
    let task = json!({"id":"source","projectId":"p","workspace":path,"worktree":source,"branch":"feat/fix",
                      "title":"Fix it","url":"session:source","cli":"claude","sessionId":""});
    post(&app, "/api/tasks", task).await;

    fs::write(source.join("staged.txt"), "two").unwrap();
    git(&source, &["add", "staged.txt"]);
    fs::write(source.join("edited.txt"), "two").unwrap();
    fs::remove_file(source.join("gone.txt")).unwrap();
    fs::create_dir_all(source.join("new")).unwrap();
    fs::write(source.join("new/file.txt"), "fresh").unwrap();
    let before = git(&source, &["status", "--porcelain"]);

    let (status, forked) = post(&app, "/api/tasks/source/fork", json!({})).await;
    assert_eq!(status, StatusCode::OK, "{forked}");
    assert_eq!(forked["warning"], Value::Null, "{forked}");
    let task = &forked["task"];
    assert_eq!((&task["name"], &task["branch"], &task["title"]), (&json!("fix (2)"), &json!("feat/fix-2"), &json!("Fix it")));
    assert_eq!((&task["cli"], &task["sessionId"]), (&json!("claude"), &json!("")));
    // No conversation on disk to fork: the fork's agent starts a new one.
    assert_eq!(task["forkFrom"], "", "{forked}");
    assert_eq!(task["forkedFrom"], "source", "{forked}");
    assert_ne!(task["url"], "session:source");
    let fork = PathBuf::from(task["worktree"].as_str().unwrap());
    assert!(fork.ends_with("fix-2"), "{forked}");
    assert_eq!(git(&fork, &["status", "--porcelain"]), before, "staged, unstaged and new alike");
    assert_eq!(fs::read_to_string(fork.join("new/file.txt")).unwrap(), "fresh");
    assert_eq!(git(&source, &["status", "--porcelain"]), before, "the source is left as it was");

    // A fork of the fork is the family's next, not `fix (2) (2)`; a branch already taken is skipped
    // and the name follows the branch. A fork not yet talked to has no conversation of its own, so
    // its fork starts from what it would have.
    let id = task["id"].as_str().unwrap().to_owned();
    let pending = app.clone().oneshot(Request::builder().method("PATCH").uri(format!("/api/tasks/{id}"))
        .header("content-type", "application/json").body(Body::from(json!({"forkFrom":"source-conversation"}).to_string())).unwrap())
        .await.unwrap();
    assert_eq!(pending.status(), StatusCode::OK);
    let (_, again) = post(&app, &format!("/api/tasks/{id}/fork"), json!({})).await;
    assert_eq!((&again["task"]["name"], &again["task"]["branch"]), (&json!("fix (3)"), &json!("feat/fix-3")), "{again}");
    assert_eq!(again["task"]["forkFrom"], "source-conversation", "{again}");
    git(&dir, &["branch", "feat/fix-4"]);
    let (_, skipped) = post(&app, "/api/tasks/source/fork", json!({})).await;
    assert_eq!((&skipped["task"]["name"], &skipped["task"]["branch"]), (&json!("fix (5)"), &json!("feat/fix-5")), "{skipped}");

    // Work git cannot snapshot (an intent-to-add file) is reported, and the new files still come across.
    fs::write(source.join("intent.txt"), "planned").unwrap();
    git(&source, &["add", "-N", "intent.txt"]);
    fs::write(source.join("loose.txt"), "loose").unwrap();
    let (status, partial) = post(&app, "/api/tasks/source/fork", json!({})).await;
    assert_eq!(status, StatusCode::OK, "{partial}");
    assert!(partial["warning"].as_str().is_some_and(|w| w.contains("uncommitted")), "{partial}");
    let partial = PathBuf::from(partial["task"]["worktree"].as_str().unwrap());
    assert_eq!(fs::read_to_string(partial.join("loose.txt")).unwrap(), "loose");

    // Two forks at once are made one after the other: each gets a number of its own.
    let (one, two) = tokio::join!(post(&app, "/api/tasks/source/fork", json!({})), post(&app, "/api/tasks/source/fork", json!({})));
    let mut names = [one.1["task"]["name"].clone(), two.1["task"]["name"].clone()];
    names.sort_by_key(|name| name.to_string());
    assert_eq!(names, [json!("fix (7)"), json!("fix (8)")], "{one:?} {two:?}");

    let shell = json!({"id":"shell","projectId":"p","workspace":path,"worktree":source,"branch":"feat/fix","cli":""});
    post(&app, "/api/tasks", shell).await;
    let (status, refused) = post(&app, "/api/tasks/shell/fork", json!({})).await;
    assert_eq!(status, StatusCode::BAD_REQUEST, "{refused}");
}

#[tokio::test]
async fn a_session_is_created_in_one_request_reusing_or_making_its_worktree() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    git(&dir, &["branch", "develop"]);
    let (status, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":path})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    let project_id = project["id"].as_str().unwrap();

    // A new branch: cut from the base, its worktree made, the record written last and answered
    // as the task list will show it.
    let (status, session) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/one","createBranch":true,"base":"main","title":"One","cli":"claude"})).await;
    assert_eq!(status, StatusCode::OK, "{session}");
    let one = root.join("app.worktrees/one");
    assert_eq!(session["worktree"], one.to_str().unwrap());
    assert_eq!(session["title"], "One");
    assert_eq!(session["branch"], "feat/one");
    assert_eq!(session["cli"], "claude");
    assert!(session["url"].as_str().unwrap().starts_with("session:"));
    assert!(one.join(".git").exists());
    let (_, tasks) = get(&app, "/api/tasks").await;
    assert_eq!(tasks.as_array().map(Vec::len), Some(1));
    assert_eq!(tasks[0]["id"], session["id"]);

    // Typed as words, a new branch is named for git here, whoever asked. Nothing to name it by is refused.
    let (status, words) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":" fix the login ","createBranch":true,"base":"main","cli":"claude"})).await;
    assert_eq!(status, StatusCode::OK, "{words}");
    assert_eq!((&words["branch"], &words["worktree"]), (&json!("fix-the-login"), &json!(root.join("app.worktrees/fix-the-login"))));
    let (status, nothing) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"???","createBranch":true,"base":"main"})).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{nothing}");
    // Git's own names for the checkout's commit, which would leave the session on no branch.
    for name in ["@", "HEAD", "head"] {
        let (status, refused) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":name,"createBranch":true,"base":"main"})).await;
        assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{name}: {refused}");
    }

    // The same branch again reuses the worktree; the session is new and titled by the branch.
    let (status, again) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/one"})).await;
    assert_eq!(status, StatusCode::OK, "{again}");
    assert_eq!(again["worktree"], session["worktree"]);
    assert_ne!(again["id"], session["id"]);
    assert_eq!(again["title"], "feat/one");

    // A page that resolved to a worktree that is gone is refused rather than silently remade.
    let (status, stale) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/one","reuseWorktree":"/nowhere"})).await;
    assert_eq!(status, StatusCode::CONFLICT, "{stale}");
    let (status, reused) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/one","reuseWorktree":one.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::OK, "{reused}");

    // The branch the main checkout holds: the checkout is parked on the base first, then the
    // branch gets a worktree of its own, never the main repository's path.
    let (status, held) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"main","base":"develop"})).await;
    assert_eq!(status, StatusCode::OK, "{held}");
    assert_eq!(git(&dir, &["rev-parse", "--abbrev-ref", "HEAD"]), "develop");
    assert_eq!(held["worktree"], root.join("app.worktrees/main").to_str().unwrap());

    // Nowhere to park it: the branch is the base this session forks from.
    let (status, refused) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"develop","base":"develop"})).await;
    assert_eq!(status, StatusCode::CONFLICT, "{refused}");
    assert!(refused["error"].as_str().unwrap().contains("cannot be moved off it"), "{refused}");

    // A bad address, or an unknown project, is refused before anything is touched.
    let (status, _) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/two","createBranch":true,"url":"file:///etc/passwd"})).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert!(!root.join("app.worktrees/two").exists());
    let (status, _) = post(&app, "/api/sessions", json!({"projectId":"missing","branch":"feat/two"})).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

/// The agents' CLIs scripted, everything else (git) run for real.
struct AgentsScripted(cascade_backend::cli::ScriptedRunner);

impl cascade_backend::cli::CommandRunner for AgentsScripted {
    fn output<'a>(
        &'a self,
        invocation: cascade_backend::cli::Invocation,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<Vec<u8>>> + Send + 'a>> {
        if matches!(invocation.program.as_str(), "claude" | "codex") {
            self.0.output(invocation)
        } else {
            cascade_backend::cli::ProcessRunner.output(invocation)
        }
    }
}

/// The session list's entry for `id` once its name is `name`, or the last one seen.
async fn named(app: &axum::Router, id: &Value, name: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let (_, tasks) = get(app, "/api/tasks").await;
        let task = tasks.as_array().unwrap().iter().find(|task| task["id"] == *id).cloned().unwrap();
        if task["name"] == name || Instant::now() > deadline {
            return task;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[tokio::test]
async fn a_session_is_named_by_its_own_agent_from_what_was_typed_and_a_page_by_its_title() {
    use cascade_backend::cli::{self, CommandRunner, ScriptedRunner};
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let (_, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":dir.to_str().unwrap()})).await;
    let project_id = project["id"].as_str().unwrap().to_owned();

    let envelope = |title: &str| {
        json!({ "type": "result", "is_error": false, "structured_output": { "title": title } }).to_string().into_bytes()
    };
    let scripted = Arc::new(AgentsScripted(
        ScriptedRunner::new()
            .on("claude", move |_| Some(Ok(envelope("Pull latest main and Synara release, port the fixes"))))
            // Codex refuses the pinned model once; its own default answers.
            .on("codex", |args| {
                let pinned = args.iter().any(|arg| arg == "gpt-6-luna");
                Some(if pinned { Err(cli::Failed::timed_out("codex", Duration::from_secs(1))) } else { Ok(br#"{"title":"Port Synara fixes"}"#.to_vec()) })
            }),
    ));
    let runner: Arc<dyn CommandRunner> = scripted.clone();

    // Typed, on Claude: the reply is held to one title, and the name lands a moment later.
    let typed = json!({"projectId":project_id,"branch":"pull-latest-mian","createBranch":true,"base":"main","title":"pull latest mian","cli":"claude",
                       "prompt":"pull latest mian and also pull latest release from Synara see anything we can include"});
    let (status, session) = cli::scoped(runner.clone(), post(&app, "/api/sessions", typed)).await;
    assert_eq!(status, StatusCode::OK, "{session}");
    let task = named(&app, &session["id"], "Pull latest main and Synara release").await;
    assert_eq!(task["name"], "Pull latest main and Synara release", "{task}");
    assert_eq!(task["title"], "pull latest mian", "the title stays what was typed");

    // Typed, on Codex: Codex names it, never Claude, which may be installed but signed out.
    let codex = json!({"projectId":project_id,"branch":"port-fixes","createBranch":true,"base":"main","cli":"codex","prompt":"port the synara fixes"});
    let (status, on_codex) = cli::scoped(runner.clone(), post(&app, "/api/sessions", codex)).await;
    assert_eq!(status, StatusCode::OK, "{on_codex}");
    assert_eq!(named(&app, &on_codex["id"], "Port Synara fixes").await["name"], "Port Synara fixes");

    let asked = scripted.0.asked.lock().unwrap().clone();
    let args = |call: &cli::Invocation| call.args.iter().map(|arg| arg.to_string_lossy().into_owned()).collect::<Vec<_>>();
    let claude: Vec<_> = asked.iter().filter(|call| call.program == "claude").collect();
    assert_eq!(claude.len(), 1, "only the Claude session asked Claude");
    let claude_args = args(claude[0]);
    assert_eq!(claude_args[claude_args.iter().position(|arg| arg == "--model").unwrap() + 1], "sonnet");
    let prompt = String::from_utf8(claude[0].input.clone().unwrap()).unwrap();
    assert!(prompt.starts_with("You name coding sessions.") && prompt.ends_with("see anything we can include"), "{prompt}");
    let codex_calls: Vec<Vec<String>> = asked.iter().filter(|call| call.program == "codex").map(args).collect();
    assert_eq!(codex_calls.len(), 2, "{codex_calls:?}");
    assert!(codex_calls[0].windows(2).any(|pair| pair == ["--model", "gpt-6-luna"]));
    assert!(!codex_calls[1].iter().any(|arg| arg == "--model"), "the retry is on Codex's own default");

    // A pull request names its session at once, by number and title; no model is asked.
    let before = scripted.0.asked.lock().unwrap().len();
    let page = json!({"projectId":project_id,"branch":"fix-login","createBranch":true,"base":"main","cli":"claude","kind":"github",
                      "url":"https://github.com/example/app/pull/482","title":"Fix login crash","prompt":"https://github.com/example/app/pull/482"});
    let (status, from_page) = cli::scoped(runner.clone(), post(&app, "/api/sessions", page)).await;
    assert_eq!(status, StatusCode::OK, "{from_page}");
    assert_eq!(from_page["name"], "#482 Fix login crash");
    assert_eq!(scripted.0.asked.lock().unwrap().len(), before);

    // Nothing typed: no name, and the sidebar keeps the folder.
    let (status, plain) = cli::scoped(runner, post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"plain","createBranch":true,"base":"main","cli":"claude"}))).await;
    assert_eq!(status, StatusCode::OK, "{plain}");
    assert_eq!(plain["name"], "");
}

/// A project folder must be a git repository: one that is not is refused, and made one, its files
/// in a first commit, when the project is created with `initGit`.
#[tokio::test]
async fn a_folder_without_git_becomes_a_repository_only_when_asked() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let dir = parent.path().canonicalize().unwrap().join("notes");
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("todo.md"), "- one").unwrap();
    let path = dir.to_str().unwrap();
    let (_, detected) = get(&app, &format!("/api/detect-repo?path={path}")).await;
    assert_eq!(detected["git"], false, "{detected}");

    // A step git refuses (here, a file it cannot read) leaves no repository behind to be taken
    // for one.
    let locked = dir.join("locked.txt");
    fs::write(&locked, "secret").unwrap();
    fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    let (status, failed) = post(&app, "/api/projects", json!({"name":"Notes","workspace":path,"initGit":true})).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{failed}");
    assert!(!dir.join(".git").exists());
    fs::remove_file(&locked).unwrap();

    let (status, refused) = post(&app, "/api/projects", json!({"name":"Notes","workspace":path})).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(!dir.join(".git").exists());

    let (status, project) = post(&app, "/api/projects", json!({"name":"Notes","workspace":path,"initGit":true})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    let (_, detected) = get(&app, &format!("/api/detect-repo?path={path}")).await;
    assert_eq!(detected["git"], true, "{detected}");
    let (status, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"first","create":true})).await;
    assert_eq!(status, StatusCode::OK, "{made}");
    assert!(PathBuf::from(made["path"].as_str().unwrap()).join("todo.md").exists());
}

/// A new project can have its folder made: a git repository with a first commit, ready for a session.
/// One that is there already, or whose parent is not, is refused, and nothing is made.
#[tokio::test]
async fn a_new_projects_folder_is_made_a_repository() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let make = |path: PathBuf| json!({"name":"Fresh","workspace":path.to_str().unwrap(),"createFolder":true});

    let dir = root.join("fresh");
    let (status, project) = post(&app, "/api/projects", make(dir.clone())).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    assert_eq!(project["workspace"], dir.to_str().unwrap());
    git(&dir, &["rev-parse", "--verify", "HEAD"]);
    let (status, made) = post(&app, "/api/worktree", json!({"path":dir.to_str().unwrap(),"branch":"first","create":true})).await;
    assert_eq!(status, StatusCode::OK, "{made}");

    let taken = root.join("taken");
    fs::create_dir(&taken).unwrap();
    fs::write(taken.join("a.txt"), "a").unwrap();
    let (status, refused) = post(&app, "/api/projects", make(taken.clone())).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(!taken.join(".git").exists(), "a folder that was there is left as it was");

    let (status, refused) = post(&app, "/api/projects", make(root.join("nowhere/fresh"))).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(!root.join("nowhere").exists());
    let (status, _) = post(&app, "/api/projects", json!({"name":"Fresh","workspace":"fresh","createFolder":true})).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (_, projects) = get(&app, "/api/projects").await;
    assert_eq!(projects.as_array().unwrap().len(), 1, "no project is left without its folder");
}

/// A new project can be cloned: the repository lands in a folder made for it, ready for a session.
/// A folder already there is refused, and a clone that fails leaves nothing behind.
#[tokio::test]
async fn a_new_project_can_be_cloned() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    git(&source, &["init", "-q", "-b", "main"]);
    fs::write(source.join("readme.md"), "hi").unwrap();
    git(&source, &["add", "-A"]);
    git(&source, &["commit", "-q", "-m", "first"]);
    let from = format!("file://{}", source.display());
    let clone = |path: &Path, repo: &str| json!({"name":"Cloned","workspace":path.to_str().unwrap(),"cloneRepo":repo});

    let dir = root.join("cloned");
    let (status, project) = post(&app, "/api/projects", clone(&dir, &from)).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    assert!(dir.join("readme.md").exists());
    let (status, made) = post(&app, "/api/worktree", json!({"path":dir.to_str().unwrap(),"branch":"first","create":true})).await;
    assert_eq!(status, StatusCode::OK, "{made}");

    let (status, refused) = post(&app, "/api/projects", clone(&dir, &from)).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    let missing = root.join("missing");
    let (status, refused) = post(&app, "/api/projects", clone(&missing, &format!("file://{}", root.join("nothing").display()))).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(!missing.exists(), "a failed clone leaves no folder");
    let (status, _) = post(&app, "/api/projects", clone(&root.join("x"), "--upload-pack=evil")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (_, projects) = get(&app, "/api/projects").await;
    assert_eq!(projects.as_array().unwrap().len(), 1);
}

/// A repository with no commit yet has nothing to make a worktree from, and may be one still being
/// set up: it is not taken for a project folder until it has its first commit.
#[tokio::test]
async fn a_repository_with_no_commit_is_given_its_first() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let dir = parent.path().canonicalize().unwrap().join("fresh");
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("a.txt"), "a").unwrap();
    git(&dir, &["init", "-q"]);
    let path = dir.to_str().unwrap();
    let (_, detected) = get(&app, &format!("/api/detect-repo?path={path}")).await;
    assert_eq!(detected["git"], false, "{detected}");
    let (status, refused) = post(&app, "/api/projects", json!({"name":"F","workspace":path})).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(dir.join(".git").exists(), "a repository that was there is kept");
    let (status, project) = post(&app, "/api/projects", json!({"name":"F","workspace":path,"initGit":true})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    git(&dir, &["rev-parse", "--verify", "HEAD"]);
}

/// A project moved to a folder without git is held/// A project moved to a folder without git is held to what a new project is: refused, or made a
/// repository when asked. Saving anything else leaves its folder unasked.
#[tokio::test]
async fn a_project_moved_to_a_folder_without_git_needs_it_set_up() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let repo = root.join("repo");
    fs::create_dir(&repo).unwrap();
    git(&repo, &["init", "-q"]);
    git(&repo, &["commit", "--allow-empty", "-q", "-m", "first"]);
    let notes = root.join("notes");
    fs::create_dir(&notes).unwrap();
    fs::write(notes.join("todo.md"), "- one").unwrap();
    let (status, project) = post(&app, "/api/projects", json!({"name":"P","workspace":repo.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    let path = format!("/api/projects/{}", project["id"].as_str().unwrap());

    let (status, gone) = put(&app, "/api/projects/missing", json!({"workspace":notes.to_str().unwrap(),"initGit":true})).await;
    assert_eq!(status, StatusCode::NOT_FOUND, "{gone}");
    assert!(!notes.join(".git").exists(), "a project gone sets up nothing");
    let (status, refused) = put(&app, &path, json!({"workspace":notes.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{refused}");
    assert!(!notes.join(".git").exists());
    let (status, renamed) = put(&app, &path, json!({"name":"Q","workspace":repo.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::OK, "the folder it is in is not asked again: {renamed}");

    let (status, moved) = put(&app, &path, json!({"workspace":notes.to_str().unwrap(),"initGit":true})).await;
    assert_eq!(status, StatusCode::OK, "{moved}");
    assert_eq!(moved["workspace"], notes.to_str().unwrap());
    assert!(notes.join(".git").exists());
}

/// A new branch with no base named is cut from the repository's default branch, even when that
/// branch is gone locally: `origin/main` is what the checkout knows, never the branch that happens
/// to have the newest commit. The most-recent fallback is for parking the main checkout alone.
#[tokio::test]
async fn a_fork_with_no_base_starts_from_the_default_branch_not_the_newest() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = repo(&root);
    let path = dir.to_str().unwrap();
    // A remote publishing main as its HEAD; then the local main is dropped after moving on.
    let origin = root.join("origin.git");
    git(&root, &["clone", "-q", "--bare", path, origin.to_str().unwrap()]);
    git(&dir, &["remote", "add", "origin", origin.to_str().unwrap()]);
    git(&dir, &["fetch", "-q", "origin"]);
    git(&dir, &["remote", "set-head", "origin", "main"]);
    git(&dir, &["checkout", "-q", "-b", "feature/a"]);
    fs::write(dir.join("later.txt"), "later").unwrap();
    git(&dir, &["add", "later.txt"]);
    git(&dir, &["commit", "-qm", "later"]);
    git(&dir, &["branch", "-D", "main"]);
    let main = git(&dir, &["rev-parse", "origin/main"]);
    assert_ne!(git(&dir, &["rev-parse", "feature/a"]), main);
    let (status, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":path})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    let project_id = project["id"].as_str().unwrap();

    let (status, session) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/new","createBranch":true})).await;
    assert_eq!(status, StatusCode::OK, "{session}");
    assert_eq!(git(&dir, &["rev-parse", "feat/new"]), main, "forked from origin/main, not feature/a");
    assert_eq!(git(&dir, &["rev-parse", "--abbrev-ref", "HEAD"]), "feature/a", "nothing was parked");
}

/// A repository whose default branch git cannot name (no `origin/HEAD`, none of main, master or
/// develop) forks from its most recently committed branch, not from a name only guessed at.
#[tokio::test]
async fn a_fork_with_no_base_and_no_known_default_starts_from_the_newest_branch() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap();
    let dir = root.join("app");
    fs::create_dir_all(&dir).unwrap();
    git(&dir, &["init", "-q", "-b", "trunk"]);
    fs::write(dir.join("a.txt"), "a").unwrap();
    git(&dir, &["add", "a.txt"]);
    git(&dir, &["commit", "-qm", "init"]);
    let trunk = git(&dir, &["rev-parse", "trunk"]);
    let path = dir.to_str().unwrap();
    let (status, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":path})).await;
    assert_eq!(status, StatusCode::OK, "{project}");
    let project_id = project["id"].as_str().unwrap();

    let (status, session) = post(&app, "/api/sessions", json!({"projectId":project_id,"branch":"feat/new","createBranch":true})).await;
    assert_eq!(status, StatusCode::OK, "{session}");
    assert_eq!(git(&dir, &["rev-parse", "feat/new"]), trunk, "forked from trunk, the one branch there is");
}

/// Everything a shared worktree folder holds is listed with the project that claims it. One no
/// project claims is deleted on request: through git while its checkout exists, as a plain folder
/// once that is gone. A project's own worktree is not deleted here.
#[tokio::test]
async fn the_shared_folder_is_listed_and_its_leftovers_removed() {
    let (app, _data) = app().await;
    let parent = tempfile::tempdir().unwrap();
    let base = parent.path().canonicalize().unwrap();
    let shared = base.join("shared");
    let dir = repo(&base);
    let path = dir.to_str().unwrap();
    let (_, project) = post(&app, "/api/projects", json!({"name":"App","repo":"example/app","workspace":path})).await;
    let project_id = project["id"].as_str().unwrap().to_owned();
    post(&app, "/api/config", json!({"worktree_location":"custom","worktree_root":shared.to_str().unwrap()})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":path,"branch":"mine","create":true})).await;
    let mine = made["path"].as_str().unwrap().to_owned();
    assert!(Path::new(&mine).starts_with(&shared), "{made}");

    // A worktree Cascade made for a project since removed from it (the checkout is still there),
    // and one whose checkout was deleted from under it.
    let other = base.join("other");
    fs::create_dir_all(&other).unwrap();
    git(&other, &["init", "-q", "-b", "main"]);
    git(&other, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let (_, removed_project) = post(&app, "/api/projects", json!({"name":"Other","workspace":other.to_str().unwrap()})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":other.to_str().unwrap(),"branch":"feat","create":true})).await;
    let kept = PathBuf::from(made["path"].as_str().unwrap());
    let kept_folder = kept.parent().unwrap().to_path_buf();
    send(&app, "DELETE", &format!("/api/projects/{}", removed_project["id"].as_str().unwrap()), json!({})).await;
    // The second is still a project here: its checkout going does not make it claim the folder.
    let gone = base.join("gone");
    fs::create_dir_all(&gone).unwrap();
    git(&gone, &["init", "-q", "-b", "main"]);
    git(&gone, &["commit", "-q", "--allow-empty", "-m", "init"]);
    post(&app, "/api/projects", json!({"name":"Gone","workspace":gone.to_str().unwrap()})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":gone.to_str().unwrap(),"branch":"fix","create":true})).await;
    let orphan = PathBuf::from(made["path"].as_str().unwrap());
    fs::remove_dir_all(&gone).unwrap();

    // A project whose checkout git cannot read just now claims its whole folder, so its worktree
    // is never offered as a leftover.
    let broken = base.join("broken");
    fs::create_dir_all(&broken).unwrap();
    git(&broken, &["init", "-q", "-b", "main"]);
    git(&broken, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let (_, unread) = post(&app, "/api/projects", json!({"name":"Broken","workspace":broken.to_str().unwrap()})).await;
    let (_, held) = post(&app, "/api/worktree", json!({"path":broken.to_str().unwrap(),"branch":"held","create":true})).await;
    let held = held["path"].as_str().unwrap().to_owned();
    fs::write(broken.join(".git/HEAD"), "not a ref").unwrap();

    // A custom folder may hold anything: a whole checkout or a plain folder in it is no worktree,
    // never listed, and never deleted.
    let checkout = shared.join("code/repo");
    fs::create_dir_all(&checkout).unwrap();
    git(&checkout, &["init", "-q", "-b", "main"]);
    let plain = shared.join("code/notes");
    fs::create_dir_all(&plain).unwrap();
    // Another tool's worktree there, in a folder Cascade did not name, is not Cascade's either;
    // nor is one in a folder shaped like Cascade's whose name is not the one its checkout gets.
    let foreign = shared.join("other.worktrees/tool");
    git(&other, &["worktree", "add", "-q", "-b", "tool", foreign.to_str().unwrap()]);
    let lookalike = shared.join("backup-deadbeef/copy");
    git(&other, &["worktree", "add", "-q", "-b", "copy", lookalike.to_str().unwrap()]);

    // A project whose checkout is out of reach with the folder it sits in (a drive not mounted)
    // still claims its worktrees: listed as its own, never as a leftover.
    let volume = base.join("volume");
    let away = volume.join("away");
    fs::create_dir_all(&away).unwrap();
    git(&away, &["init", "-q", "-b", "main"]);
    git(&away, &["commit", "-q", "--allow-empty", "-m", "init"]);
    let (_, unmounted) = post(&app, "/api/projects", json!({"name":"Away","workspace":away.to_str().unwrap()})).await;
    let (_, made) = post(&app, "/api/worktree", json!({"path":away.to_str().unwrap(),"branch":"far","create":true})).await;
    let far = PathBuf::from(made["path"].as_str().unwrap());
    fs::rename(&volume, base.join("volume-unmounted")).unwrap();

    let (status, listed) = get(&app, "/api/worktrees/shared").await;
    assert_eq!(status, StatusCode::OK, "{listed}");
    let ours: Vec<&Value> = listed.as_array().unwrap().iter()
        .filter(|l| Path::new(l["path"].as_str().unwrap()).starts_with(&shared))
        .collect();
    assert_eq!(ours.len(), 5, "{listed}");
    let found = |p: &Path| ours.iter().find(|l| l["path"] == p.to_str().unwrap()).copied().unwrap();
    assert_eq!(found(Path::new(&mine))["projectId"], project_id);
    assert_eq!(found(Path::new(&mine))["branch"], "mine");
    assert_eq!(found(&kept)["projectId"], Value::Null);
    assert_eq!(found(&kept)["repo"], other.to_str().unwrap());
    assert_eq!(found(&kept)["branch"], "feat");
    assert_eq!(found(&orphan)["repo"], "");
    let asked = json!({"paths": [&mine, &mine, format!("{mine}/."), checkout.to_str().unwrap(), lookalike.to_str().unwrap(), "/etc"]});
    let (status, sizes) = post(&app, "/api/worktrees/shared/sizes", asked).await;
    assert_eq!(status, StatusCode::OK, "{sizes}");
    assert!(sizes[&mine].as_u64().is_some_and(|bytes| bytes > 0), "{sizes}");
    assert_eq!(sizes.as_object().map(|s| s.len()), Some(1), "only a worktree of Cascade's is measured: {sizes}");
    assert_eq!(found(Path::new(&held))["projectId"], unread["id"]);
    assert_eq!(found(&far)["projectId"], unmounted["id"]);
    let (status, _) = post(&app, "/api/worktrees/leftover/remove", json!({"path":far.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(far.exists());
    for other in [&checkout, &plain, &foreign, &lookalike] {
        let (status, _) = post(&app, "/api/worktrees/leftover/remove", json!({"path":other.to_str().unwrap()})).await;
        assert_eq!(status, StatusCode::CONFLICT, "{}", other.display());
        assert!(other.exists());
    }
    let (status, _) = post(&app, "/api/worktrees/leftover/remove", json!({"path":held})).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(Path::new(&held).exists());

    // The project's own worktree is not a leftover, so it is refused and left alone.
    let (status, _) = post(&app, "/api/worktrees/leftover/remove", json!({"path":mine})).await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(Path::new(&mine).exists());

    let (status, done) = post(&app, "/api/worktrees/leftover/remove", json!({"path":kept.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::OK, "{done}");
    assert!(!kept.exists() && !kept_folder.exists());
    assert!(!git(&other, &["worktree", "list"]).contains("feat"));
    assert_eq!(git(&other, &["branch", "--list", "feat"]), "", "the merged branch Cascade made goes with it");
    assert!(git(&other, &["branch", "--list", "tool"]).ends_with("tool"), "a branch Cascade did not make stays");
    // A session that still names the orphan by a path it no longer has (the folder around it moved)
    // keeps it: listed as in use, and never deleted as a leftover.
    let stale = format!("/moved/away/{}", orphan.strip_prefix(&shared).unwrap().display());
    post(&app, "/api/tasks", json!({"id":"stale","projectId":"p","workspace":"/moved/away","worktree":stale,"branch":"fix","cli":""})).await;
    let (_, listed) = get(&app, "/api/worktrees/shared").await;
    let row = listed.as_array().unwrap().iter().find(|l| l["path"] == orphan.to_str().unwrap()).unwrap().clone();
    assert_eq!(row["inUse"], true, "{row}");
    let (status, refused) = post(&app, "/api/worktrees/leftover/remove", json!({"path":orphan.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::CONFLICT, "{refused}");
    assert!(orphan.exists());
    send(&app, "DELETE", "/api/tasks?id=stale", json!({})).await;
    let (status, done) = post(&app, "/api/worktrees/leftover/remove", json!({"path":orphan.to_str().unwrap()})).await;
    assert_eq!(status, StatusCode::OK, "{done}");
    assert!(!orphan.exists() && !orphan.parent().unwrap().exists());
}

/// Run in a child with its own PATH so this test cannot contact a real model or
/// change another test's executable resolution. Only Codex is simulated.
#[cfg(target_os = "macos")]
#[test]
fn acp_run_now_repairs_in_one_isolated_worktree() {
    use std::os::unix::fs::PermissionsExt;
    const CHILD: &str = "CASCADE_TEST_ACP_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let bin = tempfile::tempdir().unwrap();
        // Codex's app-server, as the built-in ACP drives it.
        let adapter = bin.path().join("codex");
        fs::write(&adapter, r#"#!/usr/bin/python3
import json, pathlib, sys
assert sys.argv[1:2] == ["app-server"], sys.argv
turns = 0
def send(message):
    print(json.dumps(message), flush=True)
def turn(status):
    return {"id": "turn-%d" % turns, "items": [], "status": status, "error": None}
for line in sys.stdin:
    request = json.loads(line)
    method, id = request.get("method"), request.get("id")
    if id is None or method is None:
        continue
    if method == "initialize":
        assert pathlib.Path("ready").read_text().splitlines() == ["ready"]
        send({"id": id, "result": {}})
    elif method == "thread/start":
        assert pathlib.Path(request["params"]["cwd"]).samefile(".")
        send({"id": id, "result": {"thread": {"id": "fixture"}, "model": "fixture-model"}})
    elif method == "turn/start":
        assert request["params"]["threadId"] == "fixture"
        if request["params"]["input"][0]["text"].strip() == "wait":
            send({"id": id, "result": {"turn": turn("inProgress")}})
            pathlib.Path("waiting").touch()
            sys.stdin.read()
            break
        turns += 1
        pathlib.Path("answer").write_text(str(turns))
        send({"id": id, "result": {"turn": turn("inProgress")}})
        send({"method": "turn/completed", "params": {"threadId": "fixture", "turn": turn("completed")}})
    else:
        send({"id": id, "error": {"code": -32601, "message": "not in the fixture"}})
"#).unwrap();
        fs::set_permissions(&adapter, fs::Permissions::from_mode(0o755)).unwrap();
        let status = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "acp_run_now_repairs_in_one_isolated_worktree", "--nocapture"])
            .env("PATH", format!("{}:{}:/usr/bin:/bin", bin.path().display(), Path::new(env!("CARGO")).parent().unwrap().display()))
            .env(CHILD, "1")
            .status().unwrap();
        assert!(status.success());
        return;
    }
    tokio::runtime::Runtime::new().unwrap().block_on(async {
        let (app, dir) = app().await;
        let checkout = repo(dir.path());
        // Codex requires setup to have finished exactly once before initialization.
        let setup = r#"if test -f "$CASCADE_ROOT_PATH/fail-setup"; then exit 7; fi
                       sleep 0.3; echo ready >> "$CASCADE_WORKTREE_PATH/ready""#;
        let (_, project) = post(&app, "/api/projects", json!({
            "name":"demo", "workspace":checkout, "worktreeSetup":setup
        })).await;
        fs::write(checkout.join("verify.rs"), r#"
            #[test]
            fn expected_answer() { assert_eq!(std::fs::read_to_string("answer").unwrap(), "2"); }
        "#).unwrap();
        fs::write(checkout.join(".gitignore"), ".env*\nconfig/*.local\nnode_modules/\n/verify\n").unwrap();
        git(&checkout, &["add", "verify.rs", ".gitignore"]);
        git(&checkout, &["commit", "-qm", "add a regression test"]);
        let check = "rustc --test verify.rs -o verify && ./verify";
        let (_, job) = post(&app, "/api/automations", json!({"name":"test", "kind":"schedule",
            "schedule":{"project":project["id"], "prompt":"repair", "cli":"codex", "acpCheck":check}})).await;
        let id = job["id"].as_str().unwrap();
        let (_, initial) = post(&app, &format!("/api/automations/{id}/run"), json!({})).await;
        assert_eq!(initial["status"], "running", "{initial}");
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let (_, runs) = get(&app, "/api/automations/runs").await;
            assert_eq!(runs.as_array().unwrap().len(), 1);
            if runs[0]["status"] != "running" {
                assert_eq!(runs[0]["status"], "completed", "{runs}");
                assert_eq!(runs[0]["steps"][2]["status"], "failed");
                assert_eq!(runs[0]["steps"][4]["status"], "passed");
                break;
            }
            assert!(Instant::now() < deadline, "{runs}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        let (_, tasks) = get(&app, "/api/tasks").await;
        assert_eq!(tasks.as_array().unwrap().len(), 1);
        assert_eq!(fs::read_to_string(Path::new(tasks[0]["worktree"].as_str().unwrap()).join("answer")).unwrap(), "2");
        assert!(!checkout.join("answer").exists());

        // The detached Run Now task must inherit the caller's runner. A real
        // precheck would succeed and start a worker instead of filtering.
        use cascade_backend::cli::{scoped, ScriptedRunner};
        let (_, job) = post(&app, "/api/automations", json!({"name":"manual", "kind":"schedule",
            "schedule":{"project":project["id"], "prompt":"wait", "cli":"codex", "precheck":"true", "acpCheck":check}})).await;
        let id = job["id"].as_str().unwrap();
        let url = format!("/api/automations/{id}/run");
        let runs_url = format!("/api/automations/runs?automation={id}");
        let script = Arc::new(ScriptedRunner::new().on("/bin/zsh", |_| Some(Err("scripted skip".into()))));
        let (_, first) = scoped(script.clone(), post(&app, &url, json!({}))).await;
        assert_eq!(first["status"], "running", "{first}");
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let (_, runs) = get(&app, &runs_url).await;
            if runs[0]["status"] != "running" {
                assert_eq!(runs[0]["status"], "filtered", "{runs}");
                assert!(runs[0]["steps"][0]["detail"].as_str().unwrap().contains("scripted skip"));
                assert_eq!(script.asked.lock().unwrap().len(), 1);
                break;
            }
            assert!(Instant::now() < deadline, "{runs}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }

        // The next run blocks inside its turn. A delayed stop from the
        // previous run cannot interrupt it, but the current key can.
        let (_, second) = post(&app, &url, json!({})).await;
        assert_eq!(second["status"], "running", "{second}");
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            let (_, tasks) = get(&app, "/api/tasks").await;
            if tasks.as_array().unwrap().iter().any(|task| Path::new(task["worktree"].as_str().unwrap()).join("waiting").exists()) {
                break;
            }
            assert!(Instant::now() < deadline, "{tasks}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        let stop = format!("/api/automations/{id}/stop");
        for (run, expected) in [(&first, false), (&second, true)] {
            let (_, response) = post(&app, &stop, json!({"key":run["eventKey"]})).await;
            assert_eq!(response["stopped"], expected, "{response}");
        }
        let run = await_acp_settlement(&app, id, &second["eventKey"]).await;
        assert_eq!(run["status"], "cancelled", "{run}");
        let (_, saved) = get(&app, &format!("/api/automations/{id}")).await;
        assert_eq!(saved["mode"], "off");
        assert_eq!(saved, job);

        // A failed setup stops before initialization or validation.
        fs::write(checkout.join("fail-setup"), "").unwrap();
        let (_, failed) = post(&app, &url, json!({})).await;
        assert_eq!(failed["status"], "running", "{failed}");
        let run = await_acp_settlement(&app, id, &failed["eventKey"]).await;
        assert_eq!(run["status"], "error", "{run}");
        assert!(run["steps"].as_array().unwrap().last().unwrap()["detail"]
            .as_str().unwrap().contains("Worktree setup failed"), "{run}");
        fs::remove_file(checkout.join("fail-setup")).unwrap();
        cancel_acp_prechecks(&app, &checkout, &project).await;
        pause_during_acp_reservation().await;
        changing_acp_checkout_stops_preparation().await;
    });
}

#[cfg(target_os = "macos")]
async fn await_acp_settlement(app: &axum::Router, id: &str, key: &Value) -> Value {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let (_, runs) = get(app, &format!("/api/automations/runs?automation={id}")).await;
        let run = runs.as_array().unwrap().iter().find(|r| r["eventKey"] == *key).unwrap();
        if run["status"] != "running" { return run.clone(); }
        assert!(Instant::now() < deadline, "{runs}");
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
}

#[cfg(target_os = "macos")]
async fn cancel_acp_prechecks(app: &axum::Router, checkout: &Path, project: &Value) {
    let (_, before) = get(app, "/api/tasks").await;
    for action in ["pause", "disable", "delete"] {
        let (_, mut job) = post(app, "/api/automations", json!({
            "name":action, "kind":"schedule", "mode":"live",
            "schedule":{"project":project["id"], "prompt":"wait", "cli":"codex",
                        "precheck":"touch checking; sleep 60", "precheckTimeout":120, "acpCheck":"cargo test"}
        })).await;
        let id = job["id"].as_str().unwrap().to_owned();
        let url = format!("/api/automations/{id}");
        let (_, initial) = post(app, &format!("{url}/run"), json!({})).await;
        assert_eq!(initial["status"], "running", "{initial}");
        let deadline = Instant::now() + Duration::from_secs(10);
        let marker = checkout.join("checking");
        while !marker.exists() {
            assert!(Instant::now() < deadline, "precheck never started for {action}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        fs::remove_file(marker).unwrap();
        match action {
            "pause" => {
                for paused in [true, false] {
                    let (status, _) = put(app, "/api/automations/settings", json!({"paused":paused})).await;
                    assert_eq!(status, StatusCode::OK);
                }
            }
            "disable" => {
                job["mode"] = json!("off");
                assert_eq!(put(app, &url, job).await.0, StatusCode::OK);
            }
            _ => assert_eq!(send(app, "DELETE", &url, json!({})).await.0, StatusCode::OK),
        }
        let settled = await_acp_settlement(app, &id, &initial["eventKey"]).await;
        assert_eq!(settled["status"], "cancelled", "{action}: {settled}");
    }
    let (_, after) = get(app, "/api/tasks").await;
    assert_eq!(before.as_array().unwrap().len(), after.as_array().unwrap().len());
}

/// Stall the log insert after the durable claim, then pause and resume before
/// allowing the run to proceed. No precheck should survive the pause.
#[cfg(target_os = "macos")]
async fn pause_during_acp_reservation() {
    let (app, dir) = app().await;
    let checkout = repo(dir.path());
    let (_, project) = post(&app, "/api/projects", json!({"name":"project","workspace":checkout})).await;
    let (_, job) = post(&app, "/api/automations", json!({
        "name":"reserve", "kind":"schedule",
        "schedule":{"project":project["id"], "prompt":"wait", "cli":"codex",
                    "precheck":"touch should-not-run; exit 1", "acpCheck":"cargo test"}
    })).await;
    let id = job["id"].as_str().unwrap();
    let path = dir.path().to_owned();
    let (locked, ready) = tokio::sync::oneshot::channel();
    let (claimed, reserved) = tokio::sync::oneshot::channel();
    let (release, wait) = std::sync::mpsc::channel();
    let lock = tokio::task::spawn_blocking(move || {
        let logs = rusqlite::Connection::open(path.join("logs.db")).unwrap();
        let db = rusqlite::Connection::open(path.join("cascade.db")).unwrap();
        logs.execute_batch("BEGIN IMMEDIATE").unwrap();
        locked.send(()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !db.query_row("SELECT EXISTS(SELECT 1 FROM automation_acp WHERE active=1)", [], |r| r.get::<_, bool>(0)).unwrap() {
            assert!(Instant::now() < deadline, "worker never reserved its project");
            std::thread::sleep(Duration::from_millis(10));
        }
        claimed.send(()).unwrap();
        wait.recv_timeout(Duration::from_secs(5)).unwrap();
        logs.execute_batch("ROLLBACK").unwrap();
    });
    ready.await.unwrap();
    let url = format!("/api/automations/{id}/run");
    let ((_, run), ()) = tokio::join!(post(&app, &url, json!({})), async {
        reserved.await.unwrap();
        for paused in [true, false] {
            let (status, _) = put(&app, "/api/automations/settings", json!({"paused":paused})).await;
            assert_eq!(status, StatusCode::OK);
        }
        release.send(()).unwrap();
    });
    lock.await.unwrap();
    let settled = await_acp_settlement(&app, id, &run["eventKey"]).await;
    assert_eq!(settled["status"], "cancelled", "{settled}");
    assert!(!checkout.join("should-not-run").exists());
}

#[cfg(target_os = "macos")]
async fn changing_acp_checkout_stops_preparation() {
    let (app, dir) = app().await;
    let checkout = repo(dir.path());
    let other = repo(&dir.path().join("other"));
    let gate = "touch checking; while test -f checking; do sleep 0.02; done";
    let setup = r#"touch "$CASCADE_ROOT_PATH/setup-ran""#;
    let (_, project) = post(&app, "/api/projects", json!({
        "name":"project", "workspace":checkout, "worktreeSetup":setup
    })).await;
    let url = format!("/api/projects/{}", project["id"].as_str().unwrap());
    let (_, job) = post(&app, "/api/automations", json!({
        "name":"check", "kind":"schedule",
        "schedule":{"project":project["id"], "prompt":"wait", "cli":"codex",
                    "precheck":gate, "acpCheck":"cargo test"}
    })).await;
    let id = job["id"].as_str().unwrap();
    for patch in [json!({"workspace":other}), json!({"worktreeSetup":"exit 7"}), json!({"worktreeInclude":"new.env"})] {
        let (_, run) = post(&app, &format!("/api/automations/{id}/run"), json!({})).await;
        assert_eq!(run["status"], "running", "{run}");
        let marker = checkout.join("checking");
        let deadline = Instant::now() + Duration::from_secs(5);
        while !marker.exists() {
            assert!(Instant::now() < deadline, "precheck did not start");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(put(&app, &url, patch).await.0, StatusCode::OK);
        fs::remove_file(marker).unwrap();
        let settled = await_acp_settlement(&app, id, &run["eventKey"]).await;
        assert_eq!(settled["status"], "error", "{settled}");
        assert!(settled["steps"][1]["detail"].as_str().unwrap().contains("changed during precheck"), "{settled}");
        assert_eq!(put(&app, &url, json!({
            "workspace":checkout, "worktreeSetup":setup, "worktreeInclude":""
        })).await.0, StatusCode::OK);
    }
    assert_eq!(get(&app, "/api/tasks").await.1, json!([]));
    for path in [&checkout, &other] {
        assert!(!path.join("setup-ran").exists());
        assert_eq!(git(path, &["worktree", "list"]).lines().count(), 1);
    }

    // If the checkout changes after the task was saved, keep that task but
    // do not launch an adapter with the old precheck output.
    let setup = r#"touch "$CASCADE_ROOT_PATH/setting-up"
                   while test -f "$CASCADE_ROOT_PATH/setting-up"; do sleep 0.02; done
                   echo ready > ready"#;
    assert_eq!(put(&app, &url, json!({"worktreeSetup":setup})).await.0, StatusCode::OK);
    let (_, job) = post(&app, "/api/automations", json!({
        "name":"setup", "kind":"schedule",
        "schedule":{"project":project["id"], "prompt":"wait", "cli":"codex",
                    "precheck":"echo original", "acpCheck":"cargo test"}
    })).await;
    let id = job["id"].as_str().unwrap();
    let (_, run) = post(&app, &format!("/api/automations/{id}/run"), json!({})).await;
    let marker = checkout.join("setting-up");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !marker.exists() {
        assert!(Instant::now() < deadline, "setup did not start");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(put(&app, &url, json!({"workspace":other})).await.0, StatusCode::OK);
    fs::remove_file(marker).unwrap();
    let settled = await_acp_settlement(&app, id, &run["eventKey"]).await;
    assert_eq!(settled["status"], "error", "{settled}");
    let (_, tasks) = get(&app, "/api/tasks").await;
    assert_eq!(tasks.as_array().unwrap().len(), 1);
    let tree = Path::new(tasks[0]["worktree"].as_str().unwrap());
    assert!(tree.exists());
    assert!(!tree.join("adapter-started").exists());
}
