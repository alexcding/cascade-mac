//! Validate in the task's worktree. Only send counts and failed test identifiers
//! back to the agent. Compiler output, environment values and raw logs stay local.
use std::{
    fs,
    os::unix::{ffi::OsStrExt, fs::PermissionsExt},
    path::Path,
    sync::LazyLock,
    time::Duration,
};

use anyhow::{ensure, Context, Result};
use regex::Regex;
use sha2::{Digest, Sha256};

use crate::cli;

mod consoles;

const TEST_OUTPUT_LIMIT: usize = 8 * 1024 * 1024;
const GIT_TIMEOUT: Duration = Duration::from_secs(30);

/// Include unstaged and new files without touching the user's index or writing
/// blobs into the repository. Ignored build output is outside the candidate.
async fn candidate(cwd: &Path) -> Result<String> {
    let head = cli::run_in("git", ["rev-parse", "HEAD"], GIT_TIMEOUT, Some(cwd)).await?;
    // A parent diff only shows a "-dirty" suffix, unchanged across edits
    // inside a submodule. Porcelain v2 reports tracked and untracked dirt
    // separately (S<c><m><u>), even when the project config hides it.
    let status = cli::run_nul(
        "git",
        [
            "status",
            "--porcelain=v2",
            "-z",
            "--no-renames",
            "--ignore-submodules=none",
            "--untracked-files=normal",
        ],
        None,
        GIT_TIMEOUT,
        Some(cwd),
        &[],
    )
    .await?;
    for entry in &status {
        if matches!(entry.first(), Some(b'1' | b'2' | b'u')) {
            let sub = entry
                .split(|&c| c == b' ')
                .nth(2)
                .context("Missing Git submodule status.")?;
            ensure!(
                !sub.starts_with(b"S") || sub.get(2..) == Some(b".."),
                "Cannot validate a dirty submodule. Commit or clean its changes before retrying."
            );
        }
    }
    let diff = cli::run_raw(
        "git",
        [
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--binary",
            "--ignore-submodules=none",
            "--submodule=short",
            "HEAD",
            "--",
        ],
        GIT_TIMEOUT,
        Some(cwd),
        &[],
    )
    .await?;
    let files = cli::run_nul(
        "git",
        ["ls-files", "-z", "--others", "--exclude-standard"],
        None,
        GIT_TIMEOUT,
        Some(cwd),
        &[],
    )
    .await?;
    let cwd = cwd.to_owned();
    tokio::task::spawn_blocking(move || {
        let mut hash = Sha256::new();
        hash.update(head);
        hash.update(Sha256::digest(diff));
        for name in files {
            let path = cwd.join(std::ffi::OsStr::from_bytes(&name));
            let meta = fs::symlink_metadata(&path)?;
            hash.update(name);
            hash.update([0]);
            hash.update(meta.permissions().mode().to_be_bytes());
            if meta.is_symlink() {
                hash.update(Sha256::digest(fs::read_link(path)?.as_os_str().as_bytes()));
            } else {
                ensure!(meta.is_file(), "Unsupported untracked file");
                let mut file = fs::File::open(path)?;
                let mut contents = Sha256::new();
                std::io::copy(&mut file, &mut contents)?;
                hash.update(contents.finalize());
            }
        }
        Ok(format!("{:x}", hash.finalize()))
    })
    .await?
}

#[derive(Debug)]
pub(super) struct Evidence {
    pub passed: bool,
    pub summary: String,
    pub revision: String,
}

pub(super) async fn validate(cwd: &Path, command: &str) -> Result<Evidence> {
    let before = candidate(cwd).await.map_err(|error| {
        anyhow::anyhow!("Could not capture the candidate before testing: {error}")
    })?;
    // Keep exit status separate from test output. The inner shell may itself call exit.
    let output = cli::run_in_bounded(
        "/bin/zsh",
        &[
            "-fc",
            r#"/bin/zsh -fc "$1" 2>&1; printf '\n%d\n' "$?""#,
            "check",
            command,
        ],
        Duration::from_secs(600),
        cwd,
        TEST_OUTPUT_LIMIT,
    )
    .await
    .context("Test command failed to run, timed out or exceeded the 8 MiB output limit.")?;
    let (log, code) = output
        .rsplit_once('\n')
        .context("Missing test exit status.")?;
    let (passed, summary) = parse(log, code.parse().context("Invalid test exit status.")?)?;
    let after = candidate(cwd)
        .await
        .map_err(|error| anyhow::anyhow!("Could not check the candidate after testing: {error}"))?;
    ensure!(
        before == after,
        "Worktree changed during validation. Discarded the result."
    );
    Ok(Evidence {
        passed,
        summary,
        revision: after,
    })
}

fn parse(log: &str, code: i32) -> Result<(bool, String)> {
    static CARGO: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?m)^test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed;").unwrap()
    });
    static XCODE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?m)^\s*Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?",
        )
        .unwrap()
    });
    static SWIFT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"Test run with (\d+) tests? (?:in \d+ suites? )?(passed|failed) after ")
            .unwrap()
    });
    static COMPLETED: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^[^\w]*Test .+ (?:passed|failed) after [0-9]").unwrap());
    static SKIPPED: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?m)^[^\r\n\w]*Test [^\r\n]+ skipped(?:[:.]|\r?$)").unwrap());
    static FAILED: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?m)^test ([a-zA-Z0-9_:.-]{1,180}) \.\.\. FAILED$").unwrap());

    let (mut total, mut failures) = consoles::counts(log)?;
    for capture in CARGO.captures_iter(log) {
        let passed: u32 = capture[1].parse()?;
        let failed: u32 = capture[2].parse()?;
        total += u64::from(passed) + u64::from(failed);
        failures += u64::from(failed);
    }
    // Each XCTest target starts its own root suite. Its count includes
    // every child suite, so only take summaries outside an open parent.
    // A standalone summary (e.g. filtered command output) is also a root.
    let mut depth = 0usize;
    let mut swift_failed = false;
    let mut swift_skipped = 0u64;
    let mut swift_completed = 0u64;
    for line in log.lines() {
        let line = line.trim_start();
        if line.starts_with("Test Suite '") {
            if line.contains("' started at ") {
                depth += 1;
            } else if line.contains("' passed at ")
                || line.contains("' failed at ")
                || line.contains("' skipped at ")
            {
                depth = depth.saturating_sub(1);
            }
        } else if depth == 0 && line.starts_with("Executed ") {
            if let Some(capture) = XCODE.captures(line) {
                let reported = capture[1].parse::<u32>()?;
                let skipped = capture
                    .get(2)
                    .map(|n| n.as_str().parse::<u32>())
                    .transpose()?
                    .unwrap_or(0);
                let executed = reported
                    .checked_sub(skipped)
                    .context("Invalid XCTest skip count.")?;
                total += u64::from(executed);
                // XCTest counts assertions. One method can fail more than once.
                let assertions = capture[3].parse::<u32>()?;
                ensure!(
                    executed > 0 || assertions == 0,
                    "XCTest reported failures without executing a test."
                );
                failures += u64::from(assertions);
            }
        } else if line.ends_with("Test run started.") {
            swift_skipped = 0;
            swift_completed = 0;
        } else if let Some(capture) = SWIFT.captures(line) {
            // Quiet mode hides both completed and skipped events. Its
            // summary alone cannot distinguish an entirely disabled run.
            let expected = u64::from(capture[1].parse::<u32>()?)
                .checked_sub(swift_skipped)
                .context("Invalid Swift Testing skip count.")?;
            ensure!(
                swift_completed == expected,
                "Cannot verify Swift Testing execution. Run without -q or --quiet and keep individual test results."
            );
            total += swift_completed;
            swift_failed |= &capture[2] == "failed";
            swift_skipped = 0;
            swift_completed = 0;
        } else if line.contains(" after ") && COMPLETED.is_match(line) {
            swift_completed += 1;
        } else if line.contains(" skipped") && SKIPPED.is_match(line) {
            swift_skipped += 1;
        }
    }
    ensure!(
        total > 0,
        "No completed tests in a supported runner summary. Check the command and test selection."
    );
    let failed = failures > 0 || swift_failed;
    ensure!(
        (code == 0 && !failed) || (matches!(code, 1 | 65 | 101) && failed),
        "Exit {code} disagrees with the test results or the runner failed. Inspect the command."
    );
    let names = FAILED
        .captures_iter(log)
        .take(6)
        .map(|c| c[1].to_owned())
        .collect::<Vec<_>>();
    let noun = if total == 1 { "test" } else { "tests" };
    let mut summary = if swift_failed {
        format!("{total} {noun}, Swift Testing reported failures")
    } else {
        format!(
            "{total} {noun}, {failures} {}",
            if failures == 1 { "failure" } else { "failures" }
        )
    };
    if !names.is_empty() {
        summary.push_str(&format!(" ({})", names.join(", ")));
    }
    Ok((!failed, summary))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discounts_skipped_tests_in_both_swift_runners() {
        let disabled =
            "􀟈  Test run started.\n􀙟  Suite Example skipped: off\n􀙟  Test one() skipped: off\n";
        let summary = "Test run with 1 test in 0 suites passed after 0.001 seconds.";
        assert!(parse(&format!("{disabled}{summary}"), 0).is_err());
        assert!(parse(
            &format!("{disabled}Test two() passed after 0.001 seconds.\nTest run with 2 tests passed after 0.001 seconds."),
            0
        )
        .unwrap()
        .1
        .starts_with("1 test,"));
        assert!(
            parse(
                &format!("{disabled}{summary}\nTest run started.\nTest two() passed after 0.001 seconds.\n{summary}"),
                0
            )
            .unwrap()
            .0
        );
        assert!(parse("Executed 2 tests, with 2 tests skipped and 0 failures", 0).is_err());
        let mixed = "Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected)";
        assert_eq!(
            parse(mixed, 65).unwrap(),
            (false, "1 test, 1 failure".into())
        );
        assert_eq!(
            parse("Executed 3 tests, with 1 test skipped and 0 failures", 0).unwrap(),
            (true, "2 tests, 0 failures".into())
        );
    }

    #[test]
    fn totals_each_target_once_and_keeps_early_failures() {
        let xctest = "Test Suite 'All tests' started at t\n\
                      Test Suite 'One.xctest' started at t\n\
                      Test Suite 'One.xctest' failed at t\n\
                      Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected)\n\
                      Test Suite 'All tests' failed at t\n\
                      Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected)\n\
                      Test Suite 'All tests' started at t\n\
                      Test Suite 'All tests' passed at t\n\
                      Executed 2 tests, with 0 failures (0 unexpected)\n";
        let swift = "Test run started.\nTest one() skipped.\n\
                     Test first() failed after 0.01 seconds with 1 issue.\n\
                     Test run with 2 tests in 1 suite failed after 0.01 seconds with 1 issue.\n\
                     Test run started.\nTest two() skipped: off\n\
                     Test other() passed after 0.01 seconds.\n\
                     Test last() passed after 0.01 seconds.\n\
                     Test run with 3 tests passed after 0.01 seconds.\n\
                     Test run started.\nTest run with 0 tests passed after 0.01 seconds.";
        assert_eq!(
            parse(xctest, 1).unwrap(),
            (false, "3 tests, 1 failure".into())
        );
        assert_eq!(
            parse(swift, 1).unwrap(),
            (false, "3 tests, Swift Testing reported failures".into())
        );
        assert!(parse(&format!("{xctest}{swift}"), 1)
            .unwrap()
            .1
            .starts_with("6 tests,"));
        assert_eq!(
            parse(&swift.replace("failed", "passed"), 0).unwrap(),
            (true, "3 tests, 0 failures".into())
        );
        assert!(
            parse(
                "Executed 1 test, with 0 failures\nExecuted 0 tests, with 0 failures",
                0
            )
            .unwrap()
            .0
        );
    }

    #[tokio::test]
    async fn rejects_dirty_submodules_even_if_config_hides_them() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let git = async |args: &[&str]| {
            let options = [
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.com",
                "-c",
                "commit.gpgsign=false",
                "-c",
                "protocol.file.allow=always",
            ];
            cli::run_in("git", options.iter().chain(args), GIT_TIMEOUT, Some(root))
                .await
                .unwrap();
        };
        git(&["init", "-q", "child"]).await;
        fs::write(root.join("child/file"), "original").unwrap();
        git(&["-C", "child", "add", "file"]).await;
        git(&["-C", "child", "commit", "-qm", "original"]).await;
        git(&["init", "-q", "parent"]).await;
        git(&["-C", "parent", "submodule", "add", "-q", "../child", "sub"]).await;
        git(&["-C", "parent", "commit", "-qm", "parent"]).await;
        git(&["-C", "parent", "config", "submodule.sub.ignore", "all"]).await;
        let repo = root.join("parent");
        candidate(&repo).await.unwrap();
        for path in ["sub/untracked", "sub/file"] {
            fs::write(repo.join(path), "edited").unwrap();
            assert!(candidate(&repo)
                .await
                .unwrap_err()
                .to_string()
                .contains("dirty submodule"));
            if path == "sub/untracked" {
                fs::remove_file(repo.join(path)).unwrap();
            }
        }
    }

    #[test]
    fn needs_an_executed_test_and_consistent_exit_status() {
        assert!(parse("done", 0).is_err());
        assert!(parse("Test run with 0 tests passed after 0.01 seconds", 0).is_err());
        let quiet =
            "􀟈  Test run started.\n􁁛  Test run with 1 test in 0 suites passed after 0.001 seconds.";
        assert!(parse(quiet, 0)
            .unwrap_err()
            .to_string()
            .contains("without -q"));
        assert!(parse(&format!("Test old() passed after 0.1 seconds.\n{quiet}"), 0).is_err());
        assert!(parse("Test run with 8 tests failed after 0.01 seconds", 65).is_err());
        assert_eq!(
            parse("Executed 1 test, with 2 failures (0 unexpected)", 1).unwrap(),
            (false, "1 test, 2 failures".into())
        );
        assert!(parse("Executed 0 tests, with 2 failures (0 unexpected)", 1).is_err());
        assert!(parse("test result: ok. 0 passed; 0 failed;", 0).is_err());
        assert!(parse("Executed 0 tests, with 0 failures", 0).is_err());
        assert!(parse("Executed 8 tests, with 1 failure", 0).is_err());
        assert!(parse("test result: ok. 2 passed; 0 failed;", 1).is_err());
        assert!(parse("Executed 1 test, with 0 failures", 0).unwrap().0);
        assert!(!parse("Executed 4 tests, with 1 failure", 65).unwrap().0);
    }
}
