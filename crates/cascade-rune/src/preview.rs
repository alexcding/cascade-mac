//! Deterministic scenes for Rune's headless runner. Never open a database or start a CLI.
use super::*;
pub fn dashboard(s: &mut State) {
    s.preview = true;
    s.model.settings.loaded = true;
    s.model.settings.catalogs.insert(
        "codex".into(),
        vec![json!({"slug":"GPT-5.5","supportedReasoningEfforts":[{"value":"low","label":"Low"},{"value":"medium","label":"Medium"},{"value":"high","label":"High"}],"defaultReasoningEffort":"medium"}), json!({"slug":"GPT-5.4"})],
    );
    s.model.settings.catalogs.insert(
        "claudeAgent".into(),
        vec![json!({"slug":"sonnet","name":"Sonnet"})],
    );
    s.model.settings.desktop.login = Some(rune::LoginItemStatus::Disabled);
    s.model.settings.desktop.microphone = desktop::Microphone::Ask;
    s.model.settings.desktop.permission = Some(rune_notify::Permission::NotDetermined);
    s.model.settings.desktop.sounds =
        json!([{"name":"Ping","path":"/System/Library/Sounds/Ping.aiff"}]);
    s.model.settings.tools = json!({"gh":{"present":true,"authed":true},"acli":{"present":false},"codex":{"present":true},"claude":{"present":true},"ghWebhook":{"present":true},"codexAcp":{"present":false},"claudeAcp":{"present":false}});
    s.model.settings.forwarders = json!({"forwardWebhooks":true,"projects":[{"name":"Atlas","repo":"atlas/maps","state":"running"},{"name":"Orbit","repo":"orbit/tools","state":"hookExists"}]});
    s.model.settings.remote = json!({"enabled":true});
    s.model.settings.clients = json!([{"id":"phone","label":"My iPhone","lastSeenAt":"Today"}]);
    s.model.settings.peers = json!([{"id":"mac","name":"Studio","reach":"online"}]);
    s.model.settings.hooks =
        json!({"claude":"absent","codex":"installed","claude-statusline":"absent"});
    s.model.settings.worktrees = json!([{"path":"/preview/worktrees/sidebar","inUse":false,"projectName":"Atlas","branch":"sidebar"},{"path":"/preview/worktrees/saved-routes","inUse":true,"projectName":"Atlas","branch":"saved-routes"}]);
    s.model.settings.sizes = json!({"/preview/worktrees/sidebar":4500000});
    s.resources.sample = Some(resources::fixture());
    let data = &mut s.model.library;
    s.model.tickets.reduce(Feed::Assigned, json!({"items":[]}));
    s.model.tickets.reduce(Feed::Others, json!({"items":[]}));
    s.model.tickets.site = Some(String::new());

    data.account = "Sam Lee".into();
    for (project, tasks) in [
        ("Atlas", ["Saved routes", "Offline map downloads"]),
        ("Beacon", ["Webhook signatures", "Retry failed deliveries"]),
        ("Orbit", ["Search by team", "Export usage reports"]),
    ] {
        data.projects.push(Project {
            last_synced: Some("2026-01-01T00:00:00Z".into()),
            info: cascade_backend::Project {
                id: project.into(),
                name: project.into(),
                workspace: "/preview".into(),
                board_enabled: project == "Atlas",
                jira_project_key: if project == "Atlas" {
                    "ATL".into()
                } else {
                    String::new()
                },
                icon: match project {
                    "Atlas" => "map",
                    "Beacon" => "antenna.radiowaves.left.and.right",
                    _ => "atom",
                }
                .into(),
                ..Default::default()
            },
            ..Default::default()
        });
        for title in tasks {
            data.tasks.push(cascade_backend::Session {
                id: title.into(),
                name: title.into(),
                project_id: project.into(),
                cli: "codex".into(),
                ..Default::default()
            })
        }
    }

    data.projects[0].info.repo = "atlas/maps".into();
    data.projects[0].prs = vec![
        json!({"title":"Respect quiet hours across midnight","author":{"login":"ann"},"number":42,"category":"other","awaitingMyReview":true,"ci":{"conclusion":"success"},"headRefName":"quiet-hours"}),
    ];
    data.automations = vec![
        json!({"name":"Release readiness","mode":"off","id":"release","trigger":{"types":["pr.merged"],"projects":[],"params":{}},"steps":[{"kind":"filter","type":"pr.draft","params":{"is":"no"}},{"kind":"action","type":"cascade.notify","params":{"title":"Merged {{pr.title}}"}}]}),
        json!({"name":"Daily change review","mode":"live"}),
    ];
    data.chats=["Quiet hours for alerts","Route cache policy","Delivery metrics","Audit log schema"].into_iter()
        .map(|title|json!({"id":title,"title":title,"workingDirectory":"/preview","modelSelection":{"provider":"codex","model":"GPT-5.5"},"hasPendingApprovals":title=="Route cache policy"})).collect();
    data.usage = json!({"agents":{"codex":{"limits":{"session":{"usedPct":79},"weekly":{"usedPct":58}},"usage":{"cost":3.03}}}});
    s.model
        .preview_pulls(pulls::Window::Open, Some(pull_list()));
}

pub fn pull_list() -> Value {
    let item = |number,
                title: &str,
                login: &str,
                state: &str,
                pinned: bool,
                label: &str,
                created: &str,
                updated: &str| {
        json!({"number":number,"title":title,"projectId":"Atlas","repository":"atlas/maps","isDraft":state=="draft",
            "state":if state=="draft" {"open"} else {state},"headBranch":if number==42 {"quiet-hours"}else{"download-state"},
            "author":{"login":login},"labels":[{"name":label}],"createdAt":created,"updatedAt":updated,
            "viewerInvolvement":{"assigned":login!="sam","authored":login=="sam"},
            "projectContexts":[{"projectId":"Atlas","projectTitle":"Atlas","isPinned":pinned}]})
    };
    json!({"items":[
        item(42,"Respect quiet hours across midnight","ann","open",true,"Notifications","2026-12-20T10:00:00Z","2026-12-27T12:00:00Z"),
        item(45,"Show download status in the list","sam","draft",false,"Design","2026-12-26T11:00:00Z","2026-12-26T12:00:00Z"),
        item(43,"Restore saved routes after going offline","sam","open",false,"Offline","2026-12-24T15:00:00Z","2026-12-27T09:00:00Z")
    ],"errors":[],"repositoryBatches":[]})
}
/// Same inventory as the Mac tests' RefreshTransport with addSession().
/// No real accounts, saved settings, worktrees or CLI queries.
pub fn native_reference(s: &mut State) {
    s.model.prefs = settings::Preferences::first_run();
    s.model.preview_pulls(pulls::Window::Open, None);
    #[cfg(target_os = "macos")]
    {
        s.model.settings.desktop.missing_screen = true;
    }
    s.model.library.usage = json!({"asOf":null});
    s.model.prefs.agent = Agent::Claude;
    s.preview = true;
    s.model.settings.loaded = true;
    let data = &mut s.model.library;
    data.projects.push(Project {
        info: cascade_backend::Project {
            id: "p".into(),
            name: "Project".into(),
            repo: "example/repo".into(),
            workspace: "/fixture".into(),
            jira_project_key: "REC".into(),
            board_enabled: true,
            ..Default::default()
        },
        ..Default::default()
    });
    data.tasks.push(cascade_backend::Session {
        id: "s".into(),
        project_id: "p".into(),
        title: "Session".into(),
        workspace: "/fixture".into(),
        worktree: "/fixture/work".into(),
        branch: "feature".into(),
        ..Default::default()
    });
    s.model.tickets.site = Some("https://jira.example.test".into());
    for feed in [Feed::Assigned, Feed::Others, Feed::Jira] {
        s.model.tickets.reduce(feed, json!({"items":[]}));
    }
}
pub fn ticket_list(s: &mut State) {
    dashboard(s);
    s.model.tickets.site = Some("https://example.org".into());
    s.model.tickets.reduce(Feed::Jira, json!({"items":[
        {"key":"ATL-42","summary":"Saved routes","status":"In progress","stage":"inProgress","priority":"High","assignee":"Sam Lee","labels":["Maps"]},
        {"key":"ATL-51","summary":"Hide expired alerts","status":"Blocked","stage":"blocked","level":"urgent","priority":"Highest"}]}));
    for (feed, n, title) in [
        (Feed::Assigned, 12, "Offline search"),
        (Feed::Others, 22, "Route history"),
    ] {
        s.model.tickets.reduce(feed,json!({"items":[{"key":format!("#{n}"),"repo":"atlas/maps","summary":title,"status":"OPEN","stage":"toDo","url":format!("https://github.com/atlas/maps/issues/{n}")}]}));
    }
    s.model.library.tasks[0].jira_key = "ATL-42".into();
    s.model.library.projects[0].prs[0]["jiraKeys"] = json!(["ATL-42"]);
    s.model.library.projects[0].prs[0]["url"] = json!("https://github.com/atlas/maps/pull/42");
    s.act(Action::Select(Page::Tickets), &mut Tx::default());
}
// Every PTY starts at the same 96-column checkpoint width as the demo.
// Distinct long rows expose stale paints, lost soft wraps and misplaced cursors.
pub fn terminals(s: &mut State) {
    dashboard(s);
    s.model.prefs.sidebar.two_lines = true;
    s.model.library.chats.clear();
    s.model.library.projects.truncate(1);
    for (i, task) in s.model.library.tasks.iter_mut().enumerate() {
        let number = i + 1;
        task.id = format!("session-{number}");
        task.name = task.id.clone();
        task.project_id = "Atlas".into();
        task.worktree = format!("/preview/{}", task.id);
        let mut bytes = String::new();
        for line in 1..=24 {
            bytes.push_str(&format!(
                "\x1b[3{number}m●\x1b[0m {} | file_{line}.swift | {} | 世界 | end-{number}\r\n",
                task.name,
                "0123456789".repeat(7)
            ));
        }
        bytes.push_str(&format!("session-{number} > "));
        s.shells.insert(
            Page::Task(task.id.clone()),
            session::Terminal::fixture(bytes.as_bytes()),
        );
    }
    s.act(
        Action::Select(Page::Task("session-1".into())),
        &mut Tx::default(),
    );
}

pub fn preset_settings(s: &mut State) {
    dashboard(s);
    s.model.prefs.presets = ["low", "high"]
        .into_iter()
        .map(|level| menu::Preset::new("codex", "GPT-5.5").with_effort(level))
        .collect();
    s.model
        .prefs
        .shortcuts
        .insert(s.model.prefs.presets[1].title(), "cmd+shift+9".into());
    s.act(Action::Preferences(Section::Shortcuts), &mut Tx::default());
}
pub fn switcher(s: &mut State) {
    terminals(s);
    s.shells.get_mut(&s.model.page).unwrap().pid = Some(11);
    s.model.prefs.presets = ["low", "high"]
        .into_iter()
        .map(|level| menu::Preset::new("codex", "GPT-6.3 Astra").with_effort(level))
        .collect();
    s.switch_keys = true;
    s.act(Action::CycleModel(1), &mut Tx::default());
}
pub fn workspace(s: &mut State) {
    dashboard(s);
    let mut tx = Tx::default();
    s.act(
        Action::Select(Page::Chat("Quiet hours for alerts".into())),
        &mut tx,
    );
    quiet_hours(s);
    s.model.work.files = vec![
        "QuietHours.swift".into(),
        "Tests/QuietHoursTests.swift".into(),
    ]
    .into();

    s.show_diff(json!({"revision":"demo","diff":r#"diff --git a/Sources/QuietHours.swift b/Sources/QuietHours.swift
--- a/Sources/QuietHours.swift
+++ b/Sources/QuietHours.swift
@@ -3,6 +3,9 @@
     let end: Int
 
     func contains(_ hour: Int) -> Bool {
+        if start > end {
+            return hour >= start || hour < end
+        }
         return hour >= start && hour < end
     }
 }
diff --git a/Tests/QuietHoursTests.swift b/Tests/QuietHoursTests.swift
--- a/Tests/QuietHoursTests.swift
+++ b/Tests/QuietHoursTests.swift
@@ -6,3 +6,14 @@
         #expect(hours.contains(9))
         #expect(hours.contains(17))
     }
+
+    @Test func overnight() {
+        let hours = QuietHours(start: 22, end: 7)
+        #expect(hours.contains(23))
+        #expect(hours.contains(6))
+        #expect(!hours.contains(7))
+    }
+
+    @Test func matchingHoursDisableMuting() {
+        #expect(!QuietHours(start: 8, end: 8).contains(8))
+    }
"#}),&mut tx);
    // Showing the working changes lets go of the commit, so this comes after.
    s.model.work.history = documents::history::sample();
}

pub fn pull() -> Page {
    Page::Review(review::Pull {
        project: "Atlas".into(),
        repo: "atlas/maps".into(),
        number: 42,
    })
}

pub fn conversation() -> Value {
    json!({"viewer":{"login":"sam"},"canWrite":true,"ways":["SQUASH","MERGE","REBASE"],"way":"SQUASH","told":[],"threads":[],"checks":{"state":null,"count":0,"all":[]},
        "pull":{"id":"PR","databaseId":42,"url":"https://github.com/atlas/maps/pull/42",
        "title":"Respect quiet hours across midnight","body":"Alerts now resume at the scheduled end time.\n\n### Verification\n- [x] Overnight windows\n- [x] Matching start and end times",
        "state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","viewerCanClose":true,"viewerCanUpdate":true,"createdAt":"2026-12-20T10:00:00Z","author":{"login":"ann"},
        "headRefName":"quiet-hours","baseRefName":"main","headRefOid":"oid3",
        "reviewRequests":{"nodes":[]},"assignees":{"nodes":[]},"labels":{"nodes":[]},"participants":{"totalCount":1,"nodes":[{"login":"ann"}]}}})
}

pub fn review(s: &mut State) {
    dashboard(s);
    let mut tx = Tx::default();
    s.act(Action::Select(pull()), &mut tx);
    while let Ok(Interaction::Review(visit, v)) = s.interactions.try_recv() {
        if v["method"] == "pullRequests.conversation" {
            s.review_reply(
                visit,
                review::Response::Call(v["id"].as_u64().unwrap()),
                Ok(conversation()),
                &mut tx,
            )
        }
    }
}

pub fn discard(s: &mut State) {
    workspace(s);
    s.act(Action::Show(Sheet::Discard), &mut Tx::default());
    s.model.form.preview = json!({"path":"Sources/QuietHours.swift","patch":"@@ -6,2 +6,5 @@\n+        if start > end {\n+            return hour >= start || hour < end\n+        }\n         return hour >= start && hour < end"});
}

pub fn read(model: &mut Model, r: Read) {
    let reference = model
        .library
        .projects
        .first()
        .is_some_and(|p| p.info.repo == "example/repo");
    match r {
        Read::Database | Read::Logs if reference => {}
        Read::Tasks if model.form.sheet == Sheet::RemoveProject => {
            model.form.checked_project = true
        }
        Read::Removal(id) => {
            let path = "/preview/worktrees/saved-routes".to_owned();
            model.form.removal = Some(Box::new(lifecycle::Preview {
                plan: cascade_backend::RemovalPlan {
                    id: id.clone(),
                    workspace: "/preview".into(),
                    worktree: path.clone(),
                    linked: Some(path),
                    tasks: [(id.clone(), id)].into(),
                    pane_chats: Default::default(),
                },
                holders: vec![],
            }))
        }
        Read::Tray => {
            model.library.reviews = vec![
                json!({"number":43,"title":"Quiet hours for alerts","category":"review","state":"OPEN","reviewPending":true,"projectId":"Atlas","repo":"atlas/maps","projectName":"Atlas","author":{"login":"ann"}}),
            ]
        }
        Read::Logs => {
            let a = &mut model.settings.activity;
            a.set_categories(vec!["webhook".into(), "agent".into(), "worktree".into()]);
            a.loaded = true;
            model.library.logs = vec![
                json!({"seq":1,"type":"pr_opened","category":"event","level":"info","payload":{"repo":"atlas/maps","pr":{"number":43,"url":"https://github.com/atlas/maps/pull/43","title":"Quiet hours for alerts"}},"created_at":"12:25 PM"}),
                json!({"seq":2,"type":"sync_failed","category":"webhook","level":"error","payload":{"repo":"atlas/maps","error":"The connection timed out."},"created_at":"12:21 PM"}),
            ].into_iter().map(settings::activity::Entry::new)
            .filter(|e| (a.category()=="all" || a.category()==e.category) && (!a.errors_only || e.level=="error")).collect();
        }
        Read::Database => {
            model.settings.database = json!({"projects":[{"id":"Atlas","name":"Atlas","repo":"atlas/maps"},{"id":"Beacon","name":"Beacon","repo":"beacon/client"},{"id":"Orbit","name":"Orbit","repo":"orbit/tools"}],"snapshots":{"Atlas":{"open":1,"lastSynced":"12:25 PM"}},"jiraSnapshots":{"board:Atlas":{"tickets":9,"lastSynced":"12:21 PM"}},"counts":{"projects":3,"links":1,"events":4},"ghStats":{"calls":0,"errors":0,"avgMs":0,"maxMs":0,"coalesced":0,"inflight":0}})
        }
        Read::Ticket(Feed::Board)
            if model
                .library
                .projects
                .first()
                .is_some_and(|p| p.info.repo == "example/repo") =>
        {
            model.tickets.reduce(Feed::Board, json!({"items":[]}));
        }
        Read::Ticket(Feed::Board) => {
            model.tickets.site = Some("https://example.org".into());
            model.tickets.reduce(Feed::Board,json!({"sprint":{"name":"Sprint 24"},"columns":[
              {"name":"To do","statusIds":["1"],"statuses":[{"id":"1","name":"Open"}]},
              {"name":"In progress","statusIds":["2"],"statuses":[{"id":"2","name":"In progress"}]},
              {"name":"Done","statusIds":["3"],"statuses":[{"id":"3","name":"Done"}]}],
              "items":[{"key":"ATL-42","summary":"Review quiet hours","type":"Task","priority":"Medium","stage":"inProgress","statusId":"2","status":"In progress","assignee":"Sam Lee","assigneeId":"sam"},
              {"key":"ATL-51","summary":"Hide expired alerts","type":"Bug","priority":"High","stage":"toDo","statusId":"1","status":"Open"}]}));
        }
        Read::File => {
            let d = &mut model.work.doc;
            d.load("struct QuietHours {\n    let start: Int\n    let end: Int\n\n    func contains(_ hour: Int) -> Bool {\n        if start > end {\n            return hour >= start || hour < end\n        }\n        return hour >= start && hour < end\n    }\n}","preview",false);
        }
        Read::StartModels(agent) => {
            let rows = match agent {
                Agent::Codex => vec![
                    ("gpt-6-astra", "gpt-6-astra", "GPT-6 Astra"),
                    ("gpt-5.5", "gpt-5.5", "GPT-5.5"),
                ],
                Agent::Claude => vec![
                    ("claude-opus-5", "opus", "Opus 5"),
                    ("claude-sonnet", "sonnet", "Sonnet"),
                ],
                Agent::Shell => vec![],
            };
            model.form.set_catalog(agent,rows.into_iter().map(|(id,alias,name)|json!({
                "id":id,"alias":alias,"name":name,"defaultEffort":"medium","efforts":[{"id":"low","name":"Low"},{"id":"medium","name":"Medium"},{"id":"high","name":"High"}]
            })).collect())
        }
        Read::Models if model.form.sheet == Sheet::PickModel && model.task().is_some() => {
            model.form.models=["GPT-6.3 Astra","GPT-6.2 Astra"].into_iter().map(|name|json!({
                "slug":name,"name":name,"id":name,"defaultEffort":"low","efforts":[{"id":"low","name":"Low"},{"id":"medium","name":"Medium"},{"id":"high","name":"High"}]
            })).collect();
        }
        Read::Models => {
            let provider = if model.form.sheet == Sheet::Chat {
                model.form.agent.provider()
            } else {
                model.model_provider()
            };
            model.form.models = model
                .settings
                .catalogs
                .get(provider)
                .cloned()
                .unwrap_or_default();
            if model.form.sheet == Sheet::Chat
                && let Some(row) = model.form.models.first()
            {
                model.form.model = TextEdit::new(field(row, "slug"));
            }
        }
        Read::Branches => {
            model.form.branches = vec![
                "main".into(),
                "feature/quiet-hours".into(),
                "fix/search-results".into(),
            ];
            model
                .form
                .remote_branches
                .insert("fix/search-results".into());
            model.form.base = TextEdit::new("main");
        }
        Read::CommitStatus => {
            model.form.preview = json!({"branch":"main","tracked":true,"ahead":2,"untracked":1})
        }
        _ => {}
    }
}

pub fn changes() -> Value {
    let mut v = conversation();
    v["pull"]["baseRefOid"] = json!("oid0");
    v["pull"]["files"] =
        json!([{"path":"Sources/QuietHours.swift","viewerViewedState":"UNVIEWED"}]);
    v["pull"]["commits"] = json!([]);
    v["patch"] = json!(
        "diff --git a/Sources/QuietHours.swift b/Sources/QuietHours.swift\n--- a/Sources/QuietHours.swift\n+++ b/Sources/QuietHours.swift\n@@ -1,1 +1,2 @@\n+if start > end { return hour >= start || hour < end }\n return hour >= start && hour < end\n"
    );
    v
}

pub fn removal(s: &mut State) {
    dashboard(s);
    s.act(
        Action::RemoveTask("Saved routes".into()),
        &mut Tx::default(),
    );
}
pub fn search_results(s: &mut State) {
    dashboard(s);
    s.act(Action::Show(Sheet::Search), &mut Tx::default());
    s.model.form.name = TextEdit::new("midnight");
    s.model.form.hits.insert(
        Page::Chat("Quiet hours for alerts".into()),
        (
            0,
            "Route alerts still arrive after midnight. Can you check how quiet hours work?".into(),
        ),
    );
    s.model.form.hits.insert(
        Page::Task("Saved routes".into()),
        (1, "Updated the test for the midnight boundary.".into()),
    );
}

pub fn statuses(s: &mut State) {
    dashboard(s);
    let now = sidebar::now();
    for (i, status) in [
        sidebar::Status::Working,
        sidebar::Status::Waiting,
        sidebar::Status::Done,
        sidebar::Status::Working,
    ]
    .into_iter()
    .enumerate()
    {
        let task = &mut s.model.library.tasks[i];
        if i == 3 {
            task.cli = Agent::Claude.cli().into();
        }
        s.model
            .library
            .activity
            .entry(Page::Task(task.id.clone()))
            .or_default()
            .set(status, now);
    }
}
pub fn previews(s: &mut State) {
    statuses(s);
    s.model.prefs.sidebar.two_lines = true;
    let now = sidebar::now();
    let a = &mut s.model.library.activity;
    a.get_mut(&Page::Task("Saved routes".into()))
        .unwrap()
        .message("Checking the midnight boundary.", now);
    a.get_mut(&Page::Task("Offline map downloads".into()))
        .unwrap()
        .ask("Which areas should I cache?");
    a.get_mut(&Page::Task("Webhook signatures".into()))
        .unwrap()
        .message("All 12 tests passed.", now);
}
pub fn held(s: &mut State) {
    statuses(s);
    s.model.shortcut_hints = true;
}
pub fn git_client(s: &mut State) {
    dashboard(s);
    s.model.prefs.git_client = "custom".into();
    s.model.prefs.git_command = "my-client --folder {path}".into();
    s.act(Action::Show(Sheet::Settings), &mut Tx::default());
}

pub fn pairing(s: &mut State) {
    dashboard(s);
    s.act(Action::Preferences(Section::Remote), &mut Tx::default());
    s.model.settings.pairing = Some(settings::Pairing::new(
        &json!({"code":"245 813","seconds":90,"link":"cascade-pair://mac?token=fixture&at=example.test%3A5678"}),
        0.,
    ))
}
pub fn automation(s: &mut State) {
    dashboard(s);
    s.model.automation.catalog = json!({"triggers":[{"type":"pr.merged","label":"PR merged"}],"filters":[{"type":"pr.draft","label":"Draft","params":[{"key":"is","kind":"enum","label":"Is draft","options":[{"value":"no","label":"Not a draft"}]}]}],"actions":[{"type":"cascade.notify","label":"Send notification","params":[{"key":"title","kind":"template","label":"Title"}]}]});
    s.model.page = Page::Automation;
    s.act(
        Action::Pipeline(automation::Command::Edit(0)),
        &mut Tx::default(),
    )
}

fn quiet_hours(s: &mut State) {
    let items = json!([
        {"id":"1","kind":"user","text":"Route alerts still arrive after midnight. Can you check how quiet hours work?","time":"12:19 AM","gap":14,"copy":"Route alerts still arrive after midnight."},
        {"id":"2","kind":"text","text":"The check assumes the start and end are on the same day. With quiet hours set to **10 PM – 7 AM**, no hour can be both after 10 PM and before 7 AM."},
        {"id":"3","kind":"foot","time":"12:20 AM","worked":"1m","gap":14,"copy":"The check assumes the start and end are on the same day."},
        {"id":"4","kind":"user","text":"Fix it and cover the boundary cases. Keep alerts enabled if the two times match.","time":"12:22 AM","gap":14},
        {"id":"5","kind":"text","text":"Updated `QuietHours.swift` and added regression tests. The end hour stays exclusive, so the first morning alert can arrive at 7 AM.\n\n| Quiet hours | Local time | Result |\n|---|---|---|\n|22:00 – 07:00|23:00|Muted|\n|22:00 – 07:00|06:00|Muted|\n|22:00 – 07:00|07:00|Delivered|\n|08:00 – 08:00|08:00|Delivered|\n\nAll **12 tests passed** with `swift test`."},
        {"id":"6","kind":"foot","time":"12:25 AM","worked":"3m","gap":14,"copy":"All 12 tests passed."}
    ]);
    s.chat
        .set(cascade_chat_view::Item::list(&items.to_string()), true);
}
pub fn paired(s: &mut State) {
    use remote::Part::*;
    dashboard(s);
    let mut tx = Tx::default();
    s.model.prefs.sidebar.folded.insert("tasks".into());
    s.model.prefs.sidebar.two_lines = true;
    s.peers_received(s.model.settings.peers.clone(), &mut tx);
    for (part, value) in [
        (
            Projects,
            json!([{"id":"Atlas","name":"Atlas","icon":"map"}]),
        ),
        (
            Tasks,
            json!([{"id":"Saved routes","projectId":"Atlas","name":"Overnight alerts","cli":"codex","worktree":"/remote/checkout"},
          {"id":"routes","projectId":"Atlas","name":"Import routes","cli":"claude"}]),
        ),
        (
            Status,
            json!({"Saved routes":{"done":true,"said":"All 12 tests passed."},"routes":{"busy":true,"said":"Checking the parser…"}}),
        ),
        (
            Chats,
            json!([{"id":"routing","title":"Offline route cache"}]),
        ),
    ] {
        s.peer_received("mac".into(), part, Ok(value), &mut tx)
    }
}
pub fn paired_transcript(s: &mut State) {
    paired(s);
    s.act(
        Action::Select(Page::RemoteTask("mac".into(), "Saved routes".into())),
        &mut Tx::default(),
    );
    quiet_hours(s);
}

pub fn paired_terminal(s: &mut State) {
    paired(s);
    let mut tx = Tx::default();
    s.act(
        Action::Select(Page::RemoteTask("mac".into(), "Saved routes".into())),
        &mut tx,
    );
    s.act(Action::Terminal(true), &mut tx);
    let mut output =
        String::from("Atlas · Overnight alerts\r\n$ swift test --filter QuietHoursTests\r\n\r\n");
    for case in [
        "overnight",
        "matchingHours",
        "startBoundary",
        "endBoundary",
        "noon",
        "midnight",
        "morning",
        "weekend",
        "timeZone",
        "localTime",
        "muted",
        "disabled",
    ] {
        output.push_str(&format!("Test Case 'QuietHoursTests.{case}' passed.\r\n"))
    }
    output
        .push_str("\r\nExecuted 12 tests, with 0 failures.\x1b[31;87H12 passed.\x1b[32;1HAtlas % ");
    s.remote_terminal = Some(session::Terminal::fixture(output.as_bytes()));
}
pub fn allowances(s: &mut State) {
    dashboard(s);
    for agent in ["claude", "codex"] {
        for (period, mins) in [("weekly", 7 * 60 * 24 / 3), ("session", 130)] {
            s.model.library.usage["agents"][agent]["limits"][period]["resetsAt"] =
                json!((chrono::Utc::now() + chrono::Duration::minutes(mins)).to_rfc3339());
        }
    }
    let history:Vec<_>=(1..=30).map(|d|json!({"date":format!("2026-06-{d:02}"),"cost":if d==30{3.03}else{f64::from((d*11)%17)*0.38},"tokens":d*11890})).collect();
    s.model.library.usage["agents"]["codex"]["usage"] =
        json!({"cost":3.03,"tokens":356700,"history":history,"topModel":"GPT-5.5"});
    s.model.library.usage["agents"]["claude"] =
        json!({"limits":{"session":{"usedPct":92},"weekly":{"usedPct":28}}});
}
pub fn paired_create(s: &mut State) {
    paired(s);
    s.act(
        Action::Peer("mac".into(), "Atlas".into(), remote::Op::Create),
        &mut Tx::default(),
    )
}
pub fn call(s: &mut State) {
    workspace(s);
    s.call = Some(voice::fixture());
}
pub fn sharing(s: &mut State) {
    call(s);
    let call = s.call.as_mut().unwrap();
    call.preview_selection();
    call.caption = "Screen shared on request".into();
}
#[cfg(target_os = "macos")]
pub fn voice_privacy(s: &mut State) {
    dashboard(s);
    s.model.prefs.voice_other_apps = true;
    s.model.settings.desktop.microphone = desktop::Microphone::Denied;
    s.model.settings.desktop.missing_accessibility = true;
    s.model.settings.desktop.missing_screen = true;
    s.act(Action::Preferences(Section::Voice), &mut Tx::default());
}
pub fn reminders(s: &mut State) {
    voice(s);
    s.apply_tasks(&json!([
        {"op":"open","title":"Check the overnight alert tests","wake":["agent_finished","run_finished"]},
        {"op":"open","title":"Review the changes in ten minutes","wake":["time"],"minutes":10}
    ]),&mut Tx::default());
}
pub fn voice(s: &mut State) {
    workspace(s);
    s.act(Action::Show(Sheet::Voice), &mut Tx::default())
}
pub fn devices(s: &mut State) {
    workspace(s);
    s.act(Action::Screen(viewer::Control::Toggle), &mut Tx::default());
    if let Some(v) = &mut s.viewer {
        v.items = vec![
            json!({"udid":"A","name":"iPhone 17","runtime":"iOS 26.0","state":"booted"}),
            json!({"udid":"B","name":"iPad Pro","runtime":"iOS 26.0","state":"shutdown"}),
        ]
    }
}
pub fn product(s: &mut State) {
    workspace(s);
    s.act(Action::Show(Sheet::Product), &mut Tx::default());
    s.product.root = "/preview/Atlas".into();
    s.product.scheme = "Atlas".into();
    s.product.schemes = vec!["Atlas".into()];
    s.product.destination = "mac".into();
    s.product.destinations = vec![
        json!({"kind":"mac","udid":"mac","name":"My Mac","runtime":"macOS"}),
        json!({"kind":"simulator","udid":"sim","name":"iPhone","runtime":"iOS Simulator"}),
        json!({"kind":"device","udid":"phone","name":"Device","runtime":"iOS"}),
    ];
}
pub fn documents(s: &mut State) {
    workspace(s);
    let mut tx = Tx::default();
    for name in ["QuietHours.swift", "Tests/QuietHoursTests.swift"] {
        s.act(Action::File(name.into()), &mut tx);
        s.model.work.doc.revision = "r".into();
        s.model.work.doc.replace_text("Edited");
    }
    s.act(Action::Show(Sheet::Documents), &mut tx);
}
pub fn find_file(s: &mut State) {
    workspace(s);
    let mut tx = Tx::default();
    s.act(Action::File("QuietHours.swift".into()), &mut tx);
    s.model.work.maximized = true;
    s.model.work.doc.load(
        "struct QuietHours {\n    let start: Int\n    let end: Int\n}",
        "r",
        false,
    );
    s.act(Action::Document(documents::Command::Show), &mut tx);
    s.model.work.find = TextEdit::new("Int");
}
pub fn task_reply(s: &mut State) {
    dashboard(s);
    let mut tx = Tx::default();
    s.act(Action::Select(Page::Task("Saved routes".into())), &mut tx);
    s.act(Action::Terminal(false), &mut tx);
}
pub fn task_commands(s: &mut State) {
    task_reply(s);
    s.model.library.tasks[0].worktree = "/preview/saved-routes".into();
    s.model.work.draft = TextEdit::new("/");
    s.model.work.commands = Some((
        Agent::Codex,
        vec![
            json!({"name":"review","description":"Review changes"}),
            json!({"name":"compact","description":"Summarize the conversation"}),
            json!({"name":"model","description":"Choose a model and reasoning effort"}),
        ],
    ));
}
pub fn task_files(s: &mut State) {
    task_commands(s);
    s.model.work.draft = TextEdit::new("Check @route");
    let q = composer::suggestions::Query::current(&s.model, composer::Composer::Main).unwrap();
    s.model.suggestions.fixture(
        q,
        vec![
            json!({"path":"src/Route Map.swift","parentPath":"src"}),
            json!({"path":"src/RouteTests.swift","parentPath":"src"}),
        ],
    );
    s.model.add_images(vec!["/preview/Route.png".into()]);
}
pub fn quick(s: &mut State) {
    task_reply(s);
    quiet_hours(s);
    s.model.work.hidden = true;
    s.model.connected = true;
    let project = &mut s.model.library.projects[0].info;
    project.ide = "xcode".into();
    project.run_scheme = "Atlas".into();
    let task = &mut s.model.library.tasks[0];
    task.url = "https://github.com/atlas/maps/pull/42".into();
    task.worktree = "/preview/session-1".into();
    task.name = "Saved routes".into();
}
pub fn clear(s: &mut State) {
    task_reply(s);
    s.act(Action::Show(Sheet::Clear), &mut Tx::default());
}
pub fn paired_remove(s: &mut State) {
    paired(s);
    let mut tx = Tx::default();
    s.act(Action::Show(Sheet::Peer), &mut tx);
    s.model.form.peer = Some(remote::commands::Dialog::new(
        "mac".into(),
        "Saved routes".into(),
        remote::Op::Remove,
    ));
    s.model.form.preview = json!({"sessions":["Saved routes","routes"],"paneChats":1,"removesWorktree":true,"holders":["Xcode (1234)"]});
}
pub fn voice_result(s: &mut State) {
    voice(s);
    s.voice.note = "Try a single request, such as “open Files” or “show Changes”.".into();
}
pub fn build_output(s: &mut State) {
    product(s);
    s.product.status = "Building…\nCompile Swift sources\nLink Atlas".into();
}
pub fn welcome(s: &mut State) {
    dashboard(s);
    s.model.settings.tools = json!({"git":{"present":true},"gh":{"present":true,"authed":true},"acli":{"present":false},"codex":{"present":true},"claude":{"present":true}});
    s.act(Action::Show(Sheet::Welcome), &mut Tx::default());
}
pub fn attachments(s: &mut State) {
    workspace(s);
    s.model.work.hidden = true;
    s.model.add_images(vec![
        "Map preview.png".into(),
        "Alerts at midnight.jpeg".into(),
    ]);
}

pub fn project_removal(s: &mut State) {
    dashboard(s);
    s.act(Action::RemoveProject("Atlas".into()), &mut Tx::default())
}
pub fn peer_handoff(s: &mut State) {
    paired(s);
    s.act(
        Action::Peer(
            "mac".into(),
            "Saved routes".into(),
            remote::Op::Handoff(Agent::Claude),
        ),
        &mut Tx::default(),
    )
}

pub fn cli_search(s: &mut State) {
    cli_panel(
        s,
        "  Select a base branch\r\n  Current branch: work\r\n\r\n  Type to search branches\r\n\r\n› main\r\n  feature/alerts\r\n  work\r\n\r\n  enter select · esc back",
    );
}
pub fn cli_text(s: &mut State) {
    cli_panel(
        s,
        "  Custom review instructions\r\n\r\n› Type instructions and press Enter\r\n\r\n  enter submit · esc back",
    );
}
pub fn cli_picker(s: &mut State) {
    cli_panel(
        s,
        "  Select a review preset\r\n\r\n› 1. Review against a base branch  (PR Style)\r\n  2. Review uncommitted changes\r\n  3. Review a commit\r\n  4. Custom review instructions\r\n\r\n  enter select · esc back",
    );
}
fn cli_panel(s: &mut State, rows: &str) {
    task_reply(s);
    let mut shell = session::Terminal::fixture(rows.as_bytes());
    shell.pid = Some(1);
    s.shells.insert(s.model.page.clone(), shell);
    s.refresh_choices(0., true, &mut Tx::default());
}

pub fn pane_terminal(s: &mut State) {
    workspace(s);
    s.act(Action::Web(browser::Command::Shell), &mut Tx::default());
    s.model.work.compact_pane = true;
}

pub fn pane_chat(s: &mut State) {
    task_reply(s);
    quiet_hours(s);
    s.model.library.tasks[0].worktree = "/preview/worktrees/routes".into();
    for (id, title, agent) in [
        ("tests", "Testing overnight alerts", "codex"),
        ("state", "Saved route state", "claudeAgent"),
    ] {
        s.model.library.chats.push(json!({"id":id,"title":title,"worktreePath":"/preview/worktrees/routes","modelSelection":{"provider":agent,"model":"GPT-5.5"}}));
    }
    s.act(Action::Web(browser::Command::NewChat), &mut Tx::default());
    s.model.work.compact_pane = true;
}
pub fn pane_thread(s: &mut State) {
    pane_chat(s);
    s.act(
        Action::Pane(1, pane::Command::Open("tests".into())),
        &mut Tx::default(),
    );
    let items = json!([
        {"id":"1","kind":"user","text":"Which cases cover midnight?","time":"12:23 AM","gap":14},
        {"id":"2","kind":"text","text":"The tests cover both sides of midnight.\n\n- 10 PM starts quiet hours.\n- 2 AM stays quiet.\n- 7 AM resumes alerts.\n\nThe equal-time case also passes."},
        {"id":"3","kind":"foot","time":"12:24 AM","worked":"42s","gap":14,"copy":"The equal-time case also passes."}
    ]);
    s.pane
        .view
        .set(cascade_chat_view::Item::list(&items.to_string()), true);
}

pub fn pane_question(s: &mut State) {
    pane_thread(s);
    chat_request::Request::refresh(
        &mut s.pane.approval,
        &json!({"id":"tests","activities":[{
            "kind":"user-input.requested","payload":{"requestId":"scope","lifecycleGeneration":"first",
            "questions":[{"id":"tests","question":"Which cases should I add?","multiSelect":true,
                "customAnswerId":"extra","options":[{"label":"Midnight","value":"00:00"},{"label":"Daylight saving time","value":"dst"}]}]}
        }]}),
    );
}
pub fn pane_approval(s: &mut State) {
    pane_thread(s);
    chat_request::Request::refresh(
        &mut s.pane.approval,
        &json!({"id":"tests","activities":[{
            "kind":"approval.requested","payload":{"requestId":"run","lifecycleGeneration":"first",
            "requestKind":"command","detail":"swift test --filter QuietHoursTests","sessionApprovalAvailable":true}
        }]}),
    );
}
pub fn pinned(s: &mut State) {
    use sidebar::Pin;
    statuses(s);
    s.model.prefs.sidebar.pinned = vec![
        Pin::row(&Page::Task("Saved routes".into())).unwrap(),
        Pin::project(None, "Beacon"),
        Pin::row(&Page::Chat("Quiet hours for alerts".into())).unwrap(),
    ];
}

pub fn worktree(s: &mut State) {
    workspace(s);
    s.act(
        Action::Web(browser::Command::Tool(browser::Tool::Files)),
        &mut Tx::default(),
    );
    s.model.work.compact_pane = true;
}
pub fn folder_card(s: &mut State) {
    worktree(s);
    let mut tx = Tx::default();
    s.model.work.files = [
        "Sources/Alerts/QuietHours.swift",
        "Sources/Alerts/Notification.swift",
        "Sources/Clock.swift",
        "Package.swift",
        "Tests/QuietHoursTests.swift",
    ]
    .into_iter()
    .map(String::from)
    .collect::<Vec<_>>()
    .into();
    s.act(
        Action::File("Sources/Alerts/QuietHours.swift".into()),
        &mut tx,
    );
    s.act(
        Action::Breadcrumb(documents::Crumb::At(String::new())),
        &mut tx,
    );
}
pub fn replace_file(s: &mut State) {
    find_file(s);
    s.model.work.finder.replace = TextEdit::new("Double");
    s.act(
        Action::Document(documents::Command::ShowReplace),
        &mut Tx::default(),
    );
}
pub fn dirty_editor(s: &mut State) {
    worktree(s);
    s.act(Action::File("QuietHours.swift".into()), &mut Tx::default());
    s.model.work.doc.replace_text(
        "struct QuietHours {
    let start: Int
    let end: Int
    var isOvernight: Bool { start > end }
}",
    );
}
pub fn files_tabs(s: &mut State) {
    workspace(s);
    let mut tx = Tx::default();
    let files = Action::Web(browser::Command::Tool(browser::Tool::Files));
    s.act(files.clone(), &mut tx);
    s.act(Action::File("QuietHours.swift".into()), &mut tx);
    s.act(files, &mut tx);
    s.act(Action::ToggleDirectory(0, "Tests/".into()), &mut tx);
    s.model.work.compact_pane = true;
}
pub fn web_chooser(s: &mut State) {
    task_reply(s);
    s.model.library.tasks[0].worktree = "/preview/saved-routes".into();
    s.model.library.projects[0].info.ide = "xcode".into();
    s.act(Action::Web(browser::Command::New), &mut Tx::default());
    s.model.work.compact_pane = true;
}
pub fn web_empty(s: &mut State) {
    workspace(s);
    s.act(Action::Web(browser::Command::NewPage), &mut Tx::default());
    s.model.work.compact_pane = true;
}
pub fn web_tabs(s: &mut State) {
    web_empty(s);
    for url in ["https://github.com/", "https://claude.ai/artifacts"] {
        let tab = s.model.web_mut().unwrap();
        tab.url = url.into();
        tab.asleep = true;
        s.act(Action::Web(browser::Command::NewPage), &mut Tx::default());
    }
    s.model.work.compact_pane = true;
}
pub fn web_favorites(s: &mut State) {
    web_empty(s);
    let m = &mut s.model;
    for i in 1..=12 {
        let url = format!("https://example.org/project/{i}");
        m.prefs
            .bookmark_titles
            .insert(url.clone(), format!("Project {i}"));
        m.prefs.bookmarks.push(url);
    }
    m.browser.workspaces.get_mut(&m.page).unwrap().visits = vec![
        ("https://example.org/docs".into(), "API Reference".into()),
        ("https://github.com/".into(), "GitHub".into()),
        (m.prefs.bookmarks[0].clone(), "Project 1".into()),
    ];
}

pub fn web_search(s: &mut State) {
    web_empty(s);
    s.model.prefs.bookmarks = vec![
        "https://github.com/".into(),
        "https://github.com/atlas/maps".into(),
    ];
    s.model.web_mut().unwrap().address = TextEdit::new("git");
}
pub fn downloads(s: &mut State) {
    web_empty(s);
    let tab = s.model.web_mut().unwrap();
    tab.muted = true;
    tab.downloads = vec![
        browser::Download {
            id: 1,
            path: "Release notes.pdf".into(),
            percent: None,
            error: None,
        },
        browser::Download {
            id: 2,
            path: "Build artifacts.zip".into(),
            percent: Some(63),
            error: None,
        },
    ];
}

#[cfg(target_os = "macos")]
pub fn web_prompt(s: &mut State) {
    use cascade_webkit::dialog::{Dialog, Kind};
    workspace(s);
    let mut tx = Tx::default();
    s.act(Action::Web(browser::Command::NewPage), &mut tx);
    s.model.work.compact_pane = true;
    let tab = s.model.web_mut().unwrap();
    tab.url = "https://example.org".into();
    tab.address = TextEdit::new(&tab.url);
    let id = tab.id;
    s.show_web_dialog(
        id,
        Dialog::new(
            "example.org".into(),
            "Name the new artifact.",
            Kind::Prompt("Release notes".into()),
            |_| {},
        ),
        &mut tx,
    );
}
pub fn automation_list(s: &mut State) {
    automation(s);
    s.act(
        Action::Pipeline(automation::Command::Cancel),
        &mut Tx::default(),
    );
    s.model.automation.catalog["triggers"][0]["group"] = json!("Pull requests");
    s.model.automation.catalog["templates"] = json!([
        {"id":"repo-audit","name":"Weekday repo audit","summary":"Check dependencies, failing tests and risky open changes each weekday.","automation":{"kind":"schedule","schedule":{"repeat":"weekdays","time":"09:00"}}},
        {"id":"daily-review","name":"Daily change review","summary":"Review changes since the last run and collect follow-ups.","automation":{"kind":"schedule","schedule":{"repeat":"daily","time":"14:00"}}},
        {"id":"release","name":"Release readiness","summary":"Report merged pull requests so the team can verify the release.","automation":s.model.library.automations[0]}]);
    s.model.library.automations[1] = json!({"id":"daily","name":"Daily change review","kind":"schedule","mode":"live","schedule":{"project":"Atlas","repeat":"daily","time":"14:00","session":"fresh","workspace":"new","cli":"codex","days":[1],"graceMinutes":720,"precheckTimeout":60}});
}
pub fn automation_templates(s: &mut State) {
    automation_list(s);
    s.model.library.automations.clear();
}
pub fn automation_schedule(s: &mut State) {
    automation_list(s);
    let mut tx = Tx::default();
    for c in [
        automation::Command::Schedule(false),
        automation::Command::Set("/schedule/repeat".into(), "weekly".into()),
    ] {
        s.act(Action::Pipeline(c), &mut tx);
    }
}
pub fn automation_project(s: &mut State) {
    automation_list(s);
    s.act(
        Action::Pipeline(automation::Command::Schedule(true)),
        &mut Tx::default(),
    );
}
pub fn automation_history(s: &mut State) {
    automation(s);
    s.act(
        Action::Pipeline(automation::Command::ShowRuns(true)),
        &mut Tx::default(),
    );
    if let Some(panel) = s
        .model
        .automation
        .draft
        .as_mut()
        .and_then(|d| d.runs.as_mut())
    {
        panel.items = vec![
            json!({"id":14,"automationId":"release","subject":"Respect quiet hours across midnight","status":"completed","triggerDetail":"Pull request merged","steps":[{"label":"Draft","status":"passed","detail":"Ready for review."},{"label":"Send notification","status":"done","detail":"Release readiness"}],"finishedAt":"2026-12-27T14:00:00Z"}),
        ];
        panel.expanded.insert(14);
    }
}

pub fn paired_tabs(s: &mut State) {
    paired_transcript(s);
    s.model.macs.get_mut("mac").unwrap().status["Saved routes"]["tabs"] = json!([
       {"id":"a","title":"Pull request #42","kind":"page"},
       {"id":"b","title":"Changes","kind":"changes"},
       {"id":"c","title":"Map.swift","kind":"file"},
       {"id":"d","title":"Chat","kind":"chat"},
       {"id":"e","title":"Preview","kind":"page"},
       {"id":"f","title":"Terminal","kind":"terminal"}
    ]);
    let mut tx = Tx::default();
    s.act(Action::Screen(viewer::Control::Toggle), &mut tx);
    s.act(Action::Screen(viewer::Control::Select("c".into())), &mut tx);
}
