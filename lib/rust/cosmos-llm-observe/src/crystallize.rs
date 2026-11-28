//! Run crystallization: a finished run as a compact, redacted source packet
//! (`-1115`).
//!
//! A [`SourcePacket`] is what a proposal pipeline reads to suggest a memory
//! entry, a skill draft, or a demo set: the prompt, a summary, and the last
//! few messages, each capped. The caps are open-design's: the last
//! [`DEFAULT_MAX_MESSAGES`] (8) messages at [`DEFAULT_MAX_CHARS`] (2000)
//! characters each. Truncation keeps the head of each message.
//!
//! Compression is lossy, so the packet records it: tokens before and after
//! (estimated at four characters a token), how many messages were dropped,
//! and `preserved_source_id`, the run whose trace and transcript still hold
//! the originals.
//!
//! Every string is masked with [`Redactor::mask`]. With the `agent` feature,
//! [`from_run`] builds a packet from a run's events through a
//! [`Transcript`](crate::transcript::Transcript), so tool payloads follow
//! the payload policy too.

use serde::{Deserialize, Serialize};

use crate::export::event_id;
use crate::redactor::Redactor;

/// The packet format version.
pub const SOURCE_PACKET_V: u32 = 1;

/// Messages kept unless set otherwise.
pub const DEFAULT_MAX_MESSAGES: usize = 8;

/// Characters kept per message unless set otherwise.
pub const DEFAULT_MAX_CHARS: usize = 2000;

/// Who wrote a message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PacketRole {
    /// The user.
    User,
    /// The model.
    Assistant,
    /// A tool call or its result.
    Tool,
}

/// One kept message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PacketMessage {
    /// Who wrote it.
    pub role: PacketRole,
    /// What it said, masked and capped.
    pub text: String,
    /// Whether the cap cut it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
}

/// What compression did.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Compression {
    /// Estimated tokens in the prompt, summary and every message.
    pub before_tokens: u64,
    /// Estimated tokens in what was kept.
    pub after_tokens: u64,
    /// Messages dropped from the front.
    pub dropped_messages: usize,
    /// The run whose trace and transcript keep the originals.
    pub preserved_source_id: String,
}

/// Caps for [`SourcePacket::from_messages`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CrystallizeCaps {
    /// Messages kept, from the end.
    pub max_messages: usize,
    /// Characters kept per message, prompt and summary.
    pub max_chars: usize,
}

impl Default for CrystallizeCaps {
    fn default() -> Self {
        Self {
            max_messages: DEFAULT_MAX_MESSAGES,
            max_chars: DEFAULT_MAX_CHARS,
        }
    }
}

impl CrystallizeCaps {
    /// Caps of `max_messages` messages at `max_chars` characters.
    pub fn new(max_messages: usize, max_chars: usize) -> Self {
        Self {
            max_messages,
            max_chars,
        }
    }
}

/// A run, compressed for a proposal pipeline. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SourcePacket {
    /// [`SOURCE_PACKET_V`].
    pub v: u32,
    /// A stable id over the run and the kept content.
    pub id: String,
    /// The run.
    pub run_id: String,
    /// The prompt that started the run, masked and capped.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    /// A summary, masked and capped.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    /// The kept messages, oldest first.
    pub messages: Vec<PacketMessage>,
    /// What compression did.
    pub compression: Compression,
}

fn tokens(text: &str) -> u64 {
    (text.chars().count() as u64).div_ceil(4)
}

/// The first `max` characters of `text`, and whether anything was cut.
fn head(text: &str, max: usize) -> (String, bool) {
    match text.char_indices().nth(max) {
        Some((at, _)) => (text[..at].to_owned(), true),
        None => (text.to_owned(), false),
    }
}

impl SourcePacket {
    /// Builds a packet from a run's messages, oldest first.
    ///
    /// # Examples
    ///
    /// ```
    /// use cosmos_llm_observe::crystallize::{CrystallizeCaps, PacketRole, SourcePacket};
    /// use cosmos_llm_observe::Redactor;
    ///
    /// let messages: Vec<(PacketRole, String)> =
    ///     (0..40).map(|i| (PacketRole::User, format!("message {i} {}", "x".repeat(3000)))).collect();
    /// let p = SourcePacket::from_messages(
    ///     "run-1", Some("Fix it"), None, &messages, CrystallizeCaps::default(), &Redactor::builtin(),
    /// );
    /// assert_eq!(p.messages.len(), 8);
    /// assert!(p.messages[0].text.starts_with("message 32 "));
    /// assert!(p.messages.iter().all(|m| m.truncated && m.text.chars().count() == 2000));
    /// assert_eq!(p.compression.dropped_messages, 32);
    /// ```
    pub fn from_messages(
        run_id: &str,
        prompt: Option<&str>,
        summary: Option<&str>,
        messages: &[(PacketRole, String)],
        caps: CrystallizeCaps,
        redactor: &Redactor,
    ) -> Self {
        let mask = |t: &str| redactor.mask(t).0;
        let run_id = mask(run_id);
        let prompt = prompt.map(mask);
        let summary = summary.map(mask);
        let masked: Vec<(PacketRole, String)> =
            messages.iter().map(|(r, t)| (*r, mask(t))).collect();

        let before_tokens = prompt.as_deref().map_or(0, tokens)
            + summary.as_deref().map_or(0, tokens)
            + masked.iter().map(|(_, t)| tokens(t)).sum::<u64>();

        let start = masked.len().saturating_sub(caps.max_messages);
        let kept: Vec<PacketMessage> = masked[start..]
            .iter()
            .map(|(role, text)| {
                let (text, truncated) = head(text, caps.max_chars);
                PacketMessage {
                    role: *role,
                    text,
                    truncated,
                }
            })
            .collect();
        let prompt = prompt.map(|p| head(&p, caps.max_chars).0);
        let summary = summary.map(|s| head(&s, caps.max_chars).0);
        let after_tokens = prompt.as_deref().map_or(0, tokens)
            + summary.as_deref().map_or(0, tokens)
            + kept.iter().map(|m| tokens(&m.text)).sum::<u64>();

        let content = serde_json::json!({
            "prompt": prompt, "summary": summary, "messages": kept,
        });
        let id = event_id("packet", "source_packet", &format!("{run_id}/{content}"));
        Self {
            v: SOURCE_PACKET_V,
            id,
            compression: Compression {
                before_tokens,
                after_tokens,
                dropped_messages: start,
                preserved_source_id: run_id.clone(),
            },
            run_id,
            prompt,
            summary,
            messages: kept,
        }
    }
}

/// Crystallizes a finished run from its events (feature `agent`).
///
/// Returns `None` unless the run ended with a successful `RunVerdict`:
/// only a run that worked is worth learning from. The messages are the
/// run's [`Transcript`](crate::transcript::Transcript) lines (user, text,
/// tool call and tool result; reasoning is left out), and the summary is
/// the last text block.
#[cfg(feature = "agent")]
pub fn from_run(
    run_id: &str,
    prompt: Option<&str>,
    events: &[cosmos_llm_tool::AgentEvent],
    redactor: &Redactor,
    policy: crate::payload::PayloadPolicy,
    caps: CrystallizeCaps,
) -> Option<SourcePacket> {
    use crate::events::EventRedactor;
    use crate::transcript::{Transcript, TranscriptLine};
    use cosmos_llm_tool::AgentEvent;

    let succeeded = events
        .iter()
        .rev()
        .find_map(|e| match e {
            AgentEvent::RunVerdict { verdict } => Some(verdict.is_success()),
            _ => None,
        })
        .unwrap_or(false);
    if !succeeded {
        return None;
    }
    let mut t = Transcript::new(EventRedactor::new(redactor.clone(), policy));
    for e in events {
        t.push(e);
    }
    let messages: Vec<(PacketRole, String)> = t
        .lines()
        .into_iter()
        .filter_map(|line| match line {
            TranscriptLine::User { text } => Some((PacketRole::User, text)),
            TranscriptLine::Text { text } => Some((PacketRole::Assistant, text)),
            TranscriptLine::ToolCall { name, input, .. } => {
                Some((PacketRole::Tool, format!("call {name} {input}")))
            }
            TranscriptLine::ToolResult { result, .. } => Some((PacketRole::Tool, result.as_text())),
            _ => None,
        })
        .collect();
    let summary = messages
        .iter()
        .rev()
        .find(|(r, _)| *r == PacketRole::Assistant)
        .map(|(_, t)| t.clone());
    Some(SourcePacket::from_messages(
        run_id,
        prompt,
        summary.as_deref(),
        &messages,
        caps,
        redactor,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn head_counts_characters_not_bytes() {
        assert_eq!(head("héllo", 2), ("hé".to_owned(), true));
        assert_eq!(head("hé", 2), ("hé".to_owned(), false));
    }

    #[test]
    fn everything_is_masked_and_the_id_is_stable() {
        let r = Redactor::builtin();
        let msgs = vec![(PacketRole::User, "mail bob@example.com".to_owned())];
        let a = SourcePacket::from_messages(
            "r",
            Some("at /home/eve/x"),
            None,
            &msgs,
            CrystallizeCaps::default(),
            &r,
        );
        assert_eq!(a.messages[0].text, "mail [REDACTED:email]");
        assert_eq!(a.prompt.as_deref(), Some("at [REDACTED:local_path]"));
        let b = SourcePacket::from_messages(
            "r",
            Some("at /home/eve/x"),
            None,
            &msgs,
            CrystallizeCaps::default(),
            &r,
        );
        assert_eq!(a.id, b.id);
        assert_eq!(a.compression.before_tokens, a.compression.after_tokens);
    }
}
