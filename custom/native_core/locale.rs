use serde::Deserialize;
use std::borrow::Cow;

include!("locale_catalog.rs");

#[derive(Clone, Copy, Deserialize)]
pub(super) enum Locale {
    #[serde(rename = "zhCN")]
    SimplifiedChinese,
    #[serde(rename = "zhTW")]
    TraditionalChinese,
    #[serde(rename = "en")]
    English,
}

impl Locale {
    pub(super) fn translate<'a>(self, source: &'a str, args: &[&str]) -> Cow<'a, str> {
        let table = match self {
            Self::SimplifiedChinese => &[][..],
            Self::TraditionalChinese => ZH_TW,
            Self::English => EN,
        };
        let text = table
            .binary_search_by_key(&source, |(key, _)| *key)
            .map_or(source, |index| table[index].1);
        if args.is_empty() {
            return Cow::Borrowed(text);
        }
        Cow::Owned(
            args.iter()
                .enumerate()
                .fold(text.to_owned(), |text, (i, arg)| {
                    text.replace(&format!("{{{i}}}"), arg)
                }),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::Locale;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Case {
        locale: Locale,
        source: String,
        args: Vec<String>,
        dart: String,
    }

    #[test]
    fn catalog_matches_dart() {
        let cases: Vec<Case> = serde_json::from_str(include_str!("locale_fixtures.json")).unwrap();
        for case in cases {
            let args: Vec<_> = case.args.iter().map(String::as_str).collect();
            assert_eq!(case.locale.translate(&case.source, &args), case.dart);
        }
    }
}
