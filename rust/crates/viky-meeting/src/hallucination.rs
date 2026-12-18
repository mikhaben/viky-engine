pub const ENERGY_FLOOR: f64 = 0.006;

const PHRASES: &[&str] = &[
    "you",
    "okay",
    "thank you for watching",
    "thanks for watching",
    "subscribe",
    "ты",
    "вы",
    "окей",
    "хорошо",
    "спасибо за просмотр",
    "подпишись",
    "подпишитесь",
    "подписывайтесь",
    "ти",
    "ви",
    "гаразд",
    "добре",
    "дякую за перегляд",
    "підпишись",
    "підпишіться",
    "підписуйтесь",
];

pub(crate) fn is_silence_filler(text: &str, mean_absolute: f64) -> bool {
    if mean_absolute >= ENERGY_FLOOR {
        return false;
    }
    let lowered = text.to_lowercase();
    let phrase = lowered.trim().trim_matches(is_punctuation).trim();
    PHRASES.contains(&phrase)
}

fn is_punctuation(character: char) -> bool {
    matches!(
        character,
        '!' | '"' | '#' | '%' | '&' | '\'' | '(' | ')' | '*' | ',' | '-' | '.' | '/' | ':' | ';'
            | '?' | '@' | '[' | '\\' | ']' | '_' | '{' | '}' | '¡' | '§' | '«' | '¶' | '·' | '»' | '¿'
            | '\u{2010}'..='\u{2027}'
            | '\u{2030}'..='\u{205E}'
            | '\u{3001}'..='\u{3003}'
            | '\u{3008}'..='\u{3011}'
            | '\u{FF01}'
            | '\u{FF0C}'
            | '\u{FF0E}'
            | '\u{FF1F}'
    )
}
