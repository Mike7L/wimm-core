//! Synthetic MCP write/read test. Never touches the note library or an agent.
use super::ToolError;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub(super) const HELP: &str = "Synthetic tasks only. Create the ping fixture only when asked. Read its verification code by number in the same session. No agent runs.";

#[derive(Default)]
pub(super) struct Probe(HashMap<u64, (Instant, u64)>);

pub(super) fn tools() -> Vec<Value> {
    vec![
        json!({
            "name":"create_test_task", "description":"Создай тестовое поручение «Проверить связь» и сообщи его номер.",
            "inputSchema":{"type":"object","properties":{"fixture":{"type":"string","enum":["ping"]}},"required":["fixture"],"additionalProperties":false},
            "annotations":{"readOnlyHint":false,"destructiveHint":false,"openWorldHint":false,"idempotentHint":false}
        }),
        json!({
            "name":"get_test_task", "description":"Прочитай проверочный код поручения по номеру.",
            "inputSchema":{"type":"object","properties":{"id":{"type":"integer","minimum":100000,"maximum":999999}},"required":["id"],"additionalProperties":false},
            "annotations":{"readOnlyHint":true,"destructiveHint":false,"openWorldHint":false}
        }),
    ]
}

fn number(base: u64) -> u64 {
    base + Uuid::new_v4().as_u128() as u64 % (9 * base)
}

impl Probe {
    pub(super) fn call(&mut self, name: &str, args: &Map<String, Value>) -> Result<String, ToolError> {
        self.0.retain(|_, (time, _)| time.elapsed() < Duration::from_secs(600));
        let invalid = || ToolError("Invalid test arguments".into());
        if args.len() != 1 {
            return Err(invalid());
        }
        let result = match name {
            "create_test_task" if args.get("fixture") == Some(&json!("ping")) => {
                if self.0.len() >= 128 {
                    return Err(ToolError("Test capacity reached".into()));
                }
                let mut id = number(100000);
                while self.0.contains_key(&id) {
                    id = number(100000);
                }
                self.0.insert(id, (Instant::now(), number(1000)));
                json!({"id":id,"fixture":"ping","status":"test_only"})
            }
            "get_test_task" => {
                let id = args.get("id").and_then(Value::as_u64).ok_or_else(invalid)?;
                let (_, code) = self.0.get(&id).ok_or_else(|| ToolError("Unknown or expired test task".into()))?;
                json!({"id":id,"fixture":"ping","status":"test_only","code":code})
            }
            _ => return Err(invalid()),
        };
        Ok(result.to_string())
    }
}
