//! [`TaggedStreamParser`]: a byte-level tokenizer over a rolling buffer.
//!
//! The parser consumes as much of its buffer as it can decide on and holds
//! back only an unfinished token: a tag still missing its `>`, a `<` that
//! may yet start a close tag or CDATA, or up to two `]` that may start a
//! CDATA terminator. Every decision depends only on bytes already seen, which
//! is what makes the output independent of how the input is chunked.

use std::collections::{BTreeSet, HashMap};

use serde_json::{Map, Number, Value};

use super::grammar::{is_name_byte, is_name_start, AttrType, BodyKind, TaggedGrammar};
use super::{ParserWarning, TaggedEvent, TaggedParseError, WarningKind};

const CDATA_OPEN: &[u8] = b"<![CDATA[";
const CDATA_CLOSE: &[u8] = b"]]>";

/// Parses a tagged reply as it streams, following a [`TaggedGrammar`].
///
/// Call [`feed`](Self::feed) with each chunk, then [`finish`](Self::finish).
/// Each returns the events completed so far. After an error, every later call
/// returns the same error.
///
/// ```
/// use cosmos_llm_adapter::tagged::{TagSpec, TaggedEvent, TaggedGrammar, TaggedStreamParser};
///
/// let grammar = TaggedGrammar::new(["answer"]).with_tag(TagSpec::text("answer"));
/// let events = TaggedStreamParser::parse_str(grammar, "Sure: <answer>4 < 5</answer>").unwrap();
/// assert!(matches!(
///     &events[1],
///     TaggedEvent::Close { text: Some(text), .. } if text == "4 < 5"
/// ));
/// ```
#[derive(Debug, Clone)]
pub struct TaggedStreamParser {
    grammar: TaggedGrammar,
    index: HashMap<String, usize>,
    strict: bool,
    /// Bytes not yet consumed: at most one unfinished token.
    buf: Vec<u8>,
    /// The reply offset of `buf[0]`.
    base: u64,
    stack: Vec<Frame>,
    /// Child counts at the top level.
    top_counts: HashMap<String, u32>,
    /// Names of every tag that has closed.
    closed: BTreeSet<String>,
    /// Where the open CDATA section started, if inside one.
    cdata: Option<u64>,
    /// Whether the current run of text in a children-only tag has warned.
    text_warned: bool,
    events: Vec<TaggedEvent>,
    failed: Option<TaggedParseError>,
    finished: bool,
}

#[derive(Debug, Clone)]
struct Frame {
    name: String,
    /// `None` for a skipped block.
    spec: Option<usize>,
    kind: FrameKind,
    start: u64,
    content_start: u64,
    cap: Option<u64>,
    attrs: Map<String, Value>,
    text: Vec<u8>,
    /// Where in `text` the first CDATA section's content starts, and where
    /// the last one's ends.
    cdata_span: Option<(usize, usize)>,
    counts: HashMap<String, u32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FrameKind {
    Children,
    Text,
    Raw,
    Skip,
}

impl FrameKind {
    fn is_leaf(self) -> bool {
        self != Self::Children
    }
}

/// What a `<` turns out to start.
#[derive(Debug, PartialEq)]
enum Lt {
    NeedMore,
    Literal,
    Cdata,
    Close {
        name: String,
        len: usize,
    },
    Open {
        name: String,
        attrs: Vec<(String, String)>,
        self_closing: bool,
        len: usize,
    },
    /// A tag that went wrong at byte `at` of the token.
    Invalid {
        at: usize,
        message: &'static str,
    },
}

impl TaggedStreamParser {
    /// A soft parser for `grammar`.
    ///
    /// # Errors
    ///
    /// Returns [`TaggedParseError::Grammar`] when the grammar fails
    /// [`TaggedGrammar::validate`].
    pub fn new(grammar: TaggedGrammar) -> Result<Self, TaggedParseError> {
        grammar.validate()?;
        let index = grammar
            .tags
            .iter()
            .enumerate()
            .map(|(i, tag)| (tag.name.clone(), i))
            .collect();
        Ok(Self {
            grammar,
            index,
            strict: false,
            buf: Vec::new(),
            base: 0,
            stack: Vec::new(),
            top_counts: HashMap::new(),
            closed: BTreeSet::new(),
            cdata: None,
            text_warned: false,
            events: Vec::new(),
            failed: None,
            finished: false,
        })
    }

    /// Turns every warning into a [`TaggedParseError::Strict`] error.
    #[must_use]
    pub fn strict(mut self) -> Self {
        self.strict = true;
        self
    }

    /// The grammar this parser follows.
    pub fn grammar(&self) -> &TaggedGrammar {
        &self.grammar
    }

    /// Parses a complete reply.
    ///
    /// # Errors
    ///
    /// As for [`TaggedStreamParser::new`] and [`TaggedStreamParser::feed`].
    pub fn parse(
        grammar: TaggedGrammar,
        input: &[u8],
    ) -> Result<Vec<TaggedEvent>, TaggedParseError> {
        let mut parser = Self::new(grammar)?;
        let mut events = parser.feed(input)?;
        events.extend(parser.finish()?);
        Ok(events)
    }

    /// Parses a complete reply held as a string.
    ///
    /// # Errors
    ///
    /// As for [`TaggedStreamParser::parse`].
    pub fn parse_str(
        grammar: TaggedGrammar,
        input: &str,
    ) -> Result<Vec<TaggedEvent>, TaggedParseError> {
        Self::parse(grammar, input.as_bytes())
    }

    /// Feeds the next chunk, which may split a tag or a UTF-8 character
    /// anywhere, and returns the events it completed.
    ///
    /// # Errors
    ///
    /// Returns the first structural error, or in strict mode the first
    /// warning. Events completed earlier in the same chunk are dropped with
    /// it.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<TaggedEvent>, TaggedParseError> {
        self.guard()?;
        let mut buf = std::mem::take(&mut self.buf);
        buf.extend_from_slice(chunk);
        let result = self.run(&buf);
        match result {
            Ok(used) => {
                buf.drain(..used);
                self.base += used as u64;
                self.buf = buf;
                Ok(std::mem::take(&mut self.events))
            }
            Err(e) => Err(self.fail(e)),
        }
    }

    /// [`feed`](Self::feed) for a string chunk.
    ///
    /// # Errors
    ///
    /// As for [`TaggedStreamParser::feed`].
    pub fn feed_str(&mut self, chunk: &str) -> Result<Vec<TaggedEvent>, TaggedParseError> {
        self.feed(chunk.as_bytes())
    }

    /// Ends the reply and returns the last events.
    ///
    /// An outermost children-only tag left open is closed with an
    /// `unclosed_tag` warning, since truncated replies often lose only that.
    ///
    /// # Errors
    ///
    /// Returns [`TaggedParseError::Malformed`] when the reply ends inside a
    /// tag token, a CDATA section, or a nested block, and
    /// [`TaggedParseError::Missing`] when a required top-level tag never
    /// appeared.
    pub fn finish(&mut self) -> Result<Vec<TaggedEvent>, TaggedParseError> {
        self.guard()?;
        self.finished = true;
        match self.finish_inner() {
            Ok(()) => Ok(std::mem::take(&mut self.events)),
            Err(e) => Err(self.fail(e)),
        }
    }

    fn guard(&self) -> Result<(), TaggedParseError> {
        if let Some(e) = &self.failed {
            return Err(e.clone());
        }
        if self.finished {
            return Err(TaggedParseError::Malformed {
                message: "the parser has already finished".to_owned(),
                offset: self.base + self.buf.len() as u64,
            });
        }
        Ok(())
    }

    fn fail(&mut self, e: TaggedParseError) -> TaggedParseError {
        self.events.clear();
        self.buf.clear();
        self.failed = Some(e.clone());
        e
    }

    fn finish_inner(&mut self) -> Result<(), TaggedParseError> {
        let end = self.base + self.buf.len() as u64;
        if !self.stack.is_empty() {
            if let Some(start) = self.cdata {
                return Err(malformed("the reply ended inside a CDATA section", start));
            }
            if !self.buf.is_empty() {
                return Err(malformed("the reply ended inside a tag", self.base));
            }
        }
        while let Some(frame) = self.stack.last() {
            if self.stack.len() > 1 || frame.kind != FrameKind::Children {
                return Err(malformed(
                    format!("<{}> was never closed", frame.name),
                    frame.start,
                ));
            }
            let name = frame.name.clone();
            self.warn(
                WarningKind::UnclosedTag,
                Some(&name),
                format!("the reply ended before </{name}>"),
                end,
            )?;
            self.close_top(end)?;
        }
        for name in &self.grammar.required_top {
            if !self.top_counts.contains_key(name) {
                return Err(TaggedParseError::Missing {
                    tag: name.clone(),
                    parent: None,
                    offset: end,
                });
            }
        }
        Ok(())
    }

    /// Consumes what it can of `buf` and returns how many bytes it used.
    fn run(&mut self, buf: &[u8]) -> Result<usize, TaggedParseError> {
        let mut pos = 0;
        while pos < buf.len() {
            let at = self.base + pos as u64;
            let rest = &buf[pos..];

            if self.cdata.is_some() {
                if let Some(i) = find(rest, CDATA_CLOSE) {
                    self.check_caps(at + (i + CDATA_CLOSE.len()) as u64, None)?;
                    self.cdata_text(&rest[..i], at)?;
                    self.end_cdata();
                    pos += i + CDATA_CLOSE.len();
                    continue;
                }
                // Hold back a `]` or `]]` that may start the terminator.
                let keep = rest
                    .iter()
                    .rev()
                    .take(2)
                    .take_while(|&&b| b == b']')
                    .count();
                self.check_caps(at + rest.len() as u64, None)?;
                self.cdata_text(&rest[..rest.len() - keep], at)?;
                pos += rest.len() - keep;
                break;
            }

            let Some(lt) = rest.iter().position(|&b| b == b'<') else {
                self.check_caps(at + rest.len() as u64, None)?;
                self.text(rest, at)?;
                pos = buf.len();
                break;
            };
            if lt > 0 {
                self.check_caps(at + lt as u64, None)?;
                self.text(&rest[..lt], at)?;
                pos += lt;
                continue;
            }

            let leaf = self.stack.last().filter(|f| f.kind.is_leaf());
            let token = match leaf {
                Some(frame) => leaf_lt(rest, &frame.name),
                None => container_lt(rest),
            };
            let at_top = self.stack.is_empty();
            let max_tag = self.grammar.max_tag_bytes;
            let too_long = |len: usize| at_top && len as u64 > max_tag;
            match token {
                Lt::NeedMore if too_long(rest.len()) => {
                    pos += 1;
                }
                Lt::NeedMore => {
                    self.check_caps(at + rest.len() as u64, Some(at))?;
                    break;
                }
                Lt::Literal => {
                    self.check_caps(at + 1, None)?;
                    self.text(b"<", at)?;
                    pos += 1;
                }
                Lt::Cdata => {
                    self.check_caps(at + CDATA_OPEN.len() as u64, Some(at))?;
                    self.start_cdata(at);
                    pos += CDATA_OPEN.len();
                }
                Lt::Invalid { .. } if at_top => {
                    pos += 1;
                }
                Lt::Invalid { at: i, message } => {
                    self.check_caps(at + i as u64 + 1, Some(at))?;
                    return Err(malformed(message, at));
                }
                Lt::Close { len, .. } | Lt::Open { len, .. } if too_long(len) => {
                    pos += 1;
                }
                Lt::Close { name, len } => {
                    self.check_caps(at + len as u64, Some(at))?;
                    self.close_token(&name, at)?;
                    pos += len;
                }
                Lt::Open {
                    name,
                    attrs,
                    self_closing,
                    len,
                } => {
                    let end = at + len as u64;
                    self.check_caps(end, Some(at))?;
                    self.open(name, attrs, self_closing, at, end)?;
                    pos += len;
                }
            }
        }
        Ok(pos)
    }

    /// Fails if any open block, or the token starting at `token_start`,
    /// would extend to `end` past its cap.
    ///
    /// Of several violations it names the one whose cap is reached first, so
    /// the answer does not depend on how much input arrived at once.
    fn check_caps(&self, end: u64, token_start: Option<u64>) -> Result<(), TaggedParseError> {
        let mut worst: Option<(u64, TaggedParseError)> = None;
        if let (Some(start), false) = (token_start, self.stack.is_empty()) {
            let limit = self.grammar.max_tag_bytes;
            if start + limit < end {
                worst = Some((
                    start + limit,
                    TaggedParseError::Oversize {
                        tag: None,
                        limit,
                        offset: start,
                    },
                ));
            }
        }
        for frame in self.stack.iter().rev() {
            let Some(limit) = frame.cap else { continue };
            let threshold = frame.start + limit;
            if threshold < end && worst.as_ref().map_or(true, |(t, _)| threshold < *t) {
                worst = Some((
                    threshold,
                    TaggedParseError::Oversize {
                        tag: Some(frame.name.clone()),
                        limit,
                        offset: frame.start,
                    },
                ));
            }
        }
        worst.map_or(Ok(()), |(_, e)| Err(e))
    }

    fn warn(
        &mut self,
        kind: WarningKind,
        tag: Option<&str>,
        detail: String,
        offset: u64,
    ) -> Result<(), TaggedParseError> {
        let warning = ParserWarning {
            kind,
            tag: tag.map(str::to_owned),
            detail,
            offset,
        };
        if self.strict {
            return Err(TaggedParseError::Strict { warning });
        }
        self.events.push(TaggedEvent::Warning(warning));
        Ok(())
    }

    /// Text outside CDATA and outside any tag token.
    fn text(&mut self, bytes: &[u8], at: u64) -> Result<(), TaggedParseError> {
        let Some(frame) = self.stack.last_mut() else {
            return Ok(());
        };
        match frame.kind {
            FrameKind::Text | FrameKind::Raw => {
                frame.text.extend_from_slice(bytes);
                Ok(())
            }
            FrameKind::Skip => Ok(()),
            FrameKind::Children => self.stray_text(bytes, at),
        }
    }

    fn cdata_text(&mut self, bytes: &[u8], at: u64) -> Result<(), TaggedParseError> {
        let Some(frame) = self.stack.last_mut() else {
            return Ok(());
        };
        match frame.kind {
            FrameKind::Text | FrameKind::Raw => {
                frame.text.extend_from_slice(bytes);
                if let Some(span) = &mut frame.cdata_span {
                    span.1 = frame.text.len();
                }
                Ok(())
            }
            FrameKind::Skip => Ok(()),
            FrameKind::Children => self.stray_text(bytes, at),
        }
    }

    fn stray_text(&mut self, bytes: &[u8], at: u64) -> Result<(), TaggedParseError> {
        if self.text_warned {
            return Ok(());
        }
        let Some(i) = bytes.iter().position(|b| !b.is_ascii_whitespace()) else {
            return Ok(());
        };
        self.text_warned = true;
        let name = self
            .stack
            .last()
            .map(|f| f.name.clone())
            .unwrap_or_default();
        self.warn(
            WarningKind::UnexpectedText,
            Some(&name),
            format!("text inside <{name}>, which holds only tags, was dropped"),
            at + i as u64,
        )
    }

    fn start_cdata(&mut self, at: u64) {
        self.cdata = Some(at);
        if let Some(frame) = self.stack.last_mut() {
            if frame.kind.is_leaf() {
                let len = frame.text.len();
                let span = frame.cdata_span.get_or_insert((len, len));
                span.1 = len;
            }
        }
    }

    fn end_cdata(&mut self) {
        self.cdata = None;
    }

    fn open(
        &mut self,
        name: String,
        raw_attrs: Vec<(String, String)>,
        self_closing: bool,
        at: u64,
        end: u64,
    ) -> Result<(), TaggedParseError> {
        self.text_warned = false;
        let parent = self.stack.last().map(|f| (f.name.clone(), f.spec));
        let Some(&idx) = self.index.get(&name) else {
            if parent.is_none() {
                // Markup in a preamble is just prose.
                return Ok(());
            }
            self.warn(
                WarningKind::UnknownTag,
                Some(&name),
                format!("<{name}> is not part of the format and was skipped"),
                at,
            )?;
            return self.skip(name, self_closing, self.grammar.max_block_bytes, at, end);
        };

        let allowed = match &parent {
            None => self.grammar.top.contains(&name),
            Some((_, Some(p))) => self.grammar.tags[*p].children.contains(&name),
            Some((_, None)) => false,
        };
        if !allowed {
            let message = match &parent {
                Some((p, _)) => format!("<{name}> is not allowed inside <{p}>"),
                None => format!("<{name}> appeared outside {}", self.top_list()),
            };
            return Err(malformed(message, at));
        }

        let spec = &self.grammar.tags[idx];
        let cap = spec.max_bytes.or(self.grammar.max_block_bytes);
        let max_count = spec.max_count;
        let seen = self.counts().get(&name).copied().unwrap_or(0);
        if let Some(max) = max_count.filter(|&max| seen >= max) {
            let place = parent.map_or("the reply".to_owned(), |(p, _)| format!("<{p}>"));
            self.warn(
                WarningKind::DuplicateTag,
                Some(&name),
                format!("another <{name}> was skipped; {place} allows {max}"),
                at,
            )?;
            return self.skip(name, self_closing, cap, at, end);
        }
        if let Some(missing) = self.grammar.tags[idx]
            .requires
            .iter()
            .find(|r| !self.closed.contains(*r))
        {
            return Err(malformed(
                format!("<{name}> appeared before any </{missing}>"),
                at,
            ));
        }

        let attrs = self.attrs(idx, raw_attrs, at)?;
        *self.counts().entry(name.clone()).or_insert(0) += 1;
        let kind = match self.grammar.tags[idx].body {
            BodyKind::Children => FrameKind::Children,
            BodyKind::Text => FrameKind::Text,
            BodyKind::Raw => FrameKind::Raw,
        };
        self.events.push(TaggedEvent::Open {
            tag: name.clone(),
            attrs: attrs.clone(),
            offset: at,
        });
        self.stack
            .push(Frame::new(name, Some(idx), kind, at, end, cap, attrs));
        self.check_caps(end, None)?;
        if self_closing {
            self.close_top(at)?;
        }
        Ok(())
    }

    fn skip(
        &mut self,
        name: String,
        self_closing: bool,
        cap: Option<u64>,
        at: u64,
        end: u64,
    ) -> Result<(), TaggedParseError> {
        if self_closing {
            return Ok(());
        }
        self.stack.push(Frame::new(
            name,
            None,
            FrameKind::Skip,
            at,
            end,
            cap,
            Map::new(),
        ));
        self.check_caps(end, None)
    }

    fn top_list(&self) -> String {
        let names: Vec<String> = self.grammar.top.iter().map(|t| format!("<{t}>")).collect();
        names.join(" or ")
    }

    fn counts(&mut self) -> &mut HashMap<String, u32> {
        match self.stack.last_mut() {
            Some(frame) => &mut frame.counts,
            None => &mut self.top_counts,
        }
    }

    fn close_token(&mut self, name: &str, at: u64) -> Result<(), TaggedParseError> {
        match self.stack.last() {
            Some(frame) if frame.name == name => self.close_top(at),
            Some(frame) => Err(malformed(
                format!("</{name}> does not close <{}>", frame.name),
                at,
            )),
            None if self.index.contains_key(name) => {
                Err(malformed(format!("</{name}> has no matching <{name}>"), at))
            }
            None => Ok(()),
        }
    }

    fn close_top(&mut self, at: u64) -> Result<(), TaggedParseError> {
        self.text_warned = false;
        let Some(frame) = self.stack.pop() else {
            return Ok(());
        };
        let Some(idx) = frame.spec else {
            return Ok(());
        };
        let spec = &self.grammar.tags[idx];
        if let Some(child) = spec
            .required_children
            .iter()
            .find(|c| !frame.counts.contains_key(*c))
        {
            return Err(TaggedParseError::Missing {
                tag: child.clone(),
                parent: Some(frame.name),
                offset: frame.start,
            });
        }
        let body = match frame.kind {
            FrameKind::Text | FrameKind::Raw => {
                let bytes = frame.trimmed_text();
                let Ok(text) = String::from_utf8(bytes.to_vec()) else {
                    return Err(malformed(
                        format!("<{}> holds invalid UTF-8", frame.name),
                        frame.start,
                    ));
                };
                if spec.non_empty && text.trim().is_empty() {
                    return Err(TaggedParseError::EmptyBody {
                        tag: frame.name,
                        offset: frame.start,
                    });
                }
                Some(text)
            }
            FrameKind::Children | FrameKind::Skip => None,
        };
        let text = if frame.kind == FrameKind::Raw {
            self.events.push(TaggedEvent::Body {
                tag: frame.name.clone(),
                body: body.unwrap_or_default(),
                offset: frame.content_start,
            });
            None
        } else {
            body
        };
        self.closed.insert(frame.name.clone());
        self.events.push(TaggedEvent::Close {
            tag: frame.name,
            attrs: frame.attrs,
            text,
            offset: at,
        });
        Ok(())
    }

    fn attrs(
        &mut self,
        idx: usize,
        raw: Vec<(String, String)>,
        at: u64,
    ) -> Result<Map<String, Value>, TaggedParseError> {
        let tag = self.grammar.tags[idx].name.clone();
        let specs = self.grammar.tags[idx].attrs.clone();
        let mut out = Map::new();
        let mut warnings = Vec::new();
        for (name, value) in &raw {
            let Some(spec) = specs.iter().find(|s| s.name == *name) else {
                out.insert(name.clone(), Value::String(value.clone()));
                continue;
            };
            let typed = match &spec.ty {
                AttrType::String => Some(Value::String(value.clone())),
                AttrType::Boolean => match value.trim() {
                    "true" | "1" => Some(Value::Bool(true)),
                    "false" | "0" => Some(Value::Bool(false)),
                    _ => None,
                },
                AttrType::Enum { values } => {
                    if !values.contains(value) {
                        warnings.push((
                            WarningKind::UnknownValue,
                            format!("{tag}.{name} = {value:?} is not one of {values:?}"),
                        ));
                    }
                    Some(Value::String(value.clone()))
                }
                AttrType::Integer { min, max } => value.trim().parse::<i64>().ok().map(|n| {
                    let clamped = n.clamp(min.unwrap_or(i64::MIN), max.unwrap_or(i64::MAX));
                    if clamped != n {
                        warnings.push((
                            WarningKind::ValueClamped,
                            format!("{tag}.{name} = {n} was clamped to {clamped}"),
                        ));
                    }
                    Value::from(clamped)
                }),
                AttrType::Number { min, max, max_attr } => value
                    .trim()
                    .parse::<f64>()
                    .ok()
                    .filter(|n| n.is_finite())
                    .map(|n| {
                        let limit = max_attr
                            .as_ref()
                            .and_then(|r| self.lookup(&tag, &raw, &r.tag, &r.attr))
                            .or(*max);
                        let clamped = clamp_f64(n, *min, limit);
                        if clamped != n {
                            warnings.push((
                                WarningKind::ValueClamped,
                                format!("{tag}.{name} = {n} was clamped to {clamped}"),
                            ));
                        }
                        number_value(clamped)
                    }),
            };
            match typed {
                Some(v) => {
                    out.insert(name.clone(), v);
                }
                None => warnings.push((
                    WarningKind::InvalidAttr,
                    format!(
                        "{tag}.{name} = {value:?} is not a valid {}",
                        type_name(&spec.ty)
                    ),
                )),
            }
        }
        for spec in specs.iter().filter(|s| s.required) {
            if !raw.iter().any(|(n, _)| *n == spec.name) {
                warnings.push((
                    WarningKind::MissingAttr,
                    format!("<{tag}> has no {} attribute", spec.name),
                ));
            }
        }
        for (kind, detail) in warnings {
            self.warn(kind, Some(&tag), detail, at)?;
        }
        Ok(out)
    }

    /// The numeric value of `attr` on the tag being opened (if it is
    /// `want`) or the nearest open `want`.
    fn lookup(
        &self,
        current: &str,
        raw: &[(String, String)],
        want: &str,
        attr: &str,
    ) -> Option<f64> {
        if current == want {
            return raw
                .iter()
                .rev()
                .find(|(n, _)| n == attr)
                .and_then(|(_, v)| v.trim().parse::<f64>().ok())
                .filter(|n| n.is_finite());
        }
        self.stack
            .iter()
            .rev()
            .find(|f| f.name == want && f.spec.is_some())
            .and_then(|f| f.attrs.get(attr))
            .and_then(Value::as_f64)
    }
}

impl Frame {
    fn new(
        name: String,
        spec: Option<usize>,
        kind: FrameKind,
        start: u64,
        content_start: u64,
        cap: Option<u64>,
        attrs: Map<String, Value>,
    ) -> Self {
        Self {
            name,
            spec,
            kind,
            start,
            content_start,
            cap,
            attrs,
            text: Vec::new(),
            cdata_span: None,
            counts: HashMap::new(),
        }
    }

    /// The body, with whitespace dropped before the first CDATA section and
    /// after the last one, so pretty-printing around a CDATA payload does
    /// not leak into it.
    fn trimmed_text(&self) -> &[u8] {
        let Some((first, last)) = self.cdata_span else {
            return &self.text;
        };
        let blank = |b: &[u8]| b.iter().all(u8::is_ascii_whitespace);
        let from = if blank(&self.text[..first]) { first } else { 0 };
        let to = if blank(&self.text[last..]) {
            last
        } else {
            self.text.len()
        };
        &self.text[from..to]
    }
}

fn malformed(message: impl Into<String>, offset: u64) -> TaggedParseError {
    TaggedParseError::Malformed {
        message: message.into(),
        offset,
    }
}

fn type_name(ty: &AttrType) -> &'static str {
    match ty {
        AttrType::Boolean => "boolean",
        AttrType::Integer { .. } => "integer",
        AttrType::Number { .. } => "number",
        _ => "value",
    }
}

/// A finite number as JSON, whole values as integers so that `8.0` and `8`
/// read the same from every format.
fn number_value(n: f64) -> Value {
    #[allow(clippy::cast_possible_truncation, clippy::cast_precision_loss)]
    let whole = n as i64;
    #[allow(clippy::cast_precision_loss)]
    let exact = n.fract() == 0.0 && whole as f64 == n;
    if exact {
        Value::from(whole)
    } else {
        Number::from_f64(n).map_or(Value::Null, Value::Number)
    }
}

fn clamp_f64(n: f64, min: Option<f64>, max: Option<f64>) -> f64 {
    let n = min.map_or(n, |m| n.max(m));
    max.map_or(n, |m| n.min(m))
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// How far `rest` matches `want` from the start.
enum Prefix {
    Full,
    Partial,
    No,
}

fn prefix(rest: &[u8], want: &[u8]) -> Prefix {
    let n = rest.len().min(want.len());
    if rest[..n] != want[..n] {
        Prefix::No
    } else if n == want.len() {
        Prefix::Full
    } else {
        Prefix::Partial
    }
}

/// Reads a `<` inside a text or raw body, where only CDATA and the body's
/// own close tag are markup.
fn leaf_lt(rest: &[u8], name: &str) -> Lt {
    let cdata = prefix(rest, CDATA_OPEN);
    if let Prefix::Full = cdata {
        return Lt::Cdata;
    }
    let mut close = Vec::with_capacity(name.len() + 2);
    close.extend_from_slice(b"</");
    close.extend_from_slice(name.as_bytes());
    match prefix(rest, &close) {
        Prefix::Full => {
            let mut i = close.len();
            while i < rest.len() && rest[i].is_ascii_whitespace() {
                i += 1;
            }
            match rest.get(i) {
                None => Lt::NeedMore,
                Some(b'>') => Lt::Close {
                    name: name.to_owned(),
                    len: i + 1,
                },
                Some(_) => Lt::Literal,
            }
        }
        Prefix::Partial => Lt::NeedMore,
        Prefix::No if matches!(cdata, Prefix::Partial) => Lt::NeedMore,
        Prefix::No => Lt::Literal,
    }
}

/// Reads a `<` at the top level or inside a children-only tag.
fn container_lt(rest: &[u8]) -> Lt {
    let Some(&next) = rest.get(1) else {
        return Lt::NeedMore;
    };
    match next {
        b'!' => match prefix(rest, CDATA_OPEN) {
            Prefix::Full => Lt::Cdata,
            Prefix::Partial => Lt::NeedMore,
            Prefix::No => Lt::Literal,
        },
        b'/' => close_tag(rest),
        b if is_name_start(b) => open_tag(rest),
        _ => Lt::Literal,
    }
}

fn name_end(rest: &[u8], from: usize) -> usize {
    let mut i = from;
    while i < rest.len() && is_name_byte(rest[i]) {
        i += 1;
    }
    i
}

fn skip_ws(rest: &[u8], from: usize) -> usize {
    let mut i = from;
    while i < rest.len() && rest[i].is_ascii_whitespace() {
        i += 1;
    }
    i
}

fn utf8(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn close_tag(rest: &[u8]) -> Lt {
    match rest.get(2) {
        None => return Lt::NeedMore,
        Some(&b) if !is_name_start(b) => {
            return Lt::Invalid {
                at: 2,
                message: "a close tag has no name",
            }
        }
        Some(_) => {}
    }
    let end = name_end(rest, 2);
    let i = skip_ws(rest, end);
    match rest.get(i) {
        None => Lt::NeedMore,
        Some(b'>') => Lt::Close {
            name: utf8(&rest[2..end]),
            len: i + 1,
        },
        Some(_) => Lt::Invalid {
            at: i,
            message: "a close tag has junk before its '>'",
        },
    }
}

fn open_tag(rest: &[u8]) -> Lt {
    let name_to = name_end(rest, 1);
    let name = utf8(&rest[1..name_to]);
    let mut attrs = Vec::new();
    let mut i = name_to;
    loop {
        i = skip_ws(rest, i);
        let Some(&b) = rest.get(i) else {
            return Lt::NeedMore;
        };
        match b {
            b'>' => {
                return Lt::Open {
                    name,
                    attrs,
                    self_closing: false,
                    len: i + 1,
                }
            }
            b'/' => {
                return match rest.get(i + 1) {
                    None => Lt::NeedMore,
                    Some(b'>') => Lt::Open {
                        name,
                        attrs,
                        self_closing: true,
                        len: i + 2,
                    },
                    Some(_) => Lt::Invalid {
                        at: i + 1,
                        message: "'/' in a tag must be followed by '>'",
                    },
                };
            }
            b if is_name_start(b) && i > name_to && rest[i - 1].is_ascii_whitespace() => {
                let key_to = name_end(rest, i);
                let key = utf8(&rest[i..key_to]);
                let eq = skip_ws(rest, key_to);
                match rest.get(eq) {
                    None => return Lt::NeedMore,
                    Some(b'=') => {}
                    Some(_) => {
                        return Lt::Invalid {
                            at: eq,
                            message: "an attribute has no '=' and value",
                        }
                    }
                }
                let q = skip_ws(rest, eq + 1);
                let quote = match rest.get(q) {
                    None => return Lt::NeedMore,
                    Some(&quote @ (b'"' | b'\'')) => quote,
                    Some(_) => {
                        return Lt::Invalid {
                            at: q,
                            message: "an attribute value is not quoted",
                        }
                    }
                };
                let Some(len) = rest[q + 1..].iter().position(|&c| c == quote) else {
                    return Lt::NeedMore;
                };
                attrs.push((key, utf8(&rest[q + 1..q + 1 + len])));
                i = q + 2 + len;
            }
            _ => {
                return Lt::Invalid {
                    at: i,
                    message: "a tag has junk where an attribute or '>' belongs",
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn container_tokens() {
        assert_eq!(container_lt(b"<"), Lt::NeedMore);
        assert_eq!(container_lt(b"<![CDA"), Lt::NeedMore);
        assert_eq!(container_lt(b"<![CDATA["), Lt::Cdata);
        assert_eq!(container_lt(b"<!-- x"), Lt::Literal);
        assert_eq!(container_lt(b"< b"), Lt::Literal);
        assert_eq!(
            container_lt(b"</a >"),
            Lt::Close {
                name: "a".into(),
                len: 5
            }
        );
        assert!(matches!(container_lt(b"</ a>"), Lt::Invalid { at: 2, .. }));
        assert!(matches!(container_lt(b"</a b>"), Lt::Invalid { at: 4, .. }));
        assert_eq!(
            container_lt(b"<a x = 'y>' z=\"\"/>"),
            Lt::Open {
                name: "a".into(),
                attrs: vec![("x".into(), "y>".into()), ("z".into(), String::new())],
                self_closing: true,
                len: 18
            }
        );
        assert_eq!(container_lt(b"<a x=\"y"), Lt::NeedMore);
        assert!(matches!(container_lt(b"<a x>"), Lt::Invalid { at: 4, .. }));
        assert!(matches!(
            container_lt(b"<a x=y>"),
            Lt::Invalid { at: 5, .. }
        ));
        assert!(matches!(
            container_lt(b"<a x=\"1\"y=\"2\">"),
            Lt::Invalid { at: 8, .. }
        ));
        assert!(matches!(container_lt(b"<a/b>"), Lt::Invalid { at: 3, .. }));
    }

    #[test]
    fn leaf_tokens() {
        assert_eq!(leaf_lt(b"<", "note"), Lt::NeedMore);
        assert_eq!(leaf_lt(b"</no", "note"), Lt::NeedMore);
        assert_eq!(leaf_lt(b"</note  ", "note"), Lt::NeedMore);
        assert_eq!(
            leaf_lt(b"</note\n>", "note"),
            Lt::Close {
                name: "note".into(),
                len: 8
            }
        );
        assert_eq!(leaf_lt(b"</notes>", "note"), Lt::Literal);
        assert_eq!(leaf_lt(b"</other>", "note"), Lt::Literal);
        assert_eq!(leaf_lt(b"<b>", "note"), Lt::Literal);
        assert_eq!(leaf_lt(b"<![C", "note"), Lt::NeedMore);
        assert_eq!(leaf_lt(b"<![CDATA[x", "note"), Lt::Cdata);
    }
}
