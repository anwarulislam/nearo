//! Interpret mirrored phone notifications for native and web presentation.
use crate::protocol::flag;
use serde_json::{json, Value};

const KEYWORDS: &[&str] = &[
    "code",
    "otp",
    "verification",
    "verify",
    "passcode",
    "password",
    "pin",
    "one-time",
    "one time",
    "2fa",
    "two-factor",
    "authentication",
    "security",
    "login",
    "log in",
    "log-in",
    "sign in",
    "sign-in",
    "signin",
    "confirm",
];

pub fn one_time_code(text: &str) -> Option<String> {
    // Byte offsets coincide with character order. Keep every position in the
    // original text by folding only ASCII, as the keywords themselves are ASCII.
    let lower = text.to_ascii_lowercase();
    let mut keywords: Vec<_> = KEYWORDS
        .iter()
        .flat_map(|word| lower.match_indices(word).map(|(i, _)| i))
        .collect();
    if keywords.is_empty() {
        return None;
    }
    keywords.sort_unstable();
    let mut chars = text.char_indices().peekable();
    let mut best: Option<(usize, usize, String)> = None;
    while let Some((start, ch)) = chars.next() {
        if !is_digit(ch) {
            continue;
        }
        while chars.next_if(|(_, c)| is_digit(*c)).is_some() {}
        let end = chars.peek().map_or(text.len(), |(i, _)| *i);
        let digits = &text[start..end];
        let prefix = &text[..start];
        let suffix = &text[end..];
        let previous = prefix.chars().next_back();
        let count = digits.chars().count();
        let (code, position) = if count == 3 && !previous.is_some_and(|c| ".,:/".contains(c)) {
            let Some(tail) = suffix.strip_prefix([' ', '-']) else {
                continue;
            };
            let tail_end = tail.find(|c| !is_digit(c)).unwrap_or(tail.len());
            if tail[..tail_end].chars().count() != 3 || !valid_end(&tail[tail_end..]) {
                continue;
            }
            (format!("{}{}", digits, &tail[..tail_end]), start)
        } else if (4..=8).contains(&count) {
            let before_dash = prefix.strip_suffix('-').unwrap_or("");
            let letters = before_dash
                .chars()
                .rev()
                .take_while(char::is_ascii_uppercase)
                .count();
            let tagged = (1..=3).contains(&letters)
                && !before_dash[..before_dash.len() - letters]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c.is_alphanumeric() || c == '_')
                && !suffix
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_alphanumeric() || c == '_');
            if tagged {
                (digits.to_owned(), start - letters - 1)
            } else {
                if previous.is_some_and(|c| ".,:/-".contains(c)) || !valid_end(suffix) {
                    continue;
                }
                if count == 4
                    && digits
                        .parse::<u32>()
                        .is_ok_and(|n| (1950..=2099).contains(&n))
                {
                    continue;
                }
                let short: String = prefix
                    .chars()
                    .rev()
                    .take(5)
                    .collect::<Vec<_>>()
                    .into_iter()
                    .rev()
                    .collect();
                let short = short.trim().to_ascii_lowercase();
                if ["rs", "rs.", "inr", "₹", "$", "usd", "eur", "€", "£", "gbp"]
                    .iter()
                    .any(|c| short.ends_with(c))
                {
                    continue;
                }
                (digits.to_owned(), start)
            }
        } else {
            continue;
        };
        let at = keywords.partition_point(|p| *p < position);
        let distance = keywords
            .get(at)
            .into_iter()
            .chain(at.checked_sub(1).map(|i| &keywords[i]))
            .map(|p| p.abs_diff(position))
            .min()
            .unwrap();
        if best
            .as_ref()
            .is_none_or(|(d, p, _)| (distance, position) < (*d, *p))
        {
            best = Some((distance, position, code));
        }
    }
    best.map(|(_, _, digits)| digits)
}

fn is_digit(c: char) -> bool {
    c.is_numeric()
}
fn valid_end(tail: &str) -> bool {
    let mut chars = tail.chars();
    match chars.next() {
        Some(':' | '/' | '%') => false,
        Some('.' | ',') => !chars.next().is_some_and(is_digit),
        _ => true,
    }
}

pub fn notice(body: &Value, now: f64) -> Option<Value> {
    let id = body["id"].as_str()?;
    let title = body["title"].as_str().unwrap_or("");
    let text = body["text"]
        .as_str()
        .or(body["ticker"].as_str())
        .unwrap_or("");
    let reply = body["requestReplyId"].as_str().filter(|s| !s.is_empty());
    let date = body["time"]
        .as_i64()
        .filter(|t| *t > 0)
        .map_or(now, |ms| ms as f64 / 1000.);
    Some(json!({
        "id":id, "app":body["appName"].as_str().unwrap_or("Notification"), "title":title, "body":text,
        "date":date, "reply":reply.is_some(), "replyId":reply, "code":one_time_code(&format!("{title}\n{text}")),
        "silent":flag(&body["silent"]), "cancel":flag(&body["isCancel"]),
        "dismiss":body.get("isClearable").is_none_or(flag),
    }))
}
