//! Detects an agent that keeps calling tools without making progress.
//!
//! A step cap counts calls; it cannot tell twenty productive edits from the
//! same failing command run twenty times. [`LoopGuard`] watches what each call
//! did and fires on two patterns:
//!
//! - **Consecutive failures.** Any success resets the count.
//! - **The same failing call, again.** Counted per [`CallSignature`], which is
//!   built from the full shell command, the edited path plus `old_string`, or
//!   the canonical JSON input, so two long commands sharing a prefix do not
//!   collide.
//!
//! Progress decides what a success clears:
//!
//! | Success | Clears |
//! |---|---|
//! | A [`ToolEffect::ReadOnly`] call (`read`, `grep`, `cat`) | only the consecutive count |
//! | The failing call itself, now succeeding | also that signature's count |
//! | Any other call ([`Mutating`](ToolEffect::Mutating) or [`Unknown`](ToolEffect::Unknown)) | every count |
//!
//! So "fail, re-read the file, fail the same way" still adds up, while a real
//! edit between attempts starts over.
//!
//! The guard is pure: it takes [`CallObservation`]s and returns
//! [`LoopDetection`]s. [`AgentLoop`](crate::AgentLoop) feeds it and acts on
//! the answer; anything else can too.
//!
//! # Examples
//!
//! ```rust
//! use cosmos_llm_tool::loop_guard::{CallObservation, LoopAction, LoopGuard, LoopPolicy};
//! use cosmos_llm_tool::ToolEffect;
//! use serde_json::json;
//!
//! let mut guard = LoopGuard::new(LoopPolicy::default());
//! let input = json!({"command": "cargo test"});
//! let fail = CallObservation::new("bash", &input, ToolEffect::Unknown, true);
//! for _ in 0..3 {
//!     assert!(guard.observe(&fail).is_none());
//! }
//! let warned = guard.observe(&fail).unwrap();
//! assert_eq!(warned.action, LoopAction::Warn);
//! assert_eq!(warned.count, 4);
//! ```

use std::collections::{HashMap, VecDeque};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::spec::ToolEffect;

/// Most signatures the guard remembers; the oldest is forgotten first.
pub const MAX_TRACKED: usize = 512;

/// Longest [`CallSignature::display`], in characters.
pub const DISPLAY_CHARS: usize = 160;

/// What the guard does when a threshold is reached.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum LoopGuardMode {
    /// Never fires.
    Off,
    /// Warns at both thresholds; never ends the run.
    #[default]
    Warn,
    /// Warns at the warn threshold and ends the run at the halt threshold.
    Halt,
}

/// Thresholds and mode for a [`LoopGuard`].
///
/// Loads from JSON or `.trongo`; every field is optional.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::loop_guard::{LoopGuardMode, LoopPolicy};
///
/// let p: LoopPolicy = serde_json::from_str(r#"{"mode": "halt"}"#).unwrap();
/// assert_eq!(p.mode, LoopGuardMode::Halt);
/// assert_eq!(p.repeat_warn, 4);
/// ```
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(default)]
pub struct LoopPolicy {
    /// Failures in a row before a warning.
    pub consecutive_warn: u32,
    /// Failures in a row before a halt.
    pub consecutive_halt: u32,
    /// Failures of one signature before a warning.
    pub repeat_warn: u32,
    /// Failures of one signature before a halt.
    pub repeat_halt: u32,
    /// What reaching a threshold does.
    pub mode: LoopGuardMode,
}

impl Default for LoopPolicy {
    fn default() -> Self {
        Self {
            consecutive_warn: 5,
            consecutive_halt: 10,
            repeat_warn: 4,
            repeat_halt: 8,
            mode: LoopGuardMode::Warn,
        }
    }
}

impl LoopPolicy {
    /// The default thresholds with `mode`.
    pub fn with_mode(mode: LoopGuardMode) -> Self {
        Self {
            mode,
            ..Self::default()
        }
    }

    /// A policy that never fires.
    pub fn off() -> Self {
        Self::with_mode(LoopGuardMode::Off)
    }
}

/// Identifies "the same call" for the repeat trigger.
///
/// `key` is compared in full; `display` is for people and is cut to
/// [`DISPLAY_CHARS`] characters.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::loop_guard::CallSignature;
/// use serde_json::json;
///
/// let a = CallSignature::of("bash", &json!({"command": "ls", "timeout_ms": 5}));
/// let b = CallSignature::of("bash", &json!({"command": "ls"}));
/// assert_eq!(a.key, b.key);
/// assert_eq!(a.display, "bash: ls");
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CallSignature {
    /// The full identity: tool name plus the command, the path and
    /// `old_string`, or the canonical JSON input.
    pub key: String,
    /// A short human-readable form.
    pub display: String,
}

impl CallSignature {
    /// The signature of calling `tool` with `input`.
    ///
    /// - A string `command` field (shell tools) is used alone, so a changed
    ///   timeout or description does not hide a repeat.
    /// - A string `old_string` with `file_path` or `path` (edit tools) uses
    ///   those two.
    /// - Anything else uses the whole input as canonical JSON (keys sorted).
    pub fn of(tool: &str, input: &Value) -> Self {
        let body = if let Some(cmd) = input.get("command").and_then(Value::as_str) {
            cmd.to_owned()
        } else if let (Some(old), Some(path)) = (
            input.get("old_string").and_then(Value::as_str),
            input
                .get("file_path")
                .or_else(|| input.get("path"))
                .and_then(Value::as_str),
        ) {
            format!("{path}: {old}")
        } else {
            canonical_json(input)
        };
        let display = cut(&format!("{tool}: {body}"), DISPLAY_CHARS);
        Self {
            key: format!("{tool}\u{0}{body}"),
            display,
        }
    }
}

/// What the guard is told about one finished call.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct CallObservation {
    /// The tool's name.
    pub tool: String,
    /// Which call this was.
    pub signature: CallSignature,
    /// What the call could change.
    pub effect: ToolEffect,
    /// The call failed (an error, or a non-zero exit code).
    pub failed: bool,
}

impl CallObservation {
    /// An observation of `tool` called with `input`.
    pub fn new(tool: impl Into<String>, input: &Value, effect: ToolEffect, failed: bool) -> Self {
        let tool = tool.into();
        Self {
            signature: CallSignature::of(&tool, input),
            tool,
            effect,
            failed,
        }
    }
}

/// Which pattern fired.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum LoopTrigger {
    /// Too many failures in a row, of any calls.
    ConsecutiveFailures,
    /// The same call failed too many times.
    RepeatedFailure,
}

/// What the caller should do about a detection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum LoopAction {
    /// Tell the model to change approach.
    Warn,
    /// End the run.
    Halt,
}

/// A threshold was reached.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::loop_guard::{LoopAction, LoopDetection, LoopTrigger};
///
/// let d = LoopDetection::new(LoopTrigger::RepeatedFailure, LoopAction::Warn, 4, "bash", "bash: cargo test");
/// assert!(d.reminder().contains("cargo test"));
/// ```
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct LoopDetection {
    /// Which pattern.
    pub trigger: LoopTrigger,
    /// Warn or halt.
    pub action: LoopAction,
    /// The count that reached the threshold.
    pub count: u32,
    /// The tool of the call that tipped it.
    pub tool: String,
    /// That call's [`CallSignature::display`].
    pub call: String,
}

impl LoopDetection {
    /// A detection with every field given.
    pub fn new(
        trigger: LoopTrigger,
        action: LoopAction,
        count: u32,
        tool: impl Into<String>,
        call: impl Into<String>,
    ) -> Self {
        Self {
            trigger,
            action,
            count,
            tool: tool.into(),
            call: call.into(),
        }
    }

    /// The text told to the model.
    pub fn reminder(&self) -> String {
        match self.trigger {
            LoopTrigger::RepeatedFailure => format!(
                "The same tool call has now failed {} times without progress in between: \
                 {}. Repeating it will not help. Change approach: read the error, check \
                 your assumptions, try a different command or edit, or stop and explain \
                 what is blocking you.",
                self.count, self.call
            ),
            LoopTrigger::ConsecutiveFailures => format!(
                "The last {} tool calls all failed (most recently {}). Stop and change \
                 approach: read the errors, check your assumptions, or stop and explain \
                 what is blocking you.",
                self.count, self.call
            ),
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct Count {
    n: u32,
    warned: bool,
    halted: bool,
}

/// Watches tool calls for loops that make no progress.
///
/// Each threshold fires at most once per streak: the consecutive triggers
/// re-arm when a success breaks the streak, a signature's triggers when its
/// count is cleared. Holds at most [`MAX_TRACKED`] signatures.
#[derive(Debug, Clone, Default)]
pub struct LoopGuard {
    policy: LoopPolicy,
    consecutive: Count,
    repeats: HashMap<String, Count>,
    order: VecDeque<String>,
}

impl LoopGuard {
    /// A guard with no history.
    pub fn new(policy: LoopPolicy) -> Self {
        Self {
            policy,
            ..Self::default()
        }
    }

    /// The policy in force.
    pub fn policy(&self) -> LoopPolicy {
        self.policy
    }

    /// How many times `signature` has failed since its count was last
    /// cleared.
    pub fn failures_of(&self, signature: &CallSignature) -> u32 {
        self.repeats.get(&signature.key).map_or(0, |c| c.n)
    }

    /// Failures in a row so far.
    pub fn consecutive_failures(&self) -> u32 {
        self.consecutive.n
    }

    /// Records one call and says whether a threshold was reached.
    ///
    /// When several are reached at once, the most severe is returned and all
    /// are spent.
    pub fn observe(&mut self, obs: &CallObservation) -> Option<LoopDetection> {
        if self.policy.mode == LoopGuardMode::Off {
            return None;
        }
        if !obs.failed {
            self.consecutive = Count::default();
            match obs.effect {
                ToolEffect::ReadOnly => self.forget(&obs.signature.key),
                _ => {
                    self.repeats.clear();
                    self.order.clear();
                }
            }
            return None;
        }

        let p = self.policy;
        self.consecutive.n = self.consecutive.n.saturating_add(1);
        let consecutive = fire(
            &mut self.consecutive,
            p.consecutive_warn,
            p.consecutive_halt,
        );

        let repeat = {
            let entry = self.entry(&obs.signature.key);
            entry.n = entry.n.saturating_add(1);
            let n = entry.n;
            fire(entry, p.repeat_warn, p.repeat_halt).map(|a| (a, n))
        };

        let consecutive = consecutive.map(|a| (a, self.consecutive.n));
        let pick = match (repeat, consecutive) {
            (Some(r), Some(c)) if c.0 == LoopAction::Halt && r.0 == LoopAction::Warn => {
                Some((LoopTrigger::ConsecutiveFailures, c))
            }
            (Some(r), _) => Some((LoopTrigger::RepeatedFailure, r)),
            (None, Some(c)) => Some((LoopTrigger::ConsecutiveFailures, c)),
            (None, None) => None,
        };
        pick.map(|(trigger, (action, count))| {
            let action = if p.mode == LoopGuardMode::Halt {
                action
            } else {
                LoopAction::Warn
            };
            LoopDetection::new(
                trigger,
                action,
                count,
                obs.tool.clone(),
                obs.signature.display.clone(),
            )
        })
    }

    fn forget(&mut self, key: &str) {
        if self.repeats.remove(key).is_some() {
            self.order.retain(|k| k != key);
        }
    }

    fn entry(&mut self, key: &str) -> &mut Count {
        if !self.repeats.contains_key(key) {
            while self.repeats.len() >= MAX_TRACKED {
                match self.order.pop_front() {
                    Some(old) => {
                        self.repeats.remove(&old);
                    }
                    None => break,
                }
            }
            self.order.push_back(key.to_owned());
        }
        self.repeats.entry(key.to_owned()).or_default()
    }
}

/// Spends the highest threshold `c` has reached that has not fired yet.
fn fire(c: &mut Count, warn: u32, halt: u32) -> Option<LoopAction> {
    if halt > 0 && c.n >= halt && !c.halted {
        c.halted = true;
        c.warned = true;
        Some(LoopAction::Halt)
    } else if warn > 0 && c.n >= warn && !c.warned {
        c.warned = true;
        Some(LoopAction::Warn)
    } else {
        None
    }
}

/// `s` cut to `max` characters, with an ellipsis when cut.
fn cut(s: &str, max: usize) -> String {
    match s.char_indices().nth(max) {
        None => s.to_owned(),
        Some((at, _)) => {
            let mut out = s[..at].to_owned();
            out.push('…');
            out
        }
    }
}

/// JSON with object keys sorted, independent of `serde_json`'s map order.
fn canonical_json(v: &Value) -> String {
    let mut out = String::new();
    write_canonical(v, &mut out);
    out
}

fn write_canonical(v: &Value, out: &mut String) {
    match v {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push('{');
            for (i, k) in keys.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&Value::String(k.clone()).to_string());
                out.push(':');
                write_canonical(&map[k], out);
            }
            out.push('}');
        }
        Value::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical(item, out);
            }
            out.push(']');
        }
        other => out.push_str(&other.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn bash(cmd: &str, effect: ToolEffect, failed: bool) -> CallObservation {
        CallObservation::new("bash", &json!({ "command": cmd }), effect, failed)
    }

    fn halting() -> LoopGuard {
        LoopGuard::new(LoopPolicy::with_mode(LoopGuardMode::Halt))
    }

    #[test]
    fn repeated_failure_warns_then_halts_through_a_read() {
        let mut g = halting();
        let fail = bash("cargo test", ToolEffect::Unknown, true);
        for _ in 0..3 {
            assert_eq!(g.observe(&fail), None);
        }
        let warn = g.observe(&fail).expect("warn at 4");
        assert_eq!(warn.trigger, LoopTrigger::RepeatedFailure);
        assert_eq!(warn.action, LoopAction::Warn);
        assert_eq!(warn.count, 4);
        assert_eq!(warn.call, "bash: cargo test");

        // A read-only success clears nothing about the failing call.
        assert_eq!(
            g.observe(&bash("cat src/lib.rs", ToolEffect::ReadOnly, false)),
            None
        );
        assert_eq!(g.consecutive_failures(), 0);
        for _ in 0..3 {
            assert_eq!(g.observe(&fail), None, "warn fires once");
        }
        let halt = g.observe(&fail).expect("halt at 8");
        assert_eq!(halt.trigger, LoopTrigger::RepeatedFailure);
        assert_eq!(halt.action, LoopAction::Halt);
        assert_eq!(halt.count, 8);
    }

    #[test]
    fn a_successful_edit_resets_the_counts() {
        let mut g = halting();
        let fail = bash("cargo test", ToolEffect::Unknown, true);
        for _ in 0..3 {
            assert_eq!(g.observe(&fail), None);
        }
        let edit = CallObservation::new(
            "edit",
            &json!({"file_path": "src/lib.rs", "old_string": "a", "new_string": "b"}),
            ToolEffect::Mutating,
            false,
        );
        assert_eq!(g.observe(&edit), None);
        assert_eq!(g.failures_of(&fail.signature), 0);
        for _ in 0..3 {
            assert_eq!(g.observe(&fail), None);
        }
        assert_eq!(g.failures_of(&fail.signature), 3);
    }

    #[test]
    fn the_failing_call_succeeding_clears_only_its_own_count() {
        let mut g = halting();
        let a = bash("cargo test", ToolEffect::ReadOnly, true);
        let b = bash("cargo build", ToolEffect::ReadOnly, true);
        g.observe(&a);
        g.observe(&b);
        g.observe(&bash("cargo test", ToolEffect::ReadOnly, false));
        assert_eq!(g.failures_of(&a.signature), 0);
        assert_eq!(g.failures_of(&b.signature), 1);
    }

    #[test]
    fn long_commands_differing_after_the_display_cut_differ() {
        let prefix = "x".repeat(200);
        let a = CallSignature::of("bash", &json!({ "command": format!("{prefix} a") }));
        let b = CallSignature::of("bash", &json!({ "command": format!("{prefix} b") }));
        assert_ne!(a.key, b.key);
        assert_eq!(a.display, b.display);
        assert_eq!(a.display.chars().count(), DISPLAY_CHARS + 1);
        assert!(a.display.ends_with('…'));
    }

    #[test]
    fn edit_signature_uses_path_and_old_string() {
        let a = CallSignature::of(
            "edit",
            &json!({"file_path": "a.rs", "old_string": "x", "new_string": "1"}),
        );
        let b = CallSignature::of(
            "edit",
            &json!({"file_path": "a.rs", "old_string": "x", "new_string": "2"}),
        );
        let c = CallSignature::of(
            "edit",
            &json!({"file_path": "b.rs", "old_string": "x", "new_string": "1"}),
        );
        assert_eq!(a, b);
        assert_ne!(a.key, c.key);
    }

    #[test]
    fn json_signature_ignores_key_order() {
        let a = CallSignature::of("t", &json!({"a": 1, "b": {"c": 2, "d": [1, 2]}}));
        let b = CallSignature::of("t", &json!({"b": {"d": [1, 2], "c": 2}, "a": 1}));
        assert_eq!(a, b);
        assert_eq!(a.display, r#"t: {"a":1,"b":{"c":2,"d":[1,2]}}"#);
    }

    #[test]
    fn consecutive_failures_warn_and_halt_and_any_success_resets() {
        let mut g = halting();
        let mut fired = Vec::new();
        for i in 0..10 {
            let obs = bash(&format!("try {i}"), ToolEffect::Unknown, true);
            if let Some(d) = g.observe(&obs) {
                fired.push((i + 1, d.trigger, d.action));
            }
        }
        assert_eq!(
            fired,
            vec![
                (5, LoopTrigger::ConsecutiveFailures, LoopAction::Warn),
                (10, LoopTrigger::ConsecutiveFailures, LoopAction::Halt),
            ]
        );

        let mut g = halting();
        for i in 0..4 {
            g.observe(&bash(&format!("try {i}"), ToolEffect::Unknown, true));
        }
        g.observe(&bash("ls", ToolEffect::ReadOnly, false));
        assert_eq!(g.observe(&bash("again", ToolEffect::Unknown, true)), None);
        assert_eq!(g.consecutive_failures(), 1);
    }

    #[test]
    fn warn_mode_never_halts_and_off_never_fires() {
        let mut g = LoopGuard::new(LoopPolicy::default());
        let fail = bash("cargo test", ToolEffect::Unknown, true);
        let actions: Vec<_> = (0..12)
            .filter_map(|_| g.observe(&fail))
            .map(|d| d.action)
            .collect();
        assert_eq!(actions, vec![LoopAction::Warn; 4]); // repeat 4, 8; consecutive 5, 10

        let mut g = LoopGuard::new(LoopPolicy::off());
        assert!((0..20).all(|_| g.observe(&fail).is_none()));
    }

    #[test]
    fn tracking_is_capped() {
        let mut g = halting();
        for i in 0..(MAX_TRACKED + 10) {
            g.observe(&bash(&format!("c{i}"), ToolEffect::ReadOnly, true));
        }
        assert_eq!(g.repeats.len(), MAX_TRACKED);
        assert_eq!(g.order.len(), MAX_TRACKED);
        assert_eq!(
            g.failures_of(&CallSignature::of("bash", &json!({"command": "c0"}))),
            0
        );
    }
}
