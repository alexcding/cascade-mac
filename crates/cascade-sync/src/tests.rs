use serde_json::json;

use super::*;

fn state(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

fn text(id: usize) -> Value {
    json!({"id": format!("a{id}"), "kind": "text", "text": format!("line {id}"), "at": id})
}

fn sync(owner: &mut Owner, client: &mut Client) -> Told {
    owner.answer(&client.have()).map_or(Told::default(), |answer| client.take(&answer).unwrap())
}

fn assert_same(owner: &Owner, client: &Client) {
    assert_eq!(client.state(), Value::Object(owner.told.clone()));
    assert_eq!(client.log(), Value::Array(owner.items.clone()));
}

struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: u64) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 33) % sides
    }
}

#[test]
fn a_prompt_answered_on_one_screen_goes_from_the_others() {
    let mut owner = Owner::new("");
    let (mut mac, mut phone) = (Client::default(), Client::default());
    owner.set_state(state(json!({"agent": {"status": "asking", "context": 0.42}, "asks": [{"id": "p7", "tool": "Bash"}]})));
    owner.set_log(vec![text(0)]);
    for client in [&mut mac, &mut phone] {
        assert_eq!(sync(&mut owner, client), Told { state: true, log: true, draft: true, history: false });
        assert_eq!(client.state()["asks"][0]["id"], "p7");
    }
    owner.set_state(state(json!({"agent": {"status": "working", "context": 0.42}, "asks": []})));
    for client in [&mut mac, &mut phone] {
        assert_eq!(sync(&mut owner, client), Told { state: true, ..Told::default() });
        assert_same(&owner, client);
        assert!(owner.answer(&client.have()).is_none(), "nothing more to tell");
    }
    assert!(!owner.set_state(owner.told.clone()) && !owner.set_log(owner.items.clone()));
}

#[test]
fn a_part_of_the_state_is_told_by_what_changed_in_it() {
    let mut owner = Owner::new("");
    let mut client = Client::default();
    let long = "x".repeat(5000);
    for (now, most) in [
        (json!({"agent": {"model": long, "busy": true}, "asks": []}), 10_000),
        (json!({"agent": {"model": long, "busy": false}, "asks": []}), 400),
        (json!({"agent": {"model": long}, "asks": [1]}), 400),
        (json!({"agent": null, "asks": {}}), 400),
        (json!({"agent": {"busy": true}, "asks": {"a": {"b": 1}}}), 500),
        (json!({"asks": "none"}), 400),
        (json!({}), 400),
    ] {
        assert!(owner.set_state(state(now)));
        let answer = owner.answer(&client.have()).unwrap();
        assert!(answer.len() < most, "{}", answer.len());
        client.take(&answer).unwrap();
        assert_same(&owner, &client);
    }
}

#[test]
fn every_value_comes_as_it_was() {
    let mut owner = Owner::new("");
    let mut client = Client::default();
    let deep = (0..60).fold(json!(1), |value, _| json!({ "in": [value] }));
    let values = json!([
        0, -1, 1.0, -0.5, 0.1, 1e300, 5e-324, 9007199254740993i64, i64::MAX, i64::MIN, u64::MAX, null, true, false, "", "\u{0}\u{1f642}\r\n\u{2028}",
        "2026-12-29T14:03:11.204Z", [], {}, [[], {}], {"z": 1, "a": {"y": u64::MAX, "b": 0.1}}, deep,
    ]);
    owner.set_log(values.as_array().unwrap().iter().enumerate().map(|(n, value)| json!({ "id": n, "value": value })).collect());
    owner.set_state(state(json!({ "all": values, "in": { "all": values } })));
    sync(&mut owner, &mut client);
    for (sent, came) in owner.items.iter().zip(client.log().as_array().unwrap()) {
        assert_eq!(sent["value"].to_string(), came["value"].to_string());
    }
    assert_same(&owner, &client);
}

#[test]
fn the_log_is_changed_only_where_it_differs() {
    let mut owner = Owner::new("");
    let mut client = Client::default();
    let long = "x".repeat(20_000);
    let call = |status: &str| json!({"id": "t", "kind": "tool", "input": {"command": long, "of": [1, 2.5, null, true]}, "status": status});
    owner.set_log(vec![text(0), text(1), call("running")]);
    sync(&mut owner, &mut client);
    owner.set_log(vec![text(1), call("done"), text(2)]);
    let answer = owner.answer(&client.have()).unwrap();
    assert!(answer.len() < 1000, "the call is not sent again: {}", answer.len());
    client.take(&answer).unwrap();
    assert_same(&owner, &client);
    // A field gone, items moved, one name twice, and nothing left.
    for now in [vec![text(2), json!({"id": "t"}), text(1)], vec![text(1), text(1), text(2)], vec![text(2), text(1), text(1), text(1)], vec![]] {
        owner.set_log(now);
        sync(&mut owner, &mut client);
        assert_same(&owner, &client);
    }
}

#[test]
fn a_client_from_before_the_past_that_is_kept_is_given_it_whole() {
    let mut owner = Owner::new("");
    let (mut near, mut away) = (Client::default(), Client::default());
    owner.set_log(vec![text(0)]);
    owner.set_state(state(json!({"n": 0})));
    sync(&mut owner, &mut near);
    sync(&mut owner, &mut away);
    let mut most = 0;
    for n in 1..PAST * 7 {
        owner.set_log((n.saturating_sub(50)..=n).map(text).collect());
        owner.set_state(state(json!({"n": n})));
        let answer = owner.answer(&near.have()).unwrap();
        most = most.max(answer.len());
        near.take(&answer).unwrap();
        if n % 250 < 2 {
            assert_same(&owner, &near);
        }
    }
    assert!(most < 2000, "one that keeps up is sent little, also as the past is let go: {most}");
    let answer = owner.answer(&away.have()).unwrap();
    assert!(answer.len() < 20_000, "{}", answer.len());
    away.take(&answer).unwrap();
    assert_same(&owner, &away);
    assert_same(&owner, &near);
}

#[test]
fn answers_lost_doubled_and_late_end_the_same() {
    for seed in 0..8 {
        let mut dice = Dice(seed);
        let mut owner = Owner::new("");
        let mut clients = [Client::default(), Client::default()];
        let mut late: Vec<(usize, Vec<u8>)> = Vec::new();
        let mut items = Vec::new();
        for n in 0..1500 {
            // The owner ends and is started again.
            if dice.roll(400) == 0 {
                owner = Owner::new(&owner.draft());
            }
            items.push(text(n));
            if dice.roll(3) == 0 {
                let at = dice.roll(items.len() as u64) as usize;
                items[at]["status"] = json!(n);
            }
            if items.len() > 20 {
                items.drain(..1 + dice.roll(3) as usize);
            }
            owner.set_log(items.clone());
            owner.set_state(state(json!({"n": n, "asks": [n / 7]})));
            for (which, client) in clients.iter_mut().enumerate() {
                let Some(answer) = owner.answer(&client.have()) else { continue };
                match dice.roll(6) {
                    0 => {}
                    1 => late.push((which, answer)),
                    2 => {
                        let _ = client.take(&answer);
                        let _ = client.take(&answer);
                    }
                    _ => {
                        let _ = client.take(&answer);
                    }
                }
            }
            if !late.is_empty() && dice.roll(3) == 0 {
                let (which, answer) = late.swap_remove(dice.roll(late.len() as u64) as usize);
                let _ = clients[which].take(&answer);
            }
        }
        for client in &mut clients {
            sync(&mut owner, client);
            assert_same(&owner, client);
        }
    }
}

#[test]
fn two_who_type_at_once_both_keep_what_they_typed() {
    let mut owner = Owner::new("run the tests");
    let (mut mac, mut phone) = (Client::default(), Client::default());
    sync(&mut owner, &mut mac);
    sync(&mut owner, &mut phone);
    assert!(mac.typing().is_none());
    mac.set_draft("run the tests again");
    phone.set_draft("please run the tests");
    // Sent twice, as after an answer that was lost.
    for typing in [mac.typing().unwrap(), phone.typing().unwrap(), mac.typing().unwrap()] {
        owner.typed(&typing).unwrap();
    }
    assert_eq!(owner.draft(), "please run the tests again");
    // Typed on while the last of it is on its way: an answer takes nothing of it.
    phone.set_draft("please run the tests \u{1f642}");
    for client in [&mut mac, &mut phone] {
        sync(&mut owner, client);
    }
    owner.typed(&phone.typing().unwrap()).unwrap();
    for client in [&mut mac, &mut phone] {
        sync(&mut owner, client);
        assert_eq!(client.draft(), owner.draft());
        assert!(client.typing().is_none() && client.draft().contains("again") && client.draft().contains('\u{1f642}'));
    }
    // Sent, by the owner.
    owner.set_draft("");
    sync(&mut owner, &mut mac);
    assert_eq!(mac.draft(), "");
}

#[test]
fn what_was_typed_outlives_an_owner_that_ended() {
    let mut owner = Owner::new("a");
    let mut client = Client::default();
    sync(&mut owner, &mut client);
    client.set_draft("ab");
    let (old, late) = (client.typing().unwrap(), owner.answer(&[]).unwrap());
    let mut owner = Owner::new("a");
    assert_eq!(owner.typed(&old), Err(Refused), "of a document that is gone");
    sync(&mut owner, &mut client);
    owner.typed(&client.typing().unwrap()).unwrap();
    assert_eq!((owner.draft(), client.draft()), ("ab".into(), "ab".into()));
    // An answer of the one that ended comes late: what is right in the end is the next one's.
    let _ = client.take(&late);
    sync(&mut owner, &mut client);
    assert_eq!(client.draft(), "ab");
}

/// A conversation of `end` items as its file is paged: ten a page, by the item it ends before.
fn page(asked: &str, end: usize) -> Value {
    let to = asked.parse().unwrap_or(end);
    let from = to.saturating_sub(10);
    json!({ "items": (from..to).map(text).collect::<Vec<_>>(), "before": from.to_string(), "earlier": from > 0 })
}

fn older(client: &mut Client, end: usize) -> Page {
    let asked = client.older().unwrap().to_owned();
    client.take_page(&asked, page(&asked, end))
}

#[test]
fn a_reader_goes_back_while_messages_come_and_is_not_moved() {
    let mut owner = Owner::new("");
    let mut client = Client::default();
    let mut end = 60;
    let mut write = |owner: &mut Owner, more: usize| {
        end += more;
        owner.set_log((end - 12..end).map(text).collect());
        end
    };
    write(&mut owner, 0);
    sync(&mut owner, &mut client);
    assert!(client.older().is_none(), "nobody at the end asks for more");
    client.read_back();
    let mut from = 48;
    let mut dice = Dice(9);
    while client.older().is_some() {
        let end = write(&mut owner, dice.roll(4) as usize);
        if dice.roll(3) > 0 { sync(&mut owner, &mut client); }
        match older(&mut client, end) { Page::Added(added) => from -= added, other => panic!("{other:?}") }
        let items = client.items();
        assert_eq!(items, (from..from + items.len()).map(text).collect::<Vec<_>>(), "each once, in order, none missing");
    }
    assert_eq!(from, 0);

    // Back at the end only the latest page is left, and what comes late of the way there is not taken.
    client.show_latest();
    assert_eq!(client.items().len(), 12);
    assert_eq!(client.take_page("", page("", 60)), Page::Late);
    write(&mut owner, 5);
    assert!(!sync(&mut owner, &mut client).history);
    assert_eq!(client.items().len(), 12, "it does not grow for one who is at the end");
}

#[test]
fn a_history_that_no_longer_joins_is_let_go() {
    let mut owner = Owner::new("");
    let mut client = Client::default();
    owner.set_log((48..60).map(text).collect());
    sync(&mut owner, &mut client);
    client.read_back();
    // The file went on by more than a page since: there is nothing in common.
    assert_eq!(client.take_page("", page("", 90)), Page::Gone);
    assert_eq!((client.items().len(), client.older()), (12, None));
    client.read_back();
    assert_eq!(older(&mut client, 60), Page::Added(0));
    assert_eq!(older(&mut client, 60), Page::Added(8));
    assert_eq!(older(&mut client, 60), Page::Added(10));
    // Another conversation, as after `/clear`.
    owner.set_log(vec![json!({ "id": "b", "text": "new" })]);
    assert!(sync(&mut owner, &mut client).history);
    assert_eq!(client.items(), [json!({ "id": "b", "text": "new" })]);
    client.read_back();
    assert_eq!(client.take_page("", json!({ "gone": true })), Page::Gone);
}

#[test]
fn both_go_on_from_their_files() {
    let folder = std::env::temp_dir().join(format!("cascade-sync-{}", std::process::id()));
    let path = folder.join("deep/s.loro");
    let mut owner = Owner::new("a draft");
    let mut client = Client::default();
    owner.set_state(state(json!({ "agent": { "busy": true, "none": {} }, "asks": [{ "z": 1, "a": 2 }] })));
    owner.set_log((0..50).map(text).collect());
    sync(&mut owner, &mut client);
    client.set_draft("a draft, typed on");
    for bytes in [vec![1], client.save()] {
        file::write(&path, &bytes).unwrap();
    }
    let mut client = Client::open(&std::fs::read(&path).unwrap()).unwrap();
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::read_dir(path.parent().unwrap()).unwrap().count(), 1, "nothing is left beside it");
    std::fs::remove_dir_all(&folder).unwrap();
    assert_eq!((client.log(), client.draft()), (Value::Array(owner.items.clone()), "a draft, typed on".into()));
    assert_eq!(client.state(), json!({}), "no prompt out of a file");
    assert_eq!(sync(&mut owner, &mut client), Told { state: true, ..Told::default() });
    assert_same(&owner, &client);

    let mut owner = Owner::open(&owner.save()).unwrap();
    assert!(owner.answer(&client.have()).is_none(), "it has all of it");
    assert!(!owner.set_log((0..50).map(text).collect()), "and reading the same again changes nothing");
    owner.typed(&client.typing().unwrap()).unwrap();
    assert_eq!(owner.draft(), "a draft, typed on");
    owner.set_log((1..51).map(text).collect());
    owner.set_state(state(json!({ "agent": { "busy": false }, "asks": [] })));
    let answer = owner.answer(&client.have()).unwrap();
    assert!(answer.len() < 1200, "only what is new: {}", answer.len());
    client.take(&answer).unwrap();
    assert_same(&owner, &client);

    for saved in [owner.save(), client.save()] {
        assert!(Owner::open(&saved[..saved.len() - 1]).is_none() && Client::open(&saved[..saved.len() - 1]).is_none());
    }
    assert!(Owner::open(&[]).is_none() && Client::open(b"another").is_none());
}

#[test]
fn an_owner_from_an_older_file_and_a_client_ahead_of_it_end_the_same() {
    let mut dice = Dice(3);
    for _ in 0..40 {
        let mut owner = Owner::new("");
        let (mut ahead, mut behind) = (Client::default(), Client::default());
        let mut saved = owner.save();
        let mut from = 0;
        for n in 0..40 {
            owner.set_log((n..n + 10).map(text).collect());
            owner.set_state(state(json!({ "n": n })));
            sync(&mut owner, &mut ahead);
            if dice.roll(8) == 0 {
                (saved, from) = (owner.save(), n);
                sync(&mut owner, &mut behind);
            }
        }
        let mut owner = Owner::open(&saved).unwrap();
        // It may find things as the file has them, or go another way than the one before it did.
        if dice.roll(2) == 0 {
            owner.set_log((from + 3..from + 12).map(text).collect());
            owner.set_state(state(json!({ "n": "another" })));
        }
        let mut clients = [behind, ahead];
        for which in [0, 1, 0] {
            let client = &mut clients[which];
            sync(&mut owner, client);
            assert_same(&owner, client);
            assert!(owner.answer(&client.have()).is_none());
        }
    }
}

#[test]
fn what_is_damaged_shows_nothing_wrong_and_is_mended_by_the_next() {
    let mut dice = Dice(5);
    let mut owner = Owner::new("");
    let mut client = Client::default();
    let (mut refused, mut items) = (0, Vec::new());
    for n in 0..600 {
        items.push(text(n));
        items.drain(..items.len().saturating_sub(20));
        owner.set_log(items.clone());
        let mut answer = owner.answer(&client.have()).unwrap();
        let at = dice.roll(answer.len() as u64) as usize;
        if n % 2 == 0 { answer[at] ^= 1 << dice.roll(8) } else { answer.truncate(at) }
        let shown = client.log();
        if client.take(&answer).is_err() {
            refused += 1;
            // The part of it that was right may have been taken.
            assert!(client.log() == shown || client.log() == json!(items));
        }
        sync(&mut owner, &mut client);
        assert_same(&owner, &client);
        let _ = owner.answer(&answer);
        let _ = owner.typed(&answer);
    }
    assert!(refused > 500, "{refused}");
}
