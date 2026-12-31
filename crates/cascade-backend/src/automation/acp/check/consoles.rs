//! Recognize complete runner summaries. Never infer success from a command
//! name, individual progress lines, a build, or an exit code alone.
use std::{collections::HashSet, sync::LazyLock};

use anyhow::{ensure, Context, Result};
use regex::Regex;

fn number(value: &str) -> Result<u64> {
    Ok(value.parse::<u32>()?.into())
}

pub(super) fn counts(log: &str) -> Result<(u64, u64)> {
    static UNIT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?m)^Ran (\d+) tests? in \d+(?:\.\d+)?s\r?\n\r?\n(OK|FAILED)(?: \(([a-z =,0-9]+)\))?\r?$").unwrap()
    });
    static PYTEST: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?m)^(?:=+ )?(\d+ (?:subtests )?[a-z]+(?:, \d+ (?:subtests )?[a-z]+)*) in \d+\.\d+s(?: \([\d:]+\))?(?: =+)?\r?$",
        )
        .unwrap()
    });
    static NODE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"(?m)^[#ℹ] tests (\d+)\r?\n[#ℹ] suites \d+\r?\n",
            r"[#ℹ] pass (\d+)\r?\n[#ℹ] fail (\d+)\r?\n[#ℹ] cancelled (\d+)\r?\n",
            r"[#ℹ] skipped (\d+)\r?\n[#ℹ] todo (\d+)\r?$"
        ))
        .unwrap()
    });
    static MINITEST: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?m)^(\d+) runs?, \d+ assertions?, (\d+) failures?, (\d+) errors?, (\d+) skips?\r?$",
        )
        .unwrap()
    });

    let (mut total, mut failures) = (0, 0);
    for report in UNIT.captures_iter(log) {
        let mut ran = number(&report[1])?;
        let mut failed = 0;
        let mut seen = HashSet::new();
        if let Some(stats) = report.get(3) {
            for field in stats.as_str().split(", ") {
                let (key, count) = field.split_once('=').context("Invalid unittest results.")?;
                ensure!(seen.insert(key), "Duplicate unittest count.");
                match key {
                    // A skipped subtest or class counts here but not in "Ran N", so there can
                    // be more of these than tests. Never less than none completed.
                    "skipped" | "expected failures" => ran = ran.saturating_sub(number(count)?),
                    "errors" | "failures" | "unexpected successes" => failed += number(count)?,
                    _ => anyhow::bail!("Unknown unittest count."),
                }
            }
        }
        ensure!(
            (&report[2] == "OK") == (failed == 0),
            "Inconsistent unittest results."
        );
        total += ran;
        failures += failed;
    }

    'summary: for report in PYTEST.captures_iter(log) {
        let (mut passed, mut failed, mut subtests) = (0, 0, 0);
        let mut seen = HashSet::new();
        for field in report[1].split(", ") {
            let (count, kind) = field.split_once(' ').context("Invalid pytest results.")?;
            match kind {
                "passed" => passed = number(count)?,
                "failed" | "error" | "errors" => failed += number(count)?,
                "subtests failed" => subtests = number(count)?,
                "subtests passed" | "subtests skipped" => {}
                "warning" | "warnings" | "skipped" | "xfailed" | "xpassed" | "deselected"
                | "rerun" | "reruns" => {}
                _ => continue 'summary,
            }
            ensure!(seen.insert(kind), "Duplicate pytest count.");
        }
        total += passed + failed;
        // A failed subtest fails its test, which is counted already where pytest says so.
        failures += if failed == 0 { subtests } else { failed };
    }

    for report in NODE.captures_iter(log) {
        let completed = number(&report[2])? + number(&report[3])?;
        let excluded = number(&report[5])? + number(&report[6])?;
        ensure!(
            number(&report[4])? == 0 && completed + excluded == number(&report[1])?,
            "Cancelled or inconsistent Node test results."
        );
        total += completed;
        failures += number(&report[3])?;
    }

    for report in MINITEST.captures_iter(log) {
        let ran = number(&report[1])?
            .checked_sub(number(&report[4])?)
            .context("Invalid Minitest skip count.")?;
        let failed = number(&report[2])? + number(&report[3])?;
        ensure!(failed <= ran, "Inconsistent Minitest results.");
        total += ran;
        failures += failed;
    }
    Ok((total, failures))
}

#[cfg(test)]
mod tests {
    use super::super::parse;

    #[test]
    fn unittest_needs_a_complete_matching_report() {
        let run = "Ran 3 tests in 0.001s\n\n";
        let ok = format!("{run}OK (skipped=1, expected failures=1)");
        assert_eq!(parse(&ok, 0).unwrap(), (true, "1 test, 0 failures".into()));
        let failed = format!("{run}FAILED (failures=1, errors=1, skipped=1)");
        assert_eq!(
            parse(&failed, 1).unwrap(),
            (false, "2 tests, 2 failures".into())
        );
        for suffix in [
            "",
            "OK (skipped=3)",
            "OK (skipped=4)",
            "OK (errors=1)",
            "FAILED",
            "OK (skipped=1, skipped=1)",
        ] {
            assert!(parse(&format!("{run}{suffix}"), 0).is_err());
        }
        assert!(parse(&failed, 0).is_err());
        assert!(parse(&ok, 1).is_err());
        // Skipped subtests outnumber the tests of one report; the other report still counts.
        let subtests = format!("Ran 1 test in 0.001s\n\nOK (skipped=3)\n\n{ok}");
        assert_eq!(parse(&subtests, 0).unwrap().1, "1 test, 0 failures");
    }

    #[test]
    fn pytest_counts_outcomes_but_excludes_skipped_and_collection_only_runs() {
        assert_eq!(
            parse("== 3 passed, 1 skipped, 2 warnings in 1.07s ==", 0)
                .unwrap()
                .1,
            "3 tests, 0 failures"
        );
        assert_eq!(
            parse("1 failed, 2 passed, 1 error in 0.19s", 1).unwrap().1,
            "4 tests, 2 failures"
        );
        assert_eq!(
            parse("== 1 passed, 3 subtests passed in 0.12s ==", 0).unwrap().1,
            "1 test, 0 failures"
        );
        let failed = "1 failed, 2 passed, 1 subtests passed, 2 subtests failed in 0.19s";
        assert_eq!(parse(failed, 1).unwrap().1, "3 tests, 1 failure");
        assert!(parse("1 passed, 1 subtests failed in 0.19s", 0).is_err());
        for log in [
            "1 passing in 0.08s",
            "0 passed in 0.02s",
            "2 skipped, 3 xfailed in 0.01s",
            "2 passed in 0.30s but failed",
        ] {
            assert!(parse(log, 0).is_err());
        }
    }

    #[test]
    fn node_counts_and_minitest_require_execution_and_consistent_totals() {
        let node =
            "# tests 4\n# suites 1\n# pass 2\n# fail 0\n# cancelled 0\n# skipped 1\n# todo 1\n";
        let ruby = "3 runs, 8 assertions, 1 failure, 0 errors, 1 skip";
        assert_eq!(
            parse(&node.replace('#', "ℹ"), 0).unwrap().1,
            "2 tests, 0 failures"
        );
        assert_eq!(
            parse(&format!("{node}{ruby}"), 1).unwrap().1,
            "4 tests, 1 failure"
        );
        for bad in [
            node.replace("cancelled 0", "cancelled 1"),
            node.replace("tests 4", "tests 8"),
            node.replace("pass 2", "pass 0"),
            ruby.replace("1 skip", "3 skips"),
        ] {
            assert!(parse(&bad, 0).is_err());
        }
    }
}
