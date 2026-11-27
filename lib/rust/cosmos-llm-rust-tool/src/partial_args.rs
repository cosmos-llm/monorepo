//! Reading fields out of a tool call's arguments while they still stream.
//!
//! Models stream a call's JSON arguments in fragments split at arbitrary
//! points. A write's `file_path` is usually the first key, so it is complete
//! after a few dozen bytes even when `content` runs to tens of kilobytes.
//! [`PartialArgsFieldExtractor`] is a resumable scanner that reports such a
//! field the moment its closing quote arrives, so a UI can say "editing
//! src/lib.rs…" long before the call is ready.
//!
//! It scans each fragment once (no re-parsing of a growing buffer), keeps
//! only the field values it watches, and reports a value only when it is
//! provably complete. It stays silent when the closing quote never comes,
//! when the key is nested or holds a non-string, or when the arguments pass
//! the scan budget first. Silence is the designed outcome, never a guess.

/// Tool names whose arguments name a file the call will write, compared
/// case-insensitively: ours, Claude Code's and Gemini CLI's.
pub const WRITE_TOOL_NAMES: &[&str] = &[
    "write",
    "edit",
    "multi_edit",
    "multiedit",
    "notebookedit",
    "write_file",
    "replace",
];

/// Argument keys that hold a write's target path, most specific first.
pub const PATH_KEYS: &[&str] = &["file_path", "notebook_path", "filePath", "path"];

/// Longest value kept; a longer one is abandoned.
pub const MAX_VALUE_CHARS: usize = 4096;
/// Longest key considered.
pub const MAX_KEY_CHARS: usize = 64;
/// Bytes scanned before giving up.
pub const SCAN_BUDGET_BYTES: usize = 1 << 18;

/// A watched field whose value is complete.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldHit {
    /// The key.
    pub key: String,
    /// Its decoded string value.
    pub value: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Role {
    Key,
    Value,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Escape {
    None,
    Backslash,
    Unicode { acc: u32, digits: u8 },
}

/// Pulls top-level string fields out of streaming JSON arguments.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::PartialArgsFieldExtractor;
///
/// let mut x = PartialArgsFieldExtractor::for_write_tool("Write").unwrap();
/// assert!(x.push(r#"{"file_path": "src/li"#).is_empty());
/// let hits = x.push(r#"b.rs", "content": "fn main"#);
/// assert_eq!(hits[0].value, "src/lib.rs");
/// assert!(x.push(r#"() {}"}"#).is_empty());
///
/// assert!(PartialArgsFieldExtractor::for_write_tool("bash").is_none());
/// ```
#[derive(Debug, Clone)]
pub struct PartialArgsFieldExtractor {
    keys: Vec<String>,
    first_only: bool,
    emitted: Vec<String>,
    done: bool,
    started: bool,
    scanned: usize,
    depth: u32,
    in_string: bool,
    escape: Escape,
    high_surrogate: Option<u32>,
    role: Role,
    expect_key: bool,
    current_key: Option<String>,
    capturing: bool,
    overflow: bool,
    buf: String,
}

impl PartialArgsFieldExtractor {
    /// Watches `keys`, reporting each at most once.
    pub fn new<I, S>(keys: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            keys: keys.into_iter().map(Into::into).collect(),
            first_only: false,
            emitted: Vec::new(),
            done: false,
            started: false,
            scanned: 0,
            depth: 0,
            in_string: false,
            escape: Escape::None,
            high_surrogate: None,
            role: Role::Other,
            expect_key: false,
            current_key: None,
            capturing: false,
            overflow: false,
            buf: String::new(),
        }
    }

    /// Stops after the first hit.
    #[must_use]
    pub fn first_only(mut self) -> Self {
        self.first_only = true;
        self
    }

    /// The target-path scanner for a write tool, or `None` for a tool that
    /// writes no file ([`WRITE_TOOL_NAMES`], [`PATH_KEYS`]).
    pub fn for_write_tool(name: &str) -> Option<Self> {
        let lower = name.to_ascii_lowercase();
        WRITE_TOOL_NAMES
            .contains(&lower.as_str())
            .then(|| Self::new(PATH_KEYS.iter().copied()).first_only())
    }

    /// Whether the scanner has stopped: the object closed, the budget ran
    /// out, the input is not an object, or (with `first_only`) it hit.
    pub fn is_done(&self) -> bool {
        self.done
    }

    /// Feeds the next fragment and returns the fields it completed.
    pub fn push(&mut self, fragment: &str) -> Vec<FieldHit> {
        let mut hits = Vec::new();
        if self.done {
            return hits;
        }
        for c in fragment.chars() {
            self.scanned += c.len_utf8();
            if self.scanned > SCAN_BUDGET_BYTES {
                self.done = true;
                break;
            }
            if self.in_string {
                self.string_char(c, &mut hits);
            } else {
                self.structural(c);
            }
            if self.done {
                break;
            }
        }
        hits
    }

    fn structural(&mut self, c: char) {
        if !self.started {
            if c.is_whitespace() {
                return;
            }
            self.started = true;
            if c != '{' {
                self.done = true;
                return;
            }
        }
        match c {
            '{' | '[' => {
                self.depth += 1;
                if self.depth == 1 {
                    self.expect_key = true;
                }
            }
            '}' | ']' => {
                self.depth = self.depth.saturating_sub(1);
                if self.depth == 0 {
                    self.done = true;
                }
            }
            ':' if self.depth == 1 => self.expect_key = false,
            ',' if self.depth == 1 => self.expect_key = true,
            '"' => {
                self.in_string = true;
                self.buf.clear();
                self.overflow = false;
                self.high_surrogate = None;
                self.role = match (self.depth, self.expect_key) {
                    (1, true) => Role::Key,
                    (1, false) => Role::Value,
                    _ => Role::Other,
                };
                self.capturing = match self.role {
                    Role::Key => true,
                    Role::Value => self
                        .current_key
                        .as_ref()
                        .is_some_and(|k| self.keys.contains(k) && !self.emitted.contains(k)),
                    Role::Other => false,
                };
            }
            _ => {}
        }
    }

    fn string_char(&mut self, c: char, hits: &mut Vec<FieldHit>) {
        match self.escape {
            Escape::Backslash => {
                self.escape = Escape::None;
                let decoded = match c {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'b' => '\u{8}',
                    'f' => '\u{c}',
                    'u' => {
                        self.escape = Escape::Unicode { acc: 0, digits: 0 };
                        return;
                    }
                    other => other,
                };
                self.put(decoded);
            }
            Escape::Unicode { acc, digits } => {
                let Some(d) = c.to_digit(16) else {
                    // Malformed escape: give up on this value.
                    self.escape = Escape::None;
                    self.overflow = true;
                    return;
                };
                let acc = acc * 16 + d;
                if digits < 3 {
                    self.escape = Escape::Unicode {
                        acc,
                        digits: digits + 1,
                    };
                    return;
                }
                self.escape = Escape::None;
                self.put_code_unit(acc);
            }
            Escape::None => match c {
                '\\' => self.escape = Escape::Backslash,
                '"' => self.end_string(hits),
                other => self.put(other),
            },
        }
    }

    fn put_code_unit(&mut self, unit: u32) {
        if (0xD800..0xDC00).contains(&unit) {
            if self.high_surrogate.is_some() {
                self.push_char(char::REPLACEMENT_CHARACTER);
            }
            self.high_surrogate = Some(unit);
            return;
        }
        if (0xDC00..0xE000).contains(&unit) {
            match self.high_surrogate.take() {
                Some(high) => {
                    let cp = 0x10000 + ((high - 0xD800) << 10) + (unit - 0xDC00);
                    self.push_char(char::from_u32(cp).unwrap_or(char::REPLACEMENT_CHARACTER));
                }
                None => self.push_char(char::REPLACEMENT_CHARACTER),
            }
            return;
        }
        self.put(char::from_u32(unit).unwrap_or(char::REPLACEMENT_CHARACTER));
    }

    fn put(&mut self, c: char) {
        if self.high_surrogate.take().is_some() {
            self.push_char(char::REPLACEMENT_CHARACTER);
        }
        self.push_char(c);
    }

    fn push_char(&mut self, c: char) {
        if !self.capturing || self.overflow {
            return;
        }
        let limit = if self.role == Role::Key {
            MAX_KEY_CHARS
        } else {
            MAX_VALUE_CHARS
        };
        if self.buf.chars().count() >= limit {
            self.overflow = true;
            self.buf.clear();
            return;
        }
        self.buf.push(c);
    }

    fn end_string(&mut self, hits: &mut Vec<FieldHit>) {
        self.in_string = false;
        if self.high_surrogate.take().is_some() {
            self.push_char(char::REPLACEMENT_CHARACTER);
        }
        match self.role {
            Role::Key => {
                self.current_key = (!self.overflow).then(|| std::mem::take(&mut self.buf));
            }
            Role::Value if self.capturing && !self.overflow => {
                let key = self.current_key.clone().unwrap_or_default();
                self.emitted.push(key.clone());
                hits.push(FieldHit {
                    key,
                    value: std::mem::take(&mut self.buf),
                });
                if self.first_only {
                    self.done = true;
                }
            }
            _ => {}
        }
        self.buf.clear();
        self.capturing = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ARGS: &str =
        r#"{"file_path": "/tmp/a \"b\"\\c\u00e9\ud83d\ude00.rs", "content": "x\"y", "n": 1}"#;
    const DECODED: &str = "/tmp/a \"b\"\\cé😀.rs";

    /// Byte offset of the quote that closes the `file_path` value.
    fn closing_quote() -> usize {
        ARGS.find(r#"", "content""#).unwrap()
    }

    fn feed(x: &mut PartialArgsFieldExtractor, parts: &[&str]) -> Vec<(usize, FieldHit)> {
        let mut out = Vec::new();
        for (i, p) in parts.iter().enumerate() {
            for h in x.push(p) {
                out.push((i, h));
            }
        }
        out
    }

    fn boundaries() -> Vec<usize> {
        (0..=ARGS.len())
            .filter(|i| ARGS.is_char_boundary(*i))
            .collect()
    }

    #[test]
    fn emits_once_after_the_closing_quote_at_every_two_way_split() {
        let q = closing_quote();
        for i in boundaries() {
            let mut x = PartialArgsFieldExtractor::for_write_tool("Write").unwrap();
            let parts = [&ARGS[..i], &ARGS[i..]];
            let hits = feed(&mut x, &parts);
            assert_eq!(hits.len(), 1, "split at {i}");
            assert_eq!(hits[0].1.value, DECODED, "split at {i}");
            let expected_part = usize::from(i <= q);
            assert_eq!(hits[0].0, expected_part, "split at {i}");
        }
    }

    #[test]
    fn emits_once_at_every_three_way_split() {
        let q = closing_quote();
        let b = boundaries();
        for &i in &b {
            for &j in b.iter().filter(|j| **j >= i) {
                let mut x = PartialArgsFieldExtractor::new(["file_path", "n"]);
                let parts = [&ARGS[..i], &ARGS[i..j], &ARGS[j..]];
                let hits = feed(&mut x, &parts);
                assert_eq!(hits.len(), 1, "split at {i},{j}");
                let part = if q < i {
                    0
                } else if q < j {
                    1
                } else {
                    2
                };
                assert_eq!(hits[0].0, part, "split at {i},{j}");
                assert_eq!(hits[0].1.value, DECODED);
            }
        }
    }

    #[test]
    fn stays_silent_without_a_closing_quote() {
        let mut x = PartialArgsFieldExtractor::for_write_tool("edit").unwrap();
        assert!(x.push(r#"{"file_path": "/tmp/half"#).is_empty());
        assert!(!x.is_done());
    }

    #[test]
    fn ignores_nested_and_non_string_values() {
        let mut x = PartialArgsFieldExtractor::new(["path"]);
        let hits = x.push(r#"{"opts": {"path": "nested"}, "path": 3, "other": "path"}"#);
        assert!(hits.is_empty());
        assert!(x.is_done());
    }

    #[test]
    fn a_late_key_still_resolves() {
        let mut x = PartialArgsFieldExtractor::for_write_tool("write_file").unwrap();
        let hits = x.push(r#"{"content": "a, \"path\": \"no\"", "path": "late.txt"}"#);
        assert_eq!(hits[0].value, "late.txt");
    }

    #[test]
    fn gives_up_on_non_objects_and_long_values() {
        let mut x = PartialArgsFieldExtractor::new(["path"]);
        assert!(x.push(r#"["path", "x"]"#).is_empty());
        assert!(x.is_done());

        let mut x = PartialArgsFieldExtractor::new(["path"]);
        let long = "a".repeat(MAX_VALUE_CHARS + 1);
        assert!(x.push(&format!(r#"{{"path": "{long}"}}"#)).is_empty());
    }
}
