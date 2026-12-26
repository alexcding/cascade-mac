//! One agent process and the ACP connection over its pipes. What the agent says comes out of one
//! channel in the order it said it, what it asks among its updates.
//!
//! Messages stay JSON here, as the other adapters read them: an update of a kind this version does
//! not know is then one more to pass over, never a connection that fails.

use std::{future::Future, io, pin::Pin, sync::Arc, time::{Duration, SystemTime}};

use agent_client_protocol::{
    v1::{ConnectionTo, Responder},
    Agent, ByteStreams, Client, Error, UntypedMessage,
};
use serde_json::{json, Value};
use tokio::{
    io::AsyncReadExt,
    sync::{mpsc, oneshot},
    task::JoinHandle,
    time::timeout,
};
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

use crate::provider::process::{group_leaders_under, terminate_group, SpawnSpec, Spawner};

/// How long an answer to anything but a prompt may take.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
/// How long what a process wrote before it ended is still read, and how long one told to go may take.
const DRAIN: Duration = Duration::from_millis(250);
const EXIT: Duration = Duration::from_secs(4);
/// How long an agent that closed its pipe may take to be gone.
const LAST_WORDS: Duration = Duration::from_secs(2);
const STDERR_KEPT: usize = 4_000;

pub enum AcpIncoming {
    /// `session/update`'s params.
    Update(Value),
    /// `session/request_permission`: the agent waits until `responder` is answered.
    Permission { params: Value, responder: Responder<Value> },
    /// `elicitation/create`, which waits likewise.
    Question { params: Value, responder: Responder<Value> },
    /// The last there is: why the connection ended.
    Closed(String),
}

pub type Answer = Pin<Box<dyn Future<Output = Result<Value, Error>> + Send>>;

pub struct AcpConnection {
    cx: ConnectionTo<Agent>,
    pub incoming: mpsc::UnboundedReceiver<AcpIncoming>,
    /// Until it is told to end.
    close: Option<oneshot::Sender<()>>,
    ended: JoinHandle<()>,
    pid: Option<libc::pid_t>,
}

impl AcpConnection {
    pub async fn open(spawner: Arc<dyn Spawner>, spec: &SpawnSpec) -> io::Result<Self> {
        let mut child = spawner.spawn(spec)?;
        let pid = child.pid;
        let (tell, incoming) = mpsc::unbounded_channel();
        let (updates, requests) = (tell.clone(), tell.clone());
        let (ready, connected) = oneshot::channel();
        let (close, closing) = oneshot::channel::<()>();
        let pipes = ByteStreams::new(child.stdin.compat_write(), child.stdout.compat());
        let connection = Client
            .v1()
            .on_receive_notification(
                async move |message: UntypedMessage, _cx| {
                    if message.method == "session/update" {
                        let _ = updates.send(AcpIncoming::Update(message.params));
                    }
                    Ok(())
                },
                agent_client_protocol::on_receive_notification!(),
            )
            .on_receive_request(
                async move |message: UntypedMessage, responder: Responder<Value>, _cx| {
                    let params = message.params;
                    let _ = requests.send(match message.method.as_str() {
                        "session/request_permission" => AcpIncoming::Permission { params, responder },
                        "elicitation/create" => AcpIncoming::Question { params, responder },
                        // Files and terminals: capabilities this client does not declare.
                        _ => return responder.respond_with_error(Error::method_not_found()),
                    });
                    Ok(())
                },
                agent_client_protocol::on_receive_request!(),
            )
            .connect_with(pipes, async move |cx: ConnectionTo<Agent>| {
                let _ = ready.send(cx);
                let _ = closing.await;
                Ok(())
            });
        let errors = child.stderr.take().map(|mut stderr| {
            tokio::spawn(async move {
                let (mut kept, mut buffer) = (Vec::new(), [0; 4096]);
                while let Ok(read @ 1..) = stderr.read(&mut buffer).await {
                    kept.extend_from_slice(&buffer[..read]);
                    let over = kept.len().saturating_sub(STDERR_KEPT);
                    kept.drain(..over);
                }
                String::from_utf8_lossy(&kept).into_owned()
            })
        });
        let ended = tokio::spawn(async move {
            let mut connection = Box::pin(connection);
            let mut exited = child.exited;
            let gone = tokio::select! {
                _ = &mut connection => false,
                _ = &mut exited => {
                    let _ = timeout(DRAIN, &mut connection).await;
                    true
                }
            };
            (child.terminate)();
            if !gone && timeout(EXIT, exited).await.is_err() {
                tracing::error!("an ACP agent did not exit after it was told to");
            }
            let said = match errors {
                Some(errors) => timeout(DRAIN, errors).await.ok().and_then(Result::ok).unwrap_or_default(),
                None => String::new(),
            };
            let last = said.lines().map(str::trim).rfind(|line| !line.is_empty()).unwrap_or("it ended without a word");
            let _ = tell.send(AcpIncoming::Closed(last.to_owned()));
        });
        // Dropped unanswered when the connection ends first, which is then the next thing heard.
        let cx = connected.await.map_err(|_| io::Error::other("the agent ended before it could be spoken to"))?;
        Ok(Self { cx, incoming, close: Some(close), ended, pid })
    }

    /// Sends a request now; the answer may be waited for beside everything else.
    pub fn send(&self, method: &str, params: Value) -> Answer {
        match UntypedMessage::new(method, params) {
            Ok(message) => Box::pin(self.cx.send_request(message).block_task()),
            Err(error) => Box::pin(async move { Err(error) }),
        }
    }

    pub async fn request(&self, method: &str, params: Value) -> Result<Value, Error> {
        let late = || Error::internal_error().data(json!({ "details": format!("{method} was not answered in time.") }));
        timeout(REQUEST_TIMEOUT, self.send(method, params)).await.unwrap_or_else(|_| Err(late()))
    }

    pub fn notify(&self, method: &str, params: Value) -> Result<(), Error> {
        self.cx.send_notification(UntypedMessage::new(method, params)?)
    }

    /// When the commands and servers that run under the agent were started. `None` when it cannot be told.
    pub fn runs(&self) -> Option<Vec<SystemTime>> {
        let found = self.pid.map_or_else(|| Some(Vec::new()), group_leaders_under)?;
        // Codex's own, from its first command on.
        Some(found.into_iter().filter(|leader| !leader.name.starts_with("codex-code-mode")).map(|leader| leader.started).collect())
    }

    /// Why the agent is gone, once a request has failed because it is: that failure says only that
    /// the pipe closed, and may be heard first.
    pub async fn last_words(&mut self) -> String {
        let closed = async {
            loop {
                match self.incoming.recv().await {
                    Some(AcpIncoming::Closed(why)) => return why,
                    Some(_) => {}
                    None => return "the connection ended".into(),
                }
            }
        };
        timeout(LAST_WORDS, closed).await.unwrap_or_else(|_| "it closed the connection".into())
    }

    /// Ends the commands the agent started since `began`: each leads a group of its own, which the agent's end does
    /// not reach. For a turn the agent did not stop when told; what it left running before is not that turn's.
    pub fn end_commands(&self, began: SystemTime) {
        let found = self.pid.and_then(group_leaders_under).unwrap_or_default();
        found.iter().filter(|leader| leader.started >= began).for_each(|leader| terminate_group(leader.pid));
    }

    /// Ends the agent, and returns once it is gone: its conversation may be opened by another process then.
    pub async fn stop(&mut self) {
        if let Some(close) = self.close.take() {
            let _ = close.send(());
            let _ = (&mut self.ended).await;
        }
    }
}

/// Whether a request failed because the agent is gone, rather than by the agent's answer.
pub fn is_gone(error: &Error) -> bool {
    agent_client_protocol::is_incoming_transport_closed(error) || agent_client_protocol::is_connection_terminated(error)
}

/// An error as a person can read it: adapters put the cause in `data.details`.
pub fn describe(error: &Error) -> String {
    let data = error.data.as_ref();
    ["details", "message"]
        .iter()
        .find_map(|key| data?.get(*key)?.as_str())
        .or_else(|| data?.as_str())
        .unwrap_or(&error.message)
        .to_owned()
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use crate::provider::process::ProcessSpawner;

    /// The end of the agent does not reach its commands: those of a turn it did not stop are ended before it, and
    /// one it left running earlier, as a server is, stays.
    #[tokio::test]
    async fn the_commands_of_a_turn_not_stopped_are_ended_and_older_ones_stay() {
        let folder = tempfile::tempdir().unwrap();
        let script = "set -m; sleep 60 & echo $! > older; until [ -e go ]; do sleep 0.02; done; sleep 60 & echo $! > newer; cat > /dev/null".into();
        let spec = SpawnSpec { program: "/bin/bash".into(), args: vec!["-c".into(), script], cwd: Some(folder.path().into()), ..SpawnSpec::default() };
        let mut agent = AcpConnection::open(Arc::new(ProcessSpawner), &spec).await.unwrap();
        let told = async |name: &str| loop {
            if let Ok(pid) = std::fs::read_to_string(folder.path().join(name)).unwrap_or_default().trim().parse::<libc::pid_t>() {
                break pid;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        };
        let older = told("older").await;
        let began = SystemTime::now();
        std::fs::write(folder.path().join("go"), "").unwrap();
        let newer = told("newer").await;
        // SAFETY: signal 0 only asks whether the process exists.
        let alive = |pid| unsafe { libc::kill(pid, 0) == 0 };
        let both = (alive(older), alive(newer));
        agent.end_commands(began);
        agent.stop().await;
        for _ in 0..200 {
            if !alive(newer) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let after = (alive(older), alive(newer));
        terminate_group(older);
        assert_eq!((both, after), ((true, true), (true, false)));
    }
}
