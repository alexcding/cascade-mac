use super::*;

fn setup() -> (State, Tx, mpsc::Receiver<api::Request>) {
    let mut s = State::new();
    preview::dashboard(&mut s);
    let mut tx = Tx::default();
    s.act(Action::NewTaskFor("Atlas".into()), &mut tx);
    s.model.form.agent = Agent::Codex;
    s.model.library.tasks.clear();
    s.model
        .library
        .projects
        .iter_mut()
        .find(|p| p.info.id == "Beacon")
        .unwrap()
        .info
        .repo = "beacon/client".into();
    s.model.form.branches = vec!["main".into(), "feature/42".into()];
    s.model.form.base = TextEdit::new("main");
    let p = &mut s
        .model
        .library
        .projects
        .iter_mut()
        .find(|p| p.info.id == "Atlas")
        .unwrap()
        .info;
    p.workspace = "/tmp/Atlas".into();
    p.repo = "atlas/maps".into();
    let (api, rx) = api::test_client();
    s.api = Some(api);
    (s, tx, rx)
}
fn edit(s: &mut State, tx: &mut Tx, text: &str) {
    s.model.form.name = TextEdit::new(text);
    s.edit_task(tx);
}
const PR: &str = "Review (https://github.com/Atlas/maps/pull/42/files#diff-12), please.";

#[test]
fn links_keep_original_targets_and_drop_surrounding_punctuation() {
    let page = PageLink::find(PR).unwrap();
    assert_eq!(
        page.url,
        "https://github.com/Atlas/maps/pull/42/files#diff-12"
    );
    assert_eq!(page.kind, PageKind::Pull("Atlas/maps".into(), 42));
    let issue =
        PageLink::find("https://example.org/先看这个，https://github.com/Atlas/maps/issues/013。")
            .unwrap();
    assert_eq!(issue.kind, PageKind::Issue("Atlas/maps".into(), 13));
    assert_eq!(
        PageLink::find("See https://tickets.test/browse/ab2-19?value=hi!")
            .unwrap()
            .kind,
        PageKind::Jira("AB2-19".into())
    );
    for input in [
        "https://github.com/a/b/pull/0",
        "https://a@github.com/a/b/pull/42",
        "https://github.com.evil/a/b/pull/42",
        "https://x/browse/ab-3abc",
        "https://x/browse/1-8",
        "https://github.com/a/b/issues/-3",
        "http://bad",
    ] {
        assert_eq!(
            PageLink::find(input).unwrap().kind,
            PageKind::Unsupported,
            "{input}"
        );
    }
    assert!(PageLink::find("Read https://example.org for context").is_none());
}

#[test]
fn enter_joins_debounced_lookup_and_adopts_exact_pr_tree_once() {
    let (mut s, mut tx, rx) = setup();
    edit(&mut s, &mut tx, PR);
    s.poll_task_link(0.05);
    assert!(rx.try_recv().is_err());
    s.act(Action::Submit, &mut tx);
    s.act(Action::Submit, &mut tx);
    let lookup = rx.try_recv().unwrap();
    assert!(lookup.path.starts_with("/api/prs/lookup?url="));
    assert!(!lookup.path.contains("diff-12"));
    assert!(rx.try_recv().is_err());
    let v = json!({"number":42,"repo":"atlas/maps","title":"Check map","headRefName":"feature/42"});
    s.reply(lookup.target, Ok(v), &mut tx);
    let tree = rx.try_recv().unwrap();
    assert!(tree.path.starts_with("/api/worktree?"));
    assert!(tree.path.contains("strict=1") && tree.path.contains("branch=feature%2F42"));
    s.reply(
        tree.target,
        Ok(json!({"matched":true,"isWorktree":true,"branch":"feature/42","path":"/tmp/Atlas-42"})),
        &mut tx,
    );
    let create = rx.try_recv().unwrap();
    assert_eq!(create.path, "/api/sessions");
    assert_eq!(create.body["branch"], "feature/42");
    assert_eq!(create.body["createBranch"], false);
    assert_eq!(create.body["title"], "Check map");
    assert_eq!(create.body["reuseWorktree"], "/tmp/Atlas-42");
    assert_eq!(
        create.body["url"],
        "https://github.com/Atlas/maps/pull/42/files#diff-12"
    );
    let Target::Write(Write::Task(launch)) = create.target else {
        panic!()
    };
    assert_eq!(launch.prompt, PR);
    assert!(rx.try_recv().is_err());
}

#[test]
fn editing_the_prompt_keeps_the_lookup_but_cancels_submit_and_main_never_reused() {
    let (mut s, mut tx, rx) = setup();
    edit(&mut s, &mut tx, PR);
    s.act(Action::Submit, &mut tx);
    let req = rx.try_recv().unwrap();
    edit(&mut s, &mut tx, &format!("Then check {PR}"));
    s.reply(
        req.target,
        Ok(json!({"repo":"atlas/maps","title":"Map","headRefName":"feature/42"})),
        &mut tx,
    );
    let tree = rx.try_recv().unwrap();
    s.reply(
        tree.target,
        Ok(json!({"matched":true,"isWorktree":false,"branch":"feature/42","path":"/tmp/Atlas"})),
        &mut tx,
    );
    assert!(rx.try_recv().is_err());
    s.act(Action::Submit, &mut tx);
    let create = rx.try_recv().unwrap();
    assert!(create.body["reuseWorktree"].is_null());
    assert_eq!(create.body["createBranch"], false);
}

#[test]
fn stale_reads_and_other_project_links_never_create_on_the_new_project() {
    let (mut s, mut tx, rx) = setup();
    edit(&mut s, &mut tx, PR);
    s.act(Action::Submit, &mut tx);
    let req = rx.try_recv().unwrap();
    edit(&mut s, &mut tx, "https://github.com/atlas/maps/issues/11");
    assert!(!s.reply(req.target, Ok(Value::Null), &mut tx));
    s.act(Action::Submit, &mut tx);
    let issue = rx.try_recv().unwrap();
    assert!(issue.path.starts_with("/api/issues/lookup?"));
    s.reply(issue.target, Err("offline".into()), &mut tx);
    let tree = rx.try_recv().unwrap();
    assert!(tree.path.contains("branch=issue-11"));
    s.act(Action::ChooseProject("Beacon".into()), &mut tx);
    assert!(!s.reply(tree.target, Ok(json!({"matched":false})), &mut tx));
    s.act(Action::Submit, &mut tx);
    assert!(rx.try_iter().all(|r| r.path != "/api/sessions"));
    assert!(s.model.start_hint().unwrap().1);
}

#[test]
fn issue_and_jira_linked_branches_titles_and_stable_keys() {
    for (url, summary, branch, title, key) in [
        (
            "https://github.com/AtLaS/maps/issues/11",
            "Fly 2.0!",
            "11-fly-2-0",
            "#11 Fly 2.0!",
            "atlas/maps#11",
        ),
        (
            "https://jira.test/browse/abc-75",
            "Fly 2.0!",
            "ABC-75-fly-2-0",
            "ABC-75 Fly 2.0!",
            "ABC-75",
        ),
    ] {
        let (mut s, mut tx, rx) = setup();
        s.model.form.existing = true;
        s.model.form.work_branch = "feature/42".into();
        edit(&mut s, &mut tx, url);
        s.poll_task_link(1.);
        let lookup = rx.try_recv().unwrap();
        if key == "ABC-75" {
            assert_eq!(lookup.method, "POST");
            assert_eq!(lookup.body, json!({"jql":"key = ABC-75","limit":1}));
        }
        s.reply(
            lookup.target,
            Ok(json!({"summary":summary,"items":[{"summary":summary}]})),
            &mut tx,
        );
        let req = rx.try_recv().unwrap();
        assert!(if key == "ABC-75" {
            req.path.contains("key=ABC-75")
        } else {
            req.path.contains("branch=11-fly-2-0")
        });
        s.reply(req.target, Ok(json!({"matched":false})), &mut tx);
        assert!(rx.try_recv().is_err());
        s.act(Action::Submit, &mut tx);
        let body = rx.try_recv().unwrap().body;
        assert_eq!(body["branch"], branch);
        assert_eq!(body["createBranch"], true);
        assert_eq!(body["title"], title);
        assert_eq!(body["jiraKey"], key);
        assert_eq!(body["base"], "main");
    }
}

#[test]
fn repo_optional_manual_branch_protects_against_malformed_names_and_stale_owners() {
    let (mut s, mut tx, rx) = setup();
    s.model
        .library
        .projects
        .iter_mut()
        .find(|p| p.info.id == "Atlas")
        .unwrap()
        .info
        .repo
        .clear();
    edit(&mut s, &mut tx, PR);
    s.act(Action::Submit, &mut tx);
    s.reply(
        rx.try_recv().unwrap().target,
        Err("offline".into()),
        &mut tx,
    );
    assert!(rx.try_recv().is_err());
    for name in [
        "",
        "-f",
        ".hidden",
        "a/.hidden",
        "a..b",
        "ab/.lock",
        "a//b",
        "a b",
        "foo@{0}",
        "hel|lo",
    ] {
        *s.model.form.lookup.as_mut().unwrap().manual_mut().unwrap() = TextEdit::new(name);
        s.act(Action::Submit, &mut tx);
        assert!(rx.try_recv().is_err(), "{name}");
    }
    *s.model.form.lookup.as_mut().unwrap().manual_mut().unwrap() = TextEdit::new("release/patch");
    s.model.library.tasks.push(cascade_backend::Session {
        project_id: "Atlas".into(),
        branch: "release/patch".into(),
        ..Default::default()
    });
    s.act(Action::Submit, &mut tx);
    assert!(rx.try_recv().is_err());
    s.model.library.tasks.clear();
    s.act(Action::Submit, &mut tx);
    let body = rx.try_recv().unwrap().body;
    assert_eq!(body["branch"], "release/patch");
    assert_eq!(body["kind"], "github");
    assert_eq!(body["createBranch"], false);
}

#[test]
fn rejects_unsupported_or_forked_pages_and_never_uses_a_mismatched_tree() {
    let (mut s, mut tx, rx) = setup();
    edit(&mut s, &mut tx, "https://github.com/atlas/maps/actions");
    s.act(Action::Submit, &mut tx);
    assert!(rx.try_recv().is_err());
    for extra in [
        json!({"fork":true}),
        json!({"number":45}),
        json!({"repo":"other/repo"}),
        json!({"headRefName":"-wrong"}),
    ] {
        edit(&mut s, &mut tx, "");
        edit(&mut s, &mut tx, PR);
        s.act(Action::Submit, &mut tx);
        let mut v = json!({"repo":"atlas/maps","number":42,"headRefName":"topic"});
        v.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        s.reply(rx.try_recv().unwrap().target, Ok(v), &mut tx);
        assert!(rx.try_recv().is_err());
        assert!(!s.model.form.complete());
    }
    edit(&mut s, &mut tx, "");
    edit(&mut s, &mut tx, PR);
    s.act(Action::Submit, &mut tx);
    s.reply(
        rx.try_recv().unwrap().target,
        Ok(json!({"repo":"atlas/maps","headRefName":"new"})),
        &mut tx,
    );
    s.reply(
        rx.try_recv().unwrap().target,
        Ok(json!({"matched":true,"isWorktree":true,"branch":"old","path":"/tmp/old"})),
        &mut tx,
    );
    assert!(rx.try_recv().is_err());
    assert!(s.model.form.lookup.as_ref().unwrap().retry());
    s.act(Action::Submit, &mut tx);
    assert!(rx.try_recv().unwrap().path.starts_with("/api/prs/lookup"));
}

#[test]
fn typed_branch_only_adopts_branch_and_plain_tasks_supply_the_naming_prompt() {
    for (name, agent, branch, create, prompt) in [
        ("feature/42", Agent::Codex, "feature/42", false, ""),
        (
            "Fix map tiles",
            Agent::Codex,
            "fix-map-tiles",
            true,
            "Fix map tiles",
        ),
        ("ship this", Agent::Shell, "ship-this", true, ""),
        ("", Agent::Codex, "session", true, ""),
    ] {
        let (mut s, mut tx, rx) = setup();
        s.model.form.agent = agent;
        edit(&mut s, &mut tx, name);
        s.act(Action::Submit, &mut tx);
        let req = rx.try_recv().unwrap();
        assert_eq!(req.body["branch"], branch);
        assert_eq!(req.body["createBranch"], create);
        assert_eq!(field(&req.body, "prompt"), prompt);
        let Target::Write(Write::Task(launch)) = req.target else {
            panic!()
        };
        assert_eq!(launch.prompt, prompt);
    }
}

#[test]
fn leaving_the_composer_drops_late_replies_and_previous_page_submit_intent() {
    let (mut s, mut tx, rx) = setup();
    edit(&mut s, &mut tx, PR);
    s.act(Action::Submit, &mut tx);
    let first = rx.try_recv().unwrap().target;
    s.act(Action::Show(Sheet::Closed), &mut tx);
    assert!(!s.reply(first, Ok(Value::Null), &mut tx));
    assert_eq!(s.model.form.sheet, Sheet::Closed);
    assert!(rx.try_recv().is_err());
}
