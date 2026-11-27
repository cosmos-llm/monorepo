//! The rollout ratchet: when does a model become, or stop being, the
//! default for a module?
//!
//! [`evaluate`] is a pure function from daily conformance numbers and a
//! [`RatchetPolicy`] to a [`RatchetDecision`]:
//!
//! - **Promote** when every day of the window has data and every day clears
//!   both thresholds: shipped rate (default 0.90) and clean-parse rate
//!   (default 0.95).
//! - **Demote** when any day's shipped rate falls below the *demote floor*,
//!   half the shipped threshold by default. The floor sits well below the
//!   promote bar, so one noisy day just under the bar holds rather than
//!   bounces.
//! - **Hold** otherwise, always with a [`HoldReason`]: a missing day (named),
//!   a day below the bar (named), bad input, or a bad policy.
//!
//! Days are run-weighted: two rows on one date, say from two devsets, add
//! their runs, so a day is one rate over all of its runs.
//!
//! ```
//! use cosmos_llm_evaluate::ratchet::{evaluate, DailyStat, RatchetDecision, RatchetPolicy};
//!
//! let policy = RatchetPolicy::default().window_days(3);
//! let days = ["2026-11-25", "2026-11-26", "2026-11-27"];
//! let stats: Vec<DailyStat> = days.iter().map(|d| DailyStat::new(*d, 20, 19, 20)).collect();
//! assert_eq!(evaluate(&stats, &policy, "2026-11-27"), RatchetDecision::Promote { evidence_days: 3 });
//! ```

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::conformance::ConformanceReport;

/// One day of conformance numbers, as counts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DailyStat {
    /// The day, `YYYY-MM-DD`.
    pub date: String,
    /// How many runs.
    pub runs: u64,
    /// How many shipped.
    pub shipped: u64,
    /// How many parsed cleanly.
    pub clean: u64,
}

impl DailyStat {
    /// A day's counts.
    pub fn new(date: impl Into<String>, runs: u64, shipped: u64, clean: u64) -> Self {
        Self {
            date: date.into(),
            runs,
            shipped,
            clean,
        }
    }

    /// The counts of `report`, dated `date`.
    pub fn from_report(date: impl Into<String>, report: &ConformanceReport) -> Self {
        Self::new(
            date,
            report.runs() as u64,
            report.shipped() as u64,
            report.clean() as u64,
        )
    }

    fn problem(&self) -> Option<String> {
        if parse_date(&self.date).is_none() {
            return Some(format!("'{}' is not a YYYY-MM-DD date", self.date));
        }
        if self.runs == 0 {
            return Some(format!("{} has no runs", self.date));
        }
        if self.shipped > self.runs || self.clean > self.runs {
            return Some(format!(
                "{} counts more shipped ({}) or clean ({}) runs than runs ({})",
                self.date, self.shipped, self.clean, self.runs
            ));
        }
        None
    }
}

/// The thresholds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct RatchetPolicy {
    /// How many days, ending today, must all pass to promote.
    #[serde(default = "default_window")]
    pub window_days: u32,
    /// The lowest passing shipped rate.
    #[serde(default = "default_shipped")]
    pub shipped_threshold: f64,
    /// The lowest passing clean-parse rate.
    #[serde(default = "default_clean")]
    pub clean_parse_threshold: f64,
    /// The demote floor as a fraction of `shipped_threshold`.
    #[serde(default = "default_demote")]
    pub demote_ratio: f64,
}

fn default_window() -> u32 {
    14
}
fn default_shipped() -> f64 {
    0.90
}
fn default_clean() -> f64 {
    0.95
}
fn default_demote() -> f64 {
    0.5
}

impl Default for RatchetPolicy {
    fn default() -> Self {
        Self {
            window_days: default_window(),
            shipped_threshold: default_shipped(),
            clean_parse_threshold: default_clean(),
            demote_ratio: default_demote(),
        }
    }
}

impl RatchetPolicy {
    /// Sets the window.
    #[must_use]
    pub fn window_days(mut self, days: u32) -> Self {
        self.window_days = days;
        self
    }

    /// Sets the shipped threshold.
    #[must_use]
    pub fn shipped_threshold(mut self, rate: f64) -> Self {
        self.shipped_threshold = rate;
        self
    }

    /// Sets the clean-parse threshold.
    #[must_use]
    pub fn clean_parse_threshold(mut self, rate: f64) -> Self {
        self.clean_parse_threshold = rate;
        self
    }

    /// Sets the demote ratio.
    #[must_use]
    pub fn demote_ratio(mut self, ratio: f64) -> Self {
        self.demote_ratio = ratio;
        self
    }

    /// The shipped rate under which a day demotes.
    pub fn demote_floor(&self) -> f64 {
        self.shipped_threshold * self.demote_ratio
    }

    fn problem(&self) -> Option<String> {
        let unit = |x: f64| x.is_finite() && (0.0..=1.0).contains(&x);
        if self.window_days == 0 {
            Some("window_days must be at least 1".to_owned())
        } else if !unit(self.shipped_threshold) {
            Some(format!(
                "shipped_threshold {} is outside 0..=1",
                self.shipped_threshold
            ))
        } else if !unit(self.clean_parse_threshold) {
            Some(format!(
                "clean_parse_threshold {} is outside 0..=1",
                self.clean_parse_threshold
            ))
        } else if !unit(self.demote_ratio) {
            Some(format!(
                "demote_ratio {} is outside 0..=1",
                self.demote_ratio
            ))
        } else {
            None
        }
    }
}

/// Why the ratchet held.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
#[non_exhaustive]
pub enum HoldReason {
    /// The policy cannot be applied.
    InvalidPolicy {
        /// What is wrong with it.
        detail: String,
    },
    /// `today` is not a `YYYY-MM-DD` date.
    InvalidToday {
        /// The value given.
        today: String,
    },
    /// Some rows cannot be trusted; nothing is promoted on them.
    InvalidStats {
        /// One line per bad row.
        problems: Vec<String>,
    },
    /// Days in the window with no data.
    MissingDays {
        /// The dates, oldest first.
        dates: Vec<String>,
    },
    /// Days in the window that missed a threshold.
    BelowThreshold {
        /// The dates, oldest first.
        dates: Vec<String>,
    },
}

impl std::fmt::Display for HoldReason {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidPolicy { detail } => write!(f, "invalid policy: {detail}"),
            Self::InvalidToday { today } => write!(f, "'{today}' is not a YYYY-MM-DD date"),
            Self::InvalidStats { problems } => write!(f, "invalid stats: {}", problems.join("; ")),
            Self::MissingDays { dates } => write!(f, "no data for {}", dates.join(", ")),
            Self::BelowThreshold { dates } => write!(f, "below threshold on {}", dates.join(", ")),
        }
    }
}

/// The ratchet's answer. A recommendation, not an action: whoever owns the
/// module's default model acts on it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "decision", rename_all = "snake_case")]
#[non_exhaustive]
pub enum RatchetDecision {
    /// Every day of the window passed.
    Promote {
        /// How many days passed.
        evidence_days: u32,
    },
    /// Stay where it is.
    Hold {
        /// Why.
        reason: HoldReason,
        /// Days in the window that passed both thresholds.
        passing_days: u32,
        /// Days in the window with data.
        observed_days: u32,
    },
    /// A day fell below the demote floor.
    Demote {
        /// The earliest such day.
        date: String,
        /// Its shipped rate.
        shipped_rate: f64,
        /// The floor it fell under.
        floor: f64,
    },
}

/// Decides from `stats` for the `policy.window_days` days ending on `today`
/// (`YYYY-MM-DD`). Rows dated outside the window are ignored; rows that
/// are not well-formed (bad date, no runs, counts over runs) are left out
/// of every rate.
///
/// The checks run in this order: a bad policy or `today` holds; a day
/// under the demote floor demotes; a bad row holds; a missing day holds;
/// a day under either threshold holds; otherwise the ratchet promotes. Demote
/// comes before the data checks so a gap in the data cannot hide a
/// breakage.
pub fn evaluate(stats: &[DailyStat], policy: &RatchetPolicy, today: &str) -> RatchetDecision {
    let hold = |reason, passing_days, observed_days| RatchetDecision::Hold {
        reason,
        passing_days,
        observed_days,
    };
    if let Some(detail) = policy.problem() {
        return hold(HoldReason::InvalidPolicy { detail }, 0, 0);
    }
    let Some(end) = parse_date(today) else {
        return hold(
            HoldReason::InvalidToday {
                today: today.to_owned(),
            },
            0,
            0,
        );
    };
    let start = end - i64::from(policy.window_days) + 1;

    let mut problems = Vec::new();
    let mut days: BTreeMap<i64, (u64, u64, u64)> = BTreeMap::new();
    for stat in stats {
        if let Some(problem) = stat.problem() {
            problems.push(problem);
            continue;
        }
        let day = parse_date(&stat.date).expect("checked by problem()");
        if day < start || day > end {
            continue;
        }
        let agg = days.entry(day).or_default();
        agg.0 += stat.runs;
        agg.1 += stat.shipped;
        agg.2 += stat.clean;
    }

    let floor = policy.demote_floor();
    let mut passing = 0u32;
    let mut below = Vec::new();
    for (day, (runs, shipped, clean)) in &days {
        let shipped_rate = *shipped as f64 / *runs as f64;
        let clean_rate = *clean as f64 / *runs as f64;
        if shipped_rate < floor {
            return RatchetDecision::Demote {
                date: format_date(*day),
                shipped_rate,
                floor,
            };
        }
        if shipped_rate >= policy.shipped_threshold && clean_rate >= policy.clean_parse_threshold {
            passing += 1;
        } else {
            below.push(format_date(*day));
        }
    }
    let observed = days.len() as u32;

    if !problems.is_empty() {
        return hold(HoldReason::InvalidStats { problems }, passing, observed);
    }
    let missing: Vec<String> = (start..=end)
        .filter(|d| !days.contains_key(d))
        .map(format_date)
        .collect();
    if !missing.is_empty() {
        return hold(
            HoldReason::MissingDays { dates: missing },
            passing,
            observed,
        );
    }
    if !below.is_empty() {
        return hold(
            HoldReason::BelowThreshold { dates: below },
            passing,
            observed,
        );
    }
    RatchetDecision::Promote {
        evidence_days: passing,
    }
}

/// Days since 1970-01-01 for a strict `YYYY-MM-DD` date.
fn parse_date(text: &str) -> Option<i64> {
    let b = text.as_bytes();
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return None;
    }
    let num = |s: &str| -> Option<i64> {
        s.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| s.parse().ok())
            .flatten()
    };
    let (y, m, d) = (num(&text[0..4])?, num(&text[5..7])?, num(&text[8..10])?);
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
    let days_in = [
        31,
        if leap { 29 } else { 28 },
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if !(1..=12).contains(&m) || d < 1 || d > days_in[(m - 1) as usize] {
        return None;
    }
    // Howard Hinnant's days_from_civil.
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some(era * 146_097 + doe - 719_468)
}

/// `YYYY-MM-DD` for days since 1970-01-01.
fn format_date(days: i64) -> String {
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_round_trip() {
        assert_eq!(parse_date("1970-01-01"), Some(0));
        assert_eq!(
            parse_date("2026-03-01").map(format_date).unwrap(),
            "2026-03-01"
        );
        let leap = parse_date("2024-02-29").unwrap();
        assert_eq!(format_date(leap + 1), "2024-03-01");
        assert_eq!(
            format_date(parse_date("2026-12-31").unwrap() + 1),
            "2027-01-01"
        );
        for bad in [
            "2026-02-29",
            "2026-13-01",
            "2026-1-01",
            "26-01-01xx",
            "2026-01-00",
            "+026-01-01",
        ] {
            assert_eq!(parse_date(bad), None, "{bad}");
        }
    }
}
