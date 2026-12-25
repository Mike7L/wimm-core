//! What Gemini is told about a recording, and what its answer means. The caller has the key, the connection, the sound
//! and the upload of a large file.

use serde::Deserialize;
use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::letters::swift_trim;
use crate::prices::Usage;

/// It stands here and not in a file of the program: one that could not be found would send its error as the prompt, and
/// that would be paid for. An explicit word for silence, since a model that is to answer with nothing makes something up.
const PROMPT: &str = "Transcribe the audio to plain text with punctuation. Return only the transcript text, with no extra commentary.\n\
    If the audio contains no speech, only silence, or only background noise, output exactly [[NO_SPEECH]] and nothing else. \
    Do not invent, guess, or pad words — when uncertain whether there is real speech, output [[NO_SPEECH]] rather than a plausible guess.";
const RECOMMENDATION: &str = "agent_recommendation:";

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Sound {
    /// Of the file that is sent.
    extension: String,
    bytes: u64,
    /// A larger file goes up by itself first.
    inline_limit: u64,
    uploaded: Option<Uploaded>,
}

/// As Google named it.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Uploaded {
    uri: String,
    mime: String,
}

fn mime(extension: &str) -> &'static str {
    match extension.to_lowercase().as_str() {
        "aac" => "audio/aac",
        "mp3" => "audio/mp3",
        "wav" => "audio/wav",
        "flac" => "audio/flac",
        _ => "audio/mp4",
    }
}

/// `{"upload":true}` for a file that must go up first. Else the body: in one piece for a file that is there already, in
/// two for one that goes along, with its base64 between them. So the sound itself never passes through here.
pub(crate) fn request(sound: &Sound) -> Value {
    let body = |part: Value| json!({"contents":[{"parts":[{"text":PROMPT}, part]}]}).to_string();
    if let Some(Uploaded { uri, mime }) = &sound.uploaded {
        return json!({"prompt":PROMPT, "mime":mime, "body":[body(json!({"file_data":{"file_uri":uri, "mime_type":mime}}))]});
    }
    let mime = mime(&sound.extension);
    if sound.bytes > sound.inline_limit {
        return json!({"prompt":PROMPT, "mime":mime, "upload":true});
    }
    let body = body(json!({"inline_data":{"data":"", "mime_type":mime}}));
    const DATA: &str = "\"data\":\"";
    let (head, tail) = body.split_at(body.find(DATA).map_or(body.len(), |at| at + DATA.len()));
    json!({"prompt":PROMPT, "mime":mime, "body":[head, tail]})
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Reply {
    /// As it came.
    body: String,
}

/// Also one written as `10.0`.
#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(try_from = "f64")]
struct Count(i64);

impl TryFrom<f64> for Count {
    type Error = &'static str;

    fn try_from(number: f64) -> Result<Count, &'static str> {
        if number.fract() == 0.0 && number.abs() < 9e15 { Ok(Count(number as i64)) } else { Err("not a whole number") }
    }
}

// Whatever may be missing is: a refused answer has no content, and a part that is no text has none.

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Envelope {
    candidates: Option<Vec<Candidate>>,
    usage_metadata: Option<Metadata>,
}

#[derive(Deserialize)]
struct Candidate {
    content: Option<Content>,
}

#[derive(Deserialize)]
struct Content {
    parts: Option<Vec<Part>>,
}

#[derive(Deserialize)]
struct Part {
    text: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Metadata {
    prompt_token_count: Option<Count>,
    candidates_token_count: Option<Count>,
    total_token_count: Option<Count>,
    cached_content_token_count: Option<Count>,
    thoughts_token_count: Option<Count>,
    prompt_tokens_details: Option<Vec<Modality>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Modality {
    modality: Option<String>,
    token_count: Option<Count>,
}

impl Metadata {
    /// Sound is priced apart from text, and only the details tell how much of it there was.
    fn usage(&self) -> Usage {
        let count = |count: Option<Count>| count.map(|Count(count)| count);
        let audio = self.prompt_tokens_details.iter().flatten()
            .filter(|part| part.modality.as_ref().is_some_and(|name| name.eq_ignore_ascii_case("audio")))
            .filter_map(|part| count(part.token_count))
            .fold(0, i64::saturating_add);
        Usage {
            input: count(self.prompt_token_count),
            output: count(self.candidates_token_count),
            total: count(self.total_token_count),
            cached: count(self.cached_content_token_count),
            audio: Some(audio).filter(|audio| *audio > 0),
            thoughts: count(self.thoughts_token_count),
        }
    }
}

/// `failed` is `unreadable` or `empty`. `is_silence` only when the model said so and nothing else; its text is empty
/// then. `said` is the whole answer, and `usage` what the event log is to say about it.
pub(crate) fn reply(reply: &Reply) -> Value {
    let Ok(Envelope { candidates, usage_metadata }) = serde_json::from_str(&reply.body) else { return json!({"failed":"unreadable"}) };
    let usage = usage_metadata.as_ref().and_then(|metadata| metadata.usage().known()).map(|usage| usage.attributes()).unwrap_or_default();
    let content = candidates.into_iter().flatten().next().and_then(|candidate| candidate.content);
    let parts: Vec<String> = content.and_then(|content| content.parts).into_iter().flatten().filter_map(|part| part.text).collect();
    let said = parts.join(" ");
    let said = swift_trim(&said);
    if said.is_empty() {
        return json!({"failed":"empty", "usage":usage});
    }
    let Told { text, agent, reason } = told(said);
    json!({"text":text, "is_silence":is_silence(said), "agent_recommendation":agent, "agent_reason":reason, "said":said, "usage":usage})
}

/// The word for silence and nothing else, however the model wrote its brackets, case and spaces.
fn is_silence(text: &str) -> bool {
    let text = swift_trim(text).to_uppercase();
    let letters = text.graphemes(true).filter(|letter| letter.chars().next().is_some_and(char::is_alphabetic));
    letters.eq("NOSPEECH".graphemes(true))
}

#[derive(Debug, Default, PartialEq)]
struct Told {
    text: String,
    agent: Option<String>,
    reason: Option<String>,
}

/// Takes the line that recommends an agent, and why, out of the transcript.
fn told(said: &str) -> Told {
    let mut told = Told::default();
    if is_silence(said) {
        return told;
    }
    let mut kept = Vec::new();
    let is_end = |c: char| matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}' | '\u{2028}' | '\u{2029}');
    for line in said.split(is_end).filter(|line| !line.is_empty()) {
        let trimmed = swift_trim(line);
        let Some((_, rest)) = trimmed.split_at_checked(RECOMMENDATION.len()).filter(|(start, _)| start.eq_ignore_ascii_case(RECOMMENDATION)) else {
            kept.push(line);
            continue;
        };
        let rest = swift_trim(rest);
        if rest.is_empty() {
            continue;
        }
        let worded = |text: &str| Some(swift_trim(text)).filter(|text| !text.is_empty()).map(String::from);
        match rest.split_once(" - ").or_else(|| rest.split_once(" | ")) {
            Some((agent, reason)) => (told.agent, told.reason) = (worded(agent), worded(reason)),
            None => told.agent = worded(rest),
        }
    }
    let text = kept.join("\n");
    if !is_silence(&text) {
        told.text = swift_trim(&text).to_string();
    }
    told
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asked(bytes: u64, uploaded: Value) -> Value {
        request(&serde_json::from_value(json!({"extension":"M4A", "bytes":bytes, "inline_limit":100, "uploaded":uploaded})).unwrap())
    }

    #[test]
    fn a_small_file_goes_along_and_a_large_one_goes_up_first() {
        let small = asked(100, Value::Null);
        let [head, tail] = [0, 1].map(|index| small["body"][index].as_str().unwrap());
        let body: Value = serde_json::from_str(&format!("{head}AA/+={tail}")).unwrap();
        assert_eq!(body, json!({"contents":[{"parts":[{"text":PROMPT}, {"inline_data":{"mime_type":"audio/mp4", "data":"AA/+="}}]}]}));
        assert_eq!(asked(101, Value::Null), json!({"prompt":PROMPT, "mime":"audio/mp4", "upload":true}));
        let there = asked(101, json!({"uri":"https://example.test/files/1", "mime":"audio/x"}));
        assert_eq!(there["body"].as_array().unwrap().len(), 1);
        let body: Value = serde_json::from_str(there["body"][0].as_str().unwrap()).unwrap();
        assert_eq!(body["contents"][0]["parts"][1], json!({"file_data":{"mime_type":"audio/x", "file_uri":"https://example.test/files/1"}}));
        assert_eq!(["aac", "MP3", "wav", "flac", "caf"].map(mime), ["audio/aac", "audio/mp3", "audio/wav", "audio/flac", "audio/mp4"]);
    }

    fn said(text: &str) -> Value {
        reply(&Reply { body: json!({"candidates":[{"content":{"parts":[{"text":text}]}}]}).to_string() })
    }

    #[test]
    fn an_answer_is_a_text_silence_or_a_failure() {
        let answer = said(" Ёлка.\n\nУ маяка. \n");
        assert_eq!((&answer["text"], &answer["is_silence"], &answer["said"]), (&json!("Ёлка.\nУ маяка."), &json!(false), &json!("Ёлка.\n\nУ маяка.")));
        for silence in ["[[NO_SPEECH]]", " no speech.\n", "[ No-Speech ]"] {
            let answer = said(silence);
            assert_eq!((&answer["text"], &answer["is_silence"]), (&json!(""), &json!(true)), "{silence}");
        }
        assert_eq!(said("No speech today")["is_silence"], false);
        assert_eq!(said(" \n"), json!({"failed":"empty", "usage":{}}));
        for (body, failed) in [("{", "unreadable"), (r#"{"candidates":[{"content":{"parts":[{"text":1}]}}]}"#, "unreadable"),
                               (r#"{"candidates":[{"finishReason":"SAFETY"}]}"#, "empty"), ("{}", "empty")] {
            assert_eq!(reply(&Reply { body: body.into() })["failed"], failed, "{body}");
        }
    }

    #[test]
    fn the_recommendation_leaves_the_text() {
        let told = |text: &str| {
            let Told { text, agent, reason } = told(text);
            (text, agent.unwrap_or_default(), reason.unwrap_or_default())
        };
        let expect = |text: &str, agent: &str, reason: &str| (text.to_string(), agent.to_string(), reason.to_string());
        assert_eq!(told("Раз\n Agent_Recommendation: codex - есть код - много\r\nДва"), expect("Раз\nДва", "codex", "есть код - много"));
        assert_eq!(told("Раз\nagent_recommendation: claude | текст"), expect("Раз", "claude", "текст"));
        assert_eq!(told("Раз\nagent_recommendation:\nagent_recommendation: claude"), expect("Раз", "claude", ""));
        assert_eq!(told("agent_recommendation: a - b\nagent_recommendation: c"), expect("", "c", "b"));
        assert_eq!(told("[[NO_SPEECH]]\nagent_recommendation: a"), expect("", "a", ""));
        assert_eq!(told("Говорили про agent_recommendation: a"), expect("Говорили про agent_recommendation: a", "", ""));
        // Silence beside another line is no verdict: the whole answer says something else.
        assert_eq!(said("[[NO_SPEECH]]\nagent_recommendation: a")["is_silence"], false);
    }

    #[test]
    fn parts_are_joined_and_counters_go_to_the_log() {
        let body = json!({
            "candidates":[{"content":{"parts":[{"text":"Раз"}, {"inlineData":{}}, {"text":"два"}]}}, {"content":{"parts":[{"text":"нет"}]}}],
            "usageMetadata":{"promptTokenCount":50, "candidatesTokenCount":7.0, "totalTokenCount":60, "thoughtsTokenCount":3,
                             "promptTokensDetails":[{"modality":"TEXT", "tokenCount":10}, {"modality":"audio", "tokenCount":40}]},
        });
        let answer = reply(&Reply { body: body.to_string() });
        assert_eq!(answer["text"], "Раз два");
        assert_eq!(answer["usage"], json!({"tokens_in":"50", "tokens_out":"7", "tokens_total":"60", "tokens_audio":"40", "tokens_thoughts":"3"}));
        let mut broken = body;
        broken["usageMetadata"]["promptTokenCount"] = json!(1.5);
        assert_eq!(reply(&Reply { body: broken.to_string() }), json!({"failed":"unreadable"}));
    }
}
