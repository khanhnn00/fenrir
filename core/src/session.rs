use crate::command::SessionCommand;
use crate::error::FenrirError;
use crate::events::AgentKind;
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize};
use std::io::{Read, Write};
use std::path::Path;
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::thread;

/// Implemented in Swift; receives PTY output and exit.
#[uniffi::export(with_foreign)]
pub trait OutputListener: Send + Sync {
    fn on_output(&self, data: Vec<u8>);
    /// `code` is the child's exit status (`-1` when unknown); ssh exits 255 when the connection fails.
    fn on_exit(&self, code: i32);
}

pub struct Session {
    master: Box<dyn MasterPty + Send>,
    writer: Box<dyn Write + Send>,
    child: Arc<Mutex<Box<dyn Child + Send + Sync>>>,
    shell_pid: Option<u32>,
}

fn err<E: std::fmt::Display>(e: E) -> FenrirError {
    FenrirError::Session(e.to_string())
}

fn size(cols: u16, rows: u16) -> PtySize {
    PtySize { rows, cols, pixel_width: 0, pixel_height: 0 }
}

/// Exit status once the PTY reached EOF (the child is gone or about to be).
fn exit_code(child: &Mutex<Box<dyn Child + Send + Sync>>) -> i32 {
    for _ in 0..40 {
        if let Ok(Some(st)) = child.lock().unwrap().try_wait() {
            return st.exit_code() as i32;
        }
        thread::sleep(Duration::from_millis(50));
    }
    -1
}

impl Session {
    pub fn spawn(
        cmd: &SessionCommand,
        cols: u16,
        rows: u16,
        listener: Arc<dyn OutputListener>,
    ) -> Result<Self, FenrirError> {
        let pair = native_pty_system().openpty(size(cols, rows)).map_err(err)?;
        let mut b = CommandBuilder::new(&cmd.program);
        b.args(&cmd.args);
        for (k, v) in &cmd.env {
            b.env(k, v);
        }
        if let Some(cwd) = &cmd.cwd {
            b.cwd(cwd);
        }
        b.env("TERM", "xterm-256color");
        // Fenrir started from inside a Claude Code run would otherwise mark every `claude` in its shells as a
        // child session, which turns transcript saving (and so `--resume`) off.
        for k in ["CLAUDECODE", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_ATTENDED"] {
            b.env_remove(k);
        }
        let spawned = pair.slave.spawn_command(b).map_err(err)?;
        let shell_pid = spawned.process_id();
        let child = Arc::new(Mutex::new(spawned));
        drop(pair.slave);
        let mut reader = pair.master.try_clone_reader().map_err(err)?;
        let writer = pair.master.take_writer().map_err(err)?;
        let waiter = child.clone();
        thread::spawn(move || {
            let mut buf = [0u8; 8192];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => listener.on_output(buf[..n].to_vec()),
                }
            }
            listener.on_exit(exit_code(&waiter));
        });
        Ok(Session { master: pair.master, writer, child, shell_pid })
    }

    pub fn write(&mut self, data: &[u8]) -> Result<(), FenrirError> {
        self.writer.write_all(data).map_err(err)?;
        self.writer.flush().map_err(err)
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), FenrirError> {
        self.master.resize(size(cols, rows)).map_err(err)
    }

    pub fn is_alive(&mut self) -> bool {
        matches!(self.child.lock().unwrap().try_wait(), Ok(None))
    }

    /// True when the PTY's foreground process group is the spawned login shell itself (i.e. idle at
    /// the shell prompt, with no foreground TUI or agent running).
    pub fn is_at_shell_prompt(&self) -> bool {
        let Some(shell) = self.shell_pid else { return false };
        match self.master.process_group_leader() {
            Some(pgid) if pgid > 0 => pgid == shell as i32,
            _ => false,
        }
    }

    /// Detects whether `agy` or `claude` is currently running in the PTY's foreground process group.
    pub fn foreground_agent(&self) -> Option<AgentKind> {
        let shell = self.shell_pid? as i32;
        let pgid = self.master.process_group_leader()?;
        if pgid <= 0 || pgid == shell {
            return None;
        }
        if let Some(path) = pid_path(pgid) {
            if let Some(kind) = classify_binary(&path) {
                return Some(kind);
            }
        }
        // Handle Node/script wrappers (e.g. `node /path/to/agy` or `node .../claude/cli.js`).
        let out = Command::new("ps").args(["-o", "args=", "-p", &pgid.to_string()]).output().ok()?;
        classify_args(&String::from_utf8_lossy(&out.stdout))
    }
}

#[cfg(target_os = "macos")]
fn pid_path(pid: i32) -> Option<String> {
    extern "C" {
        fn proc_pidpath(pid: i32, buffer: *mut u8, buffersize: u32) -> i32;
    }
    let mut buf = [0u8; 4096];
    let len = unsafe { proc_pidpath(pid, buf.as_mut_ptr(), buf.len() as u32) };
    if len <= 0 {
        return None;
    }
    String::from_utf8(buf[..len as usize].to_vec()).ok()
}

#[cfg(not(target_os = "macos"))]
fn pid_path(_pid: i32) -> Option<String> {
    None
}

fn classify_binary(path: &str) -> Option<AgentKind> {
    let base = Path::new(path).file_name()?.to_str()?;
    match base {
        "agy" | "antigravity" => Some(AgentKind::Agy),
        "claude" => Some(AgentKind::Claude),
        _ => None,
    }
}

fn classify_args(args: &str) -> Option<AgentKind> {
    for tok in args.split_whitespace().take(4) {
        if let Some(kind) = classify_binary(tok) {
            return Some(kind);
        }
        if tok.contains("@anthropic-ai/claude-code") || tok.contains("/claude-code/") {
            return Some(AgentKind::Claude);
        }
        if tok.contains("antigravity-cli") || tok.ends_with("/agy.js") || tok.ends_with("/agy.mjs") {
            return Some(AgentKind::Agy);
        }
    }
    None
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.child.lock().unwrap().kill();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    struct Collect(Mutex<Vec<u8>>);
    impl OutputListener for Collect {
        fn on_output(&self, d: Vec<u8>) {
            self.0.lock().unwrap().extend(d);
        }
        fn on_exit(&self, _code: i32) {}
    }

    #[test]
    fn pty_runs_in_cwd_and_echoes_input() {
        let l = Arc::new(Collect(Mutex::new(vec![])));
        let cmd = SessionCommand { program: "/bin/sh".into(), args: vec![], cwd: Some("/tmp".into()), env: vec![] };
        let mut s = Session::spawn(&cmd, 80, 24, l.clone()).unwrap();
        s.write(b"pwd -P; echo fenrir_$((20+22))\n").unwrap();
        let end = Instant::now() + Duration::from_secs(5);
        loop {
            let out = String::from_utf8_lossy(&l.0.lock().unwrap()).to_string();
            if out.contains("fenrir_42") || Instant::now() > end {
                assert!(out.contains("fenrir_42"), "got {out}");
                assert!(out.contains("/tmp"), "got {out}");
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert!(s.is_alive());
    }

    struct Exit(Mutex<Option<i32>>);
    impl OutputListener for Exit {
        fn on_output(&self, _d: Vec<u8>) {}
        fn on_exit(&self, code: i32) {
            *self.0.lock().unwrap() = Some(code);
        }
    }

    #[test]
    fn reports_exit_code_so_ssh_drops_can_be_told_apart() {
        for want in [0, 255] {
            let l = Arc::new(Exit(Mutex::new(None)));
            let cmd = SessionCommand { program: "/bin/sh".into(), args: vec!["-c".into(), format!("exit {want}")], cwd: None, env: vec![] };
            let _s = Session::spawn(&cmd, 80, 24, l.clone()).unwrap();
            let end = Instant::now() + Duration::from_secs(5);
            while l.0.lock().unwrap().is_none() && Instant::now() < end {
                thread::sleep(Duration::from_millis(20));
            }
            assert_eq!(*l.0.lock().unwrap(), Some(want));
        }
    }

    #[test]
    fn classifies_agent_binaries_and_node_wrappers() {
        assert_eq!(classify_binary("/opt/homebrew/bin/agy"), Some(AgentKind::Agy));
        assert_eq!(classify_binary("/usr/local/bin/antigravity"), Some(AgentKind::Agy));
        assert_eq!(classify_binary("/Users/u/.local/bin/claude"), Some(AgentKind::Claude));
        assert_eq!(classify_binary("/bin/zsh"), None);
        assert_eq!(classify_args("node /usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js --resume abc"), Some(AgentKind::Claude));
        assert_eq!(classify_args("/usr/local/bin/node /Users/u/.antigravity/bin/agy --conversation 123"), Some(AgentKind::Agy));
        assert_eq!(classify_args("/usr/local/bin/antigravity --conversation 123"), Some(AgentKind::Agy));
        assert_eq!(classify_args("vim README.md"), None);
    }

    #[test]
    fn detects_shell_prompt_vs_foreground_command() {
        let l = Arc::new(Collect(Mutex::new(vec![])));
        let cmd = SessionCommand { program: "/bin/sh".into(), args: vec!["-i".into()], cwd: Some("/tmp".into()), env: vec![] };
        let s = Session::spawn(&cmd, 80, 24, l).unwrap();
        let end = Instant::now() + Duration::from_secs(3);
        while !s.is_at_shell_prompt() && Instant::now() < end {
            thread::sleep(Duration::from_millis(30));
        }
        assert!(s.is_at_shell_prompt());
        assert_eq!(s.foreground_agent(), None);
    }
}
