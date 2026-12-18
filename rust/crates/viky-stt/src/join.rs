#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum JoinStyle {
    #[default]
    SingleSpace,
    ScriptAware,
}

impl JoinStyle {
    pub fn join<'a>(self, pieces: impl IntoIterator<Item = &'a str>) -> String {
        let mut joined = String::new();
        for piece in pieces {
            self.append(&mut joined, piece);
        }
        joined
    }

    pub(crate) fn append(self, text: &mut String, piece: &str) {
        if piece.is_empty() {
            return;
        }
        if let (Some(before), Some(after)) = (text.chars().next_back(), piece.chars().next())
            && self.separates(before, after)
        {
            text.push(' ');
        }
        text.push_str(piece);
    }

    fn separates(self, before: char, after: char) -> bool {
        match self {
            JoinStyle::SingleSpace => true,
            JoinStyle::ScriptAware => {
                let punctuated = is_cjk_mark(before) || is_cjk_mark(after);
                let continuous = writes_without_spaces(before) && writes_without_spaces(after);
                !punctuated && !continuous
            }
        }
    }
}

fn is_cjk_mark(character: char) -> bool {
    matches!(
        character,
        '\u{3001}'..='\u{3003}'
            | '\u{3008}'..='\u{3011}'
            | '\u{3014}'..='\u{301f}'
            | '\u{ff01}'
            | '\u{ff08}'..='\u{ff09}'
            | '\u{ff0c}'
            | '\u{ff0e}'
            | '\u{ff1a}'..='\u{ff1b}'
            | '\u{ff1f}'
            | '\u{ff61}'..='\u{ff64}'
    )
}

fn writes_without_spaces(character: char) -> bool {
    matches!(
        character,
        '\u{3005}'..='\u{3007}'
            | '\u{3041}'..='\u{30ff}'
            | '\u{31f0}'..='\u{31ff}'
            | '\u{3400}'..='\u{4dbf}'
            | '\u{4e00}'..='\u{9fff}'
            | '\u{f900}'..='\u{faff}'
            | '\u{ff66}'..='\u{ff9f}'
            | '\u{20000}'..='\u{323af}'
    )
}
