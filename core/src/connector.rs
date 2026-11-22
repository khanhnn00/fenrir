use crate::error::FenrirError;
use crate::extract::{content_text, first_text, item_id, list_in, DATE_KEYS, TITLE_KEYS};
use crate::mcp::Mcp;
use crate::meeting_store::{MeetingRow, MeetingStore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// How a connector reads its server. `resources` needs nothing else; `tools` names the tools to call.
/// Two-level servers (scopes, then items per scope) set `scope_tool`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct Mapping {
    /// `resources` or `tools`.
    pub mode: String,
    /// Optional tool listing scopes (projects, workspaces) with no arguments.
    pub scope_tool: String,
    /// Argument of `list_tool` that takes the scope's id.
    pub scope_arg: String,
    pub list_tool: String,
    /// Argument of `list_tool` that caps the result size, when it has one.
    pub limit_arg: String,
    pub content_tool: String,
    /// Argument of `content_tool` that takes the item's id.
    pub content_arg: String,
}

/// An MCP server the user added. The key lives in the Keychain, not here.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Connector {
    /// Empty when saving a new one; the store assigns it.
    pub id: String,
    pub label: String,
    pub endpoint: String,
    pub mapping: Mapping,
    /// Set when the stored mapping could not be read; the connector must be edited before it can fetch.
    pub problem: Option<String>,
}

/// What detection found on a server.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Detection {
    pub mapping: Mapping,
    /// False when nothing usable was found; `mapping` is then empty and `tools` helps filling it by hand.
    pub detected: bool,
    pub tools: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewItem {
    pub title: String,
    pub held_at: String,
    pub scope: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Item {
    pub raw_id: String,
    pub title: String,
    pub held_at: String,
    pub scope: String,
    pub has_content: bool,
}

const PAGE: u64 = 30;

fn bool_of(v: &Value) -> Option<bool> {
    ["has_minutes", "hasMinutes", "has_content"].iter().find_map(|k| v[*k].as_bool())
}

/// Items the mapping lists, at most `cap` (`None` = all). `label` names the scope when the server has none.
pub fn collect(client: &mut dyn Mcp, m: &Mapping, label: &str, cap: Option<usize>) -> Result<Vec<Item>, FenrirError> {
    let mut out = Vec::new();
    let full = |out: &Vec<Item>| cap.is_some_and(|c| out.len() >= c);
    if m.mode == "resources" {
        for r in client.list_resources()? {
            let Some(uri) = first_text(&r, &["uri"]) else { continue };
            let held = first_text(&r["annotations"], DATE_KEYS).or_else(|| first_text(&r, DATE_KEYS)).unwrap_or_default();
            out.push(Item {
                title: first_text(&r, TITLE_KEYS).unwrap_or_else(|| uri.clone()),
                raw_id: uri,
                held_at: held,
                scope: label.into(),
                has_content: true,
            });
            if full(&out) {
                break;
            }
        }
        return Ok(out);
    }
    if m.list_tool.is_empty() || m.content_tool.is_empty() {
        return Err(FenrirError::Invalid("the connector has no list tool or content tool set".into()));
    }
    let scopes: Vec<(Option<String>, String)> = if m.scope_tool.is_empty() {
        vec![(None, label.to_string())]
    } else {
        list_in(&client.call_tool(&m.scope_tool, json!({}))?)
            .iter()
            .filter_map(|s| {
                let id = item_id(s, &m.scope_arg)?;
                Some((Some(id.clone()), first_text(s, TITLE_KEYS).unwrap_or(id)))
            })
            .collect()
    };
    for (scope_id, scope_name) in scopes {
        let mut args = json!({});
        if let Some(id) = scope_id {
            args[&m.scope_arg] = json!(id);
        }
        if !m.limit_arg.is_empty() {
            args[&m.limit_arg] = json!(PAGE);
        }
        for it in list_in(&client.call_tool(&m.list_tool, args)?) {
            let Some(raw_id) = item_id(&it, &m.content_arg) else { continue };
            out.push(Item {
                raw_id,
                title: first_text(&it, TITLE_KEYS).unwrap_or_else(|| "Untitled".into()),
                held_at: first_text(&it, DATE_KEYS).unwrap_or_default(),
                scope: scope_name.clone(),
                has_content: bool_of(&it).unwrap_or(true),
            });
            if full(&out) {
                return Ok(out);
            }
        }
    }
    Ok(out)
}

/// Stores every item the connector lists; the stored key is `<connector id>:<item id>` unless the store already knows the bare id.
pub fn fetch(client: &mut dyn Mcp, c: &Connector, store: &MeetingStore) -> Result<crate::meetings::FetchSummary, FenrirError> {
    let items = collect(client, &c.mapping, &c.label, None)?;
    let mut new_count = 0;
    for i in &items {
        new_count += u32::from(store.upsert(&MeetingRow {
            external_id: &store.resolve_key(&c.id, &i.raw_id)?,
            source: &c.id,
            source_project: &i.scope,
            title: &i.title,
            held_at: &i.held_at,
            has_minutes: i.has_content,
        })?);
    }
    Ok(crate::meetings::FetchSummary { new_count, total: items.len() as u32 })
}

/// Text of one item.
pub fn content(client: &mut dyn Mcp, m: &Mapping, raw_id: &str) -> Result<String, FenrirError> {
    if m.mode == "resources" {
        return client.read_resource(raw_id);
    }
    Ok(content_text(&client.call_tool(&m.content_tool, json!({ m.content_arg.as_str(): raw_id }))?))
}

/// The first few items, to confirm a mapping before saving it.
pub fn preview(client: &mut dyn Mcp, m: &Mapping, label: &str) -> Result<Vec<PreviewItem>, FenrirError> {
    Ok(collect(client, m, label, Some(3))?
        .into_iter()
        .map(|i| PreviewItem { title: i.title, held_at: i.held_at, scope: i.scope })
        .collect())
}

struct Tool {
    name: String,
    required: Vec<String>,
    props: Vec<String>,
    string_arg: bool,
}

fn tool_info(t: &Value) -> Option<Tool> {
    let schema = &t["inputSchema"];
    let required: Vec<String> = schema["required"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default();
    let props = schema["properties"].as_object();
    let string_arg = required.len() == 1 && props.and_then(|p| p.get(&required[0])).map_or(true, |p| p["type"].as_str().map_or(true, |t| t == "string"));
    Some(Tool {
        name: t["name"].as_str()?.to_string(),
        props: props.map(|p| p.keys().cloned().collect()).unwrap_or_default(),
        required,
        string_arg,
    })
}

fn has(name: &str, words: &[&str]) -> bool {
    let n = name.to_lowercase();
    words.iter().any(|w| n.contains(w))
}

/// Picks list and content tools from `tools/list` by name and argument shape; `None` when nothing fits.
/// The preview, not this guess, is what the user confirms.
pub fn suggest(tools: &[Value]) -> Option<Mapping> {
    let tools: Vec<Tool> = tools.iter().filter_map(tool_info).collect();
    const LISTISH: &[&str] = &["list", "recent", "search", "sessions", "meetings", "notes", "recordings", "calls"];
    const SCOPEISH: &[&str] = &["project", "workspace", "folder", "team", "space", "channel", "org", "group"];
    const ITEMISH: &[&str] = &["meeting", "session", "recording", "call", "recent"];
    let score = |n: &str| -> u8 {
        if has(n, &["minutes", "summar", "transcript"]) { 3 } else if has(n, &["content", "detail", "note"]) { 2 } else if has(n, &["get", "read", "fetch"]) { 1 } else { 0 }
    };
    let content = tools
        .iter()
        .filter(|t| t.string_arg && !has(&t.name, &["list", "recent", "search"]) && score(&t.name) > 0)
        .max_by_key(|t| (score(&t.name), std::cmp::Reverse(t.name.clone())))?;
    let listy: Vec<&Tool> = tools.iter().filter(|t| t.name != content.name && has(&t.name, LISTISH)).collect();
    let flat = listy.iter().find(|t| t.required.is_empty() && !has(&t.name, SCOPEISH) || t.required.is_empty() && has(&t.name, ITEMISH));
    let scope = listy.iter().find(|t| t.required.is_empty() && has(&t.name, SCOPEISH) && !has(&t.name, ITEMISH));
    let scoped = listy.iter().find(|t| t.required.len() == 1 && has(&t.name, ITEMISH)).or_else(|| listy.iter().find(|t| t.required.len() == 1));
    let limit = |t: &Tool| t.props.iter().find(|p| *p == "limit").cloned().unwrap_or_default();
    let base = Mapping { mode: "tools".into(), content_tool: content.name.clone(), content_arg: content.required[0].clone(), ..Mapping::default() };
    match (flat, scope, scoped) {
        (Some(f), _, _) if scope.is_none() || has(&f.name, ITEMISH) => Some(Mapping { list_tool: f.name.clone(), limit_arg: limit(f), ..base }),
        (_, Some(sc), Some(l)) => Some(Mapping { scope_tool: sc.name.clone(), scope_arg: l.required[0].clone(), list_tool: l.name.clone(), limit_arg: limit(l), ..base }),
        (Some(f), _, _) => Some(Mapping { list_tool: f.name.clone(), limit_arg: limit(f), ..base }),
        _ => None,
    }
}

/// Works out how to read the server: `resources` when it exposes some, else a tool pair from `tools/list`.
pub fn detect(client: &mut dyn Mcp) -> Result<Detection, FenrirError> {
    if client.has_resources() && !client.list_resources().unwrap_or_default().is_empty() {
        return Ok(Detection { mapping: Mapping { mode: "resources".into(), ..Mapping::default() }, detected: true, tools: vec![] });
    }
    let tools = client.list_tools()?;
    let names = tools.iter().filter_map(|t| t["name"].as_str().map(String::from)).collect();
    Ok(match suggest(&tools) {
        Some(mapping) => Detection { mapping, detected: true, tools: names },
        None => Detection { mapping: Mapping { mode: "tools".into(), ..Mapping::default() }, detected: false, tools: names },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    /// Canned server: tool results by name, resources, and a call log.
    #[derive(Default)]
    pub struct Fake {
        pub tools: Vec<Value>,
        pub results: HashMap<String, Value>,
        pub resources: Vec<Value>,
        pub texts: HashMap<String, String>,
        pub announce_resources: bool,
        pub calls: Vec<(String, Value)>,
    }

    impl Mcp for Fake {
        fn call_tool(&mut self, name: &str, args: Value) -> Result<Value, FenrirError> {
            self.calls.push((name.into(), args));
            self.results.get(name).cloned().ok_or_else(|| FenrirError::Network(format!("no tool {name}")))
        }
        fn list_tools(&mut self) -> Result<Vec<Value>, FenrirError> {
            Ok(self.tools.clone())
        }
        fn list_resources(&mut self) -> Result<Vec<Value>, FenrirError> {
            Ok(self.resources.clone())
        }
        fn read_resource(&mut self, uri: &str) -> Result<String, FenrirError> {
            self.texts.get(uri).cloned().ok_or_else(|| FenrirError::Network("no resource".into()))
        }
        fn has_resources(&self) -> bool {
            self.announce_resources
        }
    }

    fn tool(name: &str, required: &[&str], props: &[&str]) -> Value {
        let p: serde_json::Map<String, Value> = props.iter().map(|k| (k.to_string(), json!({"type": if *k == "limit" { "integer" } else { "string" }}))).collect();
        json!({"name": name, "description": "", "inputSchema": {"type": "object", "properties": p, "required": required}})
    }

    fn two_level() -> Fake {
        let mut f = Fake {
            tools: vec![
                tool("list_projects", &[], &[]),
                tool("recent_meetings", &["project_id"], &["project_id", "limit"]),
                tool("meeting_minutes", &["meeting_id"], &["meeting_id"]),
                tool("search_notes", &["query"], &["query"]),
            ],
            ..Fake::default()
        };
        f.results.insert("list_projects".into(), json!([{"project_id": "p1", "name": "Alpha"}, {"project_id": "p2", "name": "Beta"}]));
        f.results.insert("recent_meetings".into(), json!([{"meeting_id": "m1", "title": "Kick-off", "held_at": "2026-11-01T09:00:00", "has_minutes": true}, {"meeting_id": "m2", "title": "Review", "held_at": "2026-11-02", "has_minutes": false}, {"title": "no id"}]));
        f.results.insert("meeting_minutes".into(), json!({"minutes": "# Notes"}));
        f
    }

    fn flat() -> Fake {
        let mut f = Fake {
            tools: vec![tool("list_sessions", &[], &[]), tool("summarize_session", &["session_id"], &["session_id"])],
            ..Fake::default()
        };
        f.results.insert("list_sessions".into(), json!({"sessions": [{"id": "s1", "title": "Weekly", "started_at": "2026-11-10T09:00:00Z"}, {"session_id": 7, "name": "Retro", "created_at": "2026-11-11"}, {"title": "no id"}]}));
        f.results.insert("summarize_session".into(), json!({"summary": "S"}));
        f
    }

    #[test]
    fn detects_two_level_tools() {
        let d = detect(&mut two_level()).unwrap();
        assert!(d.detected);
        let m = d.mapping;
        assert_eq!((m.mode.as_str(), m.scope_tool.as_str(), m.scope_arg.as_str()), ("tools", "list_projects", "project_id"));
        assert_eq!((m.list_tool.as_str(), m.limit_arg.as_str()), ("recent_meetings", "limit"));
        assert_eq!((m.content_tool.as_str(), m.content_arg.as_str()), ("meeting_minutes", "meeting_id"));
        assert_eq!(d.tools.len(), 4);
    }

    #[test]
    fn detects_flat_tools() {
        let m = detect(&mut flat()).unwrap().mapping;
        assert_eq!((m.scope_tool.as_str(), m.list_tool.as_str(), m.limit_arg.as_str()), ("", "list_sessions", ""));
        assert_eq!((m.content_tool.as_str(), m.content_arg.as_str()), ("summarize_session", "session_id"));
    }

    #[test]
    fn reports_when_nothing_fits() {
        let mut f = Fake { tools: vec![tool("ping", &[], &[])], ..Fake::default() };
        let d = detect(&mut f).unwrap();
        assert!(!d.detected);
        assert_eq!(d.tools, ["ping"]);
    }

    #[test]
    fn resources_mode_wins_when_the_server_has_resources() {
        let mut f = flat();
        f.announce_resources = true;
        f.resources = vec![json!({"uri": "mem://a", "name": "Standup", "annotations": {"lastModified": "2026-11-03T10:00:00Z"}}), json!({"name": "no uri"})];
        f.texts.insert("mem://a".into(), "# Standup".into());
        let m = detect(&mut f).unwrap().mapping;
        assert_eq!(m.mode, "resources");
        let items = collect(&mut f, &m, "Docs", None).unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!((items[0].title.as_str(), items[0].held_at.as_str(), items[0].scope.as_str()), ("Standup", "2026-11-03T10:00:00Z", "Docs"));
        assert_eq!(content(&mut f, &m, "mem://a").unwrap(), "# Standup");
    }

    #[test]
    fn announced_but_empty_resources_fall_back_to_tools() {
        let mut f = flat();
        f.announce_resources = true;
        assert_eq!(detect(&mut f).unwrap().mapping.mode, "tools");
    }

    #[test]
    fn lists_scopes_then_items_per_scope() {
        let mut f = two_level();
        let m = detect(&mut f).unwrap().mapping;
        let items = collect(&mut f, &m, "X", None).unwrap();
        assert_eq!(items.iter().map(|i| (i.scope.as_str(), i.raw_id.as_str())).collect::<Vec<_>>(), [("Alpha", "m1"), ("Alpha", "m2"), ("Beta", "m1"), ("Beta", "m2")]);
        assert!(items[0].has_content && !items[1].has_content);
        assert_eq!(f.calls[1], ("recent_meetings".into(), json!({"project_id": "p1", "limit": 30})));
        assert_eq!(content(&mut f, &m, "m1").unwrap(), "# Notes");
        assert_eq!(f.calls.last().unwrap(), &("meeting_minutes".to_string(), json!({"meeting_id": "m1"})));
    }

    #[test]
    fn previews_the_first_three() {
        let mut f = two_level();
        let m = detect(&mut f).unwrap().mapping;
        let p = preview(&mut f, &m, "X").unwrap();
        assert_eq!(p.len(), 3);
        assert_eq!(p[0], PreviewItem { title: "Kick-off".into(), held_at: "2026-11-01T09:00:00".into(), scope: "Alpha".into() });
    }

    #[test]
    fn reads_flat_lists_tolerantly() {
        let mut f = flat();
        let m = detect(&mut f).unwrap().mapping;
        let items = collect(&mut f, &m, "Sessions", None).unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!((items[0].raw_id.as_str(), items[0].title.as_str(), items[0].held_at.as_str(), items[0].scope.as_str()), ("s1", "Weekly", "2026-11-10T09:00:00Z", "Sessions"));
        assert_eq!((items[1].raw_id.as_str(), items[1].title.as_str(), items[1].held_at.as_str()), ("7", "Retro", "2026-11-11"));
        assert_eq!(content(&mut f, &m, "s1").unwrap(), "S");
    }

    #[test]
    fn fetch_stores_prefixed_ids_and_is_idempotent() {
        let store = MeetingStore::open_memory().unwrap();
        let mut f = flat();
        let c = Connector { id: "sess".into(), label: "Sessions".into(), endpoint: "https://x".into(), mapping: detect(&mut f).unwrap().mapping, problem: None };
        let r = fetch(&mut f, &c, &store).unwrap();
        assert_eq!((r.total, r.new_count), (2, 2));
        let r = fetch(&mut f, &c, &store).unwrap();
        assert_eq!((r.total, r.new_count), (2, 0));
        let m = &store.list(None).unwrap()[0];
        assert_eq!(m.source, "sess");
        assert_eq!(store.raw_id(m.id).unwrap(), "7");
    }

    #[test]
    fn an_unset_tools_mapping_is_an_error() {
        let m = Mapping { mode: "tools".into(), ..Mapping::default() };
        assert!(collect(&mut Fake::default(), &m, "X", None).is_err());
    }
}
