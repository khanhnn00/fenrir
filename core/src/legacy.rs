use crate::connector::{Connector, Mapping};
use crate::error::FenrirError;
use crate::meeting_store::MeetingStore;

/// The two sources built into earlier versions, expressed as connectors so their stored meetings keep working.
/// Meetings from those versions have `source` = this id.
pub fn adopt(store: &MeetingStore, id: &str, endpoint: &str) -> Result<Connector, FenrirError> {
    if let Some(c) = store.connector(id)? {
        return Ok(c);
    }
    let (label, mapping) = match id {
        "novis" => ("Novis", Mapping {
            mode: "tools".into(),
            scope_tool: "list_projects".into(),
            scope_arg: "project_id".into(),
            list_tool: "recent_meetings".into(),
            limit_arg: "limit".into(),
            content_tool: "meeting_minutes".into(),
            content_arg: "meeting_id".into(),
        }),
        "xanima" => ("Xanima", Mapping {
            mode: "tools".into(),
            list_tool: "xanima_list_sessions".into(),
            content_tool: "xanima_summarize_session".into(),
            content_arg: "session_id".into(),
            ..Mapping::default()
        }),
        other => return Err(FenrirError::Invalid(format!("no earlier source named {other}"))),
    };
    store.save_connector(&Connector { id: id.into(), label: label.into(), endpoint: endpoint.into(), mapping, problem: None })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connector::{collect, content, fetch};
    use crate::mcp::Mcp;
    use serde_json::{json, Value};

    struct Old;
    impl Mcp for Old {
        fn call_tool(&mut self, name: &str, args: Value) -> Result<Value, FenrirError> {
            Ok(match name {
                "list_projects" => json!([{"project_id": "p1", "name": "Acme"}]),
                "recent_meetings" => {
                    assert_eq!(args, json!({"project_id": "p1", "limit": 30}));
                    json!([{"meeting_id": "m1", "title": "Kick-off", "held_at": "2026-11-01T09:00:00", "has_minutes": true}])
                }
                "meeting_minutes" => json!({"minutes": "# Hi"}),
                "xanima_list_sessions" => json!({"sessions": [{"id": "s1", "title": "Weekly", "started_at": "2026-11-10"}]}),
                "xanima_summarize_session" => json!({"summary": "S"}),
                _ => return Err(FenrirError::Network("no tool".into())),
            })
        }
        fn list_tools(&mut self) -> Result<Vec<Value>, FenrirError> { Ok(vec![]) }
        fn list_resources(&mut self) -> Result<Vec<Value>, FenrirError> { Ok(vec![]) }
        fn read_resource(&mut self, _: &str) -> Result<String, FenrirError> { Ok(String::new()) }
        fn has_resources(&self) -> bool { false }
    }

    #[test]
    fn an_old_database_keeps_its_meetings_and_assignments() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("fenrir.db");
        rusqlite::Connection::open(&db).unwrap().execute_batch(
            "CREATE TABLE meetings (id INTEGER PRIMARY KEY AUTOINCREMENT, external_id TEXT NOT NULL UNIQUE, source_project TEXT NOT NULL,
             title TEXT NOT NULL, held_at TEXT NOT NULL, has_minutes INTEGER NOT NULL, minutes TEXT, project_id INTEGER, file_path TEXT,
             source TEXT NOT NULL DEFAULT 'novis');
             INSERT INTO meetings (external_id, source_project, title, held_at, has_minutes, minutes, project_id, file_path, source)
               VALUES ('m1','Acme','Kick-off','2026-11-01T09:00:00',1,'# Cached',7,'/r/.harness/meetings/2026-11-01-kick-off.md','novis');
             INSERT INTO meetings (external_id, source_project, title, held_at, has_minutes, source)
               VALUES ('xanima:s1','Xanima','Weekly','2026-11-10',1,'xanima');",
        ).unwrap();

        let store = MeetingStore::open(&db).unwrap();
        let novis = adopt(&store, "novis", "https://n/mcp").unwrap();
        let xanima = adopt(&store, "xanima", "https://x/mcp/").unwrap();
        assert_eq!(adopt(&store, "novis", "ignored").unwrap().endpoint, "https://n/mcp");
        assert!(adopt(&store, "other", "u").is_err());

        // Fetching again updates the old rows instead of duplicating them.
        let r = fetch(&mut Old, &novis, &store).unwrap();
        assert_eq!((r.total, r.new_count), (1, 0));
        let r = fetch(&mut Old, &xanima, &store).unwrap();
        assert_eq!((r.total, r.new_count), (1, 0));

        assert_eq!(store.list(None).unwrap().len(), 1);
        let assigned = store.list(Some(7)).unwrap();
        assert_eq!(assigned.len(), 1);
        assert_eq!((assigned[0].title.as_str(), assigned[0].source.as_str()), ("Kick-off", "novis"));
        assert_eq!(assigned[0].file_path.as_deref(), Some("/r/.harness/meetings/2026-11-01-kick-off.md"));
        assert_eq!(store.cached_minutes(assigned[0].id).unwrap().as_deref(), Some("# Cached"));

        // Content is asked for under the server-side ids.
        assert_eq!(store.raw_id(assigned[0].id).unwrap(), "m1");
        assert_eq!(content(&mut Old, &novis.mapping, "m1").unwrap(), "# Hi");
        let x = store.list(None).unwrap();
        assert_eq!(store.raw_id(x[0].id).unwrap(), "s1");
        assert_eq!(content(&mut Old, &xanima.mapping, "s1").unwrap(), "S");
        assert_eq!(collect(&mut Old, &xanima.mapping, "Xanima", None).unwrap()[0].scope, "Xanima");
    }
}
