#[derive(Debug, PartialEq, Eq)]
enum Action {
    Keep,
    Create,
    Destroy,
}

fn decide(setting_up: bool, has_remote: bool, owned: bool, usable_other: bool) -> Action {
    if owned && (!has_remote || usable_other) {
        Action::Destroy
    } else if setting_up && has_remote && !owned && !usable_other {
        Action::Create
    } else {
        Action::Keep
    }
}

#[cfg(test)]
mod tests {
    use super::{decide, Action};

    #[test]
    fn creates_only_during_headless_remote_setup() {
        assert_eq!(decide(true, true, false, false), Action::Create);
        assert_eq!(decide(false, true, false, false), Action::Keep);
        assert_eq!(decide(true, false, false, false), Action::Keep);
        assert_eq!(decide(true, true, false, true), Action::Keep);
    }

    #[test]
    fn shares_one_display_until_the_host_has_a_display_or_no_remotes() {
        assert_eq!(decide(true, true, true, false), Action::Keep);
        assert_eq!(decide(false, true, true, false), Action::Keep);
        assert_eq!(decide(false, false, true, false), Action::Destroy);
        assert_eq!(decide(false, true, true, true), Action::Destroy);
    }
}
