use crate::connector::{Connector, Mapping};
use crate::error::FenrirError;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Meeting {
    pub id: i64,
    pub title: String,
    /// ISO timestamp from the connector.
    pub held_at: String,
    /// Scope the item came from (a project name, or the connector label).
    pub source_project: String,
    /// Id of the connector it came from.
    pub source: String,
    pub has_minutes: bool,
    /// Fenrir project the meeting was assigned to.
    pub project_id: Option<i64>,
    pub file_path: Option<String>,
}

pub struct MeetingRow<'a> {
    pub external_id: &'a str,
    pub source: &'a str,
    pub source_project: &'a str,
    pub title: &'a str,
    pub held_at: &'a str,
    pub has_minutes: bool,
}

pub struct MeetingStore {
    conn: Connection,
}

const COLS: &str = "id, title, held_at, source_project, source, has_minutes, project_id, file_path";

fn meeting(r: &rusqlite::Row) -> rusqlite::Result<Meeting> {
    Ok(Meeting {
        id: r.get(0)?,
        title: r.get(1)?,
        held_at: r.get(2)?,
        source_project: r.get(3)?,
        source: r.get(4)?,
        has_minutes: r.get(5)?,
        project_id: r.get(6)?,
        file_path: r.get(7)?,
    })
}

impl MeetingStore {
    pub fn open(db_path: &Path) -> Result<Self, FenrirError> {
        Self::init(Connection::open(db_path)?)
    }

    #[cfg(test)]
    pub fn open_memory() -> Result<Self, FenrirError> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(conn: Connection) -> Result<Self, FenrirError> {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS meetings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                external_id TEXT NOT NULL UNIQUE,
                source_project TEXT NOT NULL,
                title TEXT NOT NULL,
                held_at TEXT NOT NULL,
                has_minutes INTEGER NOT NULL,
                minutes TEXT,
                project_id INTEGER,
                file_path TEXT
            );
            CREATE TABLE IF NOT EXISTS connectors (
                id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                endpoint TEXT NOT NULL,
                mapping TEXT NOT NULL
            );",
        )?;
        let has_source: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('meetings') WHERE name = 'source'")?
            .exists([])?;
        if !has_source {
            // Databases from before connectors held a single built-in source.
            conn.execute("ALTER TABLE meetings ADD COLUMN source TEXT NOT NULL DEFAULT 'novis'", [])?;
        }
        Ok(MeetingStore { conn })
    }

    /// Inserts or refreshes a meeting; returns true when it was not known before.
    pub fn upsert(&self, m: &MeetingRow) -> Result<bool, FenrirError> {
        let known: Option<i64> = self
            .conn
            .query_row("SELECT id FROM meetings WHERE external_id = ?1", [m.external_id], |r| r.get(0))
            .optional()?;
        if known.is_some() {
            self.conn.execute(
                "UPDATE meetings SET title=?2, held_at=?3, has_minutes=?4, source_project=?5, source=?6 WHERE external_id=?1",
                params![m.external_id, m.title, m.held_at, m.has_minutes, m.source_project, m.source],
            )?;
            return Ok(false);
        }
        self.conn.execute(
            "INSERT INTO meetings (external_id, source_project, title, held_at, has_minutes, source) VALUES (?1,?2,?3,?4,?5,?6)",
            params![m.external_id, m.source_project, m.title, m.held_at, m.has_minutes, m.source],
        )?;
        Ok(true)
    }

    pub fn get(&self, id: i64) -> Result<Option<Meeting>, FenrirError> {
        let sql = format!("SELECT {COLS} FROM meetings WHERE id = ?1");
        Ok(self.conn.query_row(&sql, [id], meeting).optional()?)
    }

    /// The id the connector's server knows the meeting by (the stored key minus its `<connector>:` prefix).
    pub fn raw_id(&self, id: i64) -> Result<String, FenrirError> {
        let (ext, source): (String, String) =
            self.conn.query_row("SELECT external_id, source FROM meetings WHERE id = ?1", [id], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(ext.strip_prefix(&format!("{source}:")).map(String::from).unwrap_or(ext))
    }

    /// Key a fetched item is stored under: `<connector>:<id>`, or the bare id when an earlier version stored it that way.
    pub fn resolve_key(&self, connector: &str, raw: &str) -> Result<String, FenrirError> {
        let bare: Option<i64> = self
            .conn
            .query_row("SELECT id FROM meetings WHERE external_id = ?1 AND source = ?2", params![raw, connector], |r| r.get(0))
            .optional()?;
        Ok(if bare.is_some() { raw.into() } else { format!("{connector}:{raw}") })
    }

    pub fn connectors(&self) -> Result<Vec<Connector>, FenrirError> {
        let mut stmt = self.conn.prepare("SELECT id, label, endpoint, mapping FROM connectors ORDER BY label COLLATE NOCASE, id")?;
        let rows = stmt.query_map([], |r| {
            let m: String = r.get(3)?;
            let parsed = serde_json::from_str::<Mapping>(&m);
            Ok(Connector {
                id: r.get(0)?,
                label: r.get(1)?,
                endpoint: r.get(2)?,
                problem: parsed.as_ref().err().map(|e| format!("stored mapping is unreadable: {e}")),
                mapping: parsed.unwrap_or_default(),
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn connector(&self, id: &str) -> Result<Option<Connector>, FenrirError> {
        Ok(self.connectors()?.into_iter().find(|c| c.id == id))
    }

    /// Inserts a connector (empty id: one is made from the label) or updates the one with that id. Returns it as stored.
    pub fn save_connector(&self, c: &Connector) -> Result<Connector, FenrirError> {
        let mut c = c.clone();
        c.label = c.label.trim().into();
        c.endpoint = c.endpoint.trim().into();
        if c.label.is_empty() || c.endpoint.is_empty() {
            return Err(FenrirError::Invalid("a connector needs a name and a URL".into()));
        }
        if c.id.is_empty() {
            let base = crate::meetings::slug(&c.label);
            let taken: Vec<String> = self.connectors()?.into_iter().map(|x| x.id).collect();
            c.id = (1..).map(|n| if n == 1 { base.clone() } else { format!("{base}-{n}") }).find(|id| !taken.contains(id)).unwrap();
        }
        let mapping = serde_json::to_string(&c.mapping).map_err(|e| FenrirError::Invalid(e.to_string()))?;
        self.conn.execute(
            "INSERT INTO connectors (id, label, endpoint, mapping) VALUES (?1,?2,?3,?4)
             ON CONFLICT(id) DO UPDATE SET label=?2, endpoint=?3, mapping=?4",
            params![c.id, c.label, c.endpoint, mapping],
        )?;
        Ok(c)
    }

    /// Removes the connector; its stored meetings stay.
    pub fn delete_connector(&self, id: &str) -> Result<(), FenrirError> {
        self.conn.execute("DELETE FROM connectors WHERE id = ?1", [id])?;
        Ok(())
    }

    /// `None` lists unassigned meetings, `Some(p)` those assigned to project `p`. Newest first.
    pub fn list(&self, project_id: Option<i64>) -> Result<Vec<Meeting>, FenrirError> {
        let sql = format!(
            "SELECT {COLS} FROM meetings WHERE project_id IS ?1 ORDER BY held_at DESC"
        );
        let mut stmt = self.conn.prepare(&sql)?;
        let rows = stmt.query_map([project_id], meeting)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn cached_minutes(&self, id: i64) -> Result<Option<String>, FenrirError> {
        Ok(self
            .conn
            .query_row("SELECT minutes FROM meetings WHERE id = ?1", [id], |r| r.get(0))?)
    }

    pub fn set_minutes(&self, id: i64, minutes: &str) -> Result<(), FenrirError> {
        self.conn.execute(
            "UPDATE meetings SET minutes = ?2, has_minutes = ?3 WHERE id = ?1",
            params![id, minutes, !minutes.is_empty()],
        )?;
        Ok(())
    }

    pub fn assign(&self, id: i64, project_id: i64, file_path: &str) -> Result<(), FenrirError> {
        self.conn.execute(
            "UPDATE meetings SET project_id = ?2, file_path = ?3 WHERE id = ?1",
            params![id, project_id, file_path],
        )?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row<'a>(ext: &'a str, held: &'a str) -> MeetingRow<'a> {
        MeetingRow { external_id: ext, source: "docs", source_project: "P", title: "Sync", held_at: held, has_minutes: false }
    }

    #[test]
    fn adds_source_column_to_an_older_database() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("old.db");
        rusqlite::Connection::open(&db).unwrap().execute_batch(
            "CREATE TABLE meetings (id INTEGER PRIMARY KEY AUTOINCREMENT, external_id TEXT NOT NULL UNIQUE, source_project TEXT NOT NULL,
             title TEXT NOT NULL, held_at TEXT NOT NULL, has_minutes INTEGER NOT NULL, minutes TEXT, project_id INTEGER, file_path TEXT);
             INSERT INTO meetings (external_id, source_project, title, held_at, has_minutes) VALUES ('a','P','Old','2026-01-01',0);",
        ).unwrap();
        let s = MeetingStore::open(&db).unwrap();
        assert_eq!(s.list(None).unwrap()[0].source, "novis");
        assert_eq!(s.raw_id(1).unwrap(), "a");
        MeetingStore::open(&db).unwrap();
    }

    #[test]
    fn keys_are_prefixed_unless_an_older_bare_key_exists() {
        let s = MeetingStore::open_memory().unwrap();
        assert_eq!(s.resolve_key("docs", "a").unwrap(), "docs:a");
        s.upsert(&row("a", "2026-11-01")).unwrap();
        assert_eq!(s.resolve_key("docs", "a").unwrap(), "a");
        assert_eq!(s.resolve_key("other", "a").unwrap(), "other:a");
        assert_eq!(s.raw_id(1).unwrap(), "a");
        s.upsert(&MeetingRow { external_id: "docs:b", ..row("", "2026-11-02") }).unwrap();
        assert_eq!(s.raw_id(2).unwrap(), "b");
    }

    #[test]
    fn saves_connectors_with_unique_ids() {
        let s = MeetingStore::open_memory().unwrap();
        let c = Connector { id: String::new(), label: " Team Notes ".into(), endpoint: "https://x/mcp".into(), mapping: Mapping { mode: "resources".into(), ..Mapping::default() }, problem: None };
        let a = s.save_connector(&c).unwrap();
        let b = s.save_connector(&c).unwrap();
        assert_eq!((a.id.as_str(), b.id.as_str()), ("team-notes", "team-notes-2"));
        assert_eq!(s.connector("team-notes").unwrap().unwrap().mapping.mode, "resources");
        s.save_connector(&Connector { label: "Renamed".into(), ..a.clone() }).unwrap();
        assert_eq!(s.connectors().unwrap().len(), 2);
        assert_eq!(s.connector("team-notes").unwrap().unwrap().label, "Renamed");
        s.delete_connector("team-notes").unwrap();
        assert!(s.connector("team-notes").unwrap().is_none());
        assert!(s.save_connector(&Connector { endpoint: " ".into(), ..c }).is_err());
    }

    #[test]
    fn a_bad_stored_mapping_is_flagged_not_hidden() {
        let s = MeetingStore::open_memory().unwrap();
        s.conn.execute("INSERT INTO connectors (id, label, endpoint, mapping) VALUES ('x','X','https://x','{not json')", []).unwrap();
        let c = s.connector("x").unwrap().unwrap();
        assert!(c.problem.unwrap().contains("unreadable"));
        assert_eq!(c.mapping, Mapping::default());
    }

    #[test]
    fn upsert_list_assign() {
        let s = MeetingStore::open_memory().unwrap();
        assert!(s.upsert(&row("a", "2026-11-01T10:00:00")).unwrap());
        assert!(s.upsert(&row("b", "2026-11-02T10:00:00")).unwrap());
        assert!(!s.upsert(&row("a", "2026-11-01T10:00:00")).unwrap());
        let un = s.list(None).unwrap();
        assert_eq!(un.iter().map(|m| m.held_at.as_str()).collect::<Vec<_>>(), ["2026-11-02T10:00:00", "2026-11-01T10:00:00"]);
        s.assign(un[0].id, 9, "/r/.harness/meetings/x.md").unwrap();
        assert_eq!(s.list(None).unwrap().len(), 1);
        assert_eq!(s.list(Some(9)).unwrap()[0].file_path.as_deref(), Some("/r/.harness/meetings/x.md"));
        s.set_minutes(un[0].id, "# Notes").unwrap();
        assert_eq!(s.cached_minutes(un[0].id).unwrap().as_deref(), Some("# Notes"));
    }
}
