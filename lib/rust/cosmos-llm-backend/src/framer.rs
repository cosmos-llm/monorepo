//! Splitting a backend's stdout into JSON frames.
//!
//! Agents print one JSON value per line, but some bridges pretty-print a
//! frame across several lines. [`JsonLines`] reassembles those, within
//! [`MAX_PENDING_LINES`] and [`MAX_PENDING_BYTES`]. If the reassembly fails
//! (the lines turn out not to be one value, or outgrow the bounds), every
//! absorbed line is replayed on its own, so a line that is a complete frame
//! by itself is never lost.

use serde_json::Value;

/// Most lines held while reassembling one frame.
pub const MAX_PENDING_LINES: usize = 256;
/// Most bytes held while reassembling one frame.
pub const MAX_PENDING_BYTES: usize = 128_000;

/// One unit of backend output.
#[derive(Debug, Clone, PartialEq)]
pub enum Frame {
    /// A JSON value.
    Json(Value),
    /// A line that is not JSON: log noise from a JSON backend, or the
    /// output itself from a plain-text one.
    Text(String),
}

#[derive(Debug, PartialEq, Eq)]
enum Parse {
    Complete(Value),
    Incomplete,
    Invalid,
}

fn parse(candidate: &str) -> Parse {
    match serde_json::from_str::<Value>(candidate) {
        Ok(v) => Parse::Complete(v),
        Err(e) if e.is_eof() => Parse::Incomplete,
        Err(_) => Parse::Invalid,
    }
}

/// A streaming JSON-lines framer. Feed it raw bytes; it splits on `\n`, so a
/// multi-byte character split across reads is decoded whole.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::framer::{Frame, JsonLines};
/// use serde_json::json;
///
/// let mut f = JsonLines::new();
/// assert!(f.push(b"{\"type\":").is_empty());
/// let frames = f.push(b" \"a\"}\nnot json\n{\n  \"type\": \"b\"\n");
/// assert_eq!(frames, [Frame::Json(json!({"type": "a"})), Frame::Text("not json".into())]);
/// // A pretty-printed frame; its last line has no newline yet.
/// assert!(f.push(b"}").is_empty());
/// assert_eq!(f.finish(), [Frame::Json(json!({"type": "b"}))]);
/// ```
#[derive(Debug, Default)]
pub struct JsonLines {
    partial: Vec<u8>,
    pending: Vec<String>,
}

impl JsonLines {
    /// An empty framer.
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds bytes and returns the frames they completed.
    pub fn push(&mut self, bytes: &[u8]) -> Vec<Frame> {
        let mut out = Vec::new();
        self.partial.extend_from_slice(bytes);
        while let Some(pos) = self.partial.iter().position(|b| *b == b'\n') {
            let line: Vec<u8> = self.partial.drain(..=pos).collect();
            let line = String::from_utf8_lossy(&line[..line.len() - 1]).into_owned();
            self.line(&line, &mut out);
        }
        out
    }

    /// Ends the stream: handles a last line without a newline, and settles
    /// any frame still being reassembled.
    pub fn finish(&mut self) -> Vec<Frame> {
        let mut out = Vec::new();
        if !self.partial.is_empty() {
            let line = String::from_utf8_lossy(&std::mem::take(&mut self.partial)).into_owned();
            self.line(&line, &mut out);
        }
        if !self.pending.is_empty() {
            match parse(&self.pending.join("\n")) {
                Parse::Complete(v) => {
                    self.clear();
                    out.push(Frame::Json(v));
                }
                _ => self.replay(&mut out),
            }
        }
        out
    }

    fn clear(&mut self) {
        self.pending.clear();
    }

    fn line(&mut self, line: &str, out: &mut Vec<Frame>) {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return;
        }
        if !self.pending.is_empty() {
            let candidate = format!("{}\n{trimmed}", self.pending.join("\n"));
            match parse(&candidate) {
                Parse::Complete(v) => {
                    self.clear();
                    out.push(Frame::Json(v));
                    return;
                }
                Parse::Incomplete
                    if candidate.len() <= MAX_PENDING_BYTES
                        && self.pending.len() < MAX_PENDING_LINES =>
                {
                    self.pending.push(trimmed.to_owned());
                    return;
                }
                _ => {
                    self.replay(out);
                    // Fall through: the new line starts fresh.
                }
            }
        }
        match parse(trimmed) {
            Parse::Complete(v) => out.push(Frame::Json(v)),
            Parse::Incomplete if trimmed.starts_with('{') || trimmed.starts_with('[') => {
                self.pending.push(trimmed.to_owned());
            }
            _ => out.push(Frame::Text(trimmed.to_owned())),
        }
    }

    /// Settles every absorbed line on its own. Settled lines do not start a
    /// new reassembly.
    fn replay(&mut self, out: &mut Vec<Frame>) {
        let absorbed = std::mem::take(&mut self.pending);
        for line in absorbed {
            match parse(&line) {
                Parse::Complete(v) => out.push(Frame::Json(v)),
                _ => out.push(Frame::Text(line)),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn all(input: &str) -> Vec<Frame> {
        let mut f = JsonLines::new();
        let mut out = f.push(input.as_bytes());
        out.extend(f.finish());
        out
    }

    #[test]
    fn a_pretty_printed_frame_across_five_lines_is_one_frame() {
        let input =
            "{\n  \"type\": \"result\",\n  \"usage\": {\"input_tokens\": 3},\n  \"ok\": true\n}\n";
        assert_eq!(input.lines().count(), 5);
        assert_eq!(
            all(input),
            [Frame::Json(
                json!({"type": "result", "usage": {"input_tokens": 3}, "ok": true})
            )]
        );
    }

    #[test]
    fn a_broken_frame_replays_its_lines() {
        // The first line opens a value the second (a complete frame) seems
        // to fill; the third breaks it. Both frames must survive.
        let input = "{\"truncated\":\n{\"type\":\"a\"}\ngarbage\n{\"type\":\"b\"}\n";
        assert_eq!(
            all(input),
            [
                Frame::Text("{\"truncated\":".into()),
                Frame::Json(json!({"type": "a"})),
                Frame::Text("garbage".into()),
                Frame::Json(json!({"type": "b"})),
            ]
        );
    }

    #[test]
    fn an_unfinished_frame_at_eof_replays() {
        assert_eq!(
            all("{\"a\": [1,\n{\"b\":2}"),
            [
                Frame::Text("{\"a\": [1,".into()),
                Frame::Json(json!({"b": 2}))
            ]
        );
    }

    #[test]
    fn reassembly_is_bounded() {
        let mut input = String::from("[\n");
        for _ in 0..MAX_PENDING_LINES + 10 {
            input.push_str("1,\n");
        }
        input.push_str("{\"after\": true}\n");
        let frames = all(&input);
        assert_eq!(frames.last(), Some(&Frame::Json(json!({"after": true}))));
    }

    #[test]
    fn utf8_split_across_reads_is_kept() {
        let bytes = "{\"t\":\"é\"}\n".as_bytes();
        let mut f = JsonLines::new();
        let mut out = f.push(&bytes[..7]);
        out.extend(f.push(&bytes[7..]));
        assert_eq!(out, [Frame::Json(json!({"t": "é"}))]);
    }
}
