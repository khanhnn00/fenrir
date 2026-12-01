//! Discovers available Claude Code and Antigravity skills for a project (local or remote).

use crate::error::FenrirError;
use crate::events::AgentKind;
use crate::ssh::{quote, Ssh};
use std::collections::HashSet;
use std::fs;
use std::path::Path;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SkillInfo {
    pub agent: AgentKind,
    pub name: String,
    pub description: String,
    /// `"project"` or `"global"`.
    pub scope: String,
    /// Path to the skill's `SKILL.md` file.
    pub path: String,
}

const MARKER: &str = "===FENRIR_SKILL===";

/// Extracts `(name, description)` from YAML frontmatter of a `SKILL.md` file.
pub fn parse_frontmatter(text: &str, fallback_name: &str) -> (String, String) {
    let mut name = String::new();
    let mut desc = String::new();
    let mut lines = text.lines();
    if lines.next().map(str::trim) != Some("---") {
        return (fallback_name.into(), String::new());
    }
    let mut in_desc_block = false;
    let mut desc_parts: Vec<String> = Vec::new();
    for line in lines {
        let trimmed = line.trim();
        if trimmed == "---" {
            break;
        }
        if in_desc_block {
            if line.starts_with(' ') || line.starts_with('\t') {
                if !trimmed.is_empty() {
                    desc_parts.push(trimmed.to_string());
                }
                continue;
            } else {
                in_desc_block = false;
            }
        }
        if let Some(rest) = line.strip_prefix("name:") {
            let v = unquote(rest.trim());
            if !v.is_empty() {
                name = v;
            }
        } else if let Some(rest) = line.strip_prefix("description:") {
            let v = rest.trim();
            if matches!(v, ">" | ">-" | ">+" | "|" | "|-" | "|+") {
                in_desc_block = true;
            } else {
                desc = unquote(v);
            }
        }
    }
    if desc.is_empty() && !desc_parts.is_empty() {
        desc = desc_parts.join(" ");
    }
    if name.is_empty() {
        name = fallback_name.into();
    }
    (name, desc)
}

fn unquote(s: &str) -> String {
    if s.len() >= 2 && ((s.starts_with('"') && s.ends_with('"')) || (s.starts_with('\'') && s.ends_with('\''))) {
        s[1..s.len() - 1].to_string()
    } else {
        s.to_string()
    }
}

fn fallback_name(skill_md: &Path) -> String {
    skill_md
        .parent()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("skill")
        .to_string()
}

fn scan_dir(dir: &Path, agent: AgentKind, scope: &str, seen: &mut HashSet<(u8, String)>, out: &mut Vec<SkillInfo>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    let mut dirs: Vec<_> = entries.flatten().map(|e| e.path()).collect();
    dirs.sort();
    for entry in dirs {
        let md = entry.join("SKILL.md");
        if !md.is_file() {
            continue;
        }
        let Ok(text) = fs::read_to_string(&md) else { continue };
        let (name, description) = parse_frontmatter(&text, &fallback_name(&md));
        let key = (if agent == AgentKind::Claude { 0 } else { 1 }, name.to_lowercase());
        if seen.insert(key) {
            out.push(SkillInfo {
                agent,
                name,
                description,
                scope: scope.into(),
                path: md.to_string_lossy().into_owned(),
            });
        }
    }
}

/// Lists available Claude Code and Antigravity skills on this Mac for `project_path`.
/// Project-level skills take precedence over global ones with the same name.
pub fn list_local(home: &Path, project_path: &Path) -> Vec<SkillInfo> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();

    // Claude Code: project then global
    scan_dir(&project_path.join(".claude/skills"), AgentKind::Claude, "project", &mut seen, &mut out);
    scan_dir(&home.join(".claude/skills"), AgentKind::Claude, "global", &mut seen, &mut out);

    // Antigravity: project then global
    scan_dir(&project_path.join(".agents/skills"), AgentKind::Agy, "project", &mut seen, &mut out);
    scan_dir(&project_path.join(".agent/skills"), AgentKind::Agy, "project", &mut seen, &mut out);
    scan_dir(&home.join(".agents/skills"), AgentKind::Agy, "global", &mut seen, &mut out);
    scan_dir(&home.join(".gemini/config/skills"), AgentKind::Agy, "global", &mut seen, &mut out);
    scan_dir(&home.join(".gemini/antigravity/skills"), AgentKind::Agy, "global", &mut seen, &mut out);

    sort_skills(&mut out);
    out
}

fn sort_skills(skills: &mut [SkillInfo]) {
    skills.sort_by(|a, b| {
        let ag = |k: AgentKind| if k == AgentKind::Claude { 0 } else { 1 };
        let sc = |s: &str| if s == "project" { 0 } else { 1 };
        (ag(a.agent), sc(&a.scope), a.name.to_lowercase()).cmp(&(ag(b.agent), sc(&b.scope), b.name.to_lowercase()))
    });
}

/// Builds the remote POSIX shell script that emits headers + frontmatter of every discovered SKILL.md.
pub fn remote_cmd(project_path: &str) -> String {
    let p = quote(project_path);
    format!(
        "scan() {{ ag=\"$1\"; sc=\"$2\"; d=\"$3\"; [ -d \"$d\" ] || return; \
         for f in \"$d\"/*/SKILL.md; do [ -f \"$f\" ] || continue; \
         printf '%s%s\\t%s\\t%s\\n' '{MARKER}' \"$ag\" \"$sc\" \"$f\"; head -n 40 \"$f\"; printf '\\n'; done; }}; \
         P={p}; \
         scan claude project \"$P/.claude/skills\"; \
         scan claude global \"$HOME/.claude/skills\"; \
         scan agy project \"$P/.agents/skills\"; \
         scan agy project \"$P/.agent/skills\"; \
         scan agy global \"$HOME/.agents/skills\"; \
         scan agy global \"$HOME/.gemini/config/skills\"; \
         scan agy global \"$HOME/.gemini/antigravity/skills\"; true"
    )
}

pub fn parse_remote_output(output: &str) -> Vec<SkillInfo> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut current: Option<(AgentKind, String, String, String)> = None;

    let flush = |cur: Option<(AgentKind, String, String, String)>, seen: &mut HashSet<(u8, String)>, out: &mut Vec<SkillInfo>| {
        let Some((agent, scope, path, body)) = cur else { return };
        let (name, description) = parse_frontmatter(&body, &fallback_name(Path::new(&path)));
        let key = (if agent == AgentKind::Claude { 0 } else { 1 }, name.to_lowercase());
        if seen.insert(key) {
            out.push(SkillInfo { agent, name, description, scope, path });
        }
    };

    for line in output.lines() {
        if let Some(rest) = line.strip_prefix(MARKER) {
            flush(current.take(), &mut seen, &mut out);
            let mut parts = rest.splitn(3, '\t');
            if let (Some(ag), Some(sc), Some(path)) = (parts.next(), parts.next(), parts.next()) {
                let agent = if ag == "agy" { AgentKind::Agy } else { AgentKind::Claude };
                current = Some((agent, sc.to_string(), path.to_string(), String::new()));
            }
        } else if let Some((_, _, _, ref mut body)) = current {
            body.push_str(line);
            body.push('\n');
        }
    }
    flush(current.take(), &mut seen, &mut out);
    sort_skills(&mut out);
    out
}

pub fn list_remote(ssh: &Ssh, host: &str, project_path: &str) -> Result<Vec<SkillInfo>, FenrirError> {
    let out = ssh.run(host, &remote_cmd(project_path), None, Duration::from_secs(15))?;
    Ok(parse_remote_output(&out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_inline_and_multiline_frontmatter() {
        let inline = "---\nname: \"deploy-check\"\ndescription: 'Verify staging before deploy'\n---\n# Body";
        assert_eq!(parse_frontmatter(inline, "fallback"), ("deploy-check".into(), "Verify staging before deploy".into()));

        let folded = "---\nname: agy-customizations\ndescription: >-\n  Comprehensive guide for\n  Antigravity customizations.\n---\n";
        assert_eq!(
            parse_frontmatter(folded, "fallback"),
            ("agy-customizations".into(), "Comprehensive guide for Antigravity customizations.".into())
        );

        assert_eq!(parse_frontmatter("# No frontmatter", "my-skill"), ("my-skill".into(), String::new()));
    }

    #[test]
    fn discovers_and_separates_claude_and_agy_skills_with_project_precedence() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let proj = dir.path().join("proj");
        fs::create_dir_all(proj.join(".claude/skills/review")).unwrap();
        fs::write(proj.join(".claude/skills/review/SKILL.md"), "---\nname: review\ndescription: Project review\n---\n").unwrap();
        fs::create_dir_all(home.join(".claude/skills/review")).unwrap();
        fs::write(home.join(".claude/skills/review/SKILL.md"), "---\nname: review\ndescription: Global review\n---\n").unwrap();
        fs::create_dir_all(home.join(".claude/skills/ship")).unwrap();
        fs::write(home.join(".claude/skills/ship/SKILL.md"), "---\nname: ship\ndescription: Ship code\n---\n").unwrap();

        fs::create_dir_all(proj.join(".agents/skills/refactor")).unwrap();
        fs::write(proj.join(".agents/skills/refactor/SKILL.md"), "---\nname: refactor\ndescription: Safe refactor\n---\n").unwrap();
        fs::create_dir_all(home.join(".agents/skills/no-mistakes")).unwrap();
        fs::write(home.join(".agents/skills/no-mistakes/SKILL.md"), "---\nname: no-mistakes\ndescription: Validate changes\n---\n").unwrap();

        let skills = list_local(&home, &proj);
        assert_eq!(skills.len(), 4);
        let claude: Vec<_> = skills.iter().filter(|s| s.agent == AgentKind::Claude).collect();
        let agy: Vec<_> = skills.iter().filter(|s| s.agent == AgentKind::Agy).collect();
        assert_eq!(claude.len(), 2);
        assert_eq!(claude[0].name, "review");
        assert_eq!(claude[0].scope, "project");
        assert_eq!(claude[0].description, "Project review");
        assert_eq!(claude[1].name, "ship");
        assert_eq!(claude[1].scope, "global");
        assert_eq!(agy.len(), 2);
        assert_eq!(agy[0].name, "refactor");
        assert_eq!(agy[1].name, "no-mistakes");
    }

    #[test]
    fn remote_script_runs_through_sh_and_parses_output() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let proj = dir.path().join("proj");
        fs::create_dir_all(home.join(".gemini/config/skills/helper")).unwrap();
        fs::write(home.join(".gemini/config/skills/helper/SKILL.md"), "---\nname: helper\ndescription: Remote agy skill\n---\n").unwrap();
        let out = std::process::Command::new("sh")
            .arg("-c")
            .arg(remote_cmd(proj.to_str().unwrap()))
            .env("HOME", &home)
            .output()
            .unwrap();
        let parsed = parse_remote_output(&String::from_utf8_lossy(&out.stdout));
        assert_eq!(parsed.len(), 1);
        assert_eq!((parsed[0].agent, parsed[0].name.as_str(), parsed[0].description.as_str()), (AgentKind::Agy, "helper", "Remote agy skill"));
    }
}
