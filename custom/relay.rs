use base::config::keys::{OPTION_MD_RELAY_KEY, OPTION_RELAY_SERVER};
use hbb_common::{
    anyhow::Error,
    config::{Config, RELAY_PORT},
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum RelayFailure {
    Required,
    Unreachable,
    LoginRequired,
    AccountServiceUnavailable,
}

impl RelayFailure {
    pub(crate) fn code(self) -> &'static str {
        match self {
            Self::Required => "mydesk-relay-required",
            Self::Unreachable => "mydesk-relay-unreachable",
            Self::LoginRequired => crate::md_account_gate::LOGIN_REQUIRED,
            Self::AccountServiceUnavailable => crate::md_account_gate::UNAVAILABLE,
        }
    }

    pub(crate) fn from_code(code: &str) -> Option<Self> {
        [
            Self::Required,
            Self::Unreachable,
            Self::LoginRequired,
            Self::AccountServiceUnavailable,
        ]
        .into_iter()
        .find(|failure| failure.code() == code)
    }

    pub(crate) fn text(self) -> &'static str {
        match self {
            Self::Required => "Failed to make direct connection to remote desktop",
            Self::Unreachable => "Failed to connect via relay server",
            Self::LoginRequired => "Sign in to your CC remote account to use the ID server",
            Self::AccountServiceUnavailable => "Account verification service is unavailable",
        }
    }
}

impl std::fmt::Display for RelayFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.code())
    }
}

impl std::error::Error for RelayFailure {}

fn matches_configured_relay(configured: &str, relay: &str) -> bool {
    !configured.is_empty() && crate::check_port(configured, RELAY_PORT) == relay
}

pub(crate) fn public_id_server(host: &str) -> bool {
    let built_in = crate::md_account_gate::built_in_server();
    if built_in.is_empty() {
        return Config::get_option("mydesk-use-public-server") == "Y"
            && Config::get_option("custom-rendezvous-server").is_empty();
    }
    crate::md_account_gate::matches_endpoint(built_in, host)
}

/// Our own relay, built in from CI (`MYDESK_BUILTIN_RELAY` + `MYDESK_BUILTIN_RELAY_KEY`). A
/// device whose user set no relay falls back to it, so a failed punch (a controller behind a
/// proxy's TUN, say) relays instead of asking the user for a relay server, as UU does.
fn built_in() -> Option<(&'static str, &'static str)> {
    let server = option_env!("MYDESK_BUILTIN_RELAY").filter(|s| !s.is_empty())?;
    let key = option_env!("MYDESK_BUILTIN_RELAY_KEY").filter(|s| !s.is_empty())?;
    Some((server, key))
}

/// The relay this device offers and dials, with its key: the user's own, else the built-in one.
pub(crate) fn effective() -> (String, String) {
    let server = Config::get_option(OPTION_RELAY_SERVER);
    if !server.is_empty() {
        return (server, Config::get_option(OPTION_MD_RELAY_KEY));
    }
    built_in()
        .map(|(server, key)| (server.to_owned(), key.to_owned()))
        .unwrap_or_default()
}

pub(crate) fn missing_relay() -> Error {
    if effective().0.is_empty() {
        RelayFailure::Required.into()
    } else {
        Error::msg("Failed to negotiate the configured relay with the remote desktop")
    }
}

fn dial_failure(configured: &str, relay: &str) -> Option<RelayFailure> {
    if matches_configured_relay(configured, relay) {
        Some(RelayFailure::Unreachable)
    } else if configured.is_empty() {
        Some(RelayFailure::Unreachable)
    } else {
        None
    }
}

pub(crate) fn relay_dial_failed(relay: &str, source: Error) -> Error {
    match dial_failure(&effective().0, relay) {
        Some(failure) => source.context(failure),
        None => source.context("Failed to connect to relay server"),
    }
}

pub(crate) fn prefer_failure(first: Error, last: Error) -> Error {
    let first_code = first.downcast_ref::<RelayFailure>();
    let last_code = last.downcast_ref::<RelayFailure>();
    if first_code == Some(&RelayFailure::LoginRequired)
        || (first_code.is_some() && last_code.is_none())
        || (first_code == Some(&RelayFailure::Unreachable)
            && last_code == Some(&RelayFailure::Required))
    {
        first
    } else {
        last
    }
}

pub(crate) fn relay_key(relay: &str) -> Option<String> {
    let (server, key) = effective();
    (!key.is_empty() && matches_configured_relay(&server, relay)).then_some(key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relay_errors_survive_a_concurrent_punch_timeout() {
        for failure in [
            RelayFailure::Required,
            RelayFailure::Unreachable,
            RelayFailure::LoginRequired,
        ] {
            let err = prefer_failure(
                Error::msg("Connection refused").context(failure),
                Error::msg("Punch timed out"),
            );
            assert_eq!(RelayFailure::from_code(&err.to_string()), Some(failure));
        }
    }

    #[test]
    fn ordinary_connection_errors_are_not_relay_errors() {
        for text in [
            "Remote desktop is offline",
            "ID does not exist",
            "Wrong Password",
            "Failed to connect to rendezvous server",
        ] {
            let err = prefer_failure(Error::msg("Punch timed out"), Error::msg(text));
            assert_eq!(err.to_string(), text);
            assert_eq!(RelayFailure::from_code(&err.to_string()), None);
        }
    }

    #[test]
    fn failed_dials_distinguish_the_configured_relay_from_an_advertised_relay() {
        assert_eq!(
            dial_failure("relay.example", "relay.example:21117"),
            Some(RelayFailure::Unreachable),
        );
        assert_eq!(
            dial_failure("", "relay.example:21117"),
            Some(RelayFailure::Unreachable),
        );
        assert_eq!(dial_failure("relay.example", "relay.example:21118"), None);
        let failure = prefer_failure(
            RelayFailure::Unreachable.into(),
            RelayFailure::Required.into(),
        );
        assert_eq!(failure.to_string(), "mydesk-relay-unreachable");
    }
}
