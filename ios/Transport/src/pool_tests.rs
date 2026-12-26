use super::{client, delta, identity, pool, Mac};
use serde_json::{json, Value};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;

#[tokio::test]
async fn reused_socket_sends_current_token_and_reconnects_when_closed() {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut mac = Mac {
        address: listener.local_addr().unwrap().to_string(),
        id: host.fingerprint(),
        token: "first".into(),
    };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let server = async {
        for count in [2, 1] {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(acceptor.accept(tcp).await.unwrap());
            for i in 0..count {
                let mut headers = String::new();
                while !headers.ends_with("\r\n\r\n") {
                    assert!(stream.read_line(&mut headers).await.unwrap() > 0);
                }
                let token = if i == 0 && count == 2 {
                    "first"
                } else {
                    "second"
                };
                assert!(headers
                    .to_lowercase()
                    .contains(&format!("authorization: bearer {token}\r\n")));
                let close = if i + 1 == count {
                    "Connection: close\r\n"
                } else {
                    ""
                };
                stream
                    .get_mut()
                    .write_all(
                        format!("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n{close}\r\n{{}}")
                            .as_bytes(),
                    )
                    .await
                    .unwrap();
            }
        }
    };
    let client = async {
        mac.get("/api/projects").await.unwrap();
        mac.token = "second".into();
        mac.get("/api/tasks").await.unwrap();
        mac.get("/api/session-status").await.unwrap();
        let kept = pool::idle;
        assert!(kept(&mac.id));
        assert_eq!(pool::brief(&mac.id), Some(false), "an older Cascade");
        pool::clear(Some("different"));
        assert!(kept(&mac.id));
        pool::clear(Some(&mac.id));
        assert!(!kept(&mac.id));
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(server, client)
    })
    .await
    .unwrap();
}

/// A read held by a Mac whose connection is lost is asked again at once, and a command never is.
#[tokio::test]
async fn a_read_is_asked_again_when_its_connection_is_lost() {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac { address: listener.local_addr().unwrap().to_string(), id: host.fingerprint(), token: "t".into() };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let server = async {
        let mut asked = Vec::new();
        for answers in [false, true, false] {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(acceptor.accept(tcp).await.unwrap());
            let mut headers = String::new();
            while !headers.ends_with("\r\n\r\n") {
                assert!(stream.read_line(&mut headers).await.unwrap() > 0);
            }
            asked.push(headers.lines().next().unwrap().to_owned());
            if answers {
                stream.get_mut().write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").await.unwrap();
            }
        }
        let more = tokio::time::timeout(Duration::from_millis(300), listener.accept()).await;
        assert!(more.is_err(), "the command was sent once");
        asked
    };
    let client = async {
        mac.get("/api/tasks").await.unwrap();
        pool::clear(Some(&mac.id));
        mac.request(hyper::Method::POST, "/api/session-command", None).await.unwrap_err();
    };
    let (asked, ()) = tokio::time::timeout(Duration::from_secs(5), async { tokio::join!(server, client) }).await.unwrap();
    assert_eq!(asked, ["GET /api/tasks HTTP/1.1", "GET /api/tasks HTTP/1.1", "POST /api/session-command HTTP/1.1"]);
}

/// A Mac that answers each connection's requests with the next of `script`, as they are, and closes it; what it was
/// asked, headers and all. None of the client's connections may be left over.
async fn scripted(script: Vec<Vec<Vec<u8>>>, client: impl AsyncFnOnce(Mac)) -> Vec<String> {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac { address: listener.local_addr().unwrap().to_string(), id: host.fingerprint(), token: "t".into() };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let server = async {
        let mut asked = Vec::new();
        for answers in script {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(acceptor.accept(tcp).await.unwrap());
            for answer in answers {
                let mut headers = String::new();
                while !headers.ends_with("\r\n\r\n") {
                    assert!(stream.read_line(&mut headers).await.unwrap() > 0);
                }
                asked.push(headers);
                stream.get_mut().write_all(&answer).await.unwrap();
            }
            let _ = stream.get_mut().shutdown().await;
        }
        assert!(tokio::time::timeout(Duration::from_millis(300), listener.accept()).await.is_err(), "asked once more");
        asked
    };
    tokio::time::timeout(Duration::from_secs(10), async { tokio::join!(server, client(mac)).0 }).await.unwrap()
}

fn answer(headers: &str, body: &[u8]) -> Vec<u8> {
    [format!("HTTP/1.1 200 OK\r\n{headers}Content-Length: {}\r\n\r\n", body.len()).as_bytes(), body].concat()
}

fn told(body: &[u8]) -> Vec<u8> {
    answer(&format!("{}: {}\r\n", delta::WHOLE, delta::hash(body)), body)
}

fn long(last: &str) -> Vec<u8> {
    json!({ "lines": (0..400).map(|at| format!("line {at}")).collect::<Vec<_>>(), "last": last }).to_string().into_bytes()
}

#[tokio::test]
async fn a_read_lost_halfway_through_its_answer_is_asked_again() {
    let half = |body: &[u8]| { let whole = told(body); whole[..whole.len() - 1000].to_vec() };
    let asked = scripted(vec![vec![half(&long("one"))], vec![told(&long("one"))], vec![half(&long("two"))]], async |mac| {
        assert_eq!(mac.get("/api/tasks").await.unwrap()["last"], "one");
        pool::clear(Some(&mac.id));
        // Done or not, a command is not sent twice.
        mac.request(hyper::Method::POST, "/api/session-command", None).await.unwrap_err();
    })
    .await;
    assert_eq!(asked.len(), 3);
}

#[tokio::test]
async fn a_change_that_does_not_add_up_is_asked_for_whole() {
    let (one, two) = (long("one"), long("two"));
    let changes = |whole: &[u8], changes: &[u8]| answer(&format!("{}: {}\r\n{}: 1\r\n", delta::WHOLE, delta::hash(whole), delta::DELTA), changes);
    let good = delta::encode(&one, &two).unwrap();
    let (asked_one, asked_two) = (delta::hash(&one), delta::hash(&two));
    let script = vec![vec![told(&one), changes(&two, &good), changes(&one, b"not a change"), told(&one)]];
    let asked = scripted(script, async |mac| {
        for last in ["one", "two", "one"] {
            assert_eq!(mac.get("/api/tasks").await.unwrap()["last"], last);
        }
    })
    .await;
    let have: Vec<_> = asked.iter().map(|headers| headers.lines().find_map(|line| line.strip_prefix("x-cascade-have: ")).unwrap()).collect();
    assert_eq!(have, [delta::NONE, &asked_one, &asked_two, delta::NONE]);
}

#[tokio::test]
async fn only_an_older_mac_is_asked_for_a_conversation_at_a_pace() {
    const PATH: &str = "/api/session-transcript?task=one&since=1&wait=10";
    for (old, pause) in [(true, 2), (false, 0)] {
        let body = long("one");
        let reply = if old { answer("", &body) } else { told(&body) };
        scripted(vec![vec![reply.clone(), reply]], async |mac| {
            let first = std::time::Instant::now();
            mac.get(PATH).await.unwrap();
            assert!(first.elapsed() < Duration::from_secs(1), "not known yet: asked at once");
            let second = std::time::Instant::now();
            mac.get(PATH).await.unwrap();
            assert_eq!(second.elapsed().as_secs(), pause, "older: {old}");
        })
        .await;
    }
}

#[tokio::test]
async fn events_come_whole_and_in_order_until_the_stream_is_lost() {
    const HEAD: &str = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n";
    let events = format!("{HEAD}data: {{\"type\":\"tasks\"}}\n\n: still here\n\ndata: not json\n\ndata: {{\"type\":\"sync\"}}\n\ndata: {{\"type\":\"cut");
    scripted(vec![vec![events.into_bytes()]], async |mac| {
        let mut events = client::Events::new(mac.open(hyper::Method::GET, "/api/stream", None).await.unwrap());
        assert_eq!(events.next().await.unwrap()["type"], "tasks");
        assert_eq!(events.next().await.unwrap(), Value::Null, "one that cannot be read is told of");
        assert_eq!(events.next().await.unwrap()["type"], "sync");
        events.next().await.unwrap_err();
    })
    .await;
}

#[tokio::test]
async fn a_silent_stream_is_given_up() {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac { address: listener.local_addr().unwrap().to_string(), id: host.fingerprint(), token: "t".into() };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let silent = async {
        let mut stream = acceptor.accept(listener.accept().await.unwrap().0).await.unwrap();
        stream.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
        std::future::pending::<()>().await
    };
    let following = async {
        let mut events = client::Events::new(mac.open(hyper::Method::GET, "/api/stream", None).await.unwrap());
        // Dropped and asked again: the wait is counted from the last word, not from the last look.
        for _ in 0..3 {
            let _ = tokio::time::timeout(Duration::from_millis(500), events.next()).await;
        }
        let since = std::time::Instant::now();
        assert_eq!(events.next().await.unwrap_err().to_string(), "the Mac stopped answering");
        assert!(since.elapsed() < Duration::from_secs(1), "{:?}", since.elapsed());
    };
    tokio::select! { _ = silent => {}, done = tokio::time::timeout(Duration::from_secs(6), following) => done.unwrap() }
}

#[test]
fn the_address_that_last_answered_has_a_second_to_itself() {
    let known = ["a", "b", "c"].map(String::from);
    let at = |best: Option<&String>| pool::ways(&known, best).into_iter().map(|(at, way)| (at.as_millis() as u64, way)).collect::<Vec<_>>();
    let expected = |ways: [(u64, &str); 3]| ways.map(|(at, way)| (at, way.to_owned())).to_vec();
    assert_eq!(at(Some(&known[1])), expected([(0, "b"), (1000, "a"), (1150, "c")]));
    assert_eq!(at(None), expected([(0, "a"), (150, "b"), (300, "c")]));
    assert_eq!(at(Some(&"gone".to_owned())), at(None));
}

#[tokio::test]
async fn a_command_that_never_left_goes_over_another_connection() {
    let asked = scripted(vec![vec![told(&long("one"))], vec![answer("", b"{}")]], async |mac| {
        mac.get("/api/tasks").await.unwrap();
        // The Mac closed the connection kept from it meanwhile.
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(pool::idle(&mac.id));
        mac.request(hyper::Method::POST, "/api/session-command", None).await.unwrap();
    })
    .await;
    assert_eq!(asked.iter().filter(|headers| headers.starts_with("POST")).count(), 1);
}

#[tokio::test]
async fn a_slow_answer_over_a_kept_connection_is_not_asked_for_again() {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac { address: listener.local_addr().unwrap().to_string(), id: host.fingerprint(), token: "t".into() };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let server = async {
        let mut stream = BufReader::new(acceptor.accept(listener.accept().await.unwrap().0).await.unwrap());
        for slow in [false, true] {
            let mut headers = String::new();
            while !headers.ends_with("\r\n\r\n") {
                stream.read_line(&mut headers).await.unwrap();
            }
            let all = told(&long("one"));
            // Longer in all than a connection may be silent, and never silent that long.
            for piece in all.chunks(if slow { all.len() / 4 + 1 } else { all.len() }) {
                if slow {
                    tokio::time::sleep(Duration::from_millis(800)).await;
                }
                stream.get_mut().write_all(piece).await.unwrap();
                stream.get_mut().flush().await.unwrap();
            }
        }
        let _ = listener.accept().await;
        panic!("asked again");
    };
    let reading = async {
        mac.get("/api/tasks").await.unwrap();
        mac.get("/api/tasks").await.unwrap();
    };
    tokio::select! { _ = server => {}, _ = reading => {} }
}

#[tokio::test]
async fn a_kept_connection_that_died_unnoticed_does_not_hold_a_read_up() {
    let host = identity::Identity::generate(None).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mac = Mac { address: listener.local_addr().unwrap().to_string(), id: host.fingerprint(), token: "t".into() };
    let acceptor = TlsAcceptor::from(std::sync::Arc::new(host.server_config().unwrap()));
    let server = async {
        let mut open = Vec::new();
        loop {
            let mut stream = BufReader::new(acceptor.accept(listener.accept().await.unwrap().0).await.unwrap());
            let mut headers = String::new();
            while !headers.ends_with("\r\n\r\n") {
                stream.read_line(&mut headers).await.unwrap();
            }
            stream.get_mut().write_all(&told(&long("one"))).await.unwrap();
            // Open, and never heard from again.
            open.push(stream);
        }
    };
    let reading = async {
        mac.get("/api/tasks").await.unwrap();
        let since = std::time::Instant::now();
        mac.get("/api/tasks").await.unwrap();
        assert!(since.elapsed() < Duration::from_secs(3), "{:?}", since.elapsed());
    };
    tokio::select! { _ = server => {}, _ = reading => {} }
}
