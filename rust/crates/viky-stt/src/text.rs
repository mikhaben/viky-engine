const ZERO_WIDTH_JOINER: char = '\u{200d}';

const CLUSTER_EXTENDERS: &[(char, char)] = &[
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
    ('\u{0711}', '\u{0711}'),
    ('\u{0730}', '\u{074a}'),
    ('\u{0900}', '\u{0903}'),
    ('\u{093a}', '\u{093c}'),
    ('\u{093e}', '\u{094f}'),
    ('\u{0951}', '\u{0957}'),
    ('\u{0962}', '\u{0963}'),
    ('\u{0981}', '\u{0983}'),
    ('\u{09bc}', '\u{09bc}'),
    ('\u{09be}', '\u{09cd}'),
    ('\u{09d7}', '\u{09d7}'),
    ('\u{0a01}', '\u{0a03}'),
    ('\u{0a3c}', '\u{0a51}'),
    ('\u{0a70}', '\u{0a71}'),
    ('\u{0a81}', '\u{0a83}'),
    ('\u{0abc}', '\u{0abc}'),
    ('\u{0abe}', '\u{0acd}'),
    ('\u{0b01}', '\u{0b03}'),
    ('\u{0b3c}', '\u{0b3c}'),
    ('\u{0b3e}', '\u{0b57}'),
    ('\u{0b82}', '\u{0b82}'),
    ('\u{0bbe}', '\u{0bcd}'),
    ('\u{0c00}', '\u{0c04}'),
    ('\u{0c3c}', '\u{0c3c}'),
    ('\u{0c3e}', '\u{0c56}'),
    ('\u{0c81}', '\u{0c83}'),
    ('\u{0cbc}', '\u{0cbc}'),
    ('\u{0cbe}', '\u{0cd6}'),
    ('\u{0d00}', '\u{0d03}'),
    ('\u{0d3b}', '\u{0d3c}'),
    ('\u{0d3e}', '\u{0d4d}'),
    ('\u{0d57}', '\u{0d57}'),
    ('\u{0e31}', '\u{0e31}'),
    ('\u{0e34}', '\u{0e3a}'),
    ('\u{0e47}', '\u{0e4e}'),
    ('\u{0eb1}', '\u{0eb1}'),
    ('\u{0eb4}', '\u{0ebc}'),
    ('\u{0ec8}', '\u{0ece}'),
    ('\u{1ab0}', '\u{1aff}'),
    ('\u{1dc0}', '\u{1dff}'),
    ('\u{200c}', '\u{200d}'),
    ('\u{20d0}', '\u{20f0}'),
    ('\u{302a}', '\u{302f}'),
    ('\u{3099}', '\u{309a}'),
    ('\u{fe00}', '\u{fe0f}'),
    ('\u{fe20}', '\u{fe2f}'),
    ('\u{1f3fb}', '\u{1f3ff}'),
    ('\u{e0100}', '\u{e01ef}'),
];

pub(crate) fn clusters(text: &str) -> Vec<&str> {
    let mut starts = Vec::new();
    let mut previous: Option<char> = None;
    for (index, character) in text.char_indices() {
        if !previous.is_some_and(|before| joins_cluster(before, character)) {
            starts.push(index);
        }
        previous = Some(character);
    }
    starts
        .iter()
        .enumerate()
        .map(|(position, &start)| {
            let end = starts.get(position + 1).copied().unwrap_or(text.len());
            &text[start..end]
        })
        .collect()
}

fn joins_cluster(before: char, character: char) -> bool {
    extends_cluster(character)
        || (before == ZERO_WIDTH_JOINER && !character.is_alphabetic())
        || (before == '\r' && character == '\n')
}

fn extends_cluster(character: char) -> bool {
    !character.is_ascii()
        && CLUSTER_EXTENDERS
            .iter()
            .any(|&(first, last)| (first..=last).contains(&character))
}

pub(crate) fn cluster_count(text: &str) -> usize {
    clusters(text).len()
}

pub(crate) fn lowercased(text: &str) -> String {
    text.chars().flat_map(char::to_lowercase).collect()
}

pub(crate) fn is_word_cluster(cluster: &str) -> bool {
    cluster.chars().next().is_some_and(|first| {
        first.is_alphabetic() || first.is_numeric() || first == '\'' || first == '\u{2019}'
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_combining_mark_stays_with_its_letter() {
        assert_eq!(clusters("e\u{301}a"), ["e\u{301}", "a"]);
        assert_eq!(clusters("👩\u{200d}💻!"), ["👩\u{200d}💻", "!"]);
    }
}
