//! Client pairing shared by the Mac and iOS. No access to the database or listener.

use std::{collections::HashMap, sync::{Arc, Mutex}, time::Duration};

use anyhow::{anyhow, bail, Context, Result};
use hyper::{Method, StatusCode};
use ring::hmac;
use serde::Serialize;
use serde_json::{json, Value};
use spake2::{Ed25519Group, Identity as Side, Password, Spake2};

use super::{client, identity};

/// The most the client's whole pairing may take: before it, the other end is anyone.
pub(super) const DEADLINE: Duration = Duration::from_secs(30);
pub(super) const CLIENT: &[u8] = b"cascade-client";
pub(super) const HOST: &[u8] = b"cascade-host";

/// What both sides' proofs cover: both SPAKE2 messages, in order.
#[derive(Clone)]
pub(super) struct Transcript {
    pub(super) from_client: Vec<u8>,
    pub(super) from_host: Vec<u8>,
}

/// What a proof signs: who is proving, the transcript and the fingerprint, each length-prefixed.
fn proven(side: &[u8], transcript: &Transcript, fingerprint: &str) -> Vec<u8> {
    let mut message = Vec::new();
    for part in [side, &transcript.from_client, &transcript.from_host, fingerprint.as_bytes()] {
        message.extend_from_slice(&(part.len() as u64).to_be_bytes());
        message.extend_from_slice(part);
    }
    message
}

/// HMAC-SHA256 of `proven`, keyed by the SPAKE2 key, hex.
pub(super) fn proof(key: &[u8], side: &[u8], transcript: &Transcript, fingerprint: &str) -> String {
    let tag = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), &proven(side, transcript, fingerprint));
    identity::hex(tag.as_ref())
}

/// Checks a presented proof in constant time.
pub(super) fn verify(key: &[u8], side: &[u8], transcript: &Transcript, fingerprint: &str, presented: &str) -> bool {
    let Some(presented) = identity::unhex(presented) else { return false };
    hmac::verify(&hmac::Key::new(hmac::HMAC_SHA256, key), &proven(side, transcript, fingerprint), &presented).is_ok()
}

/// The exchange itself: the peer it paired with, and the token the peer gave. `held` is the token
/// held for each Mac paired before, by its fingerprint.
pub(super) async fn exchange(address: &str, code: &str, label: &str, held: &HashMap<String, String>) -> Result<(Peer, String)> {
    let code = code.trim();
    if code.len() != 6 || !code.chars().all(|c| c.is_ascii_digit()) {
        bail!("the code is six digits");
    }
    let (spake, from_client) =
        Spake2::<Ed25519Group>::start_a(&Password::new(code.as_bytes()), &Side::new(CLIENT), &Side::new(HOST));
    let seen = Arc::new(Mutex::new(None));
    let (status, started) = client::request(
        address,
        identity::observing_client_config(seen.clone())?,
        Method::POST,
        "/pair/start",
        None,
        Some(&json!({ "message": identity::hex(&from_client), "label": label })),
        client::PAIRING_BODY,
    )
    .await?;
    check(status, &started)?;
    let fingerprint = lock_seen(&seen).context("no certificate from the other Mac")?;
    let from_host = started["message"].as_str().and_then(identity::unhex).ok_or_else(|| anyhow!("a bad answer from the other Mac"))?;
    let session = started["session"].as_str().unwrap_or_default();
    let key = spake.finish(&from_host).map_err(|_| anyhow!("a bad answer from the other Mac"))?;
    let transcript = Transcript { from_client, from_host };

    let mine = proof(&key, CLIENT, &transcript, &fingerprint);
    let (status, finished) = client::request(
        address,
        identity::pinned_client_config(&fingerprint)?,
        Method::POST,
        "/pair/finish",
        None,
        // Over a connection pinned to the certificate the old token was given by.
        Some(&json!({ "session": session, "proof": mine, "replaces": held.get(&fingerprint) })),
        client::PAIRING_BODY,
    )
    .await?;
    check(status, &finished)?;
    if !verify(&key, HOST, &transcript, &fingerprint, finished["proof"].as_str().unwrap_or_default()) {
        bail!("the other Mac could not prove it has the code");
    }
    let Some(token) = finished["token"].as_str() else {
        bail!("a bad answer from the other Mac");
    };
    // Known by its certificate, which lasts across its restarts; a new one is a new pairing.
    let peer = Peer {
        id: fingerprint,
        name: finished["name"].as_str().unwrap_or("Mac").to_owned(),
        addresses: vec![address.to_owned()],
    };
    Ok((peer, token.to_owned()))
}

fn lock_seen(seen: &Mutex<Option<String>>) -> Option<String> {
    seen.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).clone()
}

fn check(status: StatusCode, body: &Value) -> Result<()> {
    match status {
        StatusCode::OK => Ok(()),
        StatusCode::FORBIDDEN => bail!("wrong code"),
        StatusCode::NOT_FOUND => bail!("the other Mac is not pairing; open Pair a Mac there"),
        _ => bail!("the other Mac answered {status}: {}", body["error"].as_str().unwrap_or_default()),
    }
}

/// A Mac this one paired with, as it is kept; the token is read only to make a request.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Peer {
    /// SHA-256 of the other Mac's certificate: what every connection to it pins, and what it is
    /// known by, since it lasts across its restarts. Its Bonjour TXT `id` is the same.
    pub id: String,
    pub name: String,
    /// `host:port`s it was reached at, the latest first.
    pub addresses: Vec<String>,
}
