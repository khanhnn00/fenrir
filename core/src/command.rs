use crate::registry::Project;
use crate::ssh::{quote, Ssh};

/// What to spawn inside a PTY for a project.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionCommand {
    pub program: String,
    pub args: Vec<String>,
    /// Working directory; `None` for remote (cwd is set by tmux on the host).
    pub cwd: Option<String>,
    /// Extra environment for the child (e.g. FENRIR_SESSION).
    pub env: Vec<(String, String)>,
}

/// Local → login shell in the repo dir. Remote → ssh straight into a login shell in the repo dir,
/// as Termius does; the user runs tmux there themselves. FENRIR_SESSION is set on the host side
/// because ssh does not carry the local environment.
pub fn build_command(p: &Project, shell: &str, ssh: &Ssh, session: i64, ordinal: u32, tmux: Option<&str>) -> SessionCommand {
    match &p.host {
        Some(host) => {
            // Own connection per terminal, as Termius does: window-size changes did not reach the host
            // through the shared ControlMaster connection (measured: host stayed at the spawn size).
            // ssh keeps the first value of an option, so these override the shared-connection defaults.
            let mut args: Vec<String> = ["-t", "-o", "ControlMaster=no", "-o", "ControlPath=none"].map(String::from).to_vec();
            args.extend(ssh.base_args());
            args.extend(["--".into(), host.clone()]);
            // Inside tmux the shell and the agent outlive a dropped link or a relaunch; `-A` attaches the
            // terminal's tmux again (the one the user last switched to, else the terminal's own). No `-D`: re-attaching must not kick another client, or two clients would detach
            // each other forever. When tmux returns but its session still lives, this client was detached
            // (another one took over): exit 255 so the app reconnects as it does for a dropped link. A session
            // that really ended exits with tmux's own code. Hosts without tmux get a plain login shell.
            let name = tmux.map(str::to_string).unwrap_or_else(|| tmux_session_name(p, ordinal));
            let dir = quote(&p.path);
            let (n, exact) = (quote(&name), quote(&format!("={name}")));
            args.push(format!(
                "cd {dir} 2>/dev/null; export FENRIR_SESSION={session}; if command -v tmux >/dev/null 2>&1; then tmux new -A -s {n} -c {dir} \\; set -q status off \\; setw -q window-size latest; rc=$?; if tmux has-session -t {exact} 2>/dev/null; then exit 255; fi; exit $rc; else exec \"$SHELL\" -l; fi"
            ));
            SessionCommand { program: "ssh".into(), args, cwd: None, env: vec![] }
        }
        None => SessionCommand {
            program: shell.into(),
            args: vec!["-l".into()],
            cwd: Some(p.path.clone()),
            env: vec![],
        },
    }
}

/// Stable per (project, session number) so a relaunch re-attaches; tmux treats `.` and `:` as separators.
pub fn tmux_session_name(p: &Project, ordinal: u32) -> String {
    let name: String = p.name.chars().map(|c| if c.is_alphanumeric() || c == '-' || c == '_' { c } else { '_' }).collect();
    format!("fenrir-{name}-{}-{ordinal}", p.id)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn proj(host: Option<&str>) -> Project {
        Project { id: 1, name: "my.app v2".into(), path: "/srv/it's".into(), host: host.map(Into::into) }
    }

    fn ssh() -> Ssh {
        Ssh::new(std::path::Path::new("/tmp/fenrir-test-home"))
    }

    #[test]
    fn local_runs_login_shell_in_repo() {
        let c = build_command(&proj(None), "/bin/zsh", &ssh(), 1, 1, None);
        assert_eq!(c.program, "/bin/zsh");
        assert_eq!(c.args, ["-l"]);
        assert_eq!(c.cwd.as_deref(), Some("/srv/it's"));
    }

    #[test]
    fn organization_ssh_opens_a_login_shell_in_the_repo() {
        let s = ssh();
        let c = build_command(&proj(Some("dev1")), "/bin/zsh", &s, 42, 2, None);
        assert_eq!(c.program, "ssh");
        assert_eq!(c.args[..5], ["-t", "-o", "ControlMaster=no", "-o", "ControlPath=none"]);
        let n = s.base_args().len();
        assert_eq!(c.args[5..5 + n], s.base_args()[..]);
        assert_eq!(
            c.args[5 + n..],
            ["--", "dev1", "cd '/srv/it'\\''s' 2>/dev/null; export FENRIR_SESSION=42; if command -v tmux >/dev/null 2>&1; then tmux new -A -s 'fenrir-my_app_v2-1-2' -c '/srv/it'\\''s' \\; set -q status off \\; setw -q window-size latest; rc=$?; if tmux has-session -t '=fenrir-my_app_v2-1-2' 2>/dev/null; then exit 255; fi; exit $rc; else exec \"$SHELL\" -l; fi"]
        );
        assert_eq!(c.cwd, None);
        let d = build_command(&proj(Some("dev1")), "/bin/zsh", &s, 42, 2, Some("xbrain"));
        assert!(d.args.last().unwrap().contains("tmux new -A -s 'xbrain' "));
    }

    /// Runs the remote script through sh with a stand-in tmux: `new` exits 0 and `has-session` succeeds
    /// when FAKE_ALIVE=1. A detach (session alive) must read as a dropped link (255), a real end as 0.
    fn run_remote(alive: &str) -> i32 {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("fenrir-fake-tmux-{}-{alive}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let tmux = dir.join("tmux");
        std::fs::write(&tmux, "#!/bin/sh\n[ \"$1\" = has-session ] && [ \"$FAKE_ALIVE\" = 1 ] && exit 0\n[ \"$1\" = has-session ] && exit 1\nexit 0\n").unwrap();
        std::fs::set_permissions(&tmux, std::fs::Permissions::from_mode(0o755)).unwrap();
        let c = build_command(&proj(Some("dev1")), "/bin/zsh", &ssh(), 1, 1, None);
        let st = std::process::Command::new("sh").arg("-c").arg(c.args.last().unwrap())
            .env("PATH", format!("{}:/usr/bin:/bin", dir.display())).env("FAKE_ALIVE", alive).status().unwrap();
        std::fs::remove_dir_all(&dir).ok();
        st.code().unwrap()
    }

    #[test]
    fn detached_client_exits_255_and_a_real_end_exits_0() {
        assert_eq!(run_remote("1"), 255);
        assert_eq!(run_remote("0"), 0);
    }
}
