//! Ready-to-use preset tools that operate on a virtual filesystem.
//!
//! All tools take a shared reference to a [`Filesystem`] and return a
//! [`ToolDefinition`] whose handler is already wired up. The filesystem
//! provides the sandbox; agents can only touch what was explicitly granted.
//!
//! [`Filesystem`]: cosmos_llm_virtual_filesystem::Filesystem

#[cfg(feature = "catalog")]
mod catalog;
mod fs;
mod glob;
mod grep;
mod list;
mod read;
mod write;

#[cfg(feature = "web-search")]
mod web_search;
#[cfg(feature = "webfetch")]
mod webfetch;

#[cfg(feature = "catalog")]
pub use catalog::catalog_fetch_tool;
pub use fs::{glob_tool_fs, grep_tool_fs, list_tool_fs, read_tool_fs, render_read, write_tool_fs};
pub use glob::glob_tool;
pub use grep::grep_tool;
pub use list::list_tool;
pub use read::read_tool;
pub use write::write_tool;

#[cfg(feature = "web-search")]
pub use web_search::{web_search_tool, WEB_SEARCH_TOOL};
#[cfg(feature = "webfetch")]
pub use webfetch::{webfetch_tool, webfetch_tool_with_egress};
