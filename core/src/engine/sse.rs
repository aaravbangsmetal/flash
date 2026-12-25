//! A small Server-Sent Events parser. Bytes may arrive in any chunk size, so
//! the parser keeps a byte buffer and only decodes complete lines.

use std::mem;

/// Large enough for a whole tool call, small enough to bound a broken stream.
const MAX_BUFFER: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseEvent {
    pub event: Option<String>,
    pub data: String,
}

#[derive(Debug, Default)]
pub struct SseParser {
    buffer: Vec<u8>,
    event: Option<String>,
    data: String,
    has_data: bool,
    first_line: bool,
}

impl SseParser {
    pub fn new() -> Self {
        SseParser {
            first_line: true,
            ..Self::default()
        }
    }

    /// Feeds bytes and returns every event that is now complete.
    pub fn push(&mut self, chunk: &[u8]) -> Vec<SseEvent> {
        let mut events = Vec::new();
        if chunk.is_empty() {
            return events;
        }
        if self.buffer.len() + chunk.len() > MAX_BUFFER {
            // A provider that never ends a line shouldn't grow memory forever.
            self.buffer.clear();
        }
        self.buffer.extend_from_slice(chunk);
        let mut consumed = 0;
        while let Some(offset) = self.buffer[consumed..]
            .iter()
            .position(|byte| *byte == b'\n')
        {
            let end = consumed + offset;
            let line = decode_line(&self.buffer[consumed..end], &mut self.first_line);
            self.process_line(&line, &mut events);
            consumed = end + 1;
        }
        if consumed > 0 {
            self.buffer.drain(..consumed);
        }
        events
    }

    /// Flushes the last unterminated line and any pending event at EOF.
    pub fn finish(&mut self) -> Vec<SseEvent> {
        let mut events = Vec::new();
        if !self.buffer.is_empty() {
            let line = decode_line(&mem::take(&mut self.buffer), &mut self.first_line);
            self.process_line(&line, &mut events);
        }
        self.dispatch(&mut events);
        self.event = None;
        events
    }

    fn process_line(&mut self, line: &str, events: &mut Vec<SseEvent>) {
        if line.is_empty() {
            self.dispatch(events);
            self.event = None;
            return;
        }
        if line.starts_with(':') {
            return;
        }
        let (field, value) = match line.split_once(':') {
            Some((field, value)) => (field, value.strip_prefix(' ').unwrap_or(value)),
            None => (line, ""),
        };
        match field {
            "event" => self.event = Some(value.to_owned()),
            "data" => {
                if self.has_data {
                    self.data.push('\n');
                }
                self.data.push_str(value);
                self.has_data = true;
            }
            _ => {}
        }
    }

    fn dispatch(&mut self, events: &mut Vec<SseEvent>) {
        if !self.has_data {
            self.data.clear();
            return;
        }
        let data = mem::take(&mut self.data);
        self.has_data = false;
        events.push(SseEvent {
            event: self.event.take(),
            data,
        });
    }
}

fn decode_line(bytes: &[u8], first_line: &mut bool) -> String {
    let mut text = String::from_utf8_lossy(bytes).into_owned();
    if text.ends_with('\r') {
        text.pop();
    }
    if *first_line {
        *first_line = false;
        if let Some(stripped) = text.strip_prefix('\u{feff}') {
            text = stripped.to_owned();
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_events_split_at_every_byte() {
        let fixture = b"event: message_start\ndata: {\"a\":1}\n\n: keepalive\n\nevent: done\ndata: [DONE]\n\n";
        let mut whole = SseParser::new();
        let expected = whole.push(fixture);
        whole.finish();
        assert_eq!(expected.len(), 2);
        assert_eq!(expected[0].event.as_deref(), Some("message_start"));
        assert_eq!(expected[0].data, "{\"a\":1}");
        assert_eq!(expected[1].event.as_deref(), Some("done"));
        assert_eq!(expected[1].data, "[DONE]");

        for split in 1..fixture.len() {
            let mut parser = SseParser::new();
            let mut got = Vec::new();
            for chunk in fixture.chunks(split) {
                got.extend(parser.push(chunk));
            }
            got.extend(parser.finish());
            assert_eq!(got, expected, "split {split}");
        }
    }

    #[test]
    fn joins_multi_line_data_and_handles_crlf() {
        let mut parser = SseParser::new();
        let events = parser.push(b"data: first\r\ndata: second\r\n\r\n");
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].data, "first\nsecond");
    }

    #[test]
    fn ignores_comments_and_flushes_a_last_event_without_a_blank_line() {
        let mut parser = SseParser::new();
        assert!(parser.push(b": OPENROUTER PROCESSING\n\n").is_empty());
        let events = parser.push(b"data: {\"x\":1}\n");
        assert!(events.is_empty());
        let tail = parser.finish();
        assert_eq!(tail.len(), 1);
        assert_eq!(tail[0].data, "{\"x\":1}");
    }

    #[test]
    fn strips_a_leading_byte_order_mark() {
        let mut parser = SseParser::new();
        let events = parser.push("\u{feff}data: ok\n\n".as_bytes());
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].data, "ok");
    }
}
