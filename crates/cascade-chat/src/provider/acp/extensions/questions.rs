//! ACP form elicitation. The client keeps input order and descriptions from
//! the provider. Correlation is by field id even for two identical labels.
use agent_client_protocol::v1::schema::{
    CreateElicitationRequest, CreateElicitationResponse, ElicitationAcceptAction, ElicitationAction, ElicitationContentValue as Content,
    ElicitationFormMode, ElicitationMode, ElicitationPropertySchema as Field, ElicitationSchema, ElicitationScope, ElicitationSessionScope,
    MultiSelectPropertySchema, SessionId, StringPropertySchema,
};
use anyhow::{bail, ensure, Result};

use crate::contracts::{
    orchestration::{ProviderUserInputAnswer as Answer, ProviderUserInputAnswers},
    provider_runtime::UserInputQuestion,
};

pub(crate) fn form(session: &SessionId, questions: &[UserInputQuestion]) -> Result<CreateElicitationRequest> {
    let mut schema = ElicitationSchema::new();
    ensure!(!questions.is_empty(), "Empty question form");
    for q in questions {
        let labels = q.options.iter().map(|o| o.label.clone()).collect::<Vec<_>>();
        let field = if q.multi_select == Some(true) {
            Field::Array(MultiSelectPropertySchema::new(labels).title(q.header.clone()).description(q.question.clone()))
        } else {
            // The native UI also permits a custom answer. Keep suggestions in
            // metadata instead of restricting the field to an enumeration.
            let mut text = StringPropertySchema::new().title(q.header.clone()).description(q.question.clone());
            if !labels.is_empty() {
                text = text.meta(serde_json::Map::from_iter([("com.alexcding.cascade/suggestions".into(), serde_json::json!(labels))]));
            }
            Field::String(text)
        };
        ensure!(!q.id.is_empty() && schema.properties.insert(q.id.clone(), field).is_none(), "Missing or duplicate field in question");
    }
    let scope = ElicitationScope::Session(ElicitationSessionScope::new(session.clone()));
    let mode = ElicitationFormMode::new(scope, schema);
    Ok(CreateElicitationRequest::new(mode, questions.first().map_or("Question", |q| q.question.as_str())))
}

pub(crate) fn response(answers: ProviderUserInputAnswers) -> CreateElicitationResponse {
    let values = answers
        .into_iter()
        .filter_map(|(id, answer)| {
            Some((
                id,
                match answer {
                    Answer::Text(s) => Content::String(s),
                    Answer::Many(v) => Content::StringArray(v),
                    Answer::Null => return None,
                },
            ))
        })
        .collect::<std::collections::BTreeMap<_, _>>();
    if values.is_empty() {
        CreateElicitationResponse::new(ElicitationAction::Decline)
    } else {
        CreateElicitationResponse::new(ElicitationAcceptAction::new().content(values))
    }
}

pub(crate) fn answers(form: &CreateElicitationRequest, response: CreateElicitationResponse) -> Result<ProviderUserInputAnswers> {
    let ElicitationMode::Form(form) = &form.mode else { bail!("Expected a form") };
    let fields = match response.action {
        ElicitationAction::Decline | ElicitationAction::Cancel => return Ok(Default::default()),
        ElicitationAction::Accept(accepted) => accepted.content.unwrap_or_default(),
        _ => bail!("Unknown question response"),
    };
    fields
        .into_iter()
        .map(|(id, v)| {
            ensure!(form.requested_schema.properties.contains_key(&id), "Unknown question field");
            let value = match v {
                Content::String(s) => Answer::Text(s),
                Content::StringArray(v) => Answer::Many(v),
                _ => bail!("Unsupported answer"),
            };
            Ok((id, value))
        })
        .collect()
}
