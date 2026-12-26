//! Config checks and base-URL normalisation shared by the clients.

use crate::engine::EngineError;
use crate::protocol::{BrainConfig, BrainKind, ErrorCode};

pub(crate) fn validate_common(
    config: &BrainConfig,
    expected: BrainKind,
) -> Result<(), EngineError> {
    if config.kind != expected {
        return Err(EngineError::new(
            ErrorCode::BrainFailed,
            "engine does not match brain kind",
        ));
    }
    if config.model.trim().is_empty() {
        return Err(EngineError::new(ErrorCode::BrainFailed, "missing model"));
    }
    Ok(())
}

pub(crate) fn api_key(config: &BrainConfig) -> Result<&str, EngineError> {
    config
        .api_key
        .as_deref()
        .filter(|key| !key.trim().is_empty())
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "missing API key"))
}

pub(crate) fn base_url(config: &BrainConfig, default: &str) -> Result<String, EngineError> {
    let raw = config
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(default);
    let parsed = reqwest::Url::parse(raw)
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none() {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    }
    Ok(raw.trim_end_matches('/').to_owned())
}

/// OpenAI-compatible bases already carry `/v1`; the default is OpenAI's.
pub(crate) fn openai_base(config: &BrainConfig) -> Result<String, EngineError> {
    base_url(config, "https://api.openai.com/v1")
}

/// Anthropic bases may or may not include `/v1`; use the client's default.
pub(crate) fn anthropic_root(config: &BrainConfig) -> Result<String, EngineError> {
    let base = base_url(config, "https://api.anthropic.com")?;
    if base.ends_with("/v1") {
        Ok(base)
    } else {
        Ok(format!("{base}/v1"))
    }
}

/// Provider endpoints go over https, or plain http only to a local server.
pub(crate) fn secure_url(raw: &str) -> Result<reqwest::Url, EngineError> {
    let url = reqwest::Url::parse(raw.trim())
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "invalid base URL"))?;
    let Some(host) = url.host_str() else {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    };
    if !matches!(url.scheme(), "http" | "https") {
        return Err(EngineError::new(ErrorCode::BrainFailed, "invalid base URL"));
    }
    if url.scheme() == "http" && !is_local_host(host) {
        return Err(EngineError::new(
            ErrorCode::BrainFailed,
            "insecure base URL",
        ));
    }
    Ok(url)
}

pub(crate) fn is_local_host(host: &str) -> bool {
    matches!(
        host.to_ascii_lowercase().as_str(),
        "localhost" | "127.0.0.1" | "::1" | "[::1]"
    )
}

/// A required cloud field, trimmed. The message names the field but never a
/// value, so it is safe for logs.
pub(crate) fn required_field(value: Option<&str>, what: &str) -> Result<String, EngineError> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, format!("missing {what}")))
}

/// Percent-encodes one URL path segment (RFC 3986 unreserved characters stay).
pub(crate) fn encode_segment(segment: &str) -> String {
    let mut out = String::with_capacity(segment.len());
    for byte in segment.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// Header values (keys and tokens) must be one line.
pub(crate) fn check_header_value(value: &str) -> Result<(), EngineError> {
    if crate::engine::stream::header_value_is_safe(value) {
        Ok(())
    } else {
        Err(EngineError::new(ErrorCode::BrainFailed, "invalid API key"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(kind: BrainKind, base: Option<&str>, model: &str) -> BrainConfig {
        BrainConfig {
            kind,
            base_url: base.map(str::to_owned),
            model: model.into(),
            api_key: Some("sk-secret".into()),
            ..BrainConfig::default()
        }
    }

    #[test]
    fn defaults_and_custom_bases_are_normalised() {
        let openai = config(BrainKind::OpenaiCompatible, None, "m");
        assert_eq!(
            openai_base(&openai).expect("base"),
            "https://api.openai.com/v1"
        );
        let local = config(
            BrainKind::OpenaiCompatible,
            Some("http://localhost:11434/v1/"),
            "m",
        );
        assert_eq!(
            openai_base(&local).expect("base"),
            "http://localhost:11434/v1"
        );
        let anthropic = config(BrainKind::Anthropic, None, "m");
        assert_eq!(
            anthropic_root(&anthropic).expect("root"),
            "https://api.anthropic.com/v1"
        );
        let with_v1 = config(BrainKind::Anthropic, Some("https://proxy.test/v1"), "m");
        assert_eq!(
            anthropic_root(&with_v1).expect("root"),
            "https://proxy.test/v1"
        );
        let without_v1 = config(BrainKind::Anthropic, Some("https://proxy.test/"), "m");
        assert_eq!(
            anthropic_root(&without_v1).expect("root"),
            "https://proxy.test/v1"
        );
    }

    #[test]
    fn bad_configs_are_rejected_with_safe_messages() {
        let wrong = config(BrainKind::Anthropic, None, "m");
        assert!(validate_common(&wrong, BrainKind::OpenaiCompatible).is_err());
        let empty = config(BrainKind::OpenaiCompatible, None, " ");
        assert!(validate_common(&empty, BrainKind::OpenaiCompatible).is_err());
        let bad_url = config(BrainKind::OpenaiCompatible, Some("ftp://example.test"), "m");
        let err = openai_base(&bad_url).expect_err("bad url");
        assert!(!err.message.contains("sk-secret"));
        let no_key = BrainConfig {
            kind: BrainKind::Anthropic,
            base_url: None,
            model: "m".into(),
            api_key: None,
            ..BrainConfig::default()
        };
        assert!(api_key(&no_key).is_err());
    }
}
