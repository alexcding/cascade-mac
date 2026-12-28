//! DNS-SD is a hint about where a Mac can be reached. It never authorizes
//! a connection. The backend still pairs by code and verifies known peers.
use super::*;

#[derive(Debug, PartialEq, Eq, Clone)]
pub struct Nearby {
    pub id: String,
    pub name: String,
    pub address: String,
}

#[derive(Default)]
pub struct Discovery {
    #[cfg(target_os = "macos")]
    browser: Option<cascade_media::nearby::Browser>,
    #[cfg(target_os = "macos")]
    advertised: Option<(String, u16, cascade_media::nearby::Advertisement)>,
    generation: u64,
    tried: HashSet<(String, String)>,
    awake: Option<rune::KeepAwakeGuard>,
}

impl Nearby {
    fn parse(row: &Value) -> Option<Self> {
        let id = field(row, "id");
        let host = field(row, "host").trim_end_matches('.');
        let port = field(row, "port").parse::<u16>().ok().filter(|p| *p != 0)?;
        // Advertisements from Cascade use the Mac's single Bonjour label.
        // An untrusted TXT record must not redirect a reconnect off the LAN.
        let label = host.strip_suffix(".local")?;
        if id.len() != 64
            || !id.bytes().all(|c| c.is_ascii_hexdigit())
            || label.is_empty()
            || label.len() > 63
            || label.starts_with('-')
            || label.ends_with('-')
            || !label
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        {
            return None;
        }
        let name = field(row, "name").trim();
        let name = if name.is_empty() || name.chars().any(char::is_control) {
            host
        } else {
            name
        };
        Some(Self {
            id: id.to_ascii_lowercase(),
            name: name.chars().take(100).collect(),
            address: format!("{host}:{port}"),
        })
    }
}

impl State {
    pub fn follow_host(&mut self) {
        let s = &self.model.settings;
        let wanted = !self.preview
            && self.model.connected
            && s.remote["enabled"] == true
            && self.menu_handle.is_some();
        let d = &mut self.host.discovery;
        if !wanted || !self.model.prefs.keep_awake {
            d.awake = None;
        } else if d.awake.is_none() {
            match rune::KeepAwakeGuard::system("Cascade is reachable from paired devices") {
                Ok(guard) => d.awake = Some(guard),
                Err(error) => self.model.error = trf("Could not keep this Mac awake. %@", &[&error]),
            }
        }
        #[cfg(target_os = "macos")]
        {
            let id = field(&s.remote, "fingerprint");
            let port = s.remote["port"]
                .as_u64()
                .and_then(|v| u16::try_from(v).ok())
                .unwrap_or_default();
            if !wanted || port == 0 || id.is_empty() {
                d.advertised = None;
            } else if !d
                .advertised
                .as_ref()
                .is_some_and(|(key, p, _)| key == id && *p == port)
            {
                d.advertised = None;
                d.advertised = cascade_media::nearby::Advertisement::start(id, port)
                    .map(|a| (id.into(), port, a));
            }
        }
    }
    pub fn follow_discovery(&mut self) {
        if !self.model.in_settings(Section::Remote)
            || !self.visible
            || !self.model.connected
            || self.preview
            || self.menu_handle.is_none()
        {
            let d = &mut self.host.discovery;
            #[cfg(target_os = "macos")]
            {
                d.browser = None;
            }
            d.generation = d.generation.wrapping_add(1);
            d.tried.clear();
            if matches!(
                self.model.settings.pair_target,
                Some(settings::PairTarget::Nearby(_))
            ) {
                self.model.settings.cancel_pair();
            }
            self.model.settings.nearby.clear();
            self.model.settings.discovery_error = false;
            return;
        }
        #[cfg(target_os = "macos")]
        if self.host.discovery.browser.is_none()
            && let Some(handle) = self.menu_handle.clone()
        {
            let d = &mut self.host.discovery;
            d.generation = d.generation.wrapping_add(1);
            let generation = d.generation;
            d.browser = cascade_media::nearby::Browser::start(move |data| {
                let result = data.and_then(|data| serde_json::from_slice::<Vec<Value>>(data).ok());
                handle.update_if(move |s, tx| {
                    let changed = s.seen_macs(generation, result);
                    if changed {
                        tx.instant();
                    }
                    changed
                });
            });
            self.model.settings.discovery_error = d.browser.is_none();
        }
        self.retry_peers();
    }

    #[cfg(any(target_os = "macos", test))]
    fn seen_macs(&mut self, generation: u64, result: Option<Vec<Value>>) -> bool {
        if generation != self.host.discovery.generation || !self.model.in_settings(Section::Remote)
        {
            return false;
        }
        let s = &mut self.model.settings;
        let failed = result.is_none();
        let mut unique = HashSet::new();
        let mut found: Vec<_> = result
            .unwrap_or_default()
            .iter()
            .take(128)
            .filter_map(Nearby::parse)
            .filter(|m| unique.insert(m.id.clone()))
            .collect();
        found.sort_by(|a, b| a.name.cmp(&b.name).then_with(|| a.id.cmp(&b.id)));
        if failed == s.discovery_error && s.nearby == found {
            return false;
        }
        s.discovery_error = failed;
        s.nearby = found;
        // Close a pending code field if the selected service vanished or
        // changed address. A reconnect cannot reuse a person's typed code.
        if let Some(settings::PairTarget::Nearby(peer)) = &s.pair_target
            && !s
                .nearby
                .iter()
                .any(|m| m.id == *peer && m.address == s.address.text)
        {
            s.cancel_pair();
        }
        self.retry_peers();
        true
    }

    pub fn retry_peers(&mut self) {
        if self.preview
            || !self.model.connected
            || !self.visible
            || self.api.is_none()
            || !self.model.in_settings(Section::Remote)
        {
            return;
        }
        let peers = list(&self.model.settings.peers);
        let mut retry = Vec::new();
        for p in peers {
            let id = field(p, "id");
            if !matches!(field(p, "reach"), "offline" | "changed")
                || id.is_empty()
                || self
                    .model
                    .requests
                    .pending
                    .contains_key(&Read::Peer(id.into(), Part::Connect))
            {
                continue;
            }
            let address = self
                .model
                .settings
                .nearby
                .iter()
                .find(|m| m.id == id)
                .map(|m| m.address.clone())
                .unwrap_or_default();
            // Advertisements are untrusted. Bound reconnect work per paired Mac
            // during one visit even if a service constantly changes its port.
            let tried = &mut self.host.discovery.tried;
            if tried.iter().filter(|(peer, _)| peer == id).count() < 4
                && tried.insert((id.into(), address))
            {
                retry.push(id.to_owned());
            }
        }
        for id in retry {
            self.peer_part(&id, Part::Connect);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pairing_never_moves_a_pending_code_to_a_different_service() {
        use settings::PairTarget;
        let mut s = State::new();
        s.model.form.sheet = Sheet::Settings;
        s.model.settings.section = Section::Remote;
        let id = "a".repeat(64);
        let mut mac = json!({"id":id,"host":"Studio.local","port":"4567","name":"Studio"});
        assert!(s.seen_macs(0, Some(vec![mac.clone()])));
        for change in ["address", "disappear", "hidden"] {
            s.model.settings.pair_entry(PairTarget::Nearby(id.clone()));
            s.model.settings.code = TextEdit::new("123 456");
            assert_eq!(s.model.settings.pair_code().as_deref(), Some("123456"));
            match change {
                "address" => {
                    mac["port"] = json!("1234");
                    assert!(s.seen_macs(0, Some(vec![mac.clone()])));
                }
                "disappear" => {
                    assert!(s.seen_macs(0, Some(vec![])));
                }
                _ => {
                    s.visible = false;
                    s.follow_discovery();
                }
            }
            assert!(s.model.settings.pair_target.is_none());
            assert!(s.model.settings.code.text.is_empty());
            assert!(s.model.settings.pair_code().is_none());
            s.seen_macs(0, Some(vec![mac.clone()]));
        }
        assert!(s.model.settings.nearby.is_empty());
    }

    #[test]
    fn nearby_filters_hosts_and_only_retries_known_peers_once_per_address() {
        let mut s = State::new();
        s.model.form.sheet = Sheet::Settings;
        s.model.settings.section = Section::Remote;
        s.model.connected = true;
        let (api, rx) = api::test_client();
        s.api = Some(api);
        let abc = "a".repeat(64);
        let def = "d".repeat(64);
        let record = json!({"id":abc,"host":"Studio.local","port":"5921","name":"Studio"});
        let other = json!({"id":def,"host":"Mini.local","port":"1800","name":"Mini"});
        let mut bad = record.clone();
        bad["host"] = json!("not-local.example.org");
        assert!(Nearby::parse(&bad).is_none());
        bad["host"] = json!("invalid/name.local");
        assert!(Nearby::parse(&bad).is_none());
        s.seen_macs(0, Some(vec![record.clone(), other, record]));
        assert_eq!(s.model.settings.nearby.len(), 2);
        assert!(rx.try_recv().is_err());
        let mut tx = Tx::default();
        let peers = json!([{"id":abc,"name":"Studio","reach":"offline"}]);
        s.peers_received(peers.clone(), &mut tx);
        let req = rx.try_recv().unwrap();
        assert_eq!(req.path, format!("/api/remote/peers/{abc}/connect"));
        assert_eq!(req.body["address"], "Studio.local:5921");
        s.reply(req.target, Err("offline".into()), &mut tx);
        s.peers_received(peers, &mut tx);
        assert!(!rx.try_iter().any(|r| r.path.ends_with("/connect")));
        s.model.form.sheet = Sheet::Closed;
        s.follow_discovery();
        assert!(!s.seen_macs(0, Some(vec![])));
        assert!(s.model.settings.nearby.is_empty());
    }
}
