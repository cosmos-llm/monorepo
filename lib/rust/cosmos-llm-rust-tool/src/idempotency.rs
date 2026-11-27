//! A bounded set of keys for work that must not run twice.
//!
//! The rule it supports is *record only after success*: check the key before
//! doing the work, and record it only once the work has succeeded. A failure
//! leaves the key unrecorded, so a retry runs; a success is recorded, so a
//! repeat is skipped. [`IdempotencyKeys::commit_after_success`] does the
//! recording half for any `Result`.

use std::collections::VecDeque;

/// How many keys [`IdempotencyKeys::default`] keeps.
pub const DEFAULT_CAPACITY: usize = 256;

/// The most recently recorded keys, up to a capacity.
///
/// Recording a key that is already present makes it the most recent again;
/// recording past capacity evicts the least recently recorded key. The set
/// lives in memory only, so a restart forgets every key; that is a fine
/// reason to redo the work.
///
/// ```
/// use cosmos_llm_tool::IdempotencyKeys;
///
/// let mut keys = IdempotencyKeys::new(2);
/// let failed: Result<(), &str> = keys.commit_after_success("a", Err("timeout"));
/// assert!(failed.is_err());
/// assert!(!keys.contains("a"), "a failure can be retried");
///
/// keys.commit_after_success("a", Ok::<_, ()>(())).unwrap();
/// assert!(keys.contains("a"), "a success is not repeated");
///
/// keys.record("b");
/// keys.record("c");
/// assert!(!keys.contains("a"), "evicted at capacity");
/// ```
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IdempotencyKeys {
    capacity: usize,
    keys: VecDeque<String>,
}

impl Default for IdempotencyKeys {
    fn default() -> Self {
        Self::new(DEFAULT_CAPACITY)
    }
}

impl IdempotencyKeys {
    /// An empty set holding at most `capacity` keys (at least one).
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            keys: VecDeque::new(),
        }
    }

    /// The capacity.
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// How many keys are held.
    pub fn len(&self) -> usize {
        self.keys.len()
    }

    /// Whether no keys are held.
    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }

    /// Whether `key` has been recorded and not evicted.
    pub fn contains(&self, key: &str) -> bool {
        self.keys.iter().any(|k| k == key)
    }

    /// Records `key` as the most recent, evicting the oldest past capacity.
    pub fn record(&mut self, key: impl Into<String>) {
        let key = key.into();
        if let Some(at) = self.keys.iter().position(|k| *k == key) {
            self.keys.remove(at);
        }
        self.keys.push_back(key);
        while self.keys.len() > self.capacity {
            self.keys.pop_front();
        }
    }

    /// Forgets `key`. Returns whether it was held.
    pub fn forget(&mut self, key: &str) -> bool {
        match self.keys.iter().position(|k| k == key) {
            Some(at) => {
                self.keys.remove(at);
                true
            }
            None => false,
        }
    }

    /// Records `key` if `result` is `Ok`, and returns `result` unchanged.
    pub fn commit_after_success<T, E>(
        &mut self,
        key: impl Into<String>,
        result: Result<T, E>,
    ) -> Result<T, E> {
        if result.is_ok() {
            self.record(key);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rerecording_refreshes_a_key() {
        let mut keys = IdempotencyKeys::new(2);
        keys.record("a");
        keys.record("b");
        keys.record("a");
        keys.record("c");
        assert!(keys.contains("a"));
        assert!(!keys.contains("b"));
        assert_eq!(keys.len(), 2);
    }

    #[test]
    fn forget_and_zero_capacity() {
        let mut keys = IdempotencyKeys::new(0);
        assert_eq!(keys.capacity(), 1);
        keys.record("a");
        assert!(keys.forget("a"));
        assert!(!keys.forget("a"));
        assert!(keys.is_empty());
        assert_eq!(IdempotencyKeys::default().capacity(), DEFAULT_CAPACITY);
    }
}
