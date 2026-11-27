//! Spawning an [`Invocation`] and reading what it prints.

use std::path::PathBuf;
use std::process::Stdio;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::task::JoinHandle;

use crate::launch::Invocation;
use crate::spec::PromptMethod;

/// How much of stderr is kept for error messages.
pub const STDERR_TAIL_BYTES: usize = 8 * 1024;

/// Why a process could not be started.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum SpawnError {
    /// Writing the prompt file failed.
    #[error("could not write prompt file {path}: {source}")]
    PromptFile {
        /// The file.
        path: PathBuf,
        /// The error.
        source: std::io::Error,
    },
    /// The executable could not be started.
    #[error("could not start {program}: {source}")]
    Spawn {
        /// The executable.
        program: PathBuf,
        /// The error.
        source: std::io::Error,
    },
}

/// How a process ended.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ExitInfo {
    /// Exit code; `None` when killed by a signal.
    pub code: Option<i32>,
    /// The last [`STDERR_TAIL_BYTES`] of stderr.
    pub stderr_tail: String,
}

impl ExitInfo {
    /// Whether it exited 0.
    pub fn success(&self) -> bool {
        self.code == Some(0)
    }
}

/// A running backend. The prompt has been (or is being) delivered; read its
/// stdout until EOF, then [`wait`](Self::wait).
///
/// Dropping it kills the process and removes any prompt file.
#[derive(Debug)]
pub struct BackendProcess {
    child: Child,
    stdout: Option<ChildStdout>,
    stderr: Option<JoinHandle<String>>,
    stdin: Option<JoinHandle<()>>,
    stdin_pipe: Option<ChildStdin>,
    prompt_file: Option<PathBuf>,
}

/// Starts an invocation: writes the prompt file if there is one, spawns the
/// process with piped stdout and stderr, and writes the stdin payload in the
/// background (so a large prompt cannot deadlock against a full stdout
/// pipe) before closing stdin.
///
/// For [`PromptMethod::Protocol`] stdin stays open for the protocol; take it
/// with [`BackendProcess::take_stdin`].
///
/// # Errors
///
/// See [`SpawnError`].
pub async fn spawn(inv: &Invocation) -> Result<BackendProcess, SpawnError> {
    if let Some(file) = &inv.prompt_file {
        tokio::fs::write(&file.path, &file.contents)
            .await
            .map_err(|source| SpawnError::PromptFile {
                path: file.path.clone(),
                source,
            })?;
    }
    let protocol = inv.prompt_method == PromptMethod::Protocol;
    let mut cmd = Command::new(&inv.program);
    cmd.args(&inv.args)
        .current_dir(&inv.cwd)
        .envs(&inv.env)
        .stdin(if inv.stdin.is_some() || protocol {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = match crate::exec::spawn_retrying(&mut cmd).await {
        Ok(c) => c,
        Err(source) => {
            if let Some(file) = &inv.prompt_file {
                let _ = std::fs::remove_file(&file.path);
            }
            return Err(SpawnError::Spawn {
                program: inv.program.clone(),
                source,
            });
        }
    };

    let stdin_pipe = if protocol { child.stdin.take() } else { None };
    let stdin = match (child.stdin.take(), inv.stdin.clone()) {
        (Some(mut pipe), Some(payload)) => Some(tokio::spawn(async move {
            // A CLI that exits without reading stdin closes the pipe; that
            // is its business, and its exit status will say so.
            let _ = pipe.write_all(payload.as_bytes()).await;
            let _ = pipe.shutdown().await;
        })),
        _ => None,
    };
    let stderr = child.stderr.take().map(|mut pipe| {
        tokio::spawn(async move {
            let mut tail: Vec<u8> = Vec::new();
            let mut buf = [0u8; 4096];
            loop {
                match pipe.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        tail.extend_from_slice(&buf[..n]);
                        if tail.len() > STDERR_TAIL_BYTES * 2 {
                            tail.drain(..tail.len() - STDERR_TAIL_BYTES);
                        }
                    }
                }
            }
            if tail.len() > STDERR_TAIL_BYTES {
                tail.drain(..tail.len() - STDERR_TAIL_BYTES);
            }
            String::from_utf8_lossy(&tail).into_owned()
        })
    });

    Ok(BackendProcess {
        stdout: child.stdout.take(),
        child,
        stderr,
        stdin,
        stdin_pipe,
        prompt_file: inv.prompt_file.as_ref().map(|f| f.path.clone()),
    })
}

impl BackendProcess {
    /// Reads the next chunk of stdout into `buf`. Returns 0 at EOF.
    ///
    /// # Errors
    ///
    /// An I/O error reading the pipe.
    pub async fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match &mut self.stdout {
            Some(out) => out.read(buf).await,
            None => Ok(0),
        }
    }

    /// Reads all of stdout to EOF.
    ///
    /// # Errors
    ///
    /// An I/O error reading the pipe.
    pub async fn read_to_end(&mut self) -> std::io::Result<Vec<u8>> {
        let mut out = Vec::new();
        if let Some(pipe) = &mut self.stdout {
            pipe.read_to_end(&mut out).await?;
        }
        Ok(out)
    }

    /// The open stdin of a [`PromptMethod::Protocol`] process, once.
    /// Dropping it closes the process's stdin.
    pub fn take_stdin(&mut self) -> Option<ChildStdin> {
        self.stdin_pipe.take()
    }

    /// The process id, while it runs.
    pub fn id(&self) -> Option<u32> {
        self.child.id()
    }

    /// Kills the process.
    pub async fn kill(&mut self) {
        let _ = self.child.kill().await;
    }

    /// Waits for the process to exit and collects the stderr tail.
    ///
    /// # Errors
    ///
    /// An I/O error waiting for the process.
    pub async fn wait(self) -> std::io::Result<ExitInfo> {
        self.wait_or_kill(None).await
    }

    /// Like [`wait`](Self::wait), but kills the process if it has not
    /// exited within `grace`.
    ///
    /// # Errors
    ///
    /// An I/O error waiting for the process.
    pub async fn wait_or_kill(
        mut self,
        grace: Option<std::time::Duration>,
    ) -> std::io::Result<ExitInfo> {
        // Drop our end of stdout (and stdin) so a process blocked on a full
        // pipe, or reading its input, can finish.
        self.stdout = None;
        self.stdin_pipe = None;
        let status = match grace {
            Some(g) => match tokio::time::timeout(g, self.child.wait()).await {
                Ok(status) => status?,
                Err(_) => {
                    let _ = self.child.kill().await;
                    self.child.wait().await?
                }
            },
            None => self.child.wait().await?,
        };
        if let Some(t) = self.stdin.take() {
            let _ = t.await;
        }
        // A grandchild can keep stderr open after the process exits; don't
        // wait on it for long.
        let stderr_tail = match self.stderr.take() {
            Some(t) => tokio::time::timeout(std::time::Duration::from_secs(2), t)
                .await
                .ok()
                .and_then(Result::ok)
                .unwrap_or_default(),
            None => String::new(),
        };
        Ok(ExitInfo {
            code: status.code(),
            stderr_tail,
        })
    }
}

impl Drop for BackendProcess {
    fn drop(&mut self) {
        if let Some(p) = self.prompt_file.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}
