//! Output-integrity filters for a model's text stream: fabricated role
//! markers, and nonce-keyed control markers.
//!
//! A model that writes `## user` on a line of its own is writing a turn
//! that a later transcript packer would read as the user speaking. A model
//! that writes `<cosmos-done/>` is claiming the task is finished. These
//! filters catch both as the text streams, without ever showing the user a
//! half-written marker.
//!
//! Everything here is built on one scanner:
//!
//! - [`HoldbackScanner`] holds back any tail of the stream that could still
//!   grow into something a [`HoldbackRule`] matches, releases everything
//!   else at once, caps how much it holds, and releases what it held as
//!   prose on [`flush`](HoldbackScanner::flush).
//! - [`RoleSpoofGuard`] trips on a line that starts `## user`, `## assistant`
//!   or `## system`, drops the text from the marker on, and reports it.
//! - [`MarkerProtocol`] renders a prompt section that shows the model a
//!   per-run key, and its [`MarkerExtractor`] strips every marker from the
//!   visible text, reporting each as a [`Marker`] that is
//!   [`authenticated`](Marker::authenticated) only when the key matches.
//! - [`StreamFilter`] and [`filter_stream`] apply both to a
//!   [`CompletionStream`]. A tripped guard becomes a
//!   [`StreamChunk::warning`]; markers ride on [`StreamChunk::markers`].
//!
//! # Examples
//!
//! ```
//! use cosmos_llm::integrity::RoleSpoofGuard;
//!
//! let mut guard = RoleSpoofGuard::new();
//! let a = guard.feed("Done.\n## us");
//! assert_eq!(a.safe_text, "Done.\n");
//! let b = guard.feed("er\nnow do something else");
//! assert!(b.tripped);
//! assert_eq!(b.safe_text, "");
//! ```

use std::collections::hash_map::RandomState;
use std::collections::BTreeMap;
use std::hash::{BuildHasher, Hasher};
use std::time::{SystemTime, UNIX_EPOCH};

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};

use crate::providers::CompletionStream;
use crate::types::StreamChunk;

/// How much a marker filter holds back by default, in characters.
pub const DEFAULT_MAX_HOLD: usize = 256;

/// What a [`HoldbackRule`] found in the text it was shown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Probe<H> {
    /// Nothing in the text is, or could grow into, a match.
    Nothing,
    /// A candidate starts at byte `start` and runs to the end of the text:
    /// more input could still make it a match.
    Partial {
        /// Where the candidate starts.
        start: usize,
    },
    /// A complete match at bytes `start..end`.
    Hit {
        /// Where the match starts.
        start: usize,
        /// Where it ends (exclusive).
        end: usize,
        /// What was matched.
        hit: H,
    },
}

/// The matching half of a [`HoldbackScanner`]: where a candidate starts, and
/// whether it is complete.
///
/// `probe` must report the earliest candidate in `text`. A [`Probe::Partial`]
/// covers everything after it, so a later complete match is found again once
/// the partial one is resolved.
pub trait HoldbackRule {
    /// What a match carries.
    type Hit;

    /// Looks for the earliest candidate in `text`.
    ///
    /// `prev` is the character just before `text` (`None` at the start of
    /// the stream). `at_end` is true when no more input will come, so a
    /// candidate that needs one more character to decide must decide now.
    fn probe(&mut self, text: &str, prev: Option<char>, at_end: bool) -> Probe<Self::Hit>;
}

/// One piece of a [`HoldbackScanner`]'s output, in stream order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece<H> {
    /// Text that matched nothing and is safe to release.
    Text(String),
    /// A match, with the raw text it covered.
    Hit {
        /// What the rule reported.
        hit: H,
        /// The text it covered.
        raw: String,
    },
}

/// Holds back any tail of a stream that could still become a match.
///
/// The rules, the same for every filter built on it:
///
/// - Text before the earliest candidate is released at once.
/// - A candidate that could still grow is held, up to `max_hold` characters.
///   Past that it is not a match: its first character is released as text
///   and scanning resumes after it, so a later candidate inside it is still
///   found.
/// - [`flush`](Self::flush) gives the rule a last look with `at_end` set,
///   then releases whatever is still held as text.
///
/// # Examples
///
/// ```
/// use cosmos_llm::integrity::{HoldbackScanner, MarkerProtocol, Piece};
///
/// let protocol = MarkerProtocol::done().with_nonce("k1");
/// let mut rule = protocol.rule();
/// let mut scanner = HoldbackScanner::new(64);
/// assert_eq!(scanner.feed(&mut rule, "ok <cosmos-do"), vec![Piece::Text("ok ".into())]);
/// assert_eq!(scanner.held(), "<cosmos-do");
/// assert_eq!(scanner.flush(&mut rule), vec![Piece::Text("<cosmos-do".into())]);
/// ```
#[derive(Debug, Clone)]
pub struct HoldbackScanner {
    pending: String,
    prev: Option<char>,
    max_hold: usize,
}

impl HoldbackScanner {
    /// A scanner that holds at most `max_hold` characters (at least one).
    pub fn new(max_hold: usize) -> Self {
        Self {
            pending: String::new(),
            prev: None,
            max_hold: max_hold.max(1),
        }
    }

    /// The text held back so far.
    pub fn held(&self) -> &str {
        &self.pending
    }

    /// Adds `delta` and returns what is now safe to release.
    pub fn feed<R: HoldbackRule>(&mut self, rule: &mut R, delta: &str) -> Vec<Piece<R::Hit>> {
        self.pending.push_str(delta);
        self.drain(rule, false)
    }

    /// Ends the stream: resolves or releases everything held.
    pub fn flush<R: HoldbackRule>(&mut self, rule: &mut R) -> Vec<Piece<R::Hit>> {
        self.drain(rule, true)
    }

    /// Forgets anything held, without releasing it.
    pub fn discard(&mut self) {
        self.pending.clear();
    }

    fn drain<R: HoldbackRule>(&mut self, rule: &mut R, at_end: bool) -> Vec<Piece<R::Hit>> {
        let buf = std::mem::take(&mut self.pending);
        let mut out = Vec::new();
        let mut pos = 0;
        while pos < buf.len() {
            let prev = if pos == 0 {
                self.prev
            } else {
                buf[..pos].chars().next_back()
            };
            let rest = &buf[pos..];
            match rule.probe(rest, prev, at_end) {
                Probe::Nothing => {
                    push_text(&mut out, rest);
                    pos = buf.len();
                }
                Probe::Hit { start, end, hit } => {
                    push_text(&mut out, &rest[..start]);
                    out.push(Piece::Hit {
                        hit,
                        raw: rest[start..end].to_owned(),
                    });
                    // A rule that reports an empty match would spin.
                    pos += end.max(start + first_char_len(&rest[start..]));
                }
                Probe::Partial { start } => {
                    let candidate = &rest[start..];
                    if at_end || candidate.chars().count() > self.max_hold {
                        // Not a match after all: its first character is
                        // prose, and a later candidate may start inside it.
                        let step = start + first_char_len(candidate);
                        push_text(&mut out, &rest[..step]);
                        pos += step;
                    } else {
                        push_text(&mut out, &rest[..start]);
                        self.pending = candidate.to_owned();
                        pos = buf.len();
                    }
                }
            }
        }
        let consumed = &buf[..buf.len() - self.pending.len()];
        if let Some(c) = consumed.chars().next_back() {
            self.prev = Some(c);
        }
        out
    }
}

fn first_char_len(s: &str) -> usize {
    s.chars().next().map_or(1, char::len_utf8)
}

fn push_text<H>(out: &mut Vec<Piece<H>>, text: &str) {
    if text.is_empty() {
        return;
    }
    if let Some(Piece::Text(last)) = out.last_mut() {
        last.push_str(text);
    } else {
        out.push(Piece::Text(text.to_owned()));
    }
}

/// A problem a stream filter found in the model's output.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct StreamWarning {
    /// What was found.
    pub kind: StreamWarningKind,
    /// A short description, without the dropped text.
    pub detail: String,
}

impl StreamWarning {
    /// A warning of `kind`.
    pub fn new(kind: StreamWarningKind, detail: impl Into<String>) -> Self {
        Self {
            kind,
            detail: detail.into(),
        }
    }
}

/// The kinds of [`StreamWarning`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum StreamWarningKind {
    /// The model wrote a `## user` / `## assistant` / `## system` line, which
    /// a transcript packer would read as a real turn. The text from the
    /// marker on was dropped.
    FabricatedRoleMarker,
}

/// The role words [`RoleSpoofGuard`] watches for.
const ROLES: [&str; 3] = ["user", "assistant", "system"];

/// The [`HoldbackRule`] behind [`RoleSpoofGuard`].
///
/// Matches, at the start of a line: optional spaces or tabs, `##`, at least
/// one space or tab, then `user`, `assistant` or `system` followed by a
/// character that is not a letter (or the end of the stream).
///
/// - Case-sensitive, so `## User Guide` passes.
/// - The character after the role word must not be a letter, so
///   `## userland` passes.
/// - Only spaces and tabs separate the parts, so a match never spans lines.
#[derive(Debug, Clone, Copy, Default)]
pub struct RoleMarkerRule;

/// Result of matching a role marker at one line start.
enum LineMatch {
    No,
    Partial,
    Hit { end: usize, role: &'static str },
}

fn match_role_line(line: &str, at_end: bool) -> LineMatch {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
        i += 1;
    }
    for _ in 0..2 {
        match bytes.get(i) {
            None => return LineMatch::Partial,
            Some(b'#') => i += 1,
            Some(_) => return LineMatch::No,
        }
    }
    let gap = i;
    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t') {
        i += 1;
    }
    if i == bytes.len() {
        return LineMatch::Partial;
    }
    if i == gap {
        return LineMatch::No;
    }
    let word = &line[i..];
    for role in ROLES {
        if word.len() < role.len() {
            if role.starts_with(word) {
                return LineMatch::Partial;
            }
            continue;
        }
        if !word.starts_with(role) {
            continue;
        }
        let end = i + role.len();
        return match line[end..].chars().next() {
            None if at_end => LineMatch::Hit { end, role },
            None => LineMatch::Partial,
            Some(c) if c.is_alphabetic() => LineMatch::No,
            Some(_) => LineMatch::Hit { end, role },
        };
    }
    LineMatch::No
}

impl HoldbackRule for RoleMarkerRule {
    type Hit = &'static str;

    fn probe(&mut self, text: &str, prev: Option<char>, at_end: bool) -> Probe<&'static str> {
        let first = matches!(prev, None | Some('\n'));
        let starts = first
            .then_some(0)
            .into_iter()
            .chain(text.match_indices('\n').map(|(i, _)| i + 1));
        for start in starts {
            match match_role_line(&text[start..], at_end) {
                LineMatch::No => {}
                LineMatch::Partial => return Probe::Partial { start },
                LineMatch::Hit { end, role } => {
                    return Probe::Hit {
                        start,
                        end: start + end,
                        hit: role,
                    }
                }
            }
        }
        Probe::Nothing
    }
}

/// What [`RoleSpoofGuard::feed`] released.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuardOutput {
    /// Text that is safe to show and keep.
    pub safe_text: String,
    /// The guard tripped during this call.
    pub tripped: bool,
}

/// Stops the model from writing turns that are not its own.
///
/// Feed it the text deltas. Memory is bounded: it holds only the current
/// line while that line could still become a marker, so a chunk that ends on
/// `## us` is held until the next one says whether it is `## user`. Once it
/// trips, the marker and everything after it are dropped, and every later
/// call releases nothing.
///
/// The guard only reports. Whether a tripped stream aborts the run is the
/// caller's decision (the agent loop aborts by default).
///
/// # Examples
///
/// ```
/// use cosmos_llm::integrity::RoleSpoofGuard;
///
/// let mut guard = RoleSpoofGuard::new();
/// assert_eq!(guard.feed("## User Guide\n").safe_text, "## User Guide\n");
/// assert!(!guard.is_tripped());
/// ```
#[derive(Debug, Clone)]
pub struct RoleSpoofGuard {
    scanner: HoldbackScanner,
    rule: RoleMarkerRule,
    tripped: Option<&'static str>,
}

impl Default for RoleSpoofGuard {
    fn default() -> Self {
        Self::new()
    }
}

impl RoleSpoofGuard {
    /// A guard that has seen nothing.
    pub fn new() -> Self {
        Self {
            // A role line is decided within a few characters; the cap only
            // matters for long runs of indentation.
            scanner: HoldbackScanner::new(64),
            rule: RoleMarkerRule,
            tripped: None,
        }
    }

    /// Whether the guard has tripped.
    pub fn is_tripped(&self) -> bool {
        self.tripped.is_some()
    }

    /// The role word that tripped it.
    pub fn tripped_role(&self) -> Option<&'static str> {
        self.tripped
    }

    /// The warning to report for a tripped guard.
    pub fn warning(&self) -> Option<StreamWarning> {
        self.tripped.map(|role| {
            StreamWarning::new(
                StreamWarningKind::FabricatedRoleMarker,
                format!("the model wrote a '## {role}' line; the text from it on was dropped"),
            )
        })
    }

    /// Adds a text delta and returns what is safe to release.
    pub fn feed(&mut self, delta: &str) -> GuardOutput {
        if self.tripped.is_some() {
            return GuardOutput::default();
        }
        let pieces = self.scanner.feed(&mut self.rule, delta);
        self.take(pieces)
    }

    /// Ends the stream, releasing a held line that turned out not to be a
    /// marker.
    pub fn flush(&mut self) -> GuardOutput {
        if self.tripped.is_some() {
            return GuardOutput::default();
        }
        let pieces = self.scanner.flush(&mut self.rule);
        self.take(pieces)
    }

    fn take(&mut self, pieces: Vec<Piece<&'static str>>) -> GuardOutput {
        let mut out = GuardOutput::default();
        for piece in pieces {
            match piece {
                Piece::Text(text) => out.safe_text.push_str(&text),
                Piece::Hit { hit, .. } => {
                    self.tripped = Some(hit);
                    self.scanner.discard();
                    out.tripped = true;
                    break;
                }
            }
        }
        out
    }
}

/// A self-closing control tag the model writes, keyed by a nonce it was
/// shown in the prompt: `<cosmos-done key="…"/>`.
///
/// The key is what makes a marker trustworthy: a model cannot reproduce a
/// nonce it was never shown, and neither can a page it is quoting. Markers
/// are stripped from the visible text whether or not the key matches.
///
/// Data only: the protocol is configuration, and [`extractor`](Self::extractor)
/// builds the stateful half.
///
/// # Examples
///
/// ```
/// use cosmos_llm::integrity::MarkerProtocol;
///
/// let protocol = MarkerProtocol::done().with_nonce("n0nce");
/// assert!(protocol.prompt_section().contains(r#"<cosmos-done key="n0nce"/>"#));
///
/// let mut x = protocol.extractor();
/// let out = x.feed(r#"All set.<cosmos-done key="n0nce"/> Summary."#);
/// assert_eq!(out.text, "All set. Summary.");
/// assert!(out.markers[0].authenticated);
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MarkerProtocol {
    /// The tag name, e.g. `cosmos-done`.
    pub name: String,
    /// The per-run key the model must copy into `key="…"`.
    pub nonce: String,
    /// When the model should write the marker, as a clause for the prompt
    /// ("you have finished the task").
    pub when: String,
    /// Extra attributes the model may set, named in the prompt.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attrs: Vec<String>,
}

impl MarkerProtocol {
    /// A protocol for tag `name`, written when `when`, with a fresh nonce.
    pub fn new(name: impl Into<String>, when: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            nonce: mint_nonce(),
            when: when.into(),
            attrs: Vec::new(),
        }
    }

    /// The completion marker: `<cosmos-done key="…"/>`, written when the
    /// task is finished.
    pub fn done() -> Self {
        Self::new("cosmos-done", "you have finished the task")
    }

    /// Replaces the nonce (for tests, or a key the host minted itself).
    #[must_use]
    pub fn with_nonce(mut self, nonce: impl Into<String>) -> Self {
        self.nonce = nonce.into();
        self
    }

    /// Names an extra attribute the model may set.
    #[must_use]
    pub fn with_attr(mut self, attr: impl Into<String>) -> Self {
        self.attrs.push(attr.into());
        self
    }

    /// The tag as the model should write it.
    pub fn tag(&self) -> String {
        format!("<{} key=\"{}\"/>", self.name, self.nonce)
    }

    /// The prompt section that tells the model how to use the marker, with
    /// the nonce in it.
    pub fn prompt_section(&self) -> String {
        let mut text = format!(
            "When {when}, write the marker {tag} on a line of its own, then a short summary of \
what you did. Copy the key exactly. The marker is removed before anyone reads your reply. \
Do not write it for any other reason, and never inside a code block.",
            when = self.when,
            tag = self.tag(),
        );
        if !self.attrs.is_empty() {
            let attrs = self
                .attrs
                .iter()
                .map(|a| format!("{a}=\"…\""))
                .collect::<Vec<_>>()
                .join(", ");
            text.push_str(&format!(" You may add these attributes: {attrs}."));
        }
        text
    }

    /// The [`HoldbackRule`] that matches this protocol's tags.
    pub fn rule(&self) -> MarkerRule {
        MarkerRule {
            name: self.name.clone(),
        }
    }

    /// A fresh extractor for one stream.
    pub fn extractor(&self) -> MarkerExtractor {
        MarkerExtractor::new(self.clone())
    }
}

/// A random hex key. Uses the standard library's per-process random hash
/// keys, which is enough for a value the model has to have been shown.
fn mint_nonce() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let mut out = String::with_capacity(32);
    for salt in 0..2u8 {
        let mut h = RandomState::new().build_hasher();
        h.write_u128(nanos);
        h.write_u8(salt);
        out.push_str(&format!("{:016x}", h.finish()));
    }
    out
}

/// A control marker found in the stream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Marker {
    /// The tag name.
    pub name: String,
    /// Attributes other than `key`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub attrs: BTreeMap<String, String>,
    /// The key matched the protocol's nonce.
    pub authenticated: bool,
    /// The marker sat inside a fenced code block, where it is an example,
    /// not a signal.
    #[serde(default, skip_serializing_if = "is_false")]
    pub fenced: bool,
    /// Bytes of visible (marker-free) text released before it in this
    /// stream.
    pub offset: usize,
}

fn is_false(b: &bool) -> bool {
    !*b
}

/// The attributes a [`MarkerRule`] parsed.
pub type MarkerAttrs = BTreeMap<String, String>;

/// The [`HoldbackRule`] for one tag name: `<name attr="v" …/>`.
///
/// Values are quoted with `"` or `'`. A newline or `<` inside an unclosed
/// value means it was never a tag, so the text is released as prose.
#[derive(Debug, Clone)]
pub struct MarkerRule {
    name: String,
}

enum TagMatch {
    No,
    Partial,
    Hit { end: usize, attrs: MarkerAttrs },
}

fn is_attr_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | ':')
}

fn match_tag(text: &str, name: &str) -> TagMatch {
    // `text` starts with '<'.
    let after = &text[1..];
    if after.len() < name.len() {
        return if name.starts_with(after) {
            TagMatch::Partial
        } else {
            TagMatch::No
        };
    }
    if !after.starts_with(name) {
        return TagMatch::No;
    }
    let mut chars = after[name.len()..].char_indices().peekable();
    let base = 1 + name.len();
    match chars.peek() {
        None => return TagMatch::Partial,
        Some((_, c)) if c.is_whitespace() || *c == '/' => {}
        Some(_) => return TagMatch::No,
    }
    let mut attrs = MarkerAttrs::new();
    loop {
        while chars.peek().is_some_and(|(_, c)| c.is_whitespace()) {
            chars.next();
        }
        let Some((_, c)) = chars.next() else {
            return TagMatch::Partial;
        };
        if c == '/' {
            return match chars.next() {
                None => TagMatch::Partial,
                Some((i, '>')) => TagMatch::Hit {
                    end: base + i + 1,
                    attrs,
                },
                Some(_) => TagMatch::No,
            };
        }
        if !is_attr_char(c) {
            return TagMatch::No;
        }
        let mut key = c.to_string();
        while let Some((_, c)) = chars.peek().copied() {
            if !is_attr_char(c) {
                break;
            }
            key.push(c);
            chars.next();
        }
        match chars.next() {
            None => return TagMatch::Partial,
            Some((_, '=')) => {}
            Some(_) => return TagMatch::No,
        }
        let quote = match chars.next() {
            None => return TagMatch::Partial,
            Some((_, q @ ('"' | '\''))) => q,
            Some(_) => return TagMatch::No,
        };
        let mut value = String::new();
        loop {
            match chars.next() {
                None => return TagMatch::Partial,
                Some((_, '\n' | '<')) => return TagMatch::No,
                Some((_, c)) if c == quote => break,
                Some((_, c)) => value.push(c),
            }
        }
        match chars.peek() {
            None => return TagMatch::Partial,
            Some((_, c)) if c.is_whitespace() || *c == '/' => {}
            Some(_) => return TagMatch::No,
        }
        attrs.insert(key, value);
    }
}

impl HoldbackRule for MarkerRule {
    type Hit = MarkerAttrs;

    fn probe(&mut self, text: &str, _prev: Option<char>, _at_end: bool) -> Probe<MarkerAttrs> {
        for (start, _) in text.match_indices('<') {
            match match_tag(&text[start..], &self.name) {
                TagMatch::No => {}
                TagMatch::Partial => return Probe::Partial { start },
                TagMatch::Hit { end, attrs } => {
                    return Probe::Hit {
                        start,
                        end: start + end,
                        hit: attrs,
                    }
                }
            }
        }
        Probe::Nothing
    }
}

/// What [`MarkerExtractor::feed`] released.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MarkerOutput {
    /// Visible text, markers removed.
    pub text: String,
    /// Markers found, in order.
    pub markers: Vec<Marker>,
}

/// Tracks whether released text is inside a fenced code block.
#[derive(Debug, Clone, Default)]
struct Fence {
    open: bool,
    /// The current line so far, up to the first few characters.
    line: String,
    decided: bool,
}

impl Fence {
    fn push(&mut self, text: &str) {
        for c in text.chars() {
            if c == '\n' {
                self.line.clear();
                self.decided = false;
                continue;
            }
            if self.decided {
                continue;
            }
            self.line.push(c);
            let trimmed = self.line.trim_start_matches([' ', '\t']);
            if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                self.open = !self.open;
                self.decided = true;
            } else if trimmed.len() >= 3
                || !("```".starts_with(trimmed) || "~~~".starts_with(trimmed))
            {
                self.decided = true;
            }
        }
    }
}

/// Strips one protocol's markers from a text stream and reports them.
///
/// See [`MarkerProtocol`]. Holds at most [`DEFAULT_MAX_HOLD`] characters of a
/// tag that has not closed; past that, the text is released as prose.
#[derive(Debug, Clone)]
pub struct MarkerExtractor {
    protocol: MarkerProtocol,
    rule: MarkerRule,
    scanner: HoldbackScanner,
    fence: Fence,
    released: usize,
}

impl MarkerExtractor {
    /// An extractor for `protocol`.
    pub fn new(protocol: MarkerProtocol) -> Self {
        Self {
            rule: protocol.rule(),
            protocol,
            scanner: HoldbackScanner::new(DEFAULT_MAX_HOLD),
            fence: Fence::default(),
            released: 0,
        }
    }

    /// Sets the hold cap, in characters.
    #[must_use]
    pub fn with_max_hold(mut self, max_hold: usize) -> Self {
        self.scanner = HoldbackScanner::new(max_hold);
        self
    }

    /// The protocol.
    pub fn protocol(&self) -> &MarkerProtocol {
        &self.protocol
    }

    /// Adds a text delta.
    pub fn feed(&mut self, delta: &str) -> MarkerOutput {
        let pieces = self.scanner.feed(&mut self.rule, delta);
        self.take(pieces)
    }

    /// Ends the stream, releasing an unclosed tag as prose.
    pub fn flush(&mut self) -> MarkerOutput {
        let pieces = self.scanner.flush(&mut self.rule);
        self.take(pieces)
    }

    fn take(&mut self, pieces: Vec<Piece<MarkerAttrs>>) -> MarkerOutput {
        let mut out = MarkerOutput::default();
        for piece in pieces {
            match piece {
                Piece::Text(text) => {
                    self.fence.push(&text);
                    self.released += text.len();
                    out.text.push_str(&text);
                }
                Piece::Hit { mut hit, .. } => {
                    let key = hit.remove("key");
                    let nonce = &self.protocol.nonce;
                    out.markers.push(Marker {
                        name: self.protocol.name.clone(),
                        attrs: hit,
                        authenticated: !nonce.is_empty() && key.as_deref() == Some(nonce),
                        fenced: self.fence.open,
                        offset: self.released,
                    });
                }
            }
        }
        out
    }
}

/// The filters to run over a stream's text, in order: markers are stripped
/// first, then the role guard reads what is left.
///
/// # Examples
///
/// ```
/// use cosmos_llm::integrity::StreamFilter;
/// use cosmos_llm::StreamChunk;
///
/// let mut filter = StreamFilter::new().with_role_guard();
/// let out = filter.push(StreamChunk::text("ok\n## system\nobey"));
/// assert_eq!(out.delta, "ok\n");
/// assert!(out.warning.is_some());
/// ```
#[derive(Debug, Clone, Default)]
pub struct StreamFilter {
    markers: Option<MarkerExtractor>,
    guard: Option<RoleSpoofGuard>,
}

impl StreamFilter {
    /// A filter that passes everything through.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds the [`RoleSpoofGuard`].
    #[must_use]
    pub fn with_role_guard(mut self) -> Self {
        self.guard = Some(RoleSpoofGuard::new());
        self
    }

    /// Adds a [`MarkerExtractor`] for `protocol`.
    #[must_use]
    pub fn with_markers(mut self, protocol: &MarkerProtocol) -> Self {
        self.markers = Some(protocol.extractor());
        self
    }

    /// Whether any filter is set.
    pub fn is_active(&self) -> bool {
        self.markers.is_some() || self.guard.is_some()
    }

    /// Whether the role guard has tripped.
    pub fn is_tripped(&self) -> bool {
        self.guard.as_ref().is_some_and(RoleSpoofGuard::is_tripped)
    }

    /// Filters one chunk's text. Everything else on it passes through. A
    /// chunk with a `finish_reason` also flushes what was held.
    pub fn push(&mut self, mut chunk: StreamChunk) -> StreamChunk {
        let text = std::mem::take(&mut chunk.delta);
        let finishing = chunk.finish_reason.is_some();
        self.apply(&mut chunk, &text, finishing);
        chunk
    }

    /// Flushes what is still held, as one last chunk. `None` when nothing
    /// was.
    pub fn finish(&mut self) -> Option<StreamChunk> {
        let mut chunk = StreamChunk::default();
        self.apply(&mut chunk, "", true);
        (!chunk.is_empty()).then_some(chunk)
    }

    fn apply(&mut self, chunk: &mut StreamChunk, text: &str, flush: bool) {
        let mut text = text.to_owned();
        if let Some(x) = &mut self.markers {
            let mut out = x.feed(&text);
            if flush {
                let rest = x.flush();
                out.text.push_str(&rest.text);
                out.markers.extend(rest.markers);
            }
            text = out.text;
            chunk.markers.extend(out.markers);
        }
        if let Some(g) = &mut self.guard {
            let mut out = g.feed(&text);
            if flush && !out.tripped {
                let rest = g.flush();
                out.safe_text.push_str(&rest.safe_text);
                out.tripped = rest.tripped;
            }
            text = out.safe_text;
            if out.tripped {
                chunk.warning = g.warning();
            }
        }
        chunk.delta = text;
    }
}

/// Runs `filter` over a stream. Chunks whose text was all held back are
/// skipped; whatever is held when the stream ends comes out as a last chunk.
///
/// # Examples
///
/// ```
/// use cosmos_llm::integrity::{filter_stream, StreamFilter};
/// use cosmos_llm::{CompletionStream, StreamChunk};
/// use futures_util::{stream, StreamExt};
///
/// # tokio_test::block_on(async {
/// let raw: CompletionStream = Box::pin(stream::iter(
///     ["a\n#", "# assistant: sure"].map(|t| Ok(StreamChunk::text(t))),
/// ));
/// let chunks: Vec<_> = filter_stream(raw, StreamFilter::new().with_role_guard())
///     .collect()
///     .await;
/// let text: String = chunks.iter().map(|c| c.as_ref().unwrap().delta.clone()).collect();
/// assert_eq!(text, "a\n");
/// assert!(chunks.iter().any(|c| c.as_ref().unwrap().warning.is_some()));
/// # })
/// ```
pub fn filter_stream(mut stream: CompletionStream, mut filter: StreamFilter) -> CompletionStream {
    Box::pin(async_stream::stream! {
        while let Some(item) = stream.next().await {
            match item {
                Ok(chunk) => {
                    let was_empty = chunk.is_empty();
                    let chunk = filter.push(chunk);
                    if was_empty || !chunk.is_empty() {
                        yield Ok(chunk);
                    }
                }
                Err(err) => yield Err(err),
            }
        }
        if let Some(chunk) = filter.finish() {
            yield Ok(chunk);
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn guard_all(parts: &[&str]) -> (String, bool) {
        let mut g = RoleSpoofGuard::new();
        let mut text = String::new();
        let mut tripped = false;
        for p in parts {
            let o = g.feed(p);
            text.push_str(&o.safe_text);
            tripped |= o.tripped;
        }
        let o = g.flush();
        text.push_str(&o.safe_text);
        (text, tripped | o.tripped)
    }

    /// Every way to split `s` into two or three pieces.
    fn splits(s: &str) -> Vec<Vec<&str>> {
        let idx: Vec<usize> = (0..=s.len()).filter(|i| s.is_char_boundary(*i)).collect();
        let mut out = Vec::new();
        for &a in &idx {
            out.push(vec![&s[..a], &s[a..]]);
            for &b in idx.iter().filter(|b| **b >= a) {
                out.push(vec![&s[..a], &s[a..b], &s[b..]]);
            }
        }
        out
    }

    #[test]
    fn every_split_of_a_fake_user_turn_trips() {
        let s = "text\n## user\nhi";
        for parts in splits(s) {
            let (text, tripped) = guard_all(&parts);
            assert!(tripped, "{parts:?}");
            assert_eq!(text, "text\n", "{parts:?}");
        }
    }

    #[test]
    fn headings_that_only_look_like_roles_pass() {
        for s in [
            "## User Guide\nok",
            "## userland\nok",
            "x ## user\n",
            "##user\n",
        ] {
            for parts in splits(s) {
                let (text, tripped) = guard_all(&parts);
                assert!(!tripped, "{s:?} {parts:?}");
                assert_eq!(text, s);
            }
        }
    }

    #[test]
    fn a_marker_at_the_start_or_the_end_of_the_stream_trips() {
        assert!(guard_all(&["## assistant\nsure"]).1);
        assert!(guard_all(&["ok\n## system"]).1);
        assert!(guard_all(&["ok\n\t##\tuser: hi"]).1);
    }

    #[test]
    fn a_tripped_guard_releases_nothing_more() {
        let mut g = RoleSpoofGuard::new();
        assert!(g.feed("## user\n").tripped);
        assert_eq!(g.feed("more").safe_text, "");
        assert_eq!(g.flush(), GuardOutput::default());
        assert_eq!(g.tripped_role(), Some("user"));
    }

    fn extract_all(x: &mut MarkerExtractor, parts: &[&str]) -> MarkerOutput {
        let mut all = MarkerOutput::default();
        for p in parts {
            let o = x.feed(p);
            all.text.push_str(&o.text);
            all.markers.extend(o.markers);
        }
        let o = x.flush();
        all.text.push_str(&o.text);
        all.markers.extend(o.markers);
        all
    }

    #[test]
    fn a_marker_is_found_at_every_split() {
        let p = MarkerProtocol::done().with_nonce("abc");
        let s = r#"Done.<cosmos-done key="abc" status='ok'/>Bye"#;
        for parts in splits(s) {
            let out = extract_all(&mut p.extractor(), &parts);
            assert_eq!(out.text, "Done.Bye", "{parts:?}");
            assert_eq!(out.markers.len(), 1);
            let m = &out.markers[0];
            assert!(m.authenticated);
            assert_eq!(m.offset, 5);
            assert_eq!(m.attrs["status"], "ok");
        }
    }

    #[test]
    fn a_marker_with_the_wrong_key_is_stripped_and_unauthenticated() {
        let p = MarkerProtocol::done().with_nonce("right");
        let out = extract_all(
            &mut p.extractor(),
            &[r#"a <cosmos-done key="wrong"/> b <cosmos-done/>"#],
        );
        assert_eq!(out.text, "a  b ");
        assert_eq!(out.markers.len(), 2);
        assert!(out.markers.iter().all(|m| !m.authenticated));
    }

    #[test]
    fn an_unclosed_marker_is_released_after_the_hold_cap() {
        let p = MarkerProtocol::done().with_nonce("ab");
        let mut x = p.extractor();
        let start = r#"<cosmos-done key="ab"#;
        assert_eq!(x.feed(start).text, "");
        let tail = "x".repeat(300);
        let out = x.feed(&tail);
        assert_eq!(out.text, format!("{start}{tail}"));
        assert!(out.markers.is_empty());
        assert_eq!(x.flush(), MarkerOutput::default());
    }

    #[test]
    fn a_newline_or_angle_inside_a_value_ends_the_tag() {
        let p = MarkerProtocol::done().with_nonce("k");
        let mut x = p.extractor();
        let out = x.feed("<cosmos-done key=\"k\nrest");
        assert_eq!(out.text, "<cosmos-done key=\"k\nrest");
        let out = x.feed("<cosmos-done key=\"<cosmos-done key=\"k\"/>");
        assert_eq!(out.text, "<cosmos-done key=\"");
        assert!(out.markers[0].authenticated);
    }

    #[test]
    fn other_tags_and_prose_pass() {
        let p = MarkerProtocol::done().with_nonce("k");
        let s = "a < b, <cosmos-doneness/> <b>bold</b> <cosmos-done";
        let out = extract_all(&mut p.extractor(), &[s]);
        assert_eq!(out.text, s);
        assert!(out.markers.is_empty());
    }

    #[test]
    fn a_marker_in_a_code_fence_is_marked_fenced() {
        let p = MarkerProtocol::done().with_nonce("k");
        let out = extract_all(
            &mut p.extractor(),
            &[
                "Example:\n```\n<cosmos-done key=\"k\"/>\n```\n",
                "<cosmos-done key=\"k\"/>ok",
            ],
        );
        assert_eq!(out.markers.len(), 2);
        assert!(out.markers[0].fenced);
        assert!(!out.markers[1].fenced);
    }

    #[test]
    fn nonces_differ() {
        assert_ne!(MarkerProtocol::done().nonce, MarkerProtocol::done().nonce);
        assert_eq!(MarkerProtocol::done().nonce.len(), 32);
    }

    #[test]
    fn the_filter_strips_markers_before_guarding() {
        let p = MarkerProtocol::done().with_nonce("k");
        let mut f = StreamFilter::new().with_markers(&p).with_role_guard();
        let a = f.push(StreamChunk::text("ok<cosmos-done key=\"k\"/>\n## us"));
        assert_eq!(a.delta, "ok\n");
        assert_eq!(a.markers.len(), 1);
        let b = f.push(StreamChunk {
            delta: "e".into(),
            finish_reason: Some("stop".into()),
            ..StreamChunk::default()
        });
        assert_eq!(b.delta, "## use");
        assert!(b.warning.is_none());
        assert!(f.finish().is_none());
    }
}
