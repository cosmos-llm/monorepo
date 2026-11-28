//! Permission requests: the agent's options, our decision, and the record
//! of each answer.

use cosmos_llm_tool::{ApprovalRequest, ApprovalScope, Approver, Decision};
use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// The option id some agents give "allow for this session". Preferred for
/// [`Decision::AllowAlways`] over a plain `allow_always`.
pub const SESSION_OPTION_ID: &str = "approve_for_session";

/// One answer an agent offers in `session/request_permission`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PermissionOption {
    /// The agent's id for the option, sent back when it is chosen.
    pub option_id: String,
    /// Its label.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// What it means.
    pub kind: PermissionOptionKind,
}

impl PermissionOption {
    /// An option.
    pub fn new(
        option_id: impl Into<String>,
        name: impl Into<String>,
        kind: PermissionOptionKind,
    ) -> Self {
        Self {
            option_id: option_id.into(),
            name: name.into(),
            kind,
        }
    }

    /// ACP's `{optionId, name, kind}`.
    pub fn to_wire(&self) -> Value {
        let kind = match self.kind {
            PermissionOptionKind::AllowOnce => "allow_once",
            PermissionOptionKind::AllowAlways => "allow_always",
            PermissionOptionKind::RejectOnce => "reject_once",
            PermissionOptionKind::RejectAlways => "reject_always",
            PermissionOptionKind::Other => "other",
        };
        json!({"optionId": self.option_id, "name": self.name, "kind": kind})
    }

    /// Reads ACP's `{optionId, name, kind}`.
    pub fn from_wire(v: &Value) -> Option<Self> {
        let id = v.get("optionId")?.as_str()?;
        let name = v.get("name").and_then(Value::as_str).unwrap_or("");
        let kind = match v.get("kind").and_then(Value::as_str) {
            Some("allow_once") => PermissionOptionKind::AllowOnce,
            Some("allow_always") => PermissionOptionKind::AllowAlways,
            Some("reject_once") => PermissionOptionKind::RejectOnce,
            Some("reject_always") => PermissionOptionKind::RejectAlways,
            _ => PermissionOptionKind::Other,
        };
        Some(Self::new(id, name, kind))
    }
}

/// What a [`PermissionOption`] means.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum PermissionOptionKind {
    /// Allow this call.
    AllowOnce,
    /// Allow this call and later ones like it; the agent remembers.
    AllowAlways,
    /// Reject this call.
    RejectOnce,
    /// Reject this call and later ones like it.
    RejectAlways,
    /// A kind this client does not know. Never chosen.
    #[serde(other)]
    Other,
}

/// The answer sent back to the agent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PermissionOutcome {
    /// One of the agent's options.
    Selected {
        /// The option's id.
        option_id: String,
    },
    /// The prompt turn is being cancelled.
    Cancelled,
}

impl PermissionOutcome {
    /// Reads ACP's `RequestPermissionResponse` (`{"outcome": {...}}`).
    /// Anything unreadable counts as cancelled.
    pub fn from_wire(v: &Value) -> Self {
        let o = v.get("outcome").unwrap_or(v);
        match (
            o.get("outcome").and_then(Value::as_str),
            o.get("optionId").and_then(Value::as_str),
        ) {
            (Some("selected"), Some(id)) => Self::Selected {
                option_id: id.to_owned(),
            },
            _ => Self::Cancelled,
        }
    }

    /// ACP's `RequestPermissionResponse`.
    pub fn to_wire(&self) -> Value {
        match self {
            Self::Selected { option_id } => {
                json!({"outcome": {"outcome": "selected", "optionId": option_id}})
            }
            Self::Cancelled => json!({"outcome": {"outcome": "cancelled"}}),
        }
    }
}

/// One permission request and how it was answered: the approval log of an
/// ACP run, on [`RunOutcome::approvals`](crate::RunOutcome::approvals).
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::acp::{PermissionOutcome, PermissionRecord};
///
/// let rec: PermissionRecord = serde_json::from_value(serde_json::json!({
///     "call_id": "t1", "tool": "bash", "options": [],
///     "decision": {"type": "abort"}, "asked": true,
///     "outcome": {"type": "cancelled"}
/// })).unwrap();
/// assert_eq!(rec.outcome, PermissionOutcome::Cancelled);
/// ```
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PermissionRecord {
    /// The agent's tool call id.
    pub call_id: String,
    /// The tool, mapped onto our names.
    pub tool: String,
    /// What the agent offered.
    pub options: Vec<PermissionOption>,
    /// What our side decided.
    pub decision: Decision,
    /// The approver was asked. `false` when a grant from an earlier
    /// `AllowAlways` answered, or the turn was already ending.
    pub asked: bool,
    /// What was sent back.
    pub outcome: PermissionOutcome,
    /// Set when no offered option fit the decision, which fails the run.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure: Option<String>,
}

/// The option to send for a decision, or `None` when the agent offered
/// none that fits (the run then fails rather than guessing).
///
/// | Decision | Picks, in order |
/// |---|---|
/// | `Allow` | `allow_once` |
/// | `AllowAlways` | id [`SESSION_OPTION_ID`], `allow_always`, `allow_once` |
/// | `Deny` | `reject_once`, `reject_always` |
/// | `Abort` | cancelled |
///
/// `Allow` never picks `allow_always`: that would grant more than was
/// decided.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::acp::{choose_option, PermissionOption, PermissionOptionKind as K, PermissionOutcome};
/// use cosmos_llm_tool::Decision;
///
/// let options = [
///     PermissionOption::new("yes", "Allow", K::AllowOnce),
///     PermissionOption::new("no", "Reject", K::RejectOnce),
/// ];
/// assert_eq!(
///     choose_option(&Decision::deny("not now"), &options),
///     Some(PermissionOutcome::Selected { option_id: "no".into() }),
/// );
/// ```
pub fn choose_option(
    decision: &Decision,
    options: &[PermissionOption],
) -> Option<PermissionOutcome> {
    use PermissionOptionKind as K;
    let by_kind = |kinds: &[K]| {
        kinds
            .iter()
            .find_map(|k| options.iter().find(|o| o.kind == *k))
    };
    let pick = match decision {
        Decision::Allow => by_kind(&[K::AllowOnce]),
        Decision::AllowAlways { .. } => options
            .iter()
            .find(|o| o.option_id == SESSION_OPTION_ID)
            .or_else(|| by_kind(&[K::AllowAlways, K::AllowOnce])),
        Decision::Deny { .. } => by_kind(&[K::RejectOnce, K::RejectAlways]),
        Decision::Abort => return Some(PermissionOutcome::Cancelled),
        _ => None,
    };
    pick.map(|o| PermissionOutcome::Selected {
        option_id: o.option_id.clone(),
    })
}

/// The policy [`Posture::Unattended`](crate::Posture::Unattended) installs
/// when no approver is given: allow every tool for the session, which
/// [`choose_option`] turns into the agent's "for this session", then
/// "always", then "once" option.
#[derive(Debug, Clone, Copy, Default)]
pub struct UnattendedApprover;

impl Approver for UnattendedApprover {
    fn check<'a>(&'a self, req: &'a ApprovalRequest) -> BoxFuture<'a, Decision> {
        let scope = ApprovalScope::Tool {
            name: req.tool.clone(),
        };
        Box::pin(async move { Decision::AllowAlways { scope } })
    }
}

/// What a supervised run with no approver does: deny, so the agent is told
/// no rather than left waiting.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct NoApprover;

impl Approver for NoApprover {
    fn check<'a>(&'a self, _req: &'a ApprovalRequest) -> BoxFuture<'a, Decision> {
        Box::pin(async { Decision::deny("no approver is configured for this run") })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use PermissionOptionKind as K;

    fn options() -> Vec<PermissionOption> {
        vec![
            PermissionOption::new("always", "Always", K::AllowAlways),
            PermissionOption::new("once", "Once", K::AllowOnce),
            PermissionOption::new("reject", "Reject", K::RejectOnce),
        ]
    }

    fn picked(d: &Decision, opts: &[PermissionOption]) -> Option<String> {
        match choose_option(d, opts)? {
            PermissionOutcome::Selected { option_id } => Some(option_id),
            PermissionOutcome::Cancelled => Some("<cancelled>".into()),
        }
    }

    #[test]
    fn decisions_map_onto_offered_options() {
        let opts = options();
        let always = Decision::AllowAlways {
            scope: ApprovalScope::Tool {
                name: "bash".into(),
            },
        };
        assert_eq!(picked(&Decision::Allow, &opts).as_deref(), Some("once"));
        assert_eq!(picked(&always, &opts).as_deref(), Some("always"));
        assert_eq!(
            picked(&Decision::deny("x"), &opts).as_deref(),
            Some("reject")
        );
        assert_eq!(
            picked(&Decision::Abort, &opts).as_deref(),
            Some("<cancelled>")
        );
    }

    #[test]
    fn the_session_option_ranks_first_and_nothing_is_guessed() {
        let mut opts = options();
        opts.push(PermissionOption::new(
            SESSION_OPTION_ID,
            "Session",
            K::Other,
        ));
        let always = Decision::AllowAlways {
            scope: ApprovalScope::Tool {
                name: "bash".into(),
            },
        };
        assert_eq!(picked(&always, &opts).as_deref(), Some(SESSION_OPTION_ID));

        let only_always = [PermissionOption::new("a", "Always", K::AllowAlways)];
        assert_eq!(picked(&Decision::Allow, &only_always), None);
        assert_eq!(picked(&Decision::deny("x"), &only_always), None);
    }

    #[test]
    fn wire_options_and_outcomes() {
        let o = PermissionOption::from_wire(
            &json!({"optionId": "x", "name": "Do it", "kind": "allow_once"}),
        )
        .unwrap();
        assert_eq!(o, PermissionOption::new("x", "Do it", K::AllowOnce));
        let odd = PermissionOption::from_wire(&json!({"optionId": "y", "kind": "maybe"})).unwrap();
        assert_eq!(odd.kind, K::Other);
        assert_eq!(
            PermissionOutcome::Selected {
                option_id: "x".into()
            }
            .to_wire(),
            json!({"outcome": {"outcome": "selected", "optionId": "x"}})
        );
    }
}
