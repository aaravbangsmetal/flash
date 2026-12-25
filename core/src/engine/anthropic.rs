//! Anthropic messages API engine.
//!
//! Phase 0 stub: the trait shape only. F5 (P1.5) fills in the streaming HTTP
//! client, tool-use block parser and cancel handling.

use super::{Engine, EngineError, EngineEvent, Turn};
use crate::catalog::ToolSpec;
use crate::protocol::{BrainConfig, ErrorCode};
use std::sync::mpsc::{Receiver, Sender, channel};

pub struct Anthropic {
    tx: Sender<EngineEvent>,
    rx: Receiver<EngineEvent>,
}

impl Anthropic {
    pub fn new() -> Self {
        let (tx, rx) = channel();
        Anthropic { tx, rx }
    }
}

impl Default for Anthropic {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for Anthropic {
    fn start(&mut self, _config: &BrainConfig, _tools: &[ToolSpec]) -> Result<(), EngineError> {
        let _ = &self.tx;
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "anthropic is filled in by P1.5",
        ))
    }

    fn send_turn(&mut self, _turn: &Turn) -> Result<(), EngineError> {
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "anthropic is filled in by P1.5",
        ))
    }

    fn cancel(&mut self) {}

    fn events(&self) -> &Receiver<EngineEvent> {
        &self.rx
    }
}
