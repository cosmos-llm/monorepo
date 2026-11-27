use std::path::PathBuf;

use thiserror::Error;

/// Errors from a memory store.
#[derive(Debug, Error)]
#[non_exhaustive]
pub enum MemoryError {
    /// An id that could name a file outside the memory folder, or the index.
    #[error("invalid memory id '{0}'")]
    InvalidId(String),

    /// No entry has this id.
    #[error("no memory entry '{0}'")]
    NotFound(String),

    /// An entry file exists but does not parse.
    #[error("{id}.md: {reason}")]
    Unreadable {
        /// The entry.
        id: String,
        /// Why it was rejected.
        reason: String,
    },

    /// Reading or writing a file failed.
    #[error("{}: {source}", path.display())]
    Io {
        /// The file.
        path: PathBuf,
        /// The failure.
        #[source]
        source: std::io::Error,
    },

    /// The virtual filesystem refused a write.
    #[error("virtual filesystem: {0}")]
    Vfs(String),

    /// `.config.json` is not a valid [`MemoryConfig`](crate::MemoryConfig).
    #[error("invalid memory config: {0}")]
    Config(String),
}
