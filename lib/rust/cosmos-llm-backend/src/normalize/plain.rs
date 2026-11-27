//! Plain-text CLIs: everything on stdout is the reply.
//!
//! The runner hands plain backends their output line by line, newline
//! included and nothing trimmed. The turn ends with the stream; a clean exit is the only end marker.

use super::{Emitter, Parser};
use crate::framer::Frame;

pub(super) struct Plain;

impl Parser for Plain {
    fn frame(&mut self, out: &mut Emitter, frame: Frame) {
        match frame {
            Frame::Text(t) => out.text(&t),
            Frame::Json(v) => out.text(&format!("{v}\n")),
        }
    }
}
