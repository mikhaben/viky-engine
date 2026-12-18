use crate::failure::{Failure, code};
use crate::json::Json;
use crate::redact::redact_message;
use crate::retry::{AttemptFailure, Replay};
use crate::text::clusters;

const SNIPPET_CHARACTERS: usize = 300;
const MAX_UTF8_BYTES: usize = 4;
const QUOTA_MARKERS: [&str; 6] = [
    "insufficient_quota",
    "quota_exceeded",
    "credit_balance",
    "spend_limit",
    "billing_hard_limit",
    "exceeded your current quota",
];
const MONTHS: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];

#[derive(Debug, Clone, PartialEq)]
pub struct HttpResponse {
    pub status: u16,
    pub retry_after: Option<String>,
    pub received_at_unix_seconds: f64,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AttemptOutcome {
    Response(HttpResponse),
    Accepted { body: Vec<u8> },
    Refused(Failure),
    NotSent { detail: String },
    ConnectionLost { detail: String },
    TimedOut,
    Cancelled,
    NotHttp,
}

impl AttemptOutcome {
    pub(crate) fn into_body(
        self,
        endpoint: &str,
        upload_bytes: u64,
    ) -> Result<Vec<u8>, AttemptFailure> {
        let failure = match self {
            AttemptOutcome::Response(response) if (200..300).contains(&response.status) => {
                return Ok(response.body);
            }
            AttemptOutcome::Response(response) => {
                return Err(rejected(&response, endpoint, upload_bytes));
            }
            AttemptOutcome::Accepted { body } => return Ok(body),
            AttemptOutcome::Refused(failure) => {
                return Err(AttemptFailure::from_reported_failure(failure));
            }
            AttemptOutcome::NotSent { detail } => {
                return Err(AttemptFailure {
                    failure: Failure::new(
                        code::NETWORK,
                        format!("the request could not be sent to {endpoint}"),
                    )
                    .with_underlying(Some(redact_message(&detail))),
                    replay: Replay::Permitted,
                });
            }
            AttemptOutcome::ConnectionLost { detail } => Failure::new(
                code::NETWORK,
                format!("the request to {endpoint} failed before a response arrived"),
            )
            .with_underlying(Some(redact_message(&detail))),
            AttemptOutcome::TimedOut => Failure::new(
                code::TIMEOUT,
                format!("{endpoint} did not answer in time — check the connection and try again"),
            ),
            AttemptOutcome::Cancelled => Failure::unexpected_cancellation(endpoint),
            AttemptOutcome::NotHttp => Failure::new(
                code::BAD_RESPONSE,
                format!("{endpoint} answered with a non-HTTP response"),
            ),
        };
        Err(AttemptFailure::final_attempt(failure))
    }
}

pub fn upload_timeout_seconds(upload_bytes: u64) -> u64 {
    (45 + upload_bytes / 100_000).min(300)
}

fn rejected(response: &HttpResponse, endpoint: &str, upload_bytes: u64) -> AttemptFailure {
    let status = response.status;
    let provider_message = provider_error_message(&response.body)
        .map(|message| redact_message(&message))
        .or_else(|| snippet(&response.body))
        .filter(|message| !message.is_empty());
    let mut message = match provider_message {
        Some(message) if !(300..400).contains(&status) => message,
        _ => status_message(status, endpoint, upload_bytes),
    };
    let retry_after = response.retry_after.as_deref();
    if status == 429
        && let Some(seconds) = retry_after.and_then(|value| value.trim().parse::<i64>().ok())
    {
        message.push_str(&format!(" (retry in {seconds}s)"));
    }
    AttemptFailure::from_reported_failure(Failure {
        code: format!("http-{status}").into(),
        message,
        underlying: snippet(&response.body),
        retry_after_seconds: retry_after
            .and_then(|value| parse_retry_after(value, response.received_at_unix_seconds)),
        retryable: Some(is_transient(status, &response.body)),
    })
}

fn status_message(status: u16, endpoint: &str, upload_bytes: u64) -> String {
    match status {
        status if (300..400).contains(&status) => format!(
            "{endpoint} redirected the upload (HTTP {status}); the redirect was not followed"
        ),
        401 | 403 => format!("{endpoint} rejected the API key (HTTP {status})"),
        413 => format!(
            "{endpoint} rejected a {upload_bytes}-byte upload as too large (HTTP 413) — \
             its own ceiling is lower than the one this adapter enforces"
        ),
        415 => {
            format!("{endpoint} does not decode the container this upload was sent in (HTTP 415)")
        }
        429 => "rate limited — try again shortly".to_owned(),
        500..600 => format!("{endpoint} is having trouble (HTTP {status})"),
        _ => format!("{endpoint} answered HTTP {status}"),
    }
}

fn is_transient(status: u16, body: &[u8]) -> bool {
    match status {
        429 => {
            let text = String::from_utf8_lossy(body).to_lowercase();
            !QUOTA_MARKERS.iter().any(|marker| text.contains(marker))
        }
        408 | 498 | 500..600 => true,
        _ => false,
    }
}

fn provider_error_message(body: &[u8]) -> Option<String> {
    let root = Json::parse(body)?;
    let nested = root.get("error").and_then(|error| error.get("message"));
    if let Some(message) = nested
        .and_then(Json::as_str)
        .or_else(|| root.get("message").and_then(Json::as_str))
    {
        return Some(message.to_owned());
    }
    if let Some(Json::Array(details)) = root.get("detail") {
        let parts: Vec<String> = details.iter().filter_map(validation_message).collect();
        if !parts.is_empty() {
            return Some(parts.join("; "));
        }
    }
    root.get("error").and_then(Json::as_str).map(str::to_owned)
}

fn validation_message(detail: &Json) -> Option<String> {
    let message = detail.get("msg")?.as_str()?;
    let field = match detail.get("loc") {
        Some(Json::Array(location)) => location.last(),
        _ => None,
    };
    Some(match field {
        Some(Json::Text(name)) => format!("{name}: {message}"),
        Some(Json::Number(index)) => format!("{index}: {message}"),
        _ => message.to_owned(),
    })
}

pub(crate) fn snippet(body: &[u8]) -> Option<String> {
    let byte_limit = SNIPPET_CHARACTERS * MAX_UTF8_BYTES;
    let head = String::from_utf8_lossy(&body[..body.len().min(byte_limit)]);
    let text = head.trim_end_matches('\u{fffd}').trim();
    let characters = clusters(text);
    let kept: String = characters
        .iter()
        .take(SNIPPET_CHARACTERS)
        .copied()
        .collect();
    let truncated = body.len() > byte_limit || characters.len() > SNIPPET_CHARACTERS;
    let redacted = redact_message(&kept);
    if redacted.is_empty() {
        return None;
    }
    Some(if truncated {
        redacted + "…"
    } else {
        redacted
    })
}

pub fn parse_retry_after(header: &str, received_at_unix_seconds: f64) -> Option<f64> {
    let value = header.trim();
    if value.is_empty() {
        return None;
    }
    if value
        .bytes()
        .all(|byte| byte.is_ascii_digit() || byte == b'.')
    {
        return value.parse::<f64>().ok().filter(|wait| wait.is_finite());
    }
    let wait = http_date_unix_seconds(value)? - received_at_unix_seconds;
    wait.is_finite().then(|| wait.max(0.0))
}

fn http_date_unix_seconds(value: &str) -> Option<f64> {
    let (_, date) = value.split_once(", ")?;
    let fields: Vec<&str> = date.split_ascii_whitespace().collect();
    let [day, month, year, time, "GMT" | "UTC"] = fields.as_slice() else {
        return None;
    };
    let day = day
        .parse::<i64>()
        .ok()
        .filter(|day| (1..=31).contains(day))?;
    let month = MONTHS.iter().position(|name| name == month)? as i64 + 1;
    let year = year
        .parse::<i64>()
        .ok()
        .filter(|year| (1970..=9999).contains(year))?;
    let clock: Vec<i64> = time
        .split(':')
        .map(|field| field.parse::<i64>().ok())
        .collect::<Option<Vec<i64>>>()?;
    let [hour @ 0..24, minute @ 0..60, second @ 0..=60] = clock.as_slice() else {
        return None;
    };
    let days = days_since_unix_epoch(year, month, day);
    Some((days * 86_400 + hour * 3_600 + minute * 60 + second) as f64)
}

fn days_since_unix_epoch(year: i64, month: i64, day: i64) -> i64 {
    let leap_days_before = |year: i64| year / 4 - year / 100 + year / 400;
    let is_leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let month_lengths = [
        31,
        28 + i64::from(is_leap),
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    let years = (year - 1970) * 365 + leap_days_before(year - 1) - leap_days_before(1969);
    let months: i64 = month_lengths.iter().take(month as usize - 1).sum();
    years + months + day - 1
}
