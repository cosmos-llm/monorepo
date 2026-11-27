//! A JSONL exporter: one header line, then one [`TraceEvent`] per line.

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::Path;

use serde_json::Value;

use super::{
    in_order, Delivery, DeliveryState, DropReason, ExportBatch, Exporter, TraceEvent, TRACE_SCHEMA,
    TRACE_V,
};

/// The header line a trace JSONL file starts with, keys in a fixed order.
pub fn header() -> String {
    format!(r#"{{"type":"header","schema":"{TRACE_SCHEMA}","v":{TRACE_V}}}"#)
}

/// Writes trace events as JSON lines to a file or any writer.
///
/// The header is written before the first event, unless the file already
/// had content. An id this exporter already delivered is not written again.
/// A write error drops the events it affected and leaves the exporter
/// usable.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::{Exporter, JsonlExporter};
/// use cosmos_llm_observe::{Feedback, Redactor};
///
/// let mut out = JsonlExporter::new(Vec::new());
/// let batch = Feedback::thumbs("run-1", false, Some("wrong file".into())).to_batch(&Redactor::builtin());
/// assert!(out.export(&batch)[0].is_delivered());
/// out.export(&batch); // already delivered: not written twice
///
/// let text = String::from_utf8(out.into_inner()).unwrap();
/// assert_eq!(text.lines().count(), 2);
/// assert!(text.starts_with(r#"{"type":"header","schema":"cosmos-llm-trace","v":1}"#));
/// ```
#[derive(Debug)]
pub struct JsonlExporter<W: Write + Send> {
    writer: W,
    wrote_header: bool,
    state: DeliveryState,
    name: String,
}

impl<W: Write + Send> JsonlExporter<W> {
    /// Writes to `writer`, header first.
    pub fn new(writer: W) -> Self {
        Self {
            writer,
            wrote_header: false,
            state: DeliveryState::new(),
            name: "jsonl".to_owned(),
        }
    }

    /// Renames the exporter in reports.
    #[must_use]
    pub fn named(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    /// Resumes from saved delivery records.
    #[must_use]
    pub fn with_state(mut self, state: DeliveryState) -> Self {
        self.state = state;
        self
    }

    /// The delivery records so far.
    pub fn state(&self) -> &DeliveryState {
        &self.state
    }

    /// The writer.
    pub fn into_inner(self) -> W {
        self.writer
    }

    fn write_line(&mut self, line: &str) -> io::Result<()> {
        self.writer.write_all(line.as_bytes())?;
        self.writer.write_all(b"\n")
    }

    fn write_event(&mut self, event: &TraceEvent) -> Delivery {
        let id = event.id.clone();
        self.state.attempt(&id);
        let line = match serde_json::to_string(event) {
            Ok(line) => line,
            Err(e) => {
                return Delivery::Dropped {
                    id,
                    reason: DropReason::Encode {
                        message: e.to_string(),
                    },
                }
            }
        };
        let result = (|| {
            if !self.wrote_header {
                self.write_line(&header())?;
                self.wrote_header = true;
            }
            self.write_line(&line)
        })();
        match result {
            Ok(()) => Delivery::Delivered { id },
            Err(e) => Delivery::Dropped {
                id,
                reason: DropReason::Io {
                    message: e.to_string(),
                },
            },
        }
    }
}

impl JsonlExporter<File> {
    /// Appends to the file at `path`, creating it. The header is written
    /// only when the file is empty.
    ///
    /// # Errors
    ///
    /// When the file cannot be opened.
    pub fn append(path: impl AsRef<Path>) -> io::Result<Self> {
        let file = OpenOptions::new().create(true).append(true).open(path)?;
        let empty = file.metadata()?.len() == 0;
        let mut exporter = Self::new(file);
        exporter.wrote_header = !empty;
        Ok(exporter)
    }
}

impl<W: Write + Send> Exporter for JsonlExporter<W> {
    fn name(&self) -> &str {
        &self.name
    }

    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        serde_json::to_value(batch.events()).map_err(|e| e.to_string())
    }

    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        let (todo, mut out) = self.state.pending(batch);
        for event in todo.events() {
            let d = self.write_event(event);
            self.state.settle(&d);
            out.push(d);
        }
        if let Err(e) = self.writer.flush() {
            // Nothing is known to have reached the file.
            for d in &mut out {
                if let Delivery::Delivered { id } = d {
                    if todo.events().iter().any(|e| e.id == *id) {
                        *d = Delivery::Dropped {
                            id: id.clone(),
                            reason: DropReason::Io {
                                message: e.to_string(),
                            },
                        };
                        self.state.settle(d);
                    }
                }
            }
        }
        in_order(batch, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::ObservationKind;
    use crate::Redactor;
    use serde_json::json;

    struct Broken;
    impl Write for Broken {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            Err(io::Error::other("disk full"))
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn batch() -> ExportBatch {
        let e = TraceEvent::new("r", 0, ObservationKind::TaskRun, "r", "x", json!({}));
        ExportBatch::masked(&Redactor::builtin(), vec![e]).0
    }

    #[test]
    fn a_write_error_is_a_drop_not_a_panic() {
        let mut out = JsonlExporter::new(Broken);
        let d = out.export(&batch());
        assert!(matches!(
            &d[0],
            Delivery::Dropped { reason: DropReason::Io { message }, .. } if message == "disk full"
        ));
    }

    #[test]
    fn appending_to_a_file_writes_one_header() {
        let dir = std::env::temp_dir().join(format!("cosmos-observe-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("trace.jsonl");
        let _ = std::fs::remove_file(&path);
        JsonlExporter::append(&path).unwrap().export(&batch());
        // A second process does not know what the first delivered; the
        // stable id lets a reader deduplicate.
        JsonlExporter::append(&path).unwrap().export(&batch());
        let text = std::fs::read_to_string(&path).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 3);
        assert!(lines[0].contains("\"header\""));
        assert_eq!(lines[1], lines[2]);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
