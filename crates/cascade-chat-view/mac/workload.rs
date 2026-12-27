//! Shared by the two native benchmark binaries. Each defines its own Message type.
use super::Message;
use std::time::{Duration, Instant};

const REPLY: &str = "Here is **a detailed answer** with `inline code`, a [link](https://alma.now) and more prose so the paragraph wraps across several lines in the chat column.\n\n1. First item with some words\n2. Second item\n3. Third item\n\n| Name | Value |\n|---|---|\n| alpha | 1 |\n| beta | 2 |\n\n```go\nfunc main() {\n\tfor i := 0; i < 10; i++ {\n\t\tfmt.Println(i)\n\t}\n}\n```\n\nAnd a closing paragraph.";

pub fn msgs(turns: usize, live: bool) -> Vec<Message> {
    let mut m: Vec<Message> = (0..turns)
        .flat_map(|i| {
            [
                Message {
                    user: true,
                    text: format!("Question number {i} about something?"),
                },
                Message {
                    user: false,
                    text: REPLY.into(),
                },
            ]
        })
        .collect();
    if live {
        m.push(Message {
            user: true,
            text: "Stream please".into(),
        });
        m.push(Message {
            user: false,
            text: String::new(),
        })
    }
    m
}

pub fn switched(i: usize) -> Vec<Message> {
    let mut m = msgs(30, false);
    // Change visible text so the framework cannot skip the paint as identical.
    m.last_mut()
        .unwrap()
        .text
        .push_str(&format!(" Thread {i}."));
    m
}

pub const STEPS: usize = 600;
pub fn delta(i: usize) -> f32 {
    if (i / 150) % 2 == 1 { -40. } else { 40. }
}

pub const INTERVAL: Duration = Duration::from_millis(30);
pub fn chunks() -> Vec<String> {
    let source = format!("{REPLY}\n\n").repeat(4);
    let mut words = source.split_inclusive(' ').cycle();
    (0..200).map(|_| words.by_ref().take(2).collect()).collect()
}
fn cpu() -> f64 {
    unsafe {
        let mut r: libc::rusage = std::mem::zeroed();
        assert_eq!(libc::getrusage(libc::RUSAGE_SELF, &mut r), 0);
        (r.ru_utime.tv_sec + r.ru_stime.tv_sec) as f64 * 1e3
            + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) as f64 / 1e3
    }
}
pub fn mem(n: &str) {
    unsafe {
        let mut r: libc::rusage_info_v4 = std::mem::zeroed();
        assert_eq!(
            libc::proc_pid_rusage(libc::getpid(), 4, &mut r as *mut _ as *mut _),
            0
        );
        println!(
            "mem {n} {} MiB (peak {} MiB, resident {} MiB)",
            r.ri_phys_footprint >> 20,
            r.ri_lifetime_max_phys_footprint >> 20,
            r.ri_resident_size >> 20
        )
    }
}
fn gaps(n: &str, v: &[Instant]) {
    let mut g: Vec<f64> = v
        .windows(2)
        .map(|w| (w[1] - w[0]).as_secs_f64() * 1e3)
        .collect();
    if g.len() < 5 {
        println!("   {n}: {}", v.len());
        return;
    }
    g.sort_by(f64::total_cmp);
    println!(
        "   {n}: {} p50 {:.1} p95 {:.1} max {:.1} over20 {} over34 {}",
        v.len(),
        g[g.len() / 2],
        g[g.len() * 95 / 100],
        g[g.len() - 1],
        g.iter().filter(|x| **x > 20.).count(),
        g.iter().filter(|x| **x > 34.).count()
    );
}
pub struct Phase {
    c: f64,
    t: Instant,
}

impl Phase {
    pub fn start() -> Self {
        Self {
            c: cpu(),
            t: Instant::now(),
        }
    }
    pub fn end(self, n: &str, ticks: &[Instant], paints: &[Instant]) {
        let w = self.t.elapsed().as_secs_f64() * 1e3;
        let d = cpu() - self.c;
        println!(
            "{n} wall {:.2}s cpu {:.0}% of a core ({d:.0} ms)",
            w / 1e3,
            100. * d / w
        );
        if !ticks.is_empty() {
            gaps("ticks", ticks);
        }
        gaps("paints", paints);
    }
}
