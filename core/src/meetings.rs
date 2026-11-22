use crate::error::FenrirError;
use crate::meeting_store::{Meeting, MeetingStore};
use crate::ssh::Ssh;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FetchSummary {
    pub new_count: u32,
    pub total: u32,
}

/// Cached minutes, else read through `read` (given the server-side id) and cached.
pub fn minutes(store: &MeetingStore, id: i64, read: impl FnOnce(&str) -> Result<String, FenrirError>) -> Result<String, FenrirError> {
    if let Some(m) = store.cached_minutes(id)?.filter(|m| !m.is_empty()) {
        return Ok(m);
    }
    let text = read(&store.raw_id(id)?)?;
    store.set_minutes(id, &text)?;
    Ok(text)
}

pub fn slug(title: &str) -> String {
    let mut out = String::new();
    for c in title.to_lowercase().chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c);
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    let out: String = out.trim_end_matches('-').chars().take(50).collect();
    if out.is_empty() { "meeting".into() } else { out.trim_end_matches('-').into() }
}

pub fn file_name(m: &Meeting) -> String {
    format!("{}-{}.md", m.held_at.get(..10).unwrap_or("undated"), slug(&m.title))
}

fn index_body(meetings: &[Meeting]) -> String {
    let mut out = String::from("# Meetings\n\nAssigned by Fenrir.\n\n");
    for m in meetings {
        out += &format!("- {} [{}]({})\n", m.held_at.get(..10).unwrap_or(""), m.title, file_name(m));
    }
    out
}

/// The files an assignment writes under `<repo>/.harness/meetings/`: the meeting and a rebuilt
/// `index.md` from the project's meetings (which must already include `m`). Paths are `/`-joined.
pub fn plan_files(repo: &str, m: &Meeting, minutes: &str, all: &[Meeting]) -> Vec<(String, String)> {
    let dir = format!("{}/.harness/meetings", repo.trim_end_matches('/'));
    let body = if minutes.is_empty() { "_No minutes recorded yet._" } else { minutes };
    let doc = format!("# {}\n\n{} · {}\n\n{}\n", m.title, m.held_at.get(..10).unwrap_or(""), m.source_project, body);
    vec![(format!("{dir}/{}", file_name(m)), doc), (format!("{dir}/index.md"), index_body(all))]
}

fn write_all_local(files: &[(String, String)]) -> Result<(), FenrirError> {
    for (path, content) in files {
        if let Some(dir) = Path::new(path).parent() {
            std::fs::create_dir_all(dir).map_err(|e| FenrirError::Invalid(e.to_string()))?;
        }
        std::fs::write(path, content).map_err(|e| FenrirError::Invalid(e.to_string()))?;
    }
    Ok(())
}

/// Writes the meeting files into a local repo. Returns the meeting file path.
pub fn write_files(repo: &str, m: &Meeting, minutes: &str, all: &[Meeting]) -> Result<String, FenrirError> {
    let files = plan_files(repo, m, minutes, all);
    write_all_local(&files)?;
    Ok(files[0].0.clone())
}

/// Same, on `host` over ssh. Returns the remote meeting file path.
pub fn write_files_remote(ssh: &Ssh, host: &str, repo: &str, m: &Meeting, minutes: &str, all: &[Meeting]) -> Result<String, FenrirError> {
    let files = plan_files(repo, m, minutes, all);
    for (path, content) in &files {
        ssh.write_file(host, path, content.as_bytes())?;
    }
    Ok(files[0].0.clone())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(id: i64, title: &str, held: &str) -> Meeting {
        Meeting { id, title: title.into(), held_at: held.into(), source_project: "Alpha".into(), source: "docs".into(), has_minutes: true, project_id: Some(1), file_path: None }
    }

    #[test]
    fn slugs_titles() {
        assert_eq!(slug("Sprint 5: Kick-off / Q&A!"), "sprint-5-kick-off-q-a");
        assert_eq!(slug("!!!"), "meeting");
        assert_eq!(slug(&"a".repeat(80)).len(), 50);
    }

    #[test]
    fn writes_meeting_and_index() {
        let d = tempfile::tempdir().unwrap();
        let repo = d.path().to_str().unwrap();
        let a = m(1, "Kick-off", "2026-11-01T09:00:00");
        let b = m(2, "Review", "2026-11-05T09:00:00");
        let p = write_files(repo, &a, "## Decisions\n- ship", &[b.clone(), a.clone()]).unwrap();
        assert!(p.ends_with(".harness/meetings/2026-11-01-kick-off.md"));
        let doc = std::fs::read_to_string(&p).unwrap();
        assert!(doc.starts_with("# Kick-off\n\n2026-11-01 · Alpha"));
        assert!(doc.contains("## Decisions"));
        let idx = std::fs::read_to_string(d.path().join(".harness/meetings/index.md")).unwrap();
        assert!(idx.contains("- 2026-11-05 [Review](2026-11-05-review.md)"));
        assert!(idx.contains("- 2026-11-01 [Kick-off](2026-11-01-kick-off.md)"));
    }

    #[test]
    fn plans_remote_files_with_the_same_content_as_local() {
        let a = m(1, "Kick-off", "2026-11-01T09:00:00");
        let files = plan_files("/srv/repo/", &a, "## Decisions", &[a.clone()]);
        assert_eq!(files[0].0, "/srv/repo/.harness/meetings/2026-11-01-kick-off.md");
        assert_eq!(files[1].0, "/srv/repo/.harness/meetings/index.md");
        assert!(files[0].1.starts_with("# Kick-off\n\n2026-11-01 · Alpha\n\n## Decisions"));
        assert!(files[1].1.contains("[Kick-off](2026-11-01-kick-off.md)"));
        assert_eq!(
            crate::ssh::write_cmd(&files[0].0),
            "mkdir -p -- '/srv/repo/.harness/meetings' && cat > '/srv/repo/.harness/meetings/2026-11-01-kick-off.md.fenrir-tmp' \
             && mv -f -- '/srv/repo/.harness/meetings/2026-11-01-kick-off.md.fenrir-tmp' '/srv/repo/.harness/meetings/2026-11-01-kick-off.md'"
        );
    }
}
