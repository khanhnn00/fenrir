use serde_json::Value;

/// Tolerant reading of tool results: servers name the same things differently, so each field
/// is the first non-empty of several keys, and a list may sit bare or inside a wrapper object.
pub const ID_KEYS: &[&str] = &["id", "meeting_id", "session_id", "sessionId", "project_id", "uuid"];
pub const TITLE_KEYS: &[&str] = &["title", "name", "topic", "subject"];
pub const DATE_KEYS: &[&str] = &["started_at", "startedAt", "start_time", "held_at", "created_at", "createdAt", "date", "lastModified", "updated_at"];
const TEXT_KEYS: &[&str] = &["minutes", "summary", "markdown", "text", "content", "transcript"];
const LIST_KEYS: &[&str] = &["sessions", "meetings", "items", "results", "data", "projects", "notes", "records"];

pub fn text_of(v: &Value) -> Option<String> {
    match v {
        Value::String(s) if !s.is_empty() => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

pub fn first_text(v: &Value, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| text_of(&v[*k]))
}

/// Id of `item`: the `prefer` key first, then the usual id keys.
pub fn item_id(item: &Value, prefer: &str) -> Option<String> {
    (!prefer.is_empty()).then(|| text_of(&item[prefer])).flatten().or_else(|| first_text(item, ID_KEYS))
}

/// Entries of a list result: a bare array, an object holding one under a known key, or an object whose only array field is it.
pub fn list_in(v: &Value) -> Vec<Value> {
    match v {
        Value::Array(a) => a.clone(),
        Value::Object(o) => {
            if let Some(a) = LIST_KEYS.iter().find_map(|k| o.get(*k).and_then(Value::as_array)) {
                return a.clone();
            }
            let arrays: Vec<&Vec<Value>> = o.values().filter_map(Value::as_array).collect();
            if arrays.len() == 1 { arrays[0].clone() } else { Vec::new() }
        }
        _ => Vec::new(),
    }
}

/// Document text out of a content tool result: a string, or an object with a text field.
/// Anything else is kept as pretty JSON rather than dropped.
pub fn content_text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Object(_) => first_text(v, TEXT_KEYS).unwrap_or_else(|| serde_json::to_string_pretty(v).unwrap_or_default()),
        Value::Null => String::new(),
        other => serde_json::to_string_pretty(other).unwrap_or_default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_lists_in_either_shape() {
        let bare = json!([{"id": "s1", "title": "Weekly", "started_at": "2026-11-10T09:00:00Z"}, {"session_id": 7, "name": "Retro", "created_at": "2026-11-11"}, {"title": "no id"}]);
        let l = list_in(&bare);
        assert_eq!(l.len(), 3);
        assert_eq!(item_id(&l[0], "").as_deref(), Some("s1"));
        assert_eq!(first_text(&l[0], DATE_KEYS).as_deref(), Some("2026-11-10T09:00:00Z"));
        assert_eq!(item_id(&l[1], "").as_deref(), Some("7"));
        assert_eq!(first_text(&l[1], TITLE_KEYS).as_deref(), Some("Retro"));
        assert_eq!(item_id(&l[2], ""), None);
        assert_eq!(list_in(&json!({"sessions": [{"id": "a"}], "next": null})).len(), 1);
        assert_eq!(list_in(&json!({"odd": [{"id": "a"}], "next": null})).len(), 1);
        assert!(list_in(&json!({"error": "x"})).is_empty());
        assert!(list_in(&Value::Null).is_empty());
    }

    #[test]
    fn prefers_the_named_id_key() {
        assert_eq!(item_id(&json!({"id": "x", "meeting_id": "m"}), "meeting_id").as_deref(), Some("m"));
        assert_eq!(item_id(&json!({"id": "x"}), "meeting_id").as_deref(), Some("x"));
    }

    #[test]
    fn reads_content() {
        assert_eq!(content_text(&json!("## Notes")), "## Notes");
        assert_eq!(content_text(&json!({"summary": "S", "id": 1})), "S");
        assert_eq!(content_text(&json!({"minutes": "# Hi"})), "# Hi");
        assert!(content_text(&json!({"weird": 1})).contains("\"weird\""));
        assert_eq!(content_text(&Value::Null), "");
    }
}
