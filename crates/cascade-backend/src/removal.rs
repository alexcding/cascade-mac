//! The exact set a Remove Task confirmation covers. A client may stop its own
//! terminals between preview and apply, so the server always checks again.
use crate::{chat, error::ApiError, local, routes, AppState};
use axum::extract::{Path, Query, State};
use axum::Json;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemovalPlan {
    pub id: String,
    pub workspace: String,
    pub worktree: String,
    /// The path Git listed for a linked checkout. None means forget only.
    pub linked: Option<String>,
    pub tasks: BTreeMap<String, String>,
    pub pane_chats: BTreeSet<String>,
}

async fn plan(app: &AppState, id: &str) -> Result<RemovalPlan, ApiError> {
    let sessions = app.db.tasks().await?;
    let task = sessions
        .iter()
        .find(|s| s.id == id)
        .ok_or_else(|| ApiError::not_found("Task not found"))?;
    if !task.is_complete() {
        return Err(ApiError::conflict("This task has no checkout."));
    }
    let projects = app.db.projects().await?;
    let project = projects.iter().find(|p| p.id == task.project_id);
    let trees = if project.is_some() {
        // Git failing is not a checkout with no worktrees: that would forget the task and leave
        // its worktree behind.
        match local::try_list_worktrees(&task.workspace).await {
            Ok(trees) => trees,
            // A checkout that is gone has nothing left to remove but the record.
            Err(_) if !std::path::Path::new(&task.workspace).join(".git").exists() => vec![],
            Err(error) => return Err(ApiError::internal(error)),
        }
    } else {
        vec![]
    };
    let shells = match app.chat.engine() {
        Some(engine) => engine.shells(None).await.map_err(ApiError::internal)?,
        None => vec![],
    };
    let paths = sessions
        .iter()
        .map(|s| s.worktree.as_str())
        .chain([task.workspace.as_str()])
        .chain(projects.iter().map(|p| p.workspace.as_str()))
        .chain(trees.iter().map(|t| t.path.as_str()))
        .chain(shells.iter().filter_map(chat::pane_of));
    let keys = chat::folder_keys(paths).await;
    let target = keys
        .get(&task.worktree)
        .ok_or_else(|| ApiError::internal("Could not check the worktree"))?;
    // Never remove a project checkout, even through an alias or a moved project.
    let owned = project.is_some_and(|p| keys.get(&p.workspace) == keys.get(&task.workspace));
    let checkout = projects
        .iter()
        .any(|p| keys.get(&p.workspace) == Some(target));
    let linked = if owned && !checkout {
        trees
            .iter()
            .find(|tree| !tree.main && keys.get(&tree.path) == Some(target))
            .map(|tree| tree.path.clone())
    } else {
        None
    };
    let mut tasks = BTreeMap::new();
    let mut last = true;
    for session in &sessions {
        if keys.get(&session.worktree) == Some(target) {
            if linked.is_some() || session.id == id {
                tasks.insert(session.id.clone(), session.label());
            } else {
                last = false
            }
        }
    }
    let mut pane_chats = BTreeSet::new();
    if last {
        for shell in &shells {
            if chat::pane_of(shell).and_then(|path| keys.get(path)) == Some(target) {
                pane_chats.insert(shell.id.to_string());
            }
        }
    }
    Ok(RemovalPlan {
        id: id.into(),
        workspace: task.workspace.clone(),
        worktree: task.worktree.clone(),
        linked,
        tasks,
        pane_chats,
    })
}

#[derive(Deserialize)]
pub(crate) struct PreviewQuery {
    check: Option<u8>,
}
pub(crate) async fn preview(
    State(app): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<PreviewQuery>,
) -> Result<Json<Value>, ApiError> {
    let plan = plan(&app, &id).await?;
    let holders = match &plan.linked {
        Some(path) if query.check != Some(1) => {
            local::holders_for(path.clone()).await?.0["holders"].take()
        }
        _ => json!([]),
    };
    Ok(Json(json!({"plan":plan,"holders":holders})))
}

pub(crate) async fn apply(
    State(app): State<AppState>,
    Path(id): Path<String>,
    Json(expected): Json<RemovalPlan>,
) -> Result<Json<Value>, ApiError> {
    let current = plan(&app, &id).await?;
    if current != expected {
        return Err(ApiError::conflict(
            "The worktree, tasks or chats changed. Review removal again.",
        ));
    }
    if let Some(path) = current.linked {
        let _ = local::remove_worktree(
            State(app.clone()),
            Json(json!({"path":current.workspace,"worktree":path,"force":true})),
        )
        .await?;
    }
    for id in current.tasks.into_keys() {
        let _ = routes::delete_task(
            State(app.clone()),
            Query(routes::DeleteTaskQuery { id: Some(id) }),
        )
        .await?;
    }
    Ok(Json(json!({"ok":true})))
}

/// A launch event is only a hint. Re-read the retention ledger, the worktree
/// and the UI before acting. Unlike explicit removal, never force Git.
pub(crate) async fn prune_run(
    app: &AppState,
    automation: &str,
    current: &str,
    id: &str,
    unused: impl FnOnce(crate::Session) -> bool + Send + 'static,
) -> Option<()> {
    use crate::automation::{schedule, store};
    let runs = store::run_sessions(&app.db, automation).await.ok()?;
    if id == current
        || runs.first()?.as_str() != current
        || !runs
            .iter()
            .skip(schedule::KEEP_RUN_SESSIONS)
            .any(|old| old == id)
        || store::last_session(&app.db, automation).await.ok()?? != current
    {
        return None;
    }
    let task = app.db.task(id).await.ok()??;
    let latest = app.db.task(current).await.ok()??;
    if latest.project_id != task.project_id
        || !task.branch.starts_with("auto/")
        || !task.made_sim.is_empty()
    {
        return None;
    }
    let expected = plan(app, id).await.ok()?;
    let folder = expected.linked.as_ref()?;
    if expected.tasks.len() != 1
        || !expected.pane_chats.is_empty()
        || !local::list_worktrees(&expected.workspace)
            .await
            .iter()
            .any(|w| !w.main && &w.path == folder && w.branch == task.branch)
        || !local::holders_for(folder.clone()).await.ok()?.0["holders"]
            .as_array()?
            .is_empty()
        || !schedule::clean_run(&task, true).await
    {
        return None;
    }
    let check = task.clone();
    if !tokio::task::spawn_blocking(move || unused(check))
        .await
        .ok()?
        || app.db.task(id).await.ok()?? != task
        || plan(app, id).await.ok()? != expected
        || store::last_session(&app.db, automation).await.ok()?? != current
    {
        return None;
    }
    let _ = local::remove_worktree(
        State(app.clone()),
        Json(json!({"path":expected.workspace,"worktree":folder,"force":false})),
    )
    .await
    .ok()?;
    let _ = routes::delete_task(
        State(app.clone()),
        Query(routes::DeleteTaskQuery {
            id: Some(id.into()),
        }),
    )
    .await
    .ok()?;
    store::forget_run_session(&app.db, id).await.ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::automation::store;

    #[tokio::test]
    async fn git_failing_is_told_apart_from_a_checkout_that_is_gone() {
        let tmp = tempfile::tempdir().unwrap();
        let app = AppState::new(crate::Database::open(&tmp.path().join("data")).unwrap(), None);
        let repo = tmp.path().join("repo");
        // A checkout git cannot read.
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        let fields = json!({"name":"local","workspace":repo});
        let project = app.db.add_project(fields.as_object().unwrap()).await.unwrap();
        let task = crate::Session {
            id: "one".into(),
            project_id: project.id,
            branch: "one".into(),
            workspace: repo.to_str().unwrap().into(),
            worktree: tmp.path().join("tree").to_str().unwrap().into(),
            ..Default::default()
        };
        app.db.upsert_task(&task).await.unwrap();
        assert!(plan(&app, "one").await.is_err());
        std::fs::remove_dir_all(&repo).unwrap();
        assert!(plan(&app, "one").await.unwrap().linked.is_none());
    }

    #[tokio::test]
    async fn unattended_cleanup_only_retires_an_old_clean_unclaimed_run() {
        let tmp = tempfile::tempdir().unwrap();
        let app = AppState::new(
            crate::Database::open(&tmp.path().join("data")).unwrap(),
            None,
        );
        let repo = tmp.path().join("repo");
        let folder = tmp.path().join("run");
        std::fs::create_dir(&repo).unwrap();
        let git = |args: &[&str]| {
            let result = std::process::Command::new("git")
                .current_dir(&repo)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@t")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@t")
                .args(args)
                .output()
                .unwrap();
            assert!(
                result.status.success(),
                "{}",
                String::from_utf8_lossy(&result.stderr)
            );
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["commit", "--allow-empty", "-qm", "base"]);
        git(&[
            "worktree",
            "add",
            "-qb",
            "auto/old",
            folder.to_str().unwrap(),
        ]);
        let project = app
            .db
            .add_project(
                json!({"name":"local","workspace":repo})
                    .as_object()
                    .unwrap(),
            )
            .await
            .unwrap();
        let task = crate::Session {
            id: "old".into(),
            project_id: project.id,
            branch: "auto/old".into(),
            workspace: repo.to_str().unwrap().into(),
            worktree: folder.to_str().unwrap().into(),
            ..Default::default()
        };
        app.db.upsert_task(&task).await.unwrap();
        app.db
            .upsert_task(&crate::Session {
                id: "new".into(),
                worktree: tmp.path().join("current").to_str().unwrap().into(),
                ..task.clone()
            })
            .await
            .unwrap();
        store::set_last_session(&app.db, "a", "new").await.unwrap();
        for id in ["old", "two", "three", "four", "new"] {
            store::add_run_session(&app.db, "a", id).await.unwrap();
        }
        let try_prune = || prune_run(&app, "a", "new", "old", |_| true);
        assert!(try_prune().await.is_none());
        store::forget_run_session(&app.db, "new").await.unwrap();
        for id in ["five", "new"] {
            store::add_run_session(&app.db, "a", id).await.unwrap();
        }
        assert!(prune_run(&app, "a", "new", "old", |_| false)
            .await
            .is_none());
        std::fs::write(repo.join(".git/info/exclude"), ".private\n").unwrap();
        std::fs::write(folder.join(".private"), "retained").unwrap();
        assert!(try_prune().await.is_none());
        std::fs::remove_file(folder.join(".private")).unwrap();
        app.db
            .upsert_task(&crate::Session {
                id: "other".into(),
                ..task.clone()
            })
            .await
            .unwrap();
        assert!(try_prune().await.is_none());
        app.db.delete_task("other").await.unwrap();
        assert!(folder.exists());
        assert!(try_prune().await.is_some());
        assert!(!folder.exists() && repo.exists());
        assert!(app.db.task("old").await.unwrap().is_none());
        assert!(app.db.task("new").await.unwrap().is_some());
    }
}
