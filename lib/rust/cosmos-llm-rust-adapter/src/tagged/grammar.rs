//! The [`TaggedGrammar`] IR: which tags a tagged reply may hold, and how
//! each one is read.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use super::TaggedParseError;

/// The size cap on a single tag token (`<NAME attr="…">`) when a grammar
/// does not set one.
pub const DEFAULT_MAX_TAG_BYTES: u64 = 4096;

/// Declares the tags of an XML-ish reply format.
///
/// A grammar is plain data: the critique format, a signature's output tags,
/// or any other layout is one instance, loadable from JSON or TrongoScript.
///
/// ```
/// use cosmos_llm_adapter::tagged::{TagSpec, TaggedGrammar};
///
/// let grammar = TaggedGrammar::new(["answer"])
///     .with_tag(TagSpec::text("answer").with_max_bytes(1024));
/// assert!(grammar.validate().is_ok());
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TaggedGrammar {
    /// Tags allowed at the top level, outside every other tag. Text outside
    /// them is ignored, so a model may write a preamble.
    pub top: Vec<String>,
    /// Top-level tags that must appear before the reply ends.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub required_top: Vec<String>,
    /// Every tag the format knows. A tag not listed here is skipped with an
    /// `unknown_tag` warning.
    pub tags: Vec<TagSpec>,
    /// The UTF-8 byte cap on any block whose [`TagSpec::max_bytes`] is unset,
    /// and on skipped unknown blocks. `None` leaves them uncapped.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_block_bytes: Option<u64>,
    /// The UTF-8 byte cap on one tag token, from `<` to `>`.
    #[serde(default = "default_max_tag_bytes")]
    pub max_tag_bytes: u64,
}

fn default_max_tag_bytes() -> u64 {
    DEFAULT_MAX_TAG_BYTES
}

/// One tag of a [`TaggedGrammar`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct TagSpec {
    /// The tag name, matched case-sensitively.
    pub name: String,
    /// How the tag's content is read.
    pub body: BodyKind,
    /// Declared attributes. Undeclared ones are kept as strings.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attrs: Vec<AttrSpec>,
    /// Tags allowed directly inside a [`BodyKind::Children`] tag.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<String>,
    /// Children that must appear before the tag closes, or the parse fails
    /// with [`TaggedParseError::Missing`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub required_children: Vec<String>,
    /// Tags that must have closed somewhere earlier in the reply before this
    /// one may open; otherwise the reply is malformed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub requires: Vec<String>,
    /// How many times the tag may appear in one parent. Later copies are
    /// skipped with a `duplicate_tag` warning.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_count: Option<u32>,
    /// The UTF-8 byte cap on the whole block, opening tag through closing
    /// tag. Falls back to [`TaggedGrammar::max_block_bytes`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_bytes: Option<u64>,
    /// For text and raw bodies: whether an all-whitespace body is a
    /// [`TaggedParseError::Missing`] error.
    #[serde(default, skip_serializing_if = "is_false")]
    pub non_empty: bool,
}

#[allow(clippy::trivially_copy_pass_by_ref)]
fn is_false(value: &bool) -> bool {
    !*value
}

/// How a tag's content is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum BodyKind {
    /// Only child tags and whitespace. Other text earns an `unexpected_text`
    /// warning and is dropped.
    Children,
    /// A leaf: everything up to the matching close tag is text, delivered in
    /// the [`Close`](super::TaggedEvent::Close) event. `<` that does not
    /// start the close tag is literal; `<![CDATA[…]]>` sections are
    /// unwrapped.
    Text,
    /// Read like [`BodyKind::Text`], but delivered once in a separate
    /// [`Body`](super::TaggedEvent::Body) event, so a large payload can be
    /// routed away from the event stream.
    Raw,
}

/// A declared attribute.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AttrSpec {
    /// The attribute name.
    pub name: String,
    /// Its type, which decides the JSON value in events.
    #[serde(rename = "type")]
    pub ty: AttrType,
    /// Whether a missing value earns a `missing_attr` warning.
    #[serde(default, skip_serializing_if = "is_false")]
    pub required: bool,
}

/// The type of an attribute value.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
#[non_exhaustive]
pub enum AttrType {
    /// Kept as written.
    String,
    /// `true`/`false` (or `1`/`0`).
    Boolean,
    /// A whole number, clamped into range with a `value_clamped` warning.
    Integer {
        /// The smallest allowed value.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        min: Option<i64>,
        /// The largest allowed value.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max: Option<i64>,
    },
    /// A finite number, clamped into range with a `value_clamped` warning.
    Number {
        /// The smallest allowed value.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        min: Option<f64>,
        /// The largest allowed value, used when `max_attr` finds nothing.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max: Option<f64>,
        /// Takes the maximum from an attribute of an enclosing tag, such as
        /// the `scale` a run declared.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_attr: Option<AttrRef>,
    },
    /// One of a fixed set of strings. Another value is kept, with an
    /// `unknown_value` warning.
    Enum {
        /// The allowed values.
        values: Vec<String>,
    },
}

/// Names an attribute of the nearest enclosing tag called `tag` (or of the
/// tag itself).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct AttrRef {
    /// The tag to look for.
    pub tag: String,
    /// The attribute on it.
    pub attr: String,
}

impl AttrRef {
    /// Builds a reference to `tag`'s `attr`.
    pub fn new(tag: impl Into<String>, attr: impl Into<String>) -> Self {
        Self {
            tag: tag.into(),
            attr: attr.into(),
        }
    }
}

impl TaggedGrammar {
    /// A grammar allowing `top` at the top level, with no tags declared yet.
    pub fn new<I, S>(top: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            top: top.into_iter().map(Into::into).collect(),
            required_top: Vec::new(),
            tags: Vec::new(),
            max_block_bytes: None,
            max_tag_bytes: DEFAULT_MAX_TAG_BYTES,
        }
    }

    /// Adds a tag.
    #[must_use]
    pub fn with_tag(mut self, tag: TagSpec) -> Self {
        self.tags.push(tag);
        self
    }

    /// Requires `name` at the top level.
    #[must_use]
    pub fn with_required_top(mut self, name: impl Into<String>) -> Self {
        self.required_top.push(name.into());
        self
    }

    /// Sets the default block cap.
    #[must_use]
    pub fn with_max_block_bytes(mut self, bytes: u64) -> Self {
        self.max_block_bytes = Some(bytes);
        self
    }

    /// Sets the tag-token cap.
    #[must_use]
    pub fn with_max_tag_bytes(mut self, bytes: u64) -> Self {
        self.max_tag_bytes = bytes;
        self
    }

    /// The spec for `name`, if declared.
    pub fn tag(&self, name: &str) -> Option<&TagSpec> {
        self.tags.iter().find(|tag| tag.name == name)
    }

    /// Checks that every name the grammar mentions is declared once and is a
    /// valid tag name.
    ///
    /// # Errors
    ///
    /// Returns [`TaggedParseError::Grammar`] naming the first problem.
    pub fn validate(&self) -> Result<(), TaggedParseError> {
        let fail = |message: String| Err(TaggedParseError::Grammar { message });
        let mut names = BTreeSet::new();
        for tag in &self.tags {
            if !is_tag_name(&tag.name) {
                return fail(format!("'{}' is not a valid tag name", tag.name));
            }
            if !names.insert(tag.name.as_str()) {
                return fail(format!("tag '{}' is declared twice", tag.name));
            }
        }
        let known = |name: &String| names.contains(name.as_str());
        for name in self.top.iter().chain(&self.required_top) {
            if !known(name) {
                return fail(format!("top-level tag '{name}' is not declared"));
            }
        }
        for name in &self.required_top {
            if !self.top.contains(name) {
                return fail(format!("required tag '{name}' is not allowed at the top"));
            }
        }
        if self.max_tag_bytes == 0 {
            return fail("max_tag_bytes must be positive".to_owned());
        }
        for tag in &self.tags {
            for name in tag.children.iter().chain(&tag.requires) {
                if !known(name) {
                    return fail(format!("tag '{}' names undeclared '{name}'", tag.name));
                }
            }
            for name in &tag.required_children {
                if !tag.children.contains(name) {
                    return fail(format!(
                        "tag '{}' requires child '{name}' it does not allow",
                        tag.name
                    ));
                }
            }
            if tag.body != BodyKind::Children && !tag.children.is_empty() {
                return fail(format!(
                    "{:?} tag '{}' cannot have children",
                    tag.body, tag.name
                ));
            }
            for attr in &tag.attrs {
                if let AttrType::Number {
                    max_attr: Some(r), ..
                } = &attr.ty
                {
                    if !known(&r.tag) {
                        return fail(format!(
                            "attribute '{}.{}' refers to undeclared '{}'",
                            tag.name, attr.name, r.tag
                        ));
                    }
                }
            }
        }
        Ok(())
    }
}

/// Whether `name` is a tag name the parser can read: an ASCII letter or `_`,
/// then letters, digits, `_`, `-`, `.` or `:`.
pub fn is_tag_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    bytes.next().is_some_and(is_name_start) && bytes.all(is_name_byte)
}

pub(crate) fn is_name_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_'
}

pub(crate) fn is_name_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b':')
}

impl TagSpec {
    /// A tag with the given body kind and nothing else declared.
    pub fn new(name: impl Into<String>, body: BodyKind) -> Self {
        Self {
            name: name.into(),
            body,
            attrs: Vec::new(),
            children: Vec::new(),
            required_children: Vec::new(),
            requires: Vec::new(),
            max_count: None,
            max_bytes: None,
            non_empty: false,
        }
    }

    /// A [`BodyKind::Children`] tag allowing `children`.
    pub fn children<I, S>(name: impl Into<String>, children: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let mut tag = Self::new(name, BodyKind::Children);
        tag.children = children.into_iter().map(Into::into).collect();
        tag
    }

    /// A [`BodyKind::Text`] tag.
    pub fn text(name: impl Into<String>) -> Self {
        Self::new(name, BodyKind::Text)
    }

    /// A [`BodyKind::Raw`] tag.
    pub fn raw(name: impl Into<String>) -> Self {
        Self::new(name, BodyKind::Raw)
    }

    /// Declares an attribute.
    #[must_use]
    pub fn with_attr(mut self, attr: AttrSpec) -> Self {
        self.attrs.push(attr);
        self
    }

    /// Requires `child` before the tag closes.
    #[must_use]
    pub fn with_required_child(mut self, child: impl Into<String>) -> Self {
        self.required_children.push(child.into());
        self
    }

    /// Requires `tag` to have closed earlier in the reply.
    #[must_use]
    pub fn with_requires(mut self, tag: impl Into<String>) -> Self {
        self.requires.push(tag.into());
        self
    }

    /// Limits copies per parent.
    #[must_use]
    pub fn with_max_count(mut self, count: u32) -> Self {
        self.max_count = Some(count);
        self
    }

    /// Caps the block's size in UTF-8 bytes.
    #[must_use]
    pub fn with_max_bytes(mut self, bytes: u64) -> Self {
        self.max_bytes = Some(bytes);
        self
    }

    /// Rejects an all-whitespace body.
    #[must_use]
    pub fn non_empty(mut self) -> Self {
        self.non_empty = true;
        self
    }
}

impl AttrSpec {
    /// An optional attribute of type `ty`.
    pub fn new(name: impl Into<String>, ty: AttrType) -> Self {
        Self {
            name: name.into(),
            ty,
            required: false,
        }
    }

    /// Marks the attribute as required.
    #[must_use]
    pub fn required(mut self) -> Self {
        self.required = true;
        self
    }
}

impl AttrType {
    /// An integer in `min..=max`.
    pub fn integer(min: Option<i64>, max: Option<i64>) -> Self {
        Self::Integer { min, max }
    }

    /// A number in `min..=max`.
    pub fn number(min: Option<f64>, max: Option<f64>) -> Self {
        Self::Number {
            min,
            max,
            max_attr: None,
        }
    }

    /// A number from `min` up to the value of an enclosing tag's attribute.
    pub fn scaled(min: Option<f64>, max_attr: AttrRef) -> Self {
        Self::Number {
            min,
            max: None,
            max_attr: Some(max_attr),
        }
    }

    /// One of `values`.
    pub fn one_of<I, S>(values: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self::Enum {
            values: values.into_iter().map(Into::into).collect(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_names_follow_the_xml_ish_rules() {
        for good in ["a", "ROUND_END", "_x", "ns:tag", "a-b.c1"] {
            assert!(is_tag_name(good), "{good}");
        }
        for bad in ["", "1a", "-a", "a b", "é", "a>"] {
            assert!(!is_tag_name(bad), "{bad}");
        }
    }

    #[test]
    fn validate_names_the_first_problem() {
        let message = |g: TaggedGrammar| match g.validate() {
            Err(TaggedParseError::Grammar { message }) => message,
            other => panic!("{other:?}"),
        };
        assert_eq!(
            message(TaggedGrammar::new(["a"])),
            "top-level tag 'a' is not declared"
        );
        assert_eq!(
            message(
                TaggedGrammar::new(["a"])
                    .with_tag(TagSpec::text("a"))
                    .with_tag(TagSpec::text("a"))
            ),
            "tag 'a' is declared twice"
        );
        assert_eq!(
            message(TaggedGrammar::new(["a"]).with_tag(TagSpec::children("a", ["b"]))),
            "tag 'a' names undeclared 'b'"
        );
        assert_eq!(
            message(
                TaggedGrammar::new(["a"])
                    .with_tag(TagSpec::children("a", ["b"]).with_required_child("c"))
                    .with_tag(TagSpec::text("b"))
                    .with_tag(TagSpec::text("c"))
            ),
            "tag 'a' requires child 'c' it does not allow"
        );
        let mut leaf = TagSpec::text("a");
        leaf.children.push("a".to_owned());
        assert_eq!(
            message(TaggedGrammar::new(["a"]).with_tag(leaf)),
            "Text tag 'a' cannot have children"
        );
        assert_eq!(
            message(
                TaggedGrammar::new(["a"]).with_tag(TagSpec::text("a").with_attr(AttrSpec::new(
                    "s",
                    AttrType::scaled(None, AttrRef::new("z", "n"))
                )))
            ),
            "attribute 'a.s' refers to undeclared 'z'"
        );
    }
}
