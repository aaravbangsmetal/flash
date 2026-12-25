//! OpenAI-compatible text engine. Covers OpenAI, OpenRouter, Groq and local
//! servers that speak the same API.
//!
//! Phase 0 stub: the trait shape only. F5 (P1.5) fills in the streaming HTTP
//! client, tool-call delta parser and cancel handling.

use super::{Engine, EngineError, EngineEvent, Turn};
use crate::catalog::ToolSpec;
use crate::protocol::{BrainConfig, ErrorCode};
use std::sync::mpsc::{Receiver, channel};

pub struct OpenAiCompatible {
    tx: std::sync::mpsc::Sender<EngineEvent>,
    rx: Receiver<EngineEvent>,
}

impl OpenAiCompatible {
    pub fn new() -> Self {
        let (tx, rx) = channel();
        OpenAiCompatible { tx, rx }
    }
}

impl Default for OpenAiCompatible {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine for OpenAiCompatible {
    fn start(&mut self, _config: &BrainConfig, _tools: &[ToolSpec]) -> Result<(), EngineError> {
        let _ = &self.tx;
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "openai_compatible is filled in by P1.5",
        ))
    }

    fn send_turn(&mut self, _turn: &Turn) -> Result<(), EngineError> {
        Err(EngineError::new(
            ErrorCode::BrainFailed,
            "openai_compatible is filled in by P1.5",
        ))
    }

    fn cancel(&mut self) {}

    fn events(&self) -> &Receiver<EngineEvent> {
        &self.rx
    }
}
