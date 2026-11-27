//! Running a short probe command with a timeout.

use std::collections::BTreeMap;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use tokio::process::Command;

/// Largest amount of probe output kept, per stream.
const MAX_PROBE_OUTPUT: usize = 1 << 20;

/// How a probe ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ProbeResult {
    /// It exited.
    Exited {
        /// Exit code; `None` when killed by a signal.
        code: Option<i32>,
        /// stdout, then stderr, joined by a newline.
        output: String,
        /// stdout alone.
        stdout: String,
    },
    /// It ran past the timeout and was killed.
    TimedOut,
    /// It could not be started.
    SpawnFailed(String),
}

/// Runs `program args` with stdin closed, and kills it after `timeout`.
pub(crate) async fn probe(
    program: &Path,
    args: &[String],
    env: &BTreeMap<String, String>,
    timeout: Duration,
) -> ProbeResult {
    let mut cmd = Command::new(program);
    cmd.args(args)
        .envs(env)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let child = match spawn_retrying(&mut cmd).await {
        Ok(c) => c,
        Err(e) => return ProbeResult::SpawnFailed(e.to_string()),
    };
    match tokio::time::timeout(timeout, child.wait_with_output()).await {
        Ok(Ok(out)) => {
            let stdout = lossy(&out.stdout);
            let stderr = lossy(&out.stderr);
            ProbeResult::Exited {
                code: out.status.code(),
                output: format!("{stdout}\n{stderr}"),
                stdout,
            }
        }
        Ok(Err(e)) => ProbeResult::SpawnFailed(e.to_string()),
        // Dropping the future drops the child, and `kill_on_drop` kills it.
        Err(_) => ProbeResult::TimedOut,
    }
}

/// Spawns, retrying a few times on `ETXTBSY`: an executable that was just
/// written (an install in progress, or a test's fake CLI) can be briefly
/// busy while another thread's fork still holds it open.
pub(crate) async fn spawn_retrying(cmd: &mut Command) -> std::io::Result<tokio::process::Child> {
    const ETXTBSY: i32 = 26;
    let mut attempt = 0;
    loop {
        match cmd.spawn() {
            Err(e) if cfg!(unix) && e.raw_os_error() == Some(ETXTBSY) && attempt < 5 => {
                attempt += 1;
                tokio::time::sleep(Duration::from_millis(20 * attempt)).await;
            }
            other => return other,
        }
    }
}

fn lossy(bytes: &[u8]) -> String {
    let bytes = &bytes[..bytes.len().min(MAX_PROBE_OUTPUT)];
    String::from_utf8_lossy(bytes).into_owned()
}
