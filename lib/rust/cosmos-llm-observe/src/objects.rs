//! Content-addressed object bodies for eval records (`-1114`).
//!
//! An eval record never carries an attachment's bytes. It carries an
//! [`ObjectRef`]: the sha256 of the stored body, its size and media type,
//! the store it lives in, and how sensitive it is. The body goes to an
//! [`ObjectStore`], which wraps any `cosmos_llm_cache::CacheStore` (a
//! [`DiskStore`] for real use, a [`MemoryStore`] in tests) keyed by the
//! sha256.
//!
//! **Bodies are frozen when they are stored.** [`ObjectStore::freeze_file`]
//! reads the file once and stores those bytes, so a later turn that
//! overwrites the file cannot change what a record refers to.
//!
//! **Bodies are redacted before they are hashed.** A text body (a `text/*`
//! media type, JSON, XML, YAML, TOML, NDJSON, or a `+json` / `+xml` suffix)
//! that is valid UTF-8 is masked with [`Redactor::mask`] and the masked text
//! is what is stored and hashed; [`ObjectRef::redacted`] is `true`. Binary
//! bodies cannot be redacted lexically. They are stored as given, with
//! `redacted: false`, and their sensitivity is raised to at least
//! [`Sensitivity::Private`], so a dataset never includes one without an
//! explicit promotion.

use std::fmt;
use std::path::Path;

use cosmos_llm_cache::{CacheError, CacheStore, DiskStore, MemoryStore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::redactor::Redactor;

/// How sensitive a body or record is, least to most.
///
/// Ordered, so `max` combines levels. Records at [`Sensitivity::Private`] or
/// above are never put in a dataset automatically.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Sensitivity {
    /// Safe to publish.
    Public,
    /// For the team that owns the system. The default.
    #[default]
    Internal,
    /// One user's data.
    Private,
    /// Credentials, regulated data, or anything that must not be copied.
    Secret,
}

impl Sensitivity {
    /// Whether a dataset needs an explicit promotion to include this.
    pub fn needs_promotion(self) -> bool {
        self >= Sensitivity::Private
    }
}

/// A reference to a stored body. See the [module docs](self).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ObjectRef {
    /// sha256 of the stored (redacted) body, lowercase hex. Also its key.
    pub sha256: String,
    /// The stored body's length in bytes.
    pub size: u64,
    /// The body's media type, e.g. `text/markdown`.
    pub media_type: String,
    /// The name of the store holding the body.
    pub storage: String,
    /// How sensitive the body is.
    pub sensitivity: Sensitivity,
    /// Whether the body was lexically redacted before it was stored.
    pub redacted: bool,
}

/// Why an object could not be stored or read.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum ObjectError {
    /// The underlying store failed.
    #[error(transparent)]
    Store(#[from] CacheError),
    /// The file to freeze could not be read.
    #[error("could not read {path}: {message}")]
    Read {
        /// The file.
        path: String,
        /// What the operating system said.
        message: String,
    },
    /// The stored body does not hash to its reference.
    #[error("object {0} is damaged: its body does not match its sha256")]
    Damaged(String),
}

/// Whether a media type names text that lexical redaction can read.
pub fn is_text_media(media_type: &str) -> bool {
    let m = media_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    m.starts_with("text/")
        || m.ends_with("+json")
        || m.ends_with("+xml")
        || matches!(
            m.as_str(),
            "application/json"
                | "application/xml"
                | "application/yaml"
                | "application/x-yaml"
                | "application/toml"
                | "application/x-ndjson"
                | "application/jsonl"
        )
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn from_hex(text: &str) -> Option<Vec<u8>> {
    if text.len() % 2 != 0 {
        return None;
    }
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(text.get(i..i + 2)?, 16).ok())
        .collect()
}

/// A content-addressed store of object bodies. See the [module docs](self).
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::objects::{ObjectStore, Sensitivity};
/// use cosmos_llm_observe::Redactor;
///
/// let store = ObjectStore::memory();
/// let r = store
///     .put(b"mail bob@example.com", "text/plain", Sensitivity::Internal, &Redactor::builtin())
///     .unwrap();
/// assert!(r.redacted);
/// assert_eq!(store.get_text(&r).unwrap().as_deref(), Some("mail [REDACTED:email]"));
/// ```
pub struct ObjectStore {
    name: String,
    store: Box<dyn CacheStore>,
}

impl fmt::Debug for ObjectStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ObjectStore")
            .field("name", &self.name)
            .finish_non_exhaustive()
    }
}

impl ObjectStore {
    /// Bodies in `store`, which references will name as `name`.
    pub fn new(name: impl Into<String>, store: impl CacheStore + 'static) -> Self {
        Self {
            name: name.into(),
            store: Box::new(store),
        }
    }

    /// An in-memory store named `memory`, holding at most 10 000 bodies.
    pub fn memory() -> Self {
        Self::new("memory", MemoryStore::new(10_000))
    }

    /// A [`DiskStore`] in `directory`, named `disk`.
    ///
    /// # Errors
    ///
    /// [`ObjectError::Store`] when the directory cannot be created.
    pub fn disk(directory: impl AsRef<Path>) -> Result<Self, ObjectError> {
        Ok(Self::new(
            "disk",
            DiskStore::new(directory.as_ref().to_path_buf())?,
        ))
    }

    /// The name references to this store carry.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Redacts (when it is text) and stores `bytes`, returning its reference.
    ///
    /// Storing the same body twice stores it once.
    ///
    /// # Errors
    ///
    /// [`ObjectError::Store`] when the store fails.
    pub fn put(
        &self,
        bytes: &[u8],
        media_type: &str,
        sensitivity: Sensitivity,
        redactor: &Redactor,
    ) -> Result<ObjectRef, ObjectError> {
        let text = if is_text_media(media_type) {
            std::str::from_utf8(bytes).ok()
        } else {
            None
        };
        let (body, entry, redacted, sensitivity) = match text {
            Some(text) => {
                let masked = redactor.mask(text).0;
                let entry = json!({"media_type": media_type, "text": masked});
                (masked.into_bytes(), entry, true, sensitivity)
            }
            None => {
                let entry = json!({"media_type": media_type, "hex": to_hex(bytes)});
                (
                    bytes.to_vec(),
                    entry,
                    false,
                    sensitivity.max(Sensitivity::Private),
                )
            }
        };
        let sha256 = sha256_hex(&body);
        if self.store.get(&sha256)?.is_none() {
            self.store.put(&sha256, &entry)?;
        }
        Ok(ObjectRef {
            sha256,
            size: body.len() as u64,
            media_type: media_type.to_owned(),
            storage: self.name.clone(),
            sensitivity,
            redacted,
        })
    }

    /// Reads `path` now and stores its bytes, so later writes to the file do
    /// not change the reference.
    ///
    /// # Errors
    ///
    /// [`ObjectError::Read`] when the file cannot be read (the message has
    /// the path masked), or [`ObjectError::Store`].
    pub fn freeze_file(
        &self,
        path: impl AsRef<Path>,
        media_type: &str,
        sensitivity: Sensitivity,
        redactor: &Redactor,
    ) -> Result<ObjectRef, ObjectError> {
        let path = path.as_ref();
        let bytes = std::fs::read(path).map_err(|e| ObjectError::Read {
            path: redactor.mask(&path.display().to_string()).0,
            message: e.to_string(),
        })?;
        self.put(&bytes, media_type, sensitivity, redactor)
    }

    /// The stored body, or `None` when this store does not have it.
    ///
    /// # Errors
    ///
    /// [`ObjectError::Store`], or [`ObjectError::Damaged`] when the stored
    /// body does not hash to the reference.
    pub fn get(&self, object: &ObjectRef) -> Result<Option<Vec<u8>>, ObjectError> {
        let Some(entry) = self.store.get(&object.sha256)? else {
            return Ok(None);
        };
        let body = match (
            entry.get("text").and_then(Value::as_str),
            entry.get("hex").and_then(Value::as_str),
        ) {
            (Some(text), _) => text.as_bytes().to_vec(),
            (None, Some(hex)) => {
                from_hex(hex).ok_or_else(|| ObjectError::Damaged(object.sha256.clone()))?
            }
            (None, None) => return Err(ObjectError::Damaged(object.sha256.clone())),
        };
        if sha256_hex(&body) != object.sha256 {
            return Err(ObjectError::Damaged(object.sha256.clone()));
        }
        Ok(Some(body))
    }

    /// The stored body as text, or `None` when absent or not UTF-8.
    ///
    /// # Errors
    ///
    /// As for [`ObjectStore::get`].
    pub fn get_text(&self, object: &ObjectRef) -> Result<Option<String>, ObjectError> {
        Ok(self.get(object)?.and_then(|b| String::from_utf8(b).ok()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_media_types() {
        assert!(is_text_media("text/markdown; charset=utf-8"));
        assert!(is_text_media("application/vnd.api+json"));
        assert!(is_text_media("application/json"));
        assert!(!is_text_media("image/png"));
        assert!(!is_text_media("application/octet-stream"));
    }

    #[test]
    fn binary_bodies_are_kept_and_marked_private() {
        let store = ObjectStore::memory();
        let r = Redactor::builtin();
        let bytes = [0u8, 159, 146, 150, 255];
        let obj = store
            .put(&bytes, "image/png", Sensitivity::Public, &r)
            .unwrap();
        assert!(!obj.redacted);
        assert_eq!(obj.sensitivity, Sensitivity::Private);
        assert_eq!(obj.size, 5);
        assert_eq!(store.get(&obj).unwrap().unwrap(), bytes);
    }

    #[test]
    fn damaged_bodies_are_reported() {
        let mem = MemoryStore::new(10);
        mem.put("ab", &json!({"text": "x"})).unwrap();
        let store = ObjectStore::new("m", mem);
        let obj = ObjectRef {
            sha256: "ab".into(),
            size: 1,
            media_type: "text/plain".into(),
            storage: "m".into(),
            sensitivity: Sensitivity::Internal,
            redacted: true,
        };
        assert_eq!(store.get(&obj), Err(ObjectError::Damaged("ab".into())));
    }

    #[test]
    fn hex_round_trips() {
        assert_eq!(
            from_hex(&to_hex(&[0, 1, 254, 255])).unwrap(),
            [0, 1, 254, 255]
        );
        assert_eq!(from_hex("abc"), None);
        assert_eq!(from_hex("zz"), None);
    }
}
