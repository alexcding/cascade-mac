//! `elicitation/create`: an agent's questions to the person, as a form. Every question is a field, and one
//! that takes an answer of the person's own has a second field for it.

use agent_client_protocol::{v1::Responder, RequestCancellation};
use serde_json::{json, Map, Value};

use super::AcpAgent;
use crate::contracts::{
    base::ApprovalRequestId,
    orchestration::{ProviderUserInputAnswer, ProviderUserInputAnswers},
    provider_runtime::{UserInputQuestion, UserInputQuestionOption},
};

/// What Codex's form has the person choose to answer in their own words, in the field beside it.
const OTHER: &str = "None of the above";

pub struct Questions {
    pub id: ApprovalRequestId,
    /// The subagent that asks, by its session.
    pub who: Option<String>,
    /// Told when the agent no longer waits for an answer.
    pub withdrawn: RequestCancellation,
    fields: Vec<Field>,
    responder: Responder<Value>,
}

struct Field {
    id: String,
    options: Vec<String>,
    /// The field an answer of the person's own goes in.
    note: Option<String>,
    /// What is chosen beside an answer of one's own, where the form will have something chosen.
    other: Option<&'static str>,
    /// Whether several may be chosen, which are then a list however many there are.
    many: bool,
}

/// Whether Codex goes on without the answer. The question is then a message of its own in the chat
/// already, and is answered by writing one, as with today's driver.
pub fn is_async(params: &Value) -> bool {
    params["_meta"]["codex"]["delivery"] == "async"
}

/// The form's questions; `None` for a form that is not Codex's own (an MCP server's), which may
/// ask for more than a question can show.
fn read(params: &Value) -> Option<(Vec<Field>, Vec<UserInputQuestion>)> {
    let properties = params["requestedSchema"]["properties"].as_object()?;
    let note = |of: &str| {
        properties.iter().find_map(|(id, field)| {
            let about = &field["_meta"]["codex"];
            (about["role"] == "user_note" && about["questionId"] == of).then(|| id.clone())
        })
    };
    let (mut fields, mut questions) = (Vec::new(), Vec::new());
    for (id, field) in properties {
        let about = &field["_meta"]["codex"];
        if about["role"] == "user_note" {
            continue;
        }
        if !about["isOther"].is_boolean() {
            return None;
        }
        let question = field["title"].as_str()?.to_owned();
        let note = note(id);
        let options: Vec<UserInputQuestionOption> = field["oneOf"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|option| {
                let label = option["const"].as_str()?;
                let description = option["description"].as_str().unwrap_or(label);
                // The app takes an answer of one's own beside every question's options.
                (note.is_none() || label != OTHER).then(|| UserInputQuestionOption { label: label.into(), description: description.into() })
            })
            .collect();
        fields.push(Field { id: id.clone(), options: options.iter().map(|option| option.label.clone()).collect(), note, other: Some(OTHER), many: false });
        let header = field["description"].as_str().unwrap_or("Question").to_owned();
        questions.push(UserInputQuestion { id: id.clone(), header, question, options, multi_select: None });
    }
    (!questions.is_empty()).then_some((fields, questions))
}

/// Claude's form: `question_0`, with `question_0_custom` for an answer of one's own. A question asked
/// alone is the form's message.
fn read_claude(params: &Value) -> Option<(Vec<Field>, Vec<UserInputQuestion>)> {
    const OWN: &str = "_custom";
    let properties = params["requestedSchema"]["properties"].as_object()?;
    let (mut fields, mut questions) = (Vec::new(), Vec::new());
    for (id, field) in properties {
        let number = id.strip_prefix("question_")?;
        if number.strip_suffix(OWN).is_some_and(|number| properties.contains_key(&format!("question_{number}"))) {
            continue;
        }
        let note = properties.contains_key(&format!("{id}{OWN}")).then(|| format!("{id}{OWN}"))?;
        let many = field["type"] == "array";
        let offered = if many { &field["items"]["anyOf"] } else { &field["oneOf"] };
        let options: Vec<UserInputQuestionOption> = offered
            .as_array()?
            .iter()
            .filter_map(|option| {
                let label = option["const"].as_str()?.to_owned();
                Some(UserInputQuestionOption { description: option["description"].as_str().unwrap_or_default().into(), label })
            })
            .collect();
        let question = field["description"].as_str().or_else(|| params["message"].as_str())?.to_owned();
        fields.push(Field { id: id.clone(), options: options.iter().map(|option| option.label.clone()).collect(), note: Some(note), other: None, many });
        let header = field["title"].as_str().unwrap_or("Question").to_owned();
        questions.push(UserInputQuestion { id: id.clone(), header, question, options, multi_select: Some(many) });
    }
    (!questions.is_empty()).then_some((fields, questions))
}

impl Questions {
    pub fn read(agent: AcpAgent, params: &Value, responder: Responder<Value>, who: Option<String>) -> Result<(Self, Vec<UserInputQuestion>), Responder<Value>> {
        let read = match agent {
            AcpAgent::Codex => read(params),
            AcpAgent::Claude => read_claude(params),
        };
        let Some((fields, questions)) = read else { return Err(responder) };
        let id = ApprovalRequestId::new(uuid::Uuid::new_v4().to_string());
        Ok((Self { id, who, withdrawn: responder.cancellation(), fields, responder }, questions))
    }

    pub fn answer(self, answers: &ProviderUserInputAnswers) -> Result<(), String> {
        let content = content(&self.fields, answers);
        // With nothing answered the agent goes on without an answer.
        let answer = if content.is_empty() { json!({ "action": "decline" }) } else { json!({ "action": "accept", "content": content }) };
        self.responder.respond(answer).map_err(|error| error.message)
    }

    pub fn cancel(self) {
        let _ = self.responder.respond(json!({ "action": "cancel" }));
    }
}

fn content(fields: &[Field], answers: &ProviderUserInputAnswers) -> Map<String, Value> {
    let mut content = Map::new();
    for field in fields {
        let given: Vec<&str> = match answers.get(&field.id) {
            Some(ProviderUserInputAnswer::Text(text)) => vec![text],
            Some(ProviderUserInputAnswer::Many(all)) => all.iter().map(String::as_str).collect(),
            _ => continue,
        };
        let given = given.into_iter().filter(|answer| !answer.trim().is_empty());
        let (chosen, own): (Vec<&str>, Vec<&str>) = given.partition(|answer| field.note.is_none() || field.options.iter().any(|option| option == answer));
        match chosen[..] {
            [] if own.is_empty() => continue,
            [] => field.other.and_then(|other| content.insert(field.id.clone(), json!(other))),
            [one] if !field.many => content.insert(field.id.clone(), json!(one)),
            _ => content.insert(field.id.clone(), json!(chosen)),
        };
        if let Some(note) = field.note.as_ref().filter(|_| !own.is_empty()) {
            content.insert(note.clone(), json!(own.join("\n")));
        }
    }
    content
}

#[cfg(test)]
mod tests {
    use super::*;

    /// As recorded from `codex-acp` 2.18.0.
    fn form() -> Value {
        json!({ "mode": "form", "requestedSchema": { "type": "object", "properties": {
            "where": { "title": "Which place?", "description": "Place", "_meta": { "codex": { "isOther": true, "isSecret": false } }, "type": "string",
                "oneOf": [{ "const": "Here (Recommended)", "title": "Here (Recommended)", "description": "this folder" }, { "const": "There", "title": "There" },
                    { "const": OTHER, "title": OTHER, "description": "Provide a different answer in the note field." }] },
            "where_note": { "type": "string", "title": "Additional answer or note", "_meta": { "codex": { "questionId": "where", "role": "user_note", "isSecret": false } } },
            "name": { "title": "Its name?", "_meta": { "codex": { "isOther": false, "isSecret": false } }, "type": "string" }
        } } })
    }

    #[test]
    fn a_form_is_its_questions() {
        let (_, questions) = read(&form()).unwrap();
        let place = questions.iter().find(|question| question.id == "where").unwrap();
        assert_eq!((questions.len(), place.header.as_str(), place.question.as_str()), (2, "Place", "Which place?"));
        assert_eq!(place.options.iter().map(|option| option.label.as_str()).collect::<Vec<_>>(), ["Here (Recommended)", "There"]);
    }

    #[test]
    fn an_answer_of_ones_own_goes_in_the_field_for_it() {
        let (fields, _) = read(&form()).unwrap();
        let said = |place: &str| {
            let answers = [("where", place), ("name", "x")].map(|(id, text)| (id.to_owned(), ProviderUserInputAnswer::Text(text.into())));
            Value::Object(content(&fields, &answers.into()))
        };
        assert_eq!(said("There"), json!({ "where": "There", "name": "x" }));
        assert_eq!(said("Elsewhere"), json!({ "where": OTHER, "where_note": "Elsewhere", "name": "x" }));
        assert_eq!(said(" "), json!({ "name": "x" }));
    }

    /// As recorded from `claude-agent-acp` 0.119.2.
    #[test]
    fn claudes_form_is_its_questions_too() {
        let own = json!({ "type": "string", "title": "Other", "description": "Type your own answer" });
        let here = json!({ "type": "string", "title": "Place", "description": "Which place?", "oneOf": [{ "const": "Here", "title": "Here", "description": "this folder" }] });
        let many = json!({ "type": "array", "title": "Ones", "description": "Which ones?", "items": { "anyOf": [{ "const": "A", "title": "A" }, { "const": "B", "title": "B" }] } });
        let form = json!({ "message": "Please answer the following questions.", "requestedSchema": { "properties": {
            "question_0": here, "question_0_custom": own, "question_1": many, "question_1_custom": own } } });
        let (fields, questions) = read_claude(&form).unwrap();
        assert_eq!(questions.iter().map(|asked| (asked.header.as_str(), asked.question.as_str(), asked.multi_select)).collect::<Vec<_>>(),
            [("Place", "Which place?", Some(false)), ("Ones", "Which ones?", Some(true))]);
        let answers = [("question_0", ProviderUserInputAnswer::Text("Elsewhere".into())), ("question_1", ProviderUserInputAnswer::Many(vec!["A".into(), "mine".into()]))];
        let said = content(&fields, &answers.map(|(id, answer)| (id.to_owned(), answer)).into());
        assert_eq!(Value::Object(said), json!({ "question_0_custom": "Elsewhere", "question_1": ["A"], "question_1_custom": "mine" }));
        // Asked alone, the question is the message.
        let mut alone = json!({ "message": "Which place?", "requestedSchema": { "properties": { "question_0": here, "question_0_custom": own } } });
        alone["requestedSchema"]["properties"]["question_0"].as_object_mut().unwrap().remove("description");
        assert_eq!(read_claude(&alone).unwrap().1[0].question, "Which place?");
        assert!(read_claude(&json!({ "requestedSchema": { "properties": { "token": { "type": "string", "title": "Token" } } } })).is_none());
    }

    #[test]
    fn an_mcp_servers_form_is_not_a_question() {
        assert!(read(&json!({ "requestedSchema": { "properties": { "token": { "type": "string", "title": "Token" } } } })).is_none());
    }
}
