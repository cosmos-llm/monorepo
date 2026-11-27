//! A streaming parser for XML-ish tagged replies.
//!
//! Some formats are easier for a model to write as tags than as JSON: long
//! free text, code, a whole HTML document. [`TaggedStreamParser`] reads such
//! a reply as it streams, driven by a [`TaggedGrammar`] that declares the
//! tags, their attributes and children, which bodies are raw payloads, and
//! how large each block may grow.
//!
//! ```
//! use cosmos_llm_adapter::tagged::{
//!     AttrSpec, AttrType, TagSpec, TaggedEvent, TaggedGrammar, TaggedStreamParser,
//! };
//!
//! let grammar = TaggedGrammar::new(["review"])
//!     .with_tag(TagSpec::children("review", ["note", "file"]))
//!     .with_tag(
//!         TagSpec::text("note")
//!             .with_attr(AttrSpec::new("score", AttrType::number(Some(0.0), Some(10.0)))),
//!     )
//!     .with_tag(TagSpec::raw("file").with_max_bytes(1 << 20));
//!
//! let mut parser = TaggedStreamParser::new(grammar).unwrap();
//! let mut events = parser.feed_str("<review><note score=\"14\">ok</no").unwrap();
//! events.extend(parser.feed_str("te><file><![CDATA[</file>]]></file></review>").unwrap());
//! events.extend(parser.finish().unwrap());
//!
//! assert!(events.iter().any(|e| matches!(e, TaggedEvent::Warning(w) if w.offset == 8)));
//! assert!(events.iter().any(|e| matches!(e, TaggedEvent::Body { body, .. } if body == "</file>")));
//! ```
//!
//! ## What counts as an error
//!
//! Problems a consumer can live with are [`ParserWarning`]s in the event
//! stream: an unknown tag (skipped), a value out of range (clamped), a
//! duplicate block (skipped), stray text, a missing outermost close tag. A
//! [strict](TaggedStreamParser::strict) parser turns each of them into
//! [`TaggedParseError::Strict`].
//!
//! Structural problems are [`TaggedParseError`]s and stop the parse: a tag
//! where the grammar does not allow it, a mismatched close tag, a block over
//! its byte cap, a required child that never came.
//!
//! ## Guarantees
//!
//! - **Chunking does not matter.** Feeding a reply in any split, down to one
//!   byte at a time, yields the same events and the same error, at the same
//!   byte offsets.
//! - **Caps are UTF-8 bytes**, counted from a block's `<` to its closing
//!   `>`, whether the block is complete or still arriving. CJK text and
//!   emoji cannot slip past a cap that a character count would allow.
//! - **Memory is bounded** by the caps: text outside every tag is dropped as
//!   it arrives, and only an unfinished tag token is held back.
//! - **CDATA is opaque.** `<![CDATA[…]]>` content is never searched for tags,
//!   so a payload holding `</ARTIFACT>` cannot close its own artifact.

mod grammar;
mod parser;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use thiserror::Error;

pub use grammar::{
    is_tag_name, AttrRef, AttrSpec, AttrType, BodyKind, TagSpec, TaggedGrammar,
    DEFAULT_MAX_TAG_BYTES,
};
pub use parser::TaggedStreamParser;

/// One thing the parser saw.
///
/// Offsets are UTF-8 byte offsets from the start of the reply.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum TaggedEvent {
    /// A tag opened. Attribute warnings, if any, come just before it.
    Open {
        /// The tag name.
        tag: String,
        /// Attributes, typed by the grammar, in source order.
        attrs: Map<String, Value>,
        /// Where the opening tag starts.
        offset: u64,
    },
    /// The complete body of a [`BodyKind::Raw`] tag, CDATA unwrapped. Comes
    /// just before the tag's `Close`.
    Body {
        /// The tag name.
        tag: String,
        /// The payload.
        body: String,
        /// Where the body starts, just after the opening tag.
        offset: u64,
    },
    /// A tag closed.
    Close {
        /// The tag name.
        tag: String,
        /// The same attributes as in `Open`.
        attrs: Map<String, Value>,
        /// For [`BodyKind::Text`] tags, the text, CDATA unwrapped and
        /// otherwise as written.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        /// Where the closing tag starts.
        offset: u64,
    },
    /// A recoverable problem.
    Warning(ParserWarning),
}

/// A recoverable problem, reported in the event stream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ParserWarning {
    /// What kind of problem.
    pub kind: WarningKind,
    /// The tag it concerns.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tag: Option<String>,
    /// A sentence describing it.
    pub detail: String,
    /// Where it was found.
    pub offset: u64,
}

impl std::fmt::Display for ParserWarning {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} at byte {}", self.detail, self.offset)
    }
}

/// The kinds of [`ParserWarning`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum WarningKind {
    /// A tag the grammar does not declare, inside a known tag. Skipped.
    UnknownTag,
    /// Non-whitespace text where only child tags belong. Dropped.
    UnexpectedText,
    /// An enum attribute holding a value outside its set. Kept.
    UnknownValue,
    /// A number outside its range. Clamped.
    ValueClamped,
    /// An attribute that does not parse as its type. Dropped.
    InvalidAttr,
    /// A required attribute that is absent.
    MissingAttr,
    /// A tag beyond its `max_count`. Skipped.
    DuplicateTag,
    /// The reply ended with the outermost tag still open. Closed.
    UnclosedTag,
}

/// Why a tagged reply could not be parsed.
#[derive(Debug, Clone, PartialEq, Error, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[non_exhaustive]
pub enum TaggedParseError {
    /// The reply breaks the grammar's structure.
    #[error("malformed reply at byte {offset}: {message}")]
    Malformed {
        /// What is wrong.
        message: String,
        /// Where.
        offset: u64,
    },
    /// A block, or a single tag token, grew past its byte cap.
    #[error("{} at byte {offset} exceeds {limit} bytes", oversize_subject(.tag))]
    Oversize {
        /// The block's tag, or `None` for a tag token.
        tag: Option<String>,
        /// The cap, in UTF-8 bytes.
        limit: u64,
        /// Where the block or token starts.
        offset: u64,
    },
    /// A required tag never appeared.
    #[error("{} has no <{tag}>", missing_parent(.parent))]
    Missing {
        /// The missing tag.
        tag: String,
        /// The tag it belongs in, or `None` for the top level.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        parent: Option<String>,
        /// Where the parent starts, or the end of the reply.
        offset: u64,
    },
    /// A tag declared `non_empty` had a blank body.
    #[error("<{tag}> at byte {offset} is empty")]
    EmptyBody {
        /// The tag.
        tag: String,
        /// Where it starts.
        offset: u64,
    },
    /// A warning, raised as an error by a strict parser.
    #[error("strict mode: {warning}")]
    Strict {
        /// The warning.
        warning: ParserWarning,
    },
    /// The grammar itself is inconsistent.
    #[error("invalid grammar: {message}")]
    Grammar {
        /// What is wrong.
        message: String,
    },
}

fn oversize_subject(tag: &Option<String>) -> String {
    match tag {
        Some(tag) => format!("<{tag}> block"),
        None => "tag".to_owned(),
    }
}

fn missing_parent(parent: &Option<String>) -> String {
    match parent {
        Some(parent) => format!("<{parent}>"),
        None => "the reply".to_owned(),
    }
}

impl TaggedParseError {
    /// The byte offset the error points at, if it has one.
    pub fn offset(&self) -> Option<u64> {
        match self {
            Self::Malformed { offset, .. }
            | Self::Oversize { offset, .. }
            | Self::Missing { offset, .. }
            | Self::EmptyBody { offset, .. } => Some(*offset),
            Self::Strict { warning } => Some(warning.offset),
            Self::Grammar { .. } => None,
        }
    }
}
