//! Exercise the real Rust delegate, including WebKit's supplied opener configuration.
//! All pages, redirects and cookies belong to an isolated loopback fixture.
#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
fn main() {
    use cascade_webkit::{Event, fixture};
    use std::{
        io::{BufRead, BufReader, Write},
        net::TcpListener,
        time::{Duration, Instant},
    };

    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", server.local_addr().unwrap());
    std::thread::spawn(move || {
        for stream in server.incoming() {
            let mut stream = stream.unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut reader = BufReader::new(&stream);
            let mut line = String::new();
            if reader.read_line(&mut line).is_err() {
                continue;
            }
            let path = line.split_whitespace().nth(1).unwrap_or("").to_owned();
            let mut session = false;
            for header in reader.lines().map_while(Result::ok) {
                if header.is_empty() {
                    break;
                }
                if header.to_ascii_lowercase().starts_with("cookie:")
                    && header.contains("fixture=signed-in")
                {
                    session = true;
                }
            }
            if path == "/slow" {
                let _ = write!(
                    stream,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=slow.bin\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n"
                );
                std::thread::spawn(move || {
                    for _ in 0..256 {
                        if stream.write_all(&[0; 4096]).is_err() {
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(25));
                    }
                });
                continue;
            }
            let (status, body) = match path.as_str() {
                "/" => (
                    "200 OK",
                    r#"<title>Waiting</title><script>
                    addEventListener("message", event => {
                        if (event.origin === location.origin && event.data === "finished")
                            location.replace("/account");
                    });
                    window.open("/signin", "_blank");
                    </script>"#,
                ),
                "/signin" => (
                    "302 Found\r\nSet-Cookie: fixture=signed-in; HttpOnly; Path=/; SameSite=Lax\r\nLocation: /callback",
                    "",
                ),
                "/callback" if session => (
                    "200 OK",
                    r#"<script>window.opener.postMessage("finished",location.origin); window.close();</script>"#,
                ),
                "/attachment" => (
                    "200 OK\r\nContent-Disposition: attachment; filename=fixture.txt",
                    "Rune download",
                ),
                "/controls" => (
                    "200 OK",
                    r#"<title>Controls</title>
                    <body style="margin:0;height:3000px;background:white">
                    <button style="border:0;position:absolute;top:0;left:0;width:100%;height:90vh;background:teal"
                        onclick="this.style.background='orange';document.title='Tapped'">Test</button>
                    <script>addEventListener('scroll',()=>{if(scrollY>50)document.title='Scrolled';})</script>"#,
                ),
                "/dialogs" => (
                    "200 OK",
                    r#"<script>
                    alert("Demo");
                    if (confirm("Continue?") && prompt("Name","Demo")==="Rune" && !confirm("Cancel?"))
                        document.title="Dialogs complete";
                    </script>"#,
                ),
                "/account" if session => ("200 OK", "<title>Signed in</title>"),
                _ => ("200 OK", "<title>Signed out</title>"),
            };
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
        }
    });
    let profile = fixture::profile();
    let main = profile.page();
    assert!(!main.playing_audio());
    main.mute(true);
    main.mute(false);
    assert!(main.load(&format!("{base}/")));
    let mut popup = None;
    let mut closed = false;
    let deadline = Instant::now() + Duration::from_secs(15);
    while Instant::now() < deadline && !(closed && main.status().1 == "Signed in") {
        profile.step();
        for event in main.events() {
            match event {
                Event::Popup(page) => {
                    assert!(popup.is_none());
                    popup = Some(page);
                }
                Event::Error(error) => panic!("Opener failed. {error}"),
                _ => {}
            }
        }
        if let Some(child) = &popup {
            for event in child.events() {
                match event {
                    Event::Closed => closed = true,
                    Event::Error(error) => panic!("Popup failed. {error}"),
                    _ => {}
                }
            }
        }
    }
    assert!(
        closed,
        "Popup failed to return. Parent {:?}, child {:?}",
        main.status(),
        popup.as_ref().map(|p| p.status())
    );
    assert_eq!(main.status().1, "Signed in");
    drop(popup);
    use cascade_webkit::dialog::{Answer, Kind};
    assert!(main.load(&format!("{base}/dialogs")));
    let mut count = 0;
    let end = Instant::now() + Duration::from_secs(10);
    while Instant::now() < end && main.status().1 != "Dialogs complete" {
        profile.step();
        for e in main.events() {
            if let Event::Dialog(d) = e {
                assert_eq!(d.origin, "127.0.0.1");
                match (count, &d.kind) {
                    (0, Kind::Alert) | (1, Kind::Confirm) => {
                        d.answer(Answer::Accept(String::new()))
                    }
                    (2, Kind::Prompt(default)) if default == "Demo" => {
                        d.answer(Answer::Accept("Rune".into()))
                    }
                    (3, Kind::Confirm) => drop(d),
                    _ => panic!("Unexpected dialog"),
                }
                count += 1;
            }
        }
    }
    assert_eq!(count, 4);
    assert_eq!(main.status().1, "Dialogs complete");
    let folder = tempfile::tempdir().unwrap();
    fixture::download_folder(&main, folder.path());
    std::fs::write(folder.path().join("fixture.txt"), b"existing").unwrap();
    for n in 2..=3 {
        assert!(main.load(&format!("{base}/attachment")));
        let end = Instant::now() + Duration::from_secs(10);
        while Instant::now() < end {
            profile.step();
            for e in main.events() {
                if let Event::Error(error) = e {
                    panic!("download error {error}")
                }
            }
            if main.downloads().len() == n - 1 && main.downloads().iter().all(|d| !d.running()) {
                break;
            }
        }
        let files = main.downloads();
        assert_eq!(files.len(), n - 1);
        let d = files.last().unwrap();
        assert!(d.error.is_none(), "{:?}", d.error);
        assert_eq!(d.path, folder.path().join(format!("fixture {n}.txt")));
        assert_eq!(std::fs::read(&d.path).unwrap(), b"Rune download");
    }
    assert_eq!(
        std::fs::read(folder.path().join("fixture.txt")).unwrap(),
        b"existing"
    );
    main.dismiss_download(1);
    assert_eq!(main.downloads().len(), 1);
    assert!(main.load(&format!("{base}/slow")));
    let end = Instant::now() + Duration::from_secs(8);
    while Instant::now() < end {
        profile.step();
        if main
            .downloads()
            .iter()
            .any(|item| item.fraction().is_some_and(|v| v > 0. && v < 1.))
        {
            break;
        }
    }
    let active = main
        .downloads()
        .iter()
        .find(|d| d.running())
        .expect("active transfer")
        .id;
    main.dismiss_download(active);
    assert!(!main.downloads().iter().any(|d| d.running()));
    drop(main);
    check_controls(&profile, &base);
    for (ctx, expected) in [(&profile, "Signed in"), (&fixture::profile(), "Signed out")] {
        let tab = ctx.page();
        assert!(tab.load(&format!("{base}/account")));
        let end = Instant::now() + Duration::from_secs(10);
        while Instant::now() < end && tab.status().1.is_empty() {
            ctx.step()
        }
        assert_eq!(tab.status().1, expected);
    }
    println!(
        "WebKit popup, cookie redirect, opener, close, dialogs, downloads, progress, cancellation, tab recreation and profile isolation passed."
    );
}

#[cfg(target_os = "macos")]
fn check_controls(ctx: &cascade_webkit::fixture::Profile, base: &str) {
    use cascade_webkit::{Gesture, fixture};
    use std::time::{Duration, Instant};
    let page = ctx.page();
    fixture::resize(&page, 512., 384.);
    assert!(page.load(&format!("{base}/controls")));
    let wait = |name: &str| {
        let end = Instant::now() + Duration::from_secs(8);
        while Instant::now() < end && (page.status().1 != name || page.status().4) {
            ctx.step();
        }
        assert_eq!(page.status().1, name);
    };
    wait("Controls");
    let capture = |old: Option<&str>| {
        let (tx, rx) = std::sync::mpsc::channel();
        page.capture(512, 384, old, move |bytes| {
            tx.send(bytes.and_then(|b| serde_json::from_slice::<serde_json::Value>(b).ok()))
                .unwrap();
        });
        let end = Instant::now() + Duration::from_secs(10);
        loop {
            ctx.step();
            if let Ok(reply) = rx.try_recv() {
                break reply.expect("tab capture failed");
            }
            assert!(Instant::now() < end, "tab capture timed out");
        }
    };
    let doc = page.document().expect("a settled page");
    let first = capture(None);
    assert!(first["packet"].is_string() && first["parameters"].is_array());
    let seen = first["_pixels"].as_str();
    let second = capture(seen);
    assert_eq!(second["unchanged"], true);
    assert!(second.get("packet").is_none());
    let tap = Gesture {
        x: 0.5,
        y: 0.4,
        vertical: None,
        horizontal: None,
        zoom: None,
    };
    assert!(!page.gesture(&doc, Gesture { x: 1., ..tap }));
    assert!(page.gesture(&doc, tap));
    wait("Tapped");
    let changed = capture(seen);
    assert!(changed["packet"].is_string());
    assert_ne!(changed["_pixels"], first["_pixels"]);
    assert!(page.gesture(
        &doc,
        Gesture {
            vertical: Some(0.5),
            ..tap
        }
    ));
    wait("Scrolled");
    assert!(page.gesture(
        &doc,
        Gesture {
            zoom: Some(1.25),
            ..tap
        }
    ));
    assert_ne!(page.document().as_ref(), Some(&doc));
    assert!(!page.gesture(&doc, tap));
    let zoomed = page.document().unwrap();
    assert!(page.gesture(
        &zoomed,
        Gesture {
            zoom: Some(1.1),
            ..tap
        }
    ));
    assert!(!page.restore_remote_zoom(&doc, &zoomed));
    assert!(page.restore_remote_zoom(&doc, &page.document().unwrap()));
    assert_eq!(page.document().as_ref(), Some(&doc));
    assert!(!page.restore_remote_zoom(&doc, &zoomed));
    fixture::resize(&page, 640., 480.);
    assert!(!page.gesture(&doc, tap));
    let old = page.document().unwrap();
    assert!(page.load(&format!("{base}/account")));
    wait("Signed in");
    assert_ne!(page.document().unwrap().id, old.id);
    assert!(!page.gesture(&old, tap));
    println!(
        "WebKit tab snapshot, unchanged-frame suppression, tap, scroll, zoom and stale document checks passed."
    );
}
