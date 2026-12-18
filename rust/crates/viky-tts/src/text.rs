const ZERO_WIDTH_JOINER: char = '\u{200d}';

const EXTENDERS: &[(char, char)] = &[
    ('\u{0300}', '\u{036f}'),
    ('\u{0483}', '\u{0489}'),
    ('\u{0591}', '\u{05bd}'),
    ('\u{05bf}', '\u{05bf}'),
    ('\u{05c1}', '\u{05c2}'),
    ('\u{05c4}', '\u{05c5}'),
    ('\u{05c7}', '\u{05c7}'),
    ('\u{0610}', '\u{061a}'),
    ('\u{064b}', '\u{065f}'),
    ('\u{0670}', '\u{0670}'),
    ('\u{06d6}', '\u{06dc}'),
    ('\u{06df}', '\u{06e4}'),
    ('\u{06e7}', '\u{06e8}'),
    ('\u{06ea}', '\u{06ed}'),
    ('\u{0e31}', '\u{0e31}'),
    ('\u{0e34}', '\u{0e3a}'),
    ('\u{0e47}', '\u{0e4e}'),
    ('\u{1ab0}', '\u{1aff}'),
    ('\u{1dc0}', '\u{1dff}'),
    ('\u{200c}', '\u{200d}'),
    ('\u{20d0}', '\u{20ff}'),
    ('\u{3099}', '\u{309a}'),
    ('\u{fe00}', '\u{fe0f}'),
    ('\u{fe20}', '\u{fe2f}'),
    ('\u{1f3fb}', '\u{1f3ff}'),
    ('\u{e0020}', '\u{e007f}'),
    ('\u{e0100}', '\u{e01ef}'),
];

pub(crate) fn trimmed(text: Option<&str>) -> Option<&str> {
    text.map(str::trim).filter(|text| !text.is_empty())
}

pub(crate) fn character_count(text: &str) -> usize {
    let mut count = 0;
    let mut previous = None;
    let mut flag_is_open = false;
    for character in text.chars() {
        let completes_flag = flag_is_open && is_regional_indicator(character);
        if !completes_flag && !previous.is_some_and(|before| continues(before, character)) {
            count += 1;
        }
        flag_is_open = is_regional_indicator(character) && !completes_flag;
        previous = Some(character);
    }
    count
}

fn continues(before: char, character: char) -> bool {
    (before == '\r' && character == '\n')
        || (before == ZERO_WIDTH_JOINER && !character.is_alphanumeric())
        || extends(character)
}

fn extends(character: char) -> bool {
    !character.is_ascii()
        && (is_indic_mark(character)
            || EXTENDERS
                .iter()
                .any(|(first, last)| (*first..=*last).contains(&character)))
}

fn is_indic_mark(character: char) -> bool {
    let code = u32::from(character);
    (0x0900..0x0d80).contains(&code)
        && matches!(
            code % 0x80,
            0x00..=0x03 | 0x3c | 0x3e..=0x4d | 0x55..=0x57 | 0x62..=0x63
        )
}

fn is_regional_indicator(character: char) -> bool {
    ('\u{1f1e6}'..='\u{1f1ff}').contains(&character)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_visible_character_counts_once_however_it_is_encoded() {
        let cases = [
            ("", 0),
            ("abc", 3),
            ("e\u{301}a", 2),
            ("\r\n", 1),
            ("👨‍👩‍👧‍👦", 1),
            ("👍🏽", 1),
            ("🇺🇦🇵🇱", 2),
            ("नि", 1),
        ];
        for (text, expected) in cases {
            assert_eq!(character_count(text), expected, "{text:?}");
        }
    }

    #[test]
    fn blank_text_is_absent() {
        assert_eq!(trimmed(Some(" \n\t")), None);
        assert_eq!(trimmed(Some(" eve ")), Some("eve"));
        assert_eq!(trimmed(None), None);
    }
}
