//! An in-memory exporter, for tests and in-process consumers.

use std::sync::{Arc, Mutex};

use serde_json::Value;

use super::{Delivery, DeliveryState, ExportBatch, Exporter, TraceEvent};

#[derive(Debug, Default)]
struct Inner {
    events: Vec<TraceEvent>,
    state: DeliveryState,
    exports: usize,
}

/// Keeps delivered events in memory. Clones share the same store, so a test
/// can keep one handle and give another to a hub or a [`Shadow`](super::Shadow).
///
/// Like a store that deduplicates on id, it keeps one copy of each id.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::{Exporter, MemoryExporter};
/// use cosmos_llm_observe::{Feedback, Redactor};
///
/// let memory = MemoryExporter::new();
/// let mut sink = memory.clone();
/// let batch = Feedback::thumbs("run-1", true, None).to_batch(&Redactor::builtin());
/// sink.export(&batch);
/// sink.export(&batch);
/// assert_eq!(memory.events().len(), 1);
/// assert_eq!(memory.export_calls(), 2);
/// ```
#[derive(Debug, Clone, Default)]
pub struct MemoryExporter {
    inner: Arc<Mutex<Inner>>,
    name: String,
}

impl MemoryExporter {
    /// An empty store named `memory`.
    pub fn new() -> Self {
        Self {
            inner: Arc::default(),
            name: "memory".to_owned(),
        }
    }

    /// Renames the exporter in reports.
    #[must_use]
    pub fn named(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Every event delivered, in order.
    pub fn events(&self) -> Vec<TraceEvent> {
        self.lock().events.clone()
    }

    /// How many times `export` was called.
    pub fn export_calls(&self) -> usize {
        self.lock().exports
    }

    /// The delivery records.
    pub fn state(&self) -> DeliveryState {
        self.lock().state.clone()
    }
}

impl Exporter for MemoryExporter {
    fn name(&self) -> &str {
        &self.name
    }

    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        serde_json::to_value(batch.events()).map_err(|e| e.to_string())
    }

    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        let mut inner = self.lock();
        inner.exports += 1;
        batch
            .events()
            .iter()
            .map(|e| {
                let d = Delivery::Delivered { id: e.id.clone() };
                if !inner.state.delivered(&e.id) {
                    inner.state.attempt(&e.id);
                    inner.events.push(e.clone());
                    inner.state.settle(&d);
                }
                d
            })
            .collect()
    }
}
