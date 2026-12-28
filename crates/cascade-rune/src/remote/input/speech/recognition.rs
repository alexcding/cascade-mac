//! Keep recognition ordered, even if another phrase ends while Codex is
//! transcribing. A partial result must always be reviewed after a lost phrase.
use super::*;
fn joined(text: &str, words: &str) -> String {
    let spaceless = |c: char| matches!(c as u32,0x2e80..=0x9fff|0xf900..=0xfaff|0xff00..=0xffef);
    let gap = match (text.chars().next_back(), words.chars().next()) {
        (Some(a), Some(b)) if !a.is_whitespace() && !spaceless(a) && !spaceless(b) => " ",
        _ => "",
    };
    format!("{text}{gap}{words}")
}

impl Recording {
    fn take(&mut self, words: &str) -> bool {
        let words = words
            .split(|c: char| c.is_whitespace() || c.is_control())
            .filter(|p| !p.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        if words.is_empty() {
            return false;
        }
        let words = if self.missing {
            self.missing = false;
            format!("[…] {words}")
        } else {
            words
        };
        // Successive chunks only append. Retain corrections, including deletions.
        let next = joined(&self.text.text, &words);
        if !valid_text(&next) {
            self.failure =
                Some("The draft reached its size limit. Review it before sending.".into());
            return false;
        }
        self.heard = true;
        self.text = TextEdit::new(next);
        true
    }
    fn next(&mut self) -> Option<Arc<Vec<Vec<u8>>>> {
        if let Some(job) = &self.writing {
            return Some(job.clone());
        }
        let mut packets = self.queue.pop_front()?;
        while self
            .queue
            .front()
            .is_some_and(|part| part.len() + packets.len() <= audio::MAX)
        {
            packets.extend(self.queue.pop_front().unwrap());
        }
        let packets = Arc::new(packets);
        self.writing = Some(packets.clone());
        Some(packets)
    }
}

impl State {
    pub(in crate::remote::input) fn expire_dictation(&mut self, tx: &mut Tx) -> bool {
        let now = tx.clock();
        let d = &mut self.host.input.dictation;
        let old_pending = d.pending.len();
        d.pending.retain(|p, send| {
            send.until > now
                && self.shells.get(p).is_some_and(|sh| {
                    sh.stamp() == send.surface && !sh.disconnected && sh.ended.is_none()
                })
        });
        if d.live.is_empty() {
            // A consumed recording no longer has a live mic. Re-arm the next
            // delivery deadline when an earlier one was the only wake.
            if d.pending.len() != old_pending {
                d.schedule(tx)
            }
            return false;
        }
        let due = self
            .host
            .input
            .dictation
            .live
            .iter()
            .filter_map(|(tag, r)| {
                let gone = !r.valid(self) || r.finish.as_ref().is_some_and(|f| f.is_closed());
                (gone || now >= r.until || r.retry.is_some_and(|next| now >= next))
                    .then_some((*tag, gone))
            })
            .collect::<Vec<_>>();
        let mut changed = false;
        for (tag, gone) in due {
            let rec = self.host.input.dictation.live.get_mut(&tag).unwrap();
            if gone || now >= rec.until {
                if !gone && rec.finish.is_some() && rec.heard {
                    rec.failure =
                        Some("Transcription timed out. Some words may be missing.".into());
                    rec.queue.clear();
                    rec.writing = None;
                    rec.retry = None;
                    self.pump_mic(tag, tx);
                } else {
                    self.close_mic(tag, EXPIRED);
                }
                changed = true;
            } else {
                rec.retry = None;
                if let Some(packets) = rec.next() {
                    self.input_work(Job::Mux(audio::Mux { tag, packets }))
                }
            }
        }
        self.host.input.dictation.schedule(tx);
        changed
    }
    pub(super) fn decoded(
        &mut self,
        tag: Uuid,
        result: Result<Vec<Vec<Vec<u8>>>, String>,
        finish: bool,
        reply: Reply,
        tx: &mut Tx,
    ) -> bool {
        if self
            .host
            .input
            .dictation
            .live
            .get(&tag)
            .is_none_or(|r| !r.valid(self) || !r.decoding || r.until <= tx.clock())
            || reply.is_closed()
        {
            self.close_mic(tag, EXPIRED);
            let _ = reply.send(Err(EXPIRED.into()));
            return true;
        }
        let rec = self.host.input.dictation.live.get_mut(&tag).unwrap();
        rec.decoding = false;
        match result {
            Ok(pieces) => rec.queue.extend(pieces),
            Err(error) => {
                self.close_mic(tag, EXPIRED);
                let _ = reply.send(Err(error));
                return true;
            }
        }
        if finish {
            rec.finish = Some(reply);
        } else {
            let _ = reply.send(Ok(String::new()));
        }
        self.pump_mic(tag, tx)
    }
    fn pump_mic(&mut self, tag: Uuid, tx: &mut Tx) -> bool {
        let Some(rec) = self.host.input.dictation.live.get_mut(&tag) else {
            return false;
        };
        if rec.writing.is_some() || rec.retry.is_some() {
            return false;
        }
        if let Some(packets) = rec.next() {
            self.input_work(Job::Mux(audio::Mux { tag, packets }));
            return false;
        }
        let Some(reply) = rec.finish.take() else {
            return false;
        };
        if !rec.heard || rec.text.text.trim().is_empty() {
            let failure = rec.failure.take().unwrap_or_else(|| SILENCE.into());
            self.close_mic(tag, EXPIRED);
            let _ = reply.send(Err(failure));
        } else {
            rec.finished = true;
            rec.until = tx.clock() + 30.;
            let _ = reply.send(Ok(rec.text.text.clone()));
        }
        self.host.input.dictation.schedule(tx);
        true
    }
    pub(super) fn muxed(
        &mut self,
        tag: Uuid,
        result: Result<tempfile::TempPath, String>,
        tx: &mut Tx,
    ) -> bool {
        let Some(rec) = self.host.input.dictation.live.get(&tag) else {
            return false;
        };
        if rec.finished || !rec.valid(self) || rec.until <= tx.clock() {
            return self.expire_dictation(tx);
        }
        let audio = match result {
            Ok(file) => file,
            Err(e) => return self.transcribed(tag, Err(e), tx),
        };
        let body = json!({"audio":audio.to_string_lossy(),"fast":self.model.prefs.fast_voice});
        self.issue(api::Request {
            target: Target::Spoken(Box::new(Transcription { tag, _audio: audio })),
            method: "POST",
            path: "/api/voice/transcribe".into(),
            body,
        });
        false
    }
    pub fn transcribed(&mut self, tag: Uuid, result: Result<Value, String>, tx: &mut Tx) -> bool {
        let Some(rec) = self.host.input.dictation.live.get(&tag) else {
            return false;
        };
        if rec.finished || !rec.valid(self) || rec.until <= tx.clock() {
            return self.expire_dictation(tx);
        }
        let rec = self.host.input.dictation.live.get_mut(&tag).unwrap();
        let Some(audio) = rec.writing.take() else {
            return false;
        };
        let result = result.and_then(|reply| {
            reply["text"]
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| "No transcription received.".to_string())
        });
        let changed = match result {
            Ok(words) => {
                rec.failures = 0;
                rec.take(&words)
            }
            Err(error) => {
                rec.failures += 1;
                let wait = if rec.finishing {
                    0.1
                } else {
                    2_f64.powi(rec.failures as i32)
                };
                if rec.failures < if rec.finishing { 2 } else { 4 } && tx.clock() + wait < rec.until
                {
                    rec.retry = Some(tx.clock() + wait);
                    rec.writing = Some(audio);
                    self.host.input.dictation.schedule(tx);
                    return false;
                }
                rec.failure = Some(error);
                rec.missing = true;
                rec.failures = 0;
                true
            }
        };
        self.pump_mic(tag, tx) || changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn spoken_fragments_use_local_spacing() {
        assert_eq!(joined("你好", "世界"), "你好世界");
        assert_eq!(joined("Hi", "there"), "Hi there");
        assert_eq!(joined("Corrected ", "text"), "Corrected text");
        assert_eq!(joined("", "one"), "one");
    }
}
