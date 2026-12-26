//! Cloud speech providers: OpenAI-compatible transcription and synthesis.
//! Audio, text and keys stay in memory; every failure is a safe
//! [`ProviderError`] with a code and, when the provider answered, its HTTP
//! status.

use crate::engine::EngineError;
use crate::engine::config::{is_local_host, secure_url};
use crate::engine::http::{ByteStream, HttpRequest, ReqwestTransport, Transport};
use crate::engine::models::provider_error;
use crate::protocol::{
    ErrorCode, Outbound, ProviderError, ProviderErrorCode, SPEECH_MAX_AUDIO_BYTES,
    SPEECH_MAX_AUDIO_SECONDS, SPEECH_MAX_OUTPUT_BYTES, SPEECH_MAX_RATE, SPEECH_MAX_TEXT_CHARS,
    SPEECH_MIN_RATE, SpeechKind, SpeechProvider, base64_decoded_len,
};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use futures_util::StreamExt;
use serde_json::{Value, json};
use std::time::Duration;

/// OpenAI's `pcm` response format is 24 kHz, 16-bit mono.
pub const SPEECH_OUTPUT_RATE: u32 = 24_000;

const DEFAULT_BASE: &str = "https://api.openai.com/v1";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_TRANSCRIPT_BODY: usize = 4 * 1024 * 1024;
const MULTIPART_BOUNDARY: &str = "----flash-speech-boundary-6a1f0c93";

/// One cloud speech request, run off the core thread.
pub enum SpeechJob {
    Transcribe {
        id: String,
        provider: SpeechProvider,
        pcm16: String,
        rate: u32,
        language: Option<String>,
    },
    Synthesize {
        id: String,
        provider: SpeechProvider,
        text: String,
        voice: Option<String>,
    },
}

/// Checks `speech.transcribe` before any network work. A configured provider
/// still needs a valid rate, whole 16-bit samples and audio inside the limits.
pub fn validate_transcribe(
    provider: Option<&SpeechProvider>,
    pcm16: &str,
    rate: u32,
) -> Result<(), ProviderError> {
    if provider.is_none() {
        return Err(ProviderError::new(ProviderErrorCode::NoProvider));
    }
    let bytes = base64_decoded_len(pcm16);
    if !(SPEECH_MIN_RATE..=SPEECH_MAX_RATE).contains(&rate)
        || bytes == 0
        || !bytes.is_multiple_of(2)
    {
        return Err(ProviderError::new(ProviderErrorCode::BadRequest));
    }
    if bytes > SPEECH_MAX_AUDIO_BYTES
        || bytes > rate as usize * 2 * SPEECH_MAX_AUDIO_SECONDS as usize
    {
        return Err(ProviderError::new(ProviderErrorCode::TooLarge));
    }
    Ok(())
}

/// Checks `speech.synthesize` before any network work.
pub fn validate_synthesize(
    provider: Option<&SpeechProvider>,
    text: &str,
    voice: Option<&str>,
) -> Result<(), ProviderError> {
    let Some(provider) = provider else {
        return Err(ProviderError::new(ProviderErrorCode::NoProvider));
    };
    if text.trim().is_empty() {
        return Err(ProviderError::new(ProviderErrorCode::BadRequest));
    }
    if text.chars().count() > SPEECH_MAX_TEXT_CHARS {
        return Err(ProviderError::new(ProviderErrorCode::TooLarge));
    }
    if provider
        .model
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .is_empty()
    {
        return Err(ProviderError::new(ProviderErrorCode::BadRequest));
    }
    if effective_voice(provider, voice).is_none() {
        return Err(ProviderError::new(ProviderErrorCode::BadRequest));
    }
    Ok(())
}

fn effective_voice<'a>(provider: &'a SpeechProvider, voice: Option<&'a str>) -> Option<&'a str> {
    voice
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .or_else(|| {
            provider
                .voice
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty())
        })
}

/// Runs one speech job on a worker thread and returns its `Outbound` reply.
pub fn run(job: SpeechJob) -> Outbound {
    match job {
        SpeechJob::Transcribe {
            id,
            provider,
            pcm16,
            rate,
            language,
        } => match transcribe(&provider, &pcm16, rate, language.as_deref()) {
            Ok(text) => Outbound::SpeechTranscript {
                id,
                ok: true,
                text,
                error: None,
            },
            Err(error) => Outbound::SpeechTranscript {
                id,
                ok: false,
                text: String::new(),
                error: Some(error),
            },
        },
        SpeechJob::Synthesize {
            id,
            provider,
            text,
            voice,
        } => match synthesize(&provider, &text, voice.as_deref()) {
            Ok((pcm16, rate)) => Outbound::SpeechAudio {
                id,
                ok: true,
                pcm16,
                rate,
                error: None,
            },
            Err(error) => Outbound::SpeechAudio {
                id,
                ok: false,
                pcm16: String::new(),
                rate: 0,
                error: Some(error),
            },
        },
    }
}

/// Blocking transcription for a worker thread. Never call it on the core
/// thread: `flash_core_send` must not wait on the network.
pub fn transcribe(
    provider: &SpeechProvider,
    pcm16: &str,
    rate: u32,
    language: Option<&str>,
) -> Result<String, ProviderError> {
    blocking(transcribe_with(
        provider,
        pcm16,
        rate,
        language,
        &ReqwestTransport::new(),
    ))
}

/// Blocking synthesis for a worker thread.
pub fn synthesize(
    provider: &SpeechProvider,
    text: &str,
    voice: Option<&str>,
) -> Result<(String, u32), ProviderError> {
    blocking(synthesize_with(
        provider,
        text,
        voice,
        &ReqwestTransport::new(),
    ))
}

fn blocking<F, T>(future: F) -> Result<T, ProviderError>
where
    F: std::future::Future<Output = Result<T, ProviderError>>,
{
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| ProviderError::new(ProviderErrorCode::Failed))?;
    runtime.block_on(future)
}

fn check_kind(provider: &SpeechProvider) -> Result<(), ProviderError> {
    match provider.kind {
        SpeechKind::OpenaiCompatible => Ok(()),
    }
}

fn endpoint(provider: &SpeechProvider, path: &str) -> Result<reqwest::Url, ProviderError> {
    let raw = provider
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(DEFAULT_BASE);
    secure_url(raw).map_err(engine_error)?;
    let base = raw.trim_end_matches('/');
    reqwest::Url::parse(&format!("{base}{path}"))
        .map_err(|_| ProviderError::new(ProviderErrorCode::InvalidUrl))
}

fn auth_header(
    provider: &SpeechProvider,
    url: &reqwest::Url,
) -> Result<Option<(String, String)>, ProviderError> {
    let key = provider
        .api_key
        .as_deref()
        .map(str::trim)
        .filter(|key| !key.is_empty());
    let Some(key) = key else {
        let local = url.host_str().is_some_and(is_local_host);
        return if local {
            Ok(None)
        } else {
            Err(ProviderError::new(ProviderErrorCode::MissingKey))
        };
    };
    if !crate::engine::stream::header_value_is_safe(key) {
        return Err(ProviderError::new(ProviderErrorCode::InvalidKey));
    }
    Ok(Some(("Authorization".to_owned(), format!("Bearer {key}"))))
}

fn engine_error(err: EngineError) -> ProviderError {
    provider_error(&err)
}

fn transport_error(err: EngineError) -> ProviderError {
    if err.code == ErrorCode::BrainTimeout || err.message == "request timed out" {
        ProviderError::new(ProviderErrorCode::Timeout)
    } else if err.message == "could not reach the provider" {
        ProviderError::new(ProviderErrorCode::Unreachable)
    } else {
        ProviderError::new(ProviderErrorCode::Failed)
    }
}

/// Wraps mono 16-bit PCM with a 44-byte RIFF/WAVE header.
pub fn wav(pcm: &[u8], rate: u32) -> Vec<u8> {
    let data_len = pcm.len() as u32;
    let mut out = Vec::with_capacity(44 + pcm.len());
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    out.extend_from_slice(pcm);
    out
}

fn multipart_transcription(
    wav_bytes: &[u8],
    model: &str,
    language: Option<&str>,
) -> (Vec<u8>, String) {
    let mut body = Vec::new();
    let mut field = |name: &str, value: &str| {
        body.extend_from_slice(format!("--{MULTIPART_BOUNDARY}\r\n").as_bytes());
        body.extend_from_slice(
            format!("Content-Disposition: form-data; name=\"{name}\"\r\n\r\n").as_bytes(),
        );
        body.extend_from_slice(value.as_bytes());
        body.extend_from_slice(b"\r\n");
    };
    field("model", model);
    field("response_format", "json");
    if let Some(language) = language.map(str::trim).filter(|value| !value.is_empty()) {
        field("language", language);
    }
    body.extend_from_slice(format!("--{MULTIPART_BOUNDARY}\r\n").as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n",
    );
    body.extend_from_slice(wav_bytes);
    body.extend_from_slice(b"\r\n");
    body.extend_from_slice(format!("--{MULTIPART_BOUNDARY}--\r\n").as_bytes());
    (
        body,
        format!("multipart/form-data; boundary={MULTIPART_BOUNDARY}"),
    )
}

fn transcription_request(
    provider: &SpeechProvider,
    pcm16: &str,
    rate: u32,
    language: Option<&str>,
) -> Result<HttpRequest, ProviderError> {
    check_kind(provider)?;
    validate_transcribe(Some(provider), pcm16, rate)?;
    let model = provider
        .model
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| ProviderError::new(ProviderErrorCode::BadRequest))?;
    let audio = BASE64
        .decode(pcm16.trim())
        .map_err(|_| ProviderError::new(ProviderErrorCode::BadRequest))?;
    let url = endpoint(provider, "/audio/transcriptions")?;
    let auth = auth_header(provider, &url)?;
    let (body, content_type) = multipart_transcription(&wav(&audio, rate), model, language);
    let mut headers = vec![
        ("Content-Type".to_owned(), content_type),
        ("Accept".to_owned(), "application/json".to_owned()),
    ];
    if let Some(auth) = auth {
        headers.push(auth);
    }
    Ok(HttpRequest {
        method: "POST",
        url: url.to_string(),
        headers,
        body: Some(body),
    })
}

fn synthesis_request(
    provider: &SpeechProvider,
    text: &str,
    voice: Option<&str>,
) -> Result<HttpRequest, ProviderError> {
    check_kind(provider)?;
    validate_synthesize(Some(provider), text, voice)?;
    let model = provider.model.as_deref().map(str::trim).unwrap_or("");
    let voice = effective_voice(provider, voice)
        .ok_or_else(|| ProviderError::new(ProviderErrorCode::BadRequest))?;
    let url = endpoint(provider, "/audio/speech")?;
    let auth = auth_header(provider, &url)?;
    let body = serde_json::to_vec(&json!({
        "model": model,
        "input": text,
        "voice": voice,
        "response_format": "pcm",
    }))
    .map_err(|_| ProviderError::new(ProviderErrorCode::Failed))?;
    let mut headers = vec![
        ("Content-Type".to_owned(), "application/json".to_owned()),
        ("Accept".to_owned(), "*/*".to_owned()),
    ];
    if let Some(auth) = auth {
        headers.push(auth);
    }
    Ok(HttpRequest {
        method: "POST",
        url: url.to_string(),
        headers,
        body: Some(body),
    })
}

/// Async transcription with an injected transport (tests use fixtures).
pub async fn transcribe_with(
    provider: &SpeechProvider,
    pcm16: &str,
    rate: u32,
    language: Option<&str>,
    transport: &dyn Transport,
) -> Result<String, ProviderError> {
    let request = transcription_request(provider, pcm16, rate, language)?;
    let timeout = REQUEST_TIMEOUT;
    tokio::time::timeout(timeout, async {
        let response = transport.send(request).await.map_err(transport_error)?;
        if !(200..300).contains(&response.status) {
            return Err(status_error(response.status));
        }
        let body = read_body(response.body, MAX_TRANSCRIPT_BODY).await?;
        parse_transcript(&body)
    })
    .await
    .map_err(|_| ProviderError::new(ProviderErrorCode::Timeout))?
}

/// Async synthesis with an injected transport.
pub async fn synthesize_with(
    provider: &SpeechProvider,
    text: &str,
    voice: Option<&str>,
    transport: &dyn Transport,
) -> Result<(String, u32), ProviderError> {
    let request = synthesis_request(provider, text, voice)?;
    let timeout = REQUEST_TIMEOUT;
    tokio::time::timeout(timeout, async {
        let response = transport.send(request).await.map_err(transport_error)?;
        if !(200..300).contains(&response.status) {
            return Err(status_error(response.status));
        }
        let body = read_body(response.body, SPEECH_MAX_OUTPUT_BYTES).await?;
        if body.is_empty() {
            return Err(ProviderError::new(ProviderErrorCode::BadResponse));
        }
        Ok((BASE64.encode(body), SPEECH_OUTPUT_RATE))
    })
    .await
    .map_err(|_| ProviderError::new(ProviderErrorCode::Timeout))?
}

fn status_error(status: u16) -> ProviderError {
    if matches!(status, 401 | 403) {
        ProviderError::status(ProviderErrorCode::Unauthorized, status)
    } else {
        ProviderError::status(ProviderErrorCode::ProviderError, status)
    }
}

async fn read_body(mut body: ByteStream, limit: usize) -> Result<Vec<u8>, ProviderError> {
    let mut bytes = Vec::new();
    loop {
        match body.next().await {
            None => return Ok(bytes),
            Some(Err(err)) => return Err(transport_error(err)),
            Some(Ok(chunk)) => {
                if bytes.len() + chunk.len() > limit {
                    return Err(ProviderError::new(ProviderErrorCode::TooLarge));
                }
                bytes.extend_from_slice(&chunk);
            }
        }
    }
}

/// Reads the transcription JSON: `{"text": "..."}`.
pub fn parse_transcript(body: &[u8]) -> Result<String, ProviderError> {
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| ProviderError::new(ProviderErrorCode::BadResponse))?;
    value
        .get("text")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| ProviderError::new(ProviderErrorCode::BadResponse))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::http::{HttpRequest, HttpResponse, ResponseFuture};
    use crate::protocol::SpeechKind;
    use std::collections::VecDeque;
    use std::sync::Mutex;

    enum Reply {
        Fixture { status: u16, chunks: Vec<Vec<u8>> },
        Failure(EngineError),
    }

    struct FakeTransport {
        replies: Mutex<VecDeque<Reply>>,
        requests: Mutex<Vec<HttpRequest>>,
    }

    impl FakeTransport {
        fn new(replies: Vec<Reply>) -> Self {
            FakeTransport {
                replies: Mutex::new(replies.into()),
                requests: Mutex::new(Vec::new()),
            }
        }

        fn requests(&self) -> Vec<HttpRequest> {
            self.requests.lock().expect("requests").clone()
        }
    }

    impl Transport for FakeTransport {
        fn send(&self, request: HttpRequest) -> ResponseFuture {
            self.requests.lock().expect("requests").push(request);
            let reply = self.replies.lock().expect("replies").pop_front();
            Box::pin(async move {
                match reply {
                    Some(Reply::Fixture { status, chunks }) => Ok(HttpResponse {
                        status,
                        body: Box::pin(futures_util::stream::iter(
                            chunks.into_iter().map(Ok).collect::<Vec<_>>(),
                        )),
                    }),
                    Some(Reply::Failure(err)) => Err(err),
                    None => Err(EngineError::new(
                        ErrorCode::BrainFailed,
                        "could not reach the provider",
                    )),
                }
            })
        }
    }

    fn provider() -> SpeechProvider {
        SpeechProvider {
            kind: SpeechKind::OpenaiCompatible,
            base_url: Some("https://speech.test/v1/".into()),
            model: Some("whisper-1".into()),
            voice: None,
            api_key: Some("sk-speech".into()),
        }
    }

    fn synthesis_provider() -> SpeechProvider {
        SpeechProvider {
            model: Some("tts-1".into()),
            voice: Some("alloy".into()),
            ..provider()
        }
    }

    fn ok(body: &str) -> Reply {
        Reply::Fixture {
            status: 200,
            chunks: vec![body.as_bytes().to_vec()],
        }
    }

    fn audio() -> String {
        BASE64.encode([1u8, 0, 2, 0])
    }

    #[test]
    fn wav_wraps_pcm_in_a_riff_header() {
        let bytes = wav(&[1, 0, 2, 0], 16_000);
        assert_eq!(bytes.len(), 48);
        assert_eq!(&bytes[0..4], b"RIFF");
        assert_eq!(
            u32::from_le_bytes(bytes[4..8].try_into().expect("size")),
            40
        );
        assert_eq!(&bytes[8..12], b"WAVE");
        assert_eq!(&bytes[12..16], b"fmt ");
        assert_eq!(
            u32::from_le_bytes(bytes[16..20].try_into().expect("fmt")),
            16
        );
        assert_eq!(
            u16::from_le_bytes(bytes[20..22].try_into().expect("pcm")),
            1
        );
        assert_eq!(u16::from_le_bytes(bytes[22..24].try_into().expect("ch")), 1);
        assert_eq!(
            u32::from_le_bytes(bytes[24..28].try_into().expect("rate")),
            16_000
        );
        assert_eq!(
            u32::from_le_bytes(bytes[28..32].try_into().expect("byte rate")),
            32_000
        );
        assert_eq!(&bytes[36..40], b"data");
        assert_eq!(
            u32::from_le_bytes(bytes[40..44].try_into().expect("len")),
            4
        );
        assert_eq!(&bytes[44..], &[1, 0, 2, 0]);
    }

    #[test]
    fn transcription_request_is_multipart_with_a_bearer_header() {
        let request =
            transcription_request(&provider(), &audio(), 16_000, Some("en")).expect("request");
        assert_eq!(request.url, "https://speech.test/v1/audio/transcriptions");
        assert_eq!(request.method, "POST");
        assert_eq!(request.header("Authorization"), Some("Bearer sk-speech"));
        let content_type = request.header("Content-Type").expect("content type");
        assert!(content_type.starts_with("multipart/form-data; boundary="));
        let body = request.body.as_ref().expect("body");
        let text = String::from_utf8_lossy(body);
        assert!(text.contains("name=\"model\"\r\n\r\nwhisper-1\r\n"));
        assert!(text.contains("name=\"response_format\"\r\n\r\njson\r\n"));
        assert!(text.contains("name=\"language\"\r\n\r\nen\r\n"));
        assert!(
            text.contains(
                "name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
            )
        );
        assert!(text.ends_with("--\r\n"));
        let printed = format!("{request:?}");
        assert!(!printed.contains("sk-speech"));
    }

    #[test]
    fn transcription_fixture_returns_the_text_and_safe_statuses() {
        let transport = FakeTransport::new(vec![
            Reply::Fixture {
                status: 200,
                chunks: vec![b"{\"text\":\"Op".to_vec(), b"en Notes.\"}".to_vec()],
            },
            Reply::Fixture {
                status: 401,
                chunks: vec![b"{\"error\":\"bad key sk-speech\"}".to_vec()],
            },
            Reply::Fixture {
                status: 503,
                chunks: vec![b"overloaded".to_vec()],
            },
            ok("not json"),
            Reply::Failure(EngineError::new(
                ErrorCode::BrainTimeout,
                "request timed out",
            )),
            Reply::Failure(EngineError::new(
                ErrorCode::BrainFailed,
                "could not reach the provider",
            )),
        ]);
        let text = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect("text");
        assert_eq!(text, "Open Notes.");

        let status = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect_err("401");
        assert_eq!(
            status,
            ProviderError::status(ProviderErrorCode::Unauthorized, 401)
        );
        assert!(!format!("{status:?}").contains("sk-speech"));

        let status = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect_err("503");
        assert_eq!(
            status,
            ProviderError::status(ProviderErrorCode::ProviderError, 503)
        );

        let bad = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect_err("json");
        assert_eq!(bad.code, ProviderErrorCode::BadResponse);

        let timeout = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect_err("timeout");
        assert_eq!(timeout.code, ProviderErrorCode::Timeout);

        let unreachable = transcribe_with(&provider(), &audio(), 16_000, None, &transport)
            .into_blocking()
            .expect_err("unreachable");
        assert_eq!(unreachable.code, ProviderErrorCode::Unreachable);

        let requests = transport.requests();
        assert_eq!(requests.len(), 6);
        let body = String::from_utf8_lossy(requests[0].body.as_ref().expect("body")).into_owned();
        assert!(body.contains("name=\"model\"\r\n\r\nwhisper-1"));
        assert!(!body.contains("name=\"language\""));
    }

    #[test]
    fn synthesis_request_and_fixture_return_pcm_at_24khz() {
        let transport = FakeTransport::new(vec![
            Reply::Fixture {
                status: 200,
                chunks: vec![vec![0, 1, 2, 3]],
            },
            Reply::Fixture {
                status: 200,
                chunks: vec![Vec::new()],
            },
            Reply::Fixture {
                status: 400,
                chunks: vec![b"bad".to_vec()],
            },
        ]);
        let (pcm16, rate) = synthesize_with(&synthesis_provider(), "Done.", None, &transport)
            .into_blocking()
            .expect("audio");
        assert_eq!(pcm16, BASE64.encode([0u8, 1, 2, 3]));
        assert_eq!(rate, SPEECH_OUTPUT_RATE);

        let empty = synthesize_with(&synthesis_provider(), "Done.", Some("nova"), &transport)
            .into_blocking()
            .expect_err("empty");
        assert_eq!(empty.code, ProviderErrorCode::BadResponse);

        let bad = synthesize_with(&synthesis_provider(), "Done.", None, &transport)
            .into_blocking()
            .expect_err("400");
        assert_eq!(
            bad,
            ProviderError::status(ProviderErrorCode::ProviderError, 400)
        );

        let requests = transport.requests();
        let request = &requests[0];
        assert_eq!(request.url, "https://speech.test/v1/audio/speech");
        assert_eq!(request.header("Authorization"), Some("Bearer sk-speech"));
        let body = request.json_body().expect("json");
        assert_eq!(
            body,
            json!({
                "model": "tts-1",
                "input": "Done.",
                "voice": "alloy",
                "response_format": "pcm",
            })
        );
        let override_request = &requests[1];
        assert_eq!(override_request.json_body().expect("json")["voice"], "nova");
    }

    #[test]
    fn oversized_and_invalid_speech_requests_fail_before_the_network() {
        let none = validate_transcribe(None, &audio(), 16_000).expect_err("none");
        assert_eq!(none.code, ProviderErrorCode::NoProvider);
        let provider = provider();
        for (pcm, rate) in [
            ("", 16_000),
            (&audio(), 4_000),
            (&audio(), 64_000),
            (&BASE64.encode([1u8, 2, 3]), 16_000),
            ("not base64!", 16_000),
        ] {
            assert_eq!(
                validate_transcribe(Some(&provider), pcm, rate)
                    .expect_err("bad request")
                    .code,
                ProviderErrorCode::BadRequest,
                "rate {rate}"
            );
        }
        let long_audio = "A".repeat(1_300_000);
        assert_eq!(
            validate_transcribe(Some(&provider), &long_audio, 8_000)
                .expect_err("too large")
                .code,
            ProviderErrorCode::TooLarge
        );

        let synth = synthesis_provider();
        assert_eq!(
            validate_synthesize(None, "Hi", None)
                .expect_err("none")
                .code,
            ProviderErrorCode::NoProvider
        );
        assert_eq!(
            validate_synthesize(Some(&synth), "  ", None)
                .expect_err("empty")
                .code,
            ProviderErrorCode::BadRequest
        );
        let long_text = "a".repeat(SPEECH_MAX_TEXT_CHARS + 1);
        assert_eq!(
            validate_synthesize(Some(&synth), &long_text, None)
                .expect_err("long")
                .code,
            ProviderErrorCode::TooLarge
        );
        let no_voice = SpeechProvider {
            voice: None,
            ..synth.clone()
        };
        assert_eq!(
            validate_synthesize(Some(&no_voice), "Hi", None)
                .expect_err("voice")
                .code,
            ProviderErrorCode::BadRequest
        );
        let no_model = SpeechProvider {
            model: None,
            ..synth.clone()
        };
        assert_eq!(
            validate_synthesize(Some(&no_model), "Hi", None)
                .expect_err("model")
                .code,
            ProviderErrorCode::BadRequest
        );
    }

    #[test]
    fn keys_and_urls_are_validated_without_echoing_them() {
        let no_key = SpeechProvider {
            api_key: None,
            ..provider()
        };
        let err = transcribe_with(&no_key, &audio(), 16_000, None, &FakeTransport::new(vec![]))
            .into_blocking()
            .expect_err("key");
        assert_eq!(err.code, ProviderErrorCode::MissingKey);

        let local = SpeechProvider {
            base_url: Some("http://localhost:11434/v1".into()),
            api_key: None,
            ..provider()
        };
        transcribe_with(
            &local,
            &audio(),
            16_000,
            None,
            &FakeTransport::new(vec![ok("{\"text\":\"hi\"}")]),
        )
        .into_blocking()
        .expect("local needs no key");

        let newline_key = SpeechProvider {
            api_key: Some("sk-speech\nX: y".into()),
            ..provider()
        };
        let err = transcribe_with(
            &newline_key,
            &audio(),
            16_000,
            None,
            &FakeTransport::new(vec![]),
        )
        .into_blocking()
        .expect_err("key");
        assert_eq!(err.code, ProviderErrorCode::InvalidKey);

        let insecure = SpeechProvider {
            base_url: Some("http://speech.test/v1".into()),
            ..provider()
        };
        let err = transcribe_with(
            &insecure,
            &audio(),
            16_000,
            None,
            &FakeTransport::new(vec![]),
        )
        .into_blocking()
        .expect_err("url");
        assert_eq!(err.code, ProviderErrorCode::InsecureUrl);

        let invalid = SpeechProvider {
            base_url: Some("not a url".into()),
            ..provider()
        };
        let err = transcribe_with(
            &invalid,
            &audio(),
            16_000,
            None,
            &FakeTransport::new(vec![]),
        )
        .into_blocking()
        .expect_err("url");
        assert_eq!(err.code, ProviderErrorCode::InvalidUrl);
    }

    #[test]
    fn run_builds_success_and_failure_replies() {
        let job = SpeechJob::Synthesize {
            id: "s1".into(),
            provider: synthesis_provider(),
            text: String::new(),
            voice: None,
        };
        assert_eq!(
            run(job),
            Outbound::SpeechAudio {
                id: "s1".into(),
                ok: false,
                pcm16: String::new(),
                rate: 0,
                error: Some(ProviderError::new(ProviderErrorCode::BadRequest)),
            }
        );
        let job = SpeechJob::Transcribe {
            id: "s2".into(),
            provider: provider(),
            pcm16: audio(),
            rate: 4_000,
            language: None,
        };
        assert_eq!(
            run(job),
            Outbound::SpeechTranscript {
                id: "s2".into(),
                ok: false,
                text: String::new(),
                error: Some(ProviderError::new(ProviderErrorCode::BadRequest)),
            }
        );
        let printed = format!("{:?}", synthesis_provider());
        assert!(!printed.contains("sk-speech"));
    }

    trait IntoBlocking: std::future::Future + Sized {
        fn into_blocking(self) -> Self::Output {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("runtime");
            runtime.block_on(self)
        }
    }

    impl<F: std::future::Future> IntoBlocking for F {}
}
