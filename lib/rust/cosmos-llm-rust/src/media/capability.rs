//! What a media model accepts, and snapping a request to it.
//!
//! A [`MediaCapability`] lists the values a model accepts for each knob:
//! durations, pixel sizes, aspect ratios, resolution tokens, frame image
//! roles and passthrough parameters, plus body defaults. Its field names
//! follow OpenRouter's `GET /videos/models` listing, so a capability read
//! from there needs no reshaping.
//!
//! [`MediaRequest::snap`] clamps a request to a capability and reports every
//! change as an [`Adjustment`]. It is pure: no I/O, no provider knowledge
//! beyond the capability. Each rule exists because a provider answers 400 to
//! a value outside its list:
//!
//! - **Duration** snaps to the nearest allowed value. Ties go to the shorter
//!   one, which costs less. (Veo takes 4/6/8 seconds, wan 5/10.)
//! - **Resolution** is a token like `720p`. A pixel string (`1280x720`) in
//!   its place becomes the token for its short side, then snaps to the
//!   nearest allowed token, ties to the lower. (Seedance rejects a pixel
//!   resolution.)
//! - **Size** is `WxH`. One not on the list becomes the nearest listed size
//!   by area with the same orientation (portrait, landscape or square), ties
//!   to the smaller. A model that lists resolutions but no sizes gets the
//!   size turned into a resolution token instead. (Sora rejects an unlisted
//!   size; seedance and wan take no pixel size at all.)
//! - **Aspect ratio** snaps to the nearest listed ratio.
//! - **Frame images** whose role the model does not list are dropped.
//! - **Passthrough parameters** not on the list are dropped, then the
//!   model's defaults fill the parameters the request left out.
//!
//! A list that is absent (`None`) means "not declared": the knob passes
//! through untouched. A list that is present but empty means "accepts none":
//! the knob is removed. A value that cannot be parsed and is not on the list
//! is removed too, so the provider applies its own default instead of
//! failing.
//!
//! ```
//! use cosmos_llm::media::{AdjustmentReason, MediaCapability, MediaKind, MediaRequest};
//!
//! let cap = MediaCapability::new(MediaKind::Video).with_durations([5, 10]);
//! let snapped = MediaRequest::new("wan-2.5", MediaKind::Video, "A heron lands on a pier")
//!     .with_duration(7)
//!     .snap(&cap);
//! assert_eq!(snapped.request.duration_s, Some(5));
//! assert_eq!(snapped.adjustments.len(), 1);
//! assert_eq!(snapped.adjustments[0].reason, AdjustmentReason::NearestAllowed);
//! ```

use std::fmt;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// The kind of media a model generates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum MediaKind {
    /// Still images.
    Image,
    /// Video clips.
    Video,
    /// Audio (speech, music).
    Audio,
}

impl MediaKind {
    /// The `snake_case` name, which is also the modality name in
    /// [`Modalities`](crate::model::Modalities).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Image => "image",
            Self::Video => "video",
            Self::Audio => "audio",
        }
    }
}

impl fmt::Display for MediaKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// What one media model accepts. See the [module docs](self).
///
/// Every list is optional: `None` is "not declared" and constrains nothing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MediaCapability {
    /// What the model generates.
    pub kind: MediaKind,
    /// Allowed durations, in whole seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_durations: Option<Vec<u32>>,
    /// Allowed pixel sizes, `WxH`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_sizes: Option<Vec<String>>,
    /// Allowed aspect ratios, `W:H`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_aspect_ratios: Option<Vec<String>>,
    /// Allowed resolution tokens (`480p`, `720p`, `1080p`, `4k`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_resolutions: Option<Vec<String>>,
    /// Accepted frame image roles (`first_frame`, `last_frame`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_frame_images: Option<Vec<String>>,
    /// Vendor parameters a request may pass through to the provider.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allowed_passthrough_parameters: Option<Vec<String>>,
    /// Values for vendor parameters the request leaves out.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub defaults: Map<String, Value>,
}

impl MediaCapability {
    /// A capability that declares nothing, so constrains nothing.
    pub fn new(kind: MediaKind) -> Self {
        Self {
            kind,
            supported_durations: None,
            supported_sizes: None,
            supported_aspect_ratios: None,
            supported_resolutions: None,
            supported_frame_images: None,
            allowed_passthrough_parameters: None,
            defaults: Map::new(),
        }
    }

    /// Sets the allowed durations, in seconds.
    #[must_use]
    pub fn with_durations(mut self, seconds: impl IntoIterator<Item = u32>) -> Self {
        self.supported_durations = Some(seconds.into_iter().collect());
        self
    }

    /// Sets the allowed pixel sizes.
    #[must_use]
    pub fn with_sizes<S: Into<String>>(mut self, sizes: impl IntoIterator<Item = S>) -> Self {
        self.supported_sizes = Some(sizes.into_iter().map(Into::into).collect());
        self
    }

    /// Sets the allowed aspect ratios.
    #[must_use]
    pub fn with_aspect_ratios<S: Into<String>>(
        mut self,
        ratios: impl IntoIterator<Item = S>,
    ) -> Self {
        self.supported_aspect_ratios = Some(ratios.into_iter().map(Into::into).collect());
        self
    }

    /// Sets the allowed resolution tokens.
    #[must_use]
    pub fn with_resolutions<S: Into<String>>(
        mut self,
        tokens: impl IntoIterator<Item = S>,
    ) -> Self {
        self.supported_resolutions = Some(tokens.into_iter().map(Into::into).collect());
        self
    }

    /// Sets the accepted frame image roles.
    #[must_use]
    pub fn with_frame_images<S: Into<String>>(
        mut self,
        roles: impl IntoIterator<Item = S>,
    ) -> Self {
        self.supported_frame_images = Some(roles.into_iter().map(Into::into).collect());
        self
    }

    /// Sets the passthrough parameter allowlist.
    #[must_use]
    pub fn with_passthrough<S: Into<String>>(mut self, names: impl IntoIterator<Item = S>) -> Self {
        self.allowed_passthrough_parameters = Some(names.into_iter().map(Into::into).collect());
        self
    }

    /// Adds a default for a vendor parameter.
    #[must_use]
    pub fn with_default(mut self, name: impl Into<String>, value: impl Into<Value>) -> Self {
        self.defaults.insert(name.into(), value.into());
        self
    }

    /// Reads one entry of OpenRouter's `GET /videos/models` listing, leniently:
    /// numbers may be strings, and frame image roles may be plain strings or
    /// objects with a `frame_type`/`type` field. Returns the model id and its
    /// capability, or `None` when the entry has no id.
    pub fn from_openrouter_video(entry: &Value) -> Option<(String, Self)> {
        let id = entry["id"].as_str()?.to_owned();
        let strings = |key: &str| -> Option<Vec<String>> {
            entry[key].as_array().map(|items| {
                items
                    .iter()
                    .filter_map(|v| match v {
                        Value::String(s) => Some(s.clone()),
                        Value::Number(n) => Some(n.to_string()),
                        Value::Object(o) => o
                            .get("frame_type")
                            .or_else(|| o.get("type"))
                            .and_then(Value::as_str)
                            .map(str::to_owned),
                        _ => None,
                    })
                    .collect()
            })
        };
        let durations = entry["supported_durations"].as_array().map(|items| {
            items
                .iter()
                .filter_map(|v| {
                    v.as_u64()
                        .or_else(|| v.as_f64().map(|f| f.round() as u64))
                        .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
                        .and_then(|n| u32::try_from(n).ok())
                })
                .collect()
        });
        let defaults = entry["default_parameters"]
            .as_object()
            .cloned()
            .unwrap_or_default();
        Some((
            id,
            Self {
                kind: MediaKind::Video,
                supported_durations: durations,
                supported_sizes: strings("supported_sizes"),
                supported_aspect_ratios: strings("supported_aspect_ratios"),
                supported_resolutions: strings("supported_resolutions"),
                supported_frame_images: strings("supported_frame_images"),
                allowed_passthrough_parameters: strings("allowed_passthrough_parameters"),
                defaults,
            },
        ))
    }
}

/// A reference image for one frame of a video (image to video).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct FrameImage {
    /// The frame's role, e.g. `first_frame`.
    pub frame_type: String,
    /// The image: an `https:` URL or a `data:` URL the caller already
    /// resolved.
    pub url: String,
}

impl FrameImage {
    /// A frame image.
    pub fn new(frame_type: impl Into<String>, url: impl Into<String>) -> Self {
        Self {
            frame_type: frame_type.into(),
            url: url.into(),
        }
    }
}

/// A request to generate media, before or after snapping.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct MediaRequest {
    /// Model id as the provider spells it.
    pub model: String,
    /// What to generate.
    pub kind: MediaKind,
    /// The prompt.
    pub prompt: String,
    /// Duration, in whole seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_s: Option<u32>,
    /// Pixel size, `WxH`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<String>,
    /// Aspect ratio, `W:H`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aspect_ratio: Option<String>,
    /// Resolution token, e.g. `720p`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolution: Option<String>,
    /// Reference frames.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub frame_images: Vec<FrameImage>,
    /// Vendor parameters passed through to the provider.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub params: Map<String, Value>,
}

impl MediaRequest {
    /// A request with only a model, kind and prompt.
    pub fn new(model: impl Into<String>, kind: MediaKind, prompt: impl Into<String>) -> Self {
        Self {
            model: model.into(),
            kind,
            prompt: prompt.into(),
            duration_s: None,
            size: None,
            aspect_ratio: None,
            resolution: None,
            frame_images: Vec::new(),
            params: Map::new(),
        }
    }

    /// Sets the duration in seconds.
    #[must_use]
    pub fn with_duration(mut self, seconds: u32) -> Self {
        self.duration_s = Some(seconds);
        self
    }

    /// Sets the pixel size.
    #[must_use]
    pub fn with_size(mut self, size: impl Into<String>) -> Self {
        self.size = Some(size.into());
        self
    }

    /// Sets the aspect ratio.
    #[must_use]
    pub fn with_aspect_ratio(mut self, ratio: impl Into<String>) -> Self {
        self.aspect_ratio = Some(ratio.into());
        self
    }

    /// Sets the resolution token.
    #[must_use]
    pub fn with_resolution(mut self, token: impl Into<String>) -> Self {
        self.resolution = Some(token.into());
        self
    }

    /// Adds a reference frame.
    #[must_use]
    pub fn with_frame_image(mut self, frame: FrameImage) -> Self {
        self.frame_images.push(frame);
        self
    }

    /// Sets a vendor parameter.
    #[must_use]
    pub fn with_param(mut self, name: impl Into<String>, value: impl Into<Value>) -> Self {
        self.params.insert(name.into(), value.into());
        self
    }

    /// Clamps the request to `capability`, reporting every change. See the
    /// [module docs](self) for the rules.
    pub fn snap(&self, capability: &MediaCapability) -> Snapped {
        let mut out = self.clone();
        let mut adj = Vec::new();

        if let (Some(allowed), Some(want)) = (&capability.supported_durations, self.duration_s) {
            out.duration_s = snap_duration(want, allowed);
            if out.duration_s != Some(want) {
                let reason = if out.duration_s.is_some() {
                    AdjustmentReason::NearestAllowed
                } else {
                    AdjustmentReason::NotSupported
                };
                adj.push(Adjustment::new(
                    "duration_s",
                    Some(want.into()),
                    out.duration_s.map(Value::from),
                    reason,
                ));
            }
        }

        // A model that takes resolution tokens and no pixel sizes gets the
        // size turned into a token. An explicit resolution wins.
        if capability.supported_sizes.is_none() && capability.supported_resolutions.is_some() {
            if let Some(size) = out.size.take() {
                adj.push(Adjustment::new(
                    "size",
                    Some(size.clone().into()),
                    None,
                    AdjustmentReason::ConvertedToResolution,
                ));
                if out.resolution.is_none() {
                    if let Some(token) = parse_size(&size).map(|(w, h)| token_for(w.min(h))) {
                        adj.push(Adjustment::new(
                            "resolution",
                            None,
                            Some(token.clone().into()),
                            AdjustmentReason::ConvertedToResolution,
                        ));
                        out.resolution = Some(token);
                    }
                }
            }
        }

        if let (Some(allowed), Some(want)) = (&capability.supported_resolutions, &out.resolution) {
            let want = want.clone();
            let (snapped, reason) = snap_resolution(&want, allowed);
            if snapped.as_deref() != Some(want.as_str()) {
                adj.push(Adjustment::new(
                    "resolution",
                    Some(want.into()),
                    snapped.clone().map(Value::from),
                    reason,
                ));
            }
            out.resolution = snapped;
        }

        if let (Some(allowed), Some(want)) = (&capability.supported_sizes, &self.size) {
            let (snapped, reason) = snap_size(want, allowed);
            if snapped.as_deref() != Some(want.as_str()) {
                adj.push(Adjustment::new(
                    "size",
                    Some(want.clone().into()),
                    snapped.clone().map(Value::from),
                    reason,
                ));
            }
            out.size = snapped;
        }

        if let (Some(allowed), Some(want)) =
            (&capability.supported_aspect_ratios, &self.aspect_ratio)
        {
            let (snapped, reason) = snap_aspect(want, allowed);
            if snapped.as_deref() != Some(want.as_str()) {
                adj.push(Adjustment::new(
                    "aspect_ratio",
                    Some(want.clone().into()),
                    snapped.clone().map(Value::from),
                    reason,
                ));
            }
            out.aspect_ratio = snapped;
        }

        if let Some(roles) = &capability.supported_frame_images {
            let mut kept = Vec::new();
            for (i, frame) in self.frame_images.iter().enumerate() {
                if roles
                    .iter()
                    .any(|r| r.eq_ignore_ascii_case(&frame.frame_type))
                {
                    kept.push(frame.clone());
                } else {
                    adj.push(Adjustment::new(
                        format!("frame_images[{i}]"),
                        Some(frame.frame_type.clone().into()),
                        None,
                        AdjustmentReason::NotSupported,
                    ));
                }
            }
            out.frame_images = kept;
        }

        if let Some(names) = &capability.allowed_passthrough_parameters {
            out.params = Map::new();
            for (key, value) in &self.params {
                if names.iter().any(|n| n == key) {
                    out.params.insert(key.clone(), value.clone());
                } else {
                    adj.push(Adjustment::new(
                        format!("params.{key}"),
                        Some(value.clone()),
                        None,
                        AdjustmentReason::NotAllowed,
                    ));
                }
            }
        }
        for (key, value) in &capability.defaults {
            if !out.params.contains_key(key) {
                out.params.insert(key.clone(), value.clone());
                adj.push(Adjustment::new(
                    format!("params.{key}"),
                    None,
                    Some(value.clone()),
                    AdjustmentReason::DefaultApplied,
                ));
            }
        }

        Snapped {
            request: out,
            adjustments: adj,
        }
    }
}

/// Why [`MediaRequest::snap`] changed a field.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum AdjustmentReason {
    /// Replaced by the nearest value the model allows.
    NearestAllowed,
    /// Respelled to the model's spelling of the same value (`1280×720` to
    /// `1280x720`, `720P` to `720p`).
    Normalized,
    /// A pixel size turned into a resolution token, for a model that takes
    /// tokens.
    ConvertedToResolution,
    /// Removed: the model accepts no value here, or this one could not be
    /// read.
    NotSupported,
    /// A passthrough parameter the model does not allow, removed.
    NotAllowed,
    /// Filled from the model's defaults.
    DefaultApplied,
}

impl AdjustmentReason {
    /// The `snake_case` name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NearestAllowed => "nearest_allowed",
            Self::Normalized => "normalized",
            Self::ConvertedToResolution => "converted_to_resolution",
            Self::NotSupported => "not_supported",
            Self::NotAllowed => "not_allowed",
            Self::DefaultApplied => "default_applied",
        }
    }
}

/// One change [`MediaRequest::snap`] made.
///
/// `from` is `None` when the field was added, `to` is `None` when it was
/// removed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Adjustment {
    /// The field: `duration_s`, `size`, `aspect_ratio`, `resolution`,
    /// `frame_images[<i>]` or `params.<name>`.
    pub field: String,
    /// The value asked for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<Value>,
    /// The value that will be sent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to: Option<Value>,
    /// Why.
    pub reason: AdjustmentReason,
}

impl Adjustment {
    /// An adjustment.
    pub fn new(
        field: impl Into<String>,
        from: Option<Value>,
        to: Option<Value>,
        reason: AdjustmentReason,
    ) -> Self {
        Self {
            field: field.into(),
            from,
            to,
            reason,
        }
    }
}

impl fmt::Display for Adjustment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let show = |v: &Option<Value>| match v {
            None => "(none)".to_owned(),
            Some(Value::String(s)) => s.clone(),
            Some(other) => other.to_string(),
        };
        write!(
            f,
            "{}: {} -> {} ({})",
            self.field,
            show(&self.from),
            show(&self.to),
            self.reason.as_str()
        )
    }
}

/// The result of [`MediaRequest::snap`]: the request to send, and what
/// changed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Snapped {
    /// The clamped request.
    pub request: MediaRequest,
    /// Every change, in the order made.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub adjustments: Vec<Adjustment>,
}

/// The nearest allowed duration, ties to the shorter. `None` for an empty
/// list.
///
/// ```
/// use cosmos_llm::media::snap_duration;
/// assert_eq!(snap_duration(7, &[5, 10]), Some(5));
/// assert_eq!(snap_duration(8, &[4, 6, 8]), Some(8));
/// assert_eq!(snap_duration(5, &[4, 6]), Some(4));
/// assert_eq!(snap_duration(5, &[]), None);
/// ```
pub fn snap_duration(want: u32, allowed: &[u32]) -> Option<u32> {
    allowed
        .iter()
        .copied()
        .min_by_key(|&v| (v.abs_diff(want), v))
}

/// The resolution token for a short side: `{n}p`, or `4k` for 2160.
fn token_for(short_side: u32) -> String {
    if short_side == 2160 {
        "4k".to_owned()
    } else {
        format!("{short_side}p")
    }
}

/// The short side a resolution token or pixel string stands for.
fn resolution_lines(token: &str) -> Option<u32> {
    let t = token.trim().to_ascii_lowercase();
    if let Some((w, h)) = parse_size(&t) {
        return Some(w.min(h));
    }
    match t.as_str() {
        "4k" | "uhd" => return Some(2160),
        "2k" | "qhd" => return Some(1440),
        "hd" => return Some(720),
        "fhd" => return Some(1080),
        _ => {}
    }
    t.strip_suffix('p')?.parse().ok()
}

fn snap_resolution(want: &str, allowed: &[String]) -> (Option<String>, AdjustmentReason) {
    if let Some(exact) = allowed.iter().find(|a| a.as_str() == want) {
        return (Some(exact.clone()), AdjustmentReason::Normalized);
    }
    let Some(lines) = resolution_lines(want) else {
        return (None, AdjustmentReason::NotSupported);
    };
    let was_pixels = parse_size(want).is_some();
    let best = allowed
        .iter()
        .filter_map(|a| resolution_lines(a).map(|n| (n, a)))
        .min_by_key(|&(n, _)| (n.abs_diff(lines), n));
    match best {
        Some((n, a)) if n == lines && !was_pixels => {
            (Some(a.clone()), AdjustmentReason::Normalized)
        }
        Some((n, a)) if n == lines => (Some(a.clone()), AdjustmentReason::ConvertedToResolution),
        Some((_, a)) => (Some(a.clone()), AdjustmentReason::NearestAllowed),
        None => (None, AdjustmentReason::NotSupported),
    }
}

/// Parses `WxH` (also `W×H` and `W X H`).
fn parse_size(size: &str) -> Option<(u32, u32)> {
    let s = size.trim().to_ascii_lowercase().replace('×', "x");
    let (w, h) = s.split_once('x')?;
    let w: u32 = w.trim().parse().ok()?;
    let h: u32 = h.trim().parse().ok()?;
    (w > 0 && h > 0).then_some((w, h))
}

fn snap_size(want: &str, allowed: &[String]) -> (Option<String>, AdjustmentReason) {
    let Some((w, h)) = parse_size(want) else {
        return (None, AdjustmentReason::NotSupported);
    };
    let parsed: Vec<((u32, u32), &String)> = allowed
        .iter()
        .filter_map(|a| parse_size(a).map(|d| (d, a)))
        .collect();
    if let Some((_, a)) = parsed.iter().find(|(d, _)| *d == (w, h)) {
        return (Some((*a).clone()), AdjustmentReason::Normalized);
    }
    let orientation = |(w, h): (u32, u32)| w.cmp(&h);
    let same: Vec<_> = parsed
        .iter()
        .filter(|(d, _)| orientation(*d) == orientation((w, h)))
        .collect();
    let pool: Vec<_> = if same.is_empty() {
        parsed.iter().collect()
    } else {
        same
    };
    let area = u64::from(w) * u64::from(h);
    let best = pool.into_iter().min_by_key(|((aw, ah), _)| {
        let a = u64::from(*aw) * u64::from(*ah);
        (a.abs_diff(area), a)
    });
    match best {
        Some((_, a)) => (Some((*a).clone()), AdjustmentReason::NearestAllowed),
        None => (None, AdjustmentReason::NotSupported),
    }
}

fn parse_ratio(ratio: &str) -> Option<f64> {
    let (w, h) = ratio.trim().split_once(':')?;
    let w: f64 = w.trim().parse().ok()?;
    let h: f64 = h.trim().parse().ok()?;
    (w > 0.0 && h > 0.0).then(|| w / h)
}

fn snap_aspect(want: &str, allowed: &[String]) -> (Option<String>, AdjustmentReason) {
    if let Some(exact) = allowed.iter().find(|a| a.trim() == want.trim()) {
        return (Some(exact.clone()), AdjustmentReason::Normalized);
    }
    let Some(r) = parse_ratio(want) else {
        return (None, AdjustmentReason::NotSupported);
    };
    let best = allowed
        .iter()
        .filter_map(|a| parse_ratio(a).map(|ar| ((ar.ln() - r.ln()).abs(), a)))
        .min_by(|x, y| x.0.total_cmp(&y.0));
    match best {
        Some((d, a)) if d < 1e-9 => (Some(a.clone()), AdjustmentReason::Normalized),
        Some((_, a)) => (Some(a.clone()), AdjustmentReason::NearestAllowed),
        None => (None, AdjustmentReason::NotSupported),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn video(model: &str) -> MediaRequest {
        MediaRequest::new(
            model,
            MediaKind::Video,
            "A heron lands on a wooden pier at dusk",
        )
    }

    #[test]
    fn seven_seconds_against_five_and_ten_snaps_to_five_and_says_so() {
        let cap = MediaCapability::new(MediaKind::Video).with_durations([5, 10]);
        let snapped = video("wan").with_duration(7).snap(&cap);
        assert_eq!(snapped.request.duration_s, Some(5));
        assert_eq!(
            snapped.adjustments,
            vec![Adjustment::new(
                "duration_s",
                Some(json!(7)),
                Some(json!(5)),
                AdjustmentReason::NearestAllowed
            )]
        );
        assert_eq!(
            snapped.adjustments[0].to_string(),
            "duration_s: 7 -> 5 (nearest_allowed)"
        );
    }

    #[test]
    fn duration_ties_go_to_the_shorter_and_an_allowed_value_is_untouched() {
        let cap = MediaCapability::new(MediaKind::Video).with_durations([4, 6, 8]);
        assert_eq!(
            video("veo").with_duration(5).snap(&cap).request.duration_s,
            Some(4)
        );
        let kept = video("veo").with_duration(8).snap(&cap);
        assert_eq!(kept.request.duration_s, Some(8));
        assert!(kept.adjustments.is_empty());
    }

    #[test]
    fn an_empty_list_removes_the_knob_and_an_absent_one_keeps_it() {
        let none_allowed = MediaCapability::new(MediaKind::Video).with_durations([]);
        let s = video("m").with_duration(5).snap(&none_allowed);
        assert_eq!(s.request.duration_s, None);
        assert_eq!(s.adjustments[0].reason, AdjustmentReason::NotSupported);

        let undeclared = MediaCapability::new(MediaKind::Video);
        let req = video("m")
            .with_duration(7)
            .with_size("1024x1024")
            .with_param("anything", 1);
        let s = req.snap(&undeclared);
        assert_eq!(s.request, req);
        assert!(s.adjustments.is_empty());
    }

    #[test]
    fn a_pixel_resolution_becomes_a_token_by_its_short_side() {
        let cap =
            MediaCapability::new(MediaKind::Video).with_resolutions(["480p", "720p", "1080p"]);
        let s = video("seedance").with_resolution("1280x720").snap(&cap);
        assert_eq!(s.request.resolution.as_deref(), Some("720p"));
        assert_eq!(
            s.adjustments[0].reason,
            AdjustmentReason::ConvertedToResolution
        );
        // Nearest token, ties to the lower; spelling follows the model.
        let s = video("seedance").with_resolution("900p").snap(&cap);
        assert_eq!(s.request.resolution.as_deref(), Some("720p"));
        let s = video("seedance").with_resolution("1080P").snap(&cap);
        assert_eq!(s.request.resolution.as_deref(), Some("1080p"));
        assert_eq!(s.adjustments[0].reason, AdjustmentReason::Normalized);
        let s = video("seedance").with_resolution("cinema").snap(&cap);
        assert_eq!(s.request.resolution, None);
    }

    #[test]
    fn a_size_becomes_a_resolution_for_a_token_only_model() {
        let cap = MediaCapability::new(MediaKind::Video).with_resolutions(["720p", "1080p"]);
        let s = video("wan").with_size("1920x1080").snap(&cap);
        assert_eq!(s.request.size, None);
        assert_eq!(s.request.resolution.as_deref(), Some("1080p"));
        assert_eq!(s.adjustments.len(), 2);
        // An explicit resolution wins over one derived from the size.
        let s = video("wan")
            .with_size("1920x1080")
            .with_resolution("720p")
            .snap(&cap);
        assert_eq!(s.request.resolution.as_deref(), Some("720p"));
        assert_eq!(s.request.size, None);
    }

    #[test]
    fn an_unlisted_size_snaps_within_its_orientation() {
        let cap = MediaCapability::new(MediaKind::Video).with_sizes([
            "720x1280",
            "1280x720",
            "1024x1792",
            "1792x1024",
        ]);
        let s = video("sora").with_size("1080x1920").snap(&cap);
        assert_eq!(s.request.size.as_deref(), Some("1024x1792"));
        // A square size has no square option, so it falls back to the
        // nearest by area of any orientation.
        let s = video("sora").with_size("1024x1024").snap(&cap);
        assert_eq!(s.request.size.as_deref(), Some("720x1280"));
        let s = video("sora").with_size("1280×720").snap(&cap);
        assert_eq!(s.request.size.as_deref(), Some("1280x720"));
        assert_eq!(s.adjustments[0].reason, AdjustmentReason::Normalized);
    }

    #[test]
    fn aspect_ratio_snaps_to_the_nearest_ratio() {
        let cap =
            MediaCapability::new(MediaKind::Image).with_aspect_ratios(["1:1", "16:9", "9:16"]);
        let s = MediaRequest::new("img", MediaKind::Image, "p")
            .with_aspect_ratio("5:4")
            .snap(&cap);
        assert_eq!(s.request.aspect_ratio.as_deref(), Some("1:1"));
        let s = MediaRequest::new("img", MediaKind::Image, "p")
            .with_aspect_ratio("32:18")
            .snap(&cap);
        assert_eq!(s.request.aspect_ratio.as_deref(), Some("16:9"));
        assert_eq!(s.adjustments[0].reason, AdjustmentReason::Normalized);
    }

    #[test]
    fn frames_and_params_are_filtered_then_defaults_fill_in() {
        let cap = MediaCapability::new(MediaKind::Video)
            .with_frame_images(["first_frame"])
            .with_passthrough(["seed", "watermark"])
            .with_default("watermark", false)
            .with_default("prompt_extend", true);
        let s = video("wan")
            .with_frame_image(FrameImage::new("first_frame", "data:image/png;base64,AA"))
            .with_frame_image(FrameImage::new("last_frame", "data:image/png;base64,BB"))
            .with_param("seed", 7)
            .with_param("watermark", true)
            .with_param("secret_mode", "on")
            .snap(&cap);
        assert_eq!(s.request.frame_images.len(), 1);
        assert_eq!(s.request.params["seed"], json!(7));
        // The caller's own value wins over the default.
        assert_eq!(s.request.params["watermark"], json!(true));
        assert_eq!(s.request.params["prompt_extend"], json!(true));
        assert!(!s.request.params.contains_key("secret_mode"));
        let reasons: Vec<_> = s.adjustments.iter().map(|a| a.reason).collect();
        assert_eq!(
            reasons,
            [
                AdjustmentReason::NotSupported,
                AdjustmentReason::NotAllowed,
                AdjustmentReason::DefaultApplied
            ]
        );
    }

    #[test]
    fn reads_an_openrouter_video_model_entry() {
        let entry = json!({
            "id": "bytedance/seedance-2.0",
            "supported_durations": [5, "10"],
            "supported_resolutions": ["480p", "720p", "1080p"],
            "supported_aspect_ratios": ["16:9", "9:16"],
            "supported_frame_images": [{"frame_type": "first_frame"}, "last_frame"],
            "allowed_passthrough_parameters": ["seed"]
        });
        let (id, cap) = MediaCapability::from_openrouter_video(&entry).unwrap();
        assert_eq!(id, "bytedance/seedance-2.0");
        assert_eq!(cap.supported_durations, Some(vec![5, 10]));
        assert_eq!(
            cap.supported_frame_images,
            Some(vec!["first_frame".to_owned(), "last_frame".to_owned()])
        );
        assert!(cap.supported_sizes.is_none());
        assert!(MediaCapability::from_openrouter_video(&json!({})).is_none());
    }
}
