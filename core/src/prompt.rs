//! Prompt building. The fixed part (instructions and the tool catalog) comes
//! first and is identical every turn so providers can cache it; the changing
//! part (the screen as text, recent steps) comes last.
//!
//! Phase 0 fixes the shape. F5 (P1.5) writes the instructions and the
//! cache-friendly assembly.

use crate::catalog::{self, ToolSpec};

/// The cache-friendly prefix: fixed instructions followed by the tool catalog.
pub fn fixed_prefix(tools: &[ToolSpec]) -> String {
    let mut out = String::from("You are Flash. Answer briefly and call tools to act.\n\nTools:\n");
    for spec in tools {
        out.push_str("- ");
        out.push_str(spec.name);
        out.push_str(": ");
        out.push_str(spec.description);
        out.push('\n');
    }
    out
}

/// Every tool the core knows, for callers that have no shell tool list yet.
pub fn default_tools() -> Vec<ToolSpec> {
    catalog::catalog().to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_prefix_is_the_same_for_the_same_tools() {
        let tools = default_tools();
        let first = fixed_prefix(&tools);
        let second = fixed_prefix(&tools);
        assert_eq!(first, second);
        for spec in &tools {
            assert!(first.contains(spec.name), "{}", spec.name);
        }
    }
}
