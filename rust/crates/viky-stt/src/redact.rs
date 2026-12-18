const MASK: &str = "***";
const SECRET_LABELS: [&str; 4] = ["authorization", "xi-api-key", "x-api-key", "x-goog-api-key"];
const AUTHORIZATION_SCHEMES: [&str; 2] = ["bearer", "basic"];
const BARE_KEYS: [(&str, usize); 4] = [("sk-", 6), ("gsk_", 20), ("xai-", 20), ("aiza", 20)];

pub(crate) fn redact_message(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut at = 0;
    let mut previous: Option<char> = None;
    while let Some(character) = raw[at..].chars().next() {
        let rest = &raw[at..];
        let starts_word = !previous.is_some_and(|before| before.is_alphanumeric() || before == '_');
        if let Some((label, secret)) = labelled_secret(rest) {
            out.push_str(&rest[..label]);
            out.push_str(MASK);
            at += label + secret;
            previous = Some('*');
        } else if starts_word && let Some(secret) = bare_key(rest) {
            out.push_str(MASK);
            at += secret;
            previous = Some('*');
        } else {
            out.push(character);
            at += character.len_utf8();
            previous = Some(character);
        }
    }
    out
}

fn labelled_secret(text: &str) -> Option<(usize, usize)> {
    let mut value = SECRET_LABELS
        .iter()
        .find_map(|label| strip_prefix_ignoring_case(text, label))?;
    value = value.strip_prefix('"').unwrap_or(value).trim_start();
    value = value.strip_prefix([':', '='])?.trim_start();
    value = value.strip_prefix('"').unwrap_or(value);
    for scheme in AUTHORIZATION_SCHEMES {
        if let Some(after) = strip_prefix_ignoring_case(value, scheme)
            && after.starts_with(char::is_whitespace)
        {
            value = after.trim_start();
            break;
        }
    }
    let secret = leading_bytes(value, |byte| {
        byte.is_ascii_alphanumeric() || b"._~+/=%-".contains(&byte)
    });
    (secret > 0).then_some((text.len() - value.len(), secret))
}

fn bare_key(text: &str) -> Option<usize> {
    BARE_KEYS.iter().find_map(|(prefix, minimum)| {
        let body = strip_prefix_ignoring_case(text, prefix)?;
        let length = leading_bytes(body, |byte| {
            byte.is_ascii_alphanumeric() || b"._-".contains(&byte)
        });
        (length >= *minimum).then_some(prefix.len() + length)
    })
}

fn leading_bytes(text: &str, accepts: impl Fn(u8) -> bool) -> usize {
    text.bytes().take_while(|byte| accepts(*byte)).count()
}

fn strip_prefix_ignoring_case<'a>(text: &'a str, prefix: &str) -> Option<&'a str> {
    let head = text.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix)
        .then(|| &text[prefix.len()..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_echoed_credential_never_survives() {
        assert_eq!(
            redact_message("Incorrect API key provided: sk-fake-0123456789."),
            "Incorrect API key provided: ***"
        );
        assert_eq!(
            redact_message(r#"{"Authorization": "Bearer fake%20value"} denied"#),
            r#"{"Authorization": "Bearer ***"} denied"#
        );
        assert_eq!(
            redact_message("authorization: Basic ZmFrZQ== xi-api-key=fake"),
            "authorization: Basic *** xi-api-key=***"
        );
    }

    #[test]
    fn ordinary_words_are_left_alone() {
        let message = "the task-oriented xai model, gsk, and sk-a are fine";
        assert_eq!(redact_message(message), message);
    }
}
