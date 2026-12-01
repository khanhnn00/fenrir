use crate::error::FenrirError;
use crate::ssh::{quote, Ssh};
use serde_json::{json, Value};
use std::time::Duration;

const HOOK_SCRIPT: &str = include_str!("../../scripts/fenrir-hook.cjs");
const NO_FILE: &str = "__FENRIR_NOFILE__";
const EVENTS: [&str; 5] = ["UserPromptSubmit", "Stop", "Notification", "SubagentStart", "SubagentStop"];
const AGY_FLAT_EVENTS: [&str; 3] = ["SessionStart", "PreInvocation", "Stop"];

/// Run by Claude Code on the host; `$HOME` is expanded by the shell that runs hook commands.
pub const HOOK_COMMAND: &str = "node \"$HOME/.fenrir/fenrir-hook.cjs\"";
/// Run by Antigravity CLI on the host (`--agy` guarantees JSON `{}` stdout even on parse errors).
pub const AGY_HOOK_COMMAND: &str = "node \"$HOME/.fenrir/fenrir-hook.cjs\" --agy";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RemoteHookStatus {
    pub claude: bool,
    pub agy: bool,
}

/// Settings with the Fenrir hook added to each tracked Claude Code event, or `None` when already wired.
pub fn wire_settings(existing: Option<&str>) -> Result<Option<String>, FenrirError> {
    let mut v: Value = match existing.map(str::trim).filter(|s| !s.is_empty()) {
        Some(t) => serde_json::from_str(t).map_err(|e| FenrirError::Invalid(format!("remote settings.json is not valid JSON: {e}")))?,
        None => json!({}),
    };
    let root = v.as_object_mut().ok_or_else(|| FenrirError::Invalid("remote settings.json is not an object".into()))?;
    let hooks = root.entry("hooks").or_insert_with(|| json!({}));
    let hooks = hooks.as_object_mut().ok_or_else(|| FenrirError::Invalid("remote settings.json `hooks` is not an object".into()))?;
    let mut changed = false;
    for ev in EVENTS {
        let groups = hooks.entry(ev).or_insert_with(|| json!([]));
        let groups = groups.as_array_mut().ok_or_else(|| FenrirError::Invalid(format!("remote hooks.{ev} is not a list")))?;
        let wired = groups.iter().any(|g| {
            g["hooks"].as_array().is_some_and(|hs| hs.iter().any(|h| h["command"].as_str().is_some_and(|c| c.contains("fenrir-hook.cjs"))))
        });
        if !wired {
            groups.push(json!({"hooks": [{"type": "command", "command": HOOK_COMMAND, "timeout": 5}]}));
            changed = true;
        }
    }
    Ok(changed.then(|| serde_json::to_string_pretty(&v).unwrap() + "\n"))
}

/// Antigravity `~/.gemini/config/hooks.json` with the Fenrir hook wired, or `None` when already wired.
pub fn wire_agy_hooks(existing: Option<&str>) -> Result<Option<String>, FenrirError> {
    let mut v: Value = match existing.map(str::trim).filter(|s| !s.is_empty()) {
        Some(t) => serde_json::from_str(t).map_err(|e| FenrirError::Invalid(format!("remote hooks.json is not valid JSON: {e}")))?,
        None => json!({}),
    };
    let root = v.as_object_mut().ok_or_else(|| FenrirError::Invalid("remote hooks.json is not an object".into()))?;
    let fenrir = root.entry("fenrir").or_insert_with(|| json!({}));
    let fenrir = fenrir.as_object_mut().ok_or_else(|| FenrirError::Invalid("remote hooks.json `fenrir` is not an object".into()))?;
    let mut changed = false;
    if fenrir.get("enabled").and_then(Value::as_bool) != Some(true) {
        fenrir.insert("enabled".into(), json!(true));
        changed = true;
    }
    for ev in AGY_FLAT_EVENTS {
        let list = fenrir.entry(ev).or_insert_with(|| json!([]));
        let list = list.as_array_mut().ok_or_else(|| FenrirError::Invalid(format!("remote hooks.json fenrir.{ev} is not a list")))?;
        let wired = list.iter().any(|h| h["command"].as_str().is_some_and(|c| c.contains("fenrir-hook.cjs")));
        if !wired {
            list.push(json!({"type": "command", "command": AGY_HOOK_COMMAND, "timeout": 5}));
            changed = true;
        }
    }
    Ok(changed.then(|| serde_json::to_string_pretty(&v).unwrap() + "\n"))
}

/// Read-only status of Fenrir hooks on `host` for both Claude Code and Antigravity CLI.
pub fn detailed_status(ssh: &Ssh, host: &str) -> Result<RemoteHookStatus, FenrirError> {
    let cmd = concat!(
        "if [ -f \"$HOME/.fenrir/fenrir-hook.cjs\" ]; then ",
        "grep -q fenrir-hook.cjs \"$HOME/.claude/settings.json\" 2>/dev/null && echo claude; ",
        "grep -q fenrir-hook.cjs \"$HOME/.gemini/config/hooks.json\" 2>/dev/null && echo agy; ",
        "fi; true"
    );
    let out = ssh.run(host, cmd, None, Duration::from_secs(20))?;
    let lines: Vec<&str> = out.lines().map(str::trim).collect();
    Ok(RemoteHookStatus { claude: lines.contains(&"claude"), agy: lines.contains(&"agy") })
}

/// True when the script is on the host and wired into Claude or Antigravity hooks. Read-only.
pub fn status(ssh: &Ssh, host: &str) -> Result<bool, FenrirError> {
    let s = detailed_status(ssh, host)?;
    Ok(s.claude || s.agy)
}

fn wire_remote_file<F>(ssh: &Ssh, host: &str, path: &str, label: &str, now_ms: i64, wire: F) -> Result<String, FenrirError>
where
    F: FnOnce(Option<&str>) -> Result<Option<String>, FenrirError>,
{
    let t = Duration::from_secs(30);
    let q = quote(path);
    let current = ssh.run(host, &format!("if [ -f {q} ]; then cat {q}; else printf %s {NO_FILE}; fi"), None, t)?;
    let existing = (current != NO_FILE).then_some(current.as_str());
    match wire(existing)? {
        None => Ok(format!("{label} already wired")),
        Some(new) => {
            let mut note = String::new();
            if existing.is_some() {
                let backup = format!("{path}.bak-fenrir-{now_ms}");
                ssh.run(host, &format!("cp -p {q} {}", quote(&backup)), None, t)?;
                note = format!(" (backup at {backup})");
            }
            ssh.write_file(host, path, new.as_bytes())?;
            Ok(format!("{label} wired{note}"))
        }
    }
}

/// Copies the hook script to `~/.fenrir/` on the host, wires `~/.claude/settings.json`,
/// and wires `~/.gemini/config/hooks.json` only when Antigravity (`~/.gemini` or `agy`) is detected
/// on the host (each backed up first; unchanged when already wired).
pub fn install(ssh: &Ssh, host: &str, now_ms: i64) -> Result<String, FenrirError> {
    let t = Duration::from_secs(30);
    let home = ssh.home(host)?;
    if !home.starts_with('/') {
        return Err(FenrirError::Network(format!("ssh {host}: could not read $HOME")));
    }
    let probe = ssh.run(
        host,
        "command -v node >/dev/null 2>&1 && echo node; ( [ -d \"$HOME/.gemini\" ] || command -v agy >/dev/null 2>&1 ) && echo agy; true",
        None,
        t,
    )?;
    let flags: Vec<&str> = probe.lines().map(str::trim).collect();
    let has_node = flags.contains(&"node");
    let has_agy = flags.contains(&"agy");

    ssh.write_file(host, &format!("{home}/.fenrir/fenrir-hook.cjs"), HOOK_SCRIPT.as_bytes())?;
    let claude = wire_remote_file(ssh, host, &format!("{home}/.claude/settings.json"), "Claude hooks", now_ms, wire_settings)?;
    let agy = if has_agy {
        wire_remote_file(ssh, host, &format!("{home}/.gemini/config/hooks.json"), "Antigravity hooks", now_ms, wire_agy_hooks)?
    } else {
        "Antigravity not detected (skipped)".into()
    };
    let mut report = format!("hook script installed; {claude}; {agy}");
    if !has_node {
        report += ". Warning: `node` was not found on the host, so the hook cannot run until it is installed";
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wires_empty_and_missing_settings() {
        for input in [None, Some(""), Some("{}")] {
            let out = wire_settings(input).unwrap().unwrap();
            let v: Value = serde_json::from_str(&out).unwrap();
            for ev in EVENTS {
                assert_eq!(v["hooks"][ev][0]["hooks"][0]["command"], HOOK_COMMAND);
            }
        }
    }

    #[test]
    fn keeps_existing_hooks_and_is_idempotent() {
        let before = r#"{"model":"x","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}"#;
        let once = wire_settings(Some(before)).unwrap().unwrap();
        let v: Value = serde_json::from_str(&once).unwrap();
        assert_eq!(v["model"], "x");
        assert_eq!(v["hooks"]["Stop"].as_array().unwrap().len(), 2);
        assert_eq!(v["hooks"]["Stop"][0]["hooks"][0]["command"], "echo hi");
        assert_eq!(wire_settings(Some(&once)).unwrap(), None);
    }

    #[test]
    fn rejects_unreadable_settings_instead_of_overwriting() {
        assert!(wire_settings(Some("{not json")).is_err());
        assert!(wire_settings(Some("[]")).is_err());
        assert!(wire_settings(Some(r#"{"hooks":{"Stop":{}}}"#)).is_err());
    }

    #[test]
    fn wires_agy_hooks_with_flat_lifecycle_arrays() {
        for input in [None, Some(""), Some("{}")] {
            let out = wire_agy_hooks(input).unwrap().unwrap();
            let v: Value = serde_json::from_str(&out).unwrap();
            assert_eq!(v["fenrir"]["enabled"], true);
            for ev in AGY_FLAT_EVENTS {
                assert_eq!(v["fenrir"][ev][0]["command"], AGY_HOOK_COMMAND);
                assert_eq!(v["fenrir"][ev][0]["type"], "command");
            }
            assert!(v["fenrir"].get("PostToolUse").is_none());
            assert_eq!(wire_agy_hooks(Some(&out)).unwrap(), None);
        }
    }

    #[test]
    fn preserves_existing_agy_hooks_and_rejects_bad_json() {
        let before = r#"{"lint-checker":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"./lint.sh"}]}]}}"#;
        let once = wire_agy_hooks(Some(before)).unwrap().unwrap();
        let v: Value = serde_json::from_str(&once).unwrap();
        assert_eq!(v["lint-checker"]["PostToolUse"][0]["matcher"], "run_command");
        assert_eq!(v["fenrir"]["Stop"][0]["command"], AGY_HOOK_COMMAND);
        assert_eq!(wire_agy_hooks(Some(&once)).unwrap(), None);

        assert!(wire_agy_hooks(Some("{bad")).is_err());
        assert!(wire_agy_hooks(Some("[]")).is_err());
        assert!(wire_agy_hooks(Some(r#"{"fenrir":{"Stop":{}}}"#)).is_err());
    }

    #[test]
    fn script_is_embedded() {
        assert!(HOOK_SCRIPT.contains("events.ndjson"));
        assert!(HOOK_SCRIPT.contains("--agy"));
    }
}
