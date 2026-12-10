use super::{Locale, Status};
use base::config::keys::{OPTION_ACCESS_TOKEN, OPTION_USER_INFO};
use hbb_common::{
    config::{self, LocalConfig},
    sha2::{Digest, Sha256},
};
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    login: String,
    profile: String,
    sign_out: String,
    avatar_key: Option<String>,
    avatar_digest: Option<String>,
    email_detail: Option<String>,
    initial: Option<String>,
}

#[derive(Deserialize)]
struct CurrentUser {
    name: Option<String>,
    display_name: Option<String>,
    avatar: Option<String>,
}

impl CurrentUser {
    fn read() -> Result<Option<Self>, Status> {
        LocalConfig::get_option_if_set(OPTION_USER_INFO, OPTION_ACCESS_TOKEN)
            .filter(|info| !info.is_empty())
            .map(|info| serde_json::from_str(&info).map_err(|_| Status::Invalid))
            .transpose()
    }
}

fn dart_trim(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

impl Context {
    pub(super) fn bootstrap_tool(locale: Locale) -> Result<Value, Status> {
        let label = |key| locale.translate(key, &[]).into_owned();
        Ok(Self {
            login: label("登录"),
            profile: label("个人中心"),
            sign_out: label("退出登录"),
            avatar_key: None,
            avatar_digest: None,
            email_detail: None,
            initial: None,
        }
        .snapshot()?["tool"]
            .take())
    }

    pub(super) fn snapshot(&self) -> Result<Value, Status> {
        let user = CurrentUser::read()?;
        self.project(user.as_ref(), config::is_disable_account())
    }

    fn project(&self, user: Option<&CurrentUser>, disabled: bool) -> Result<Value, Status> {
        let name = user.and_then(|u| u.name.as_deref()).unwrap_or_default();
        let display_name = user
            .and_then(|u| u.display_name.as_deref())
            .unwrap_or_default();
        let username = dart_trim(name);
        let nickname = dart_trim(display_name);
        let avatar = match (&self.avatar_key, &self.avatar_digest) {
            (None, None) => None,
            (Some(key), Some(digest)) if key.starts_with("avatar-") => {
                let data = user
                    .and_then(|u| u.avatar.as_deref())
                    .filter(|data| !name.is_empty() && !data.is_empty())
                    .ok_or(Status::Stale)?;
                if format!("{:x}", Sha256::digest(data)) != *digest {
                    return Err(Status::Stale);
                }
                Some(key)
            }
            _ => return Err(Status::Invalid),
        };
        let tool = if disabled {
            Value::Null
        } else if username.is_empty() {
            json!({
                "id": "login",
                "symbol": "person.crop.circle",
                "tooltip": self.login,
            })
        } else {
            let label = if nickname.is_empty() || nickname == username {
                username.to_owned()
            } else {
                format!("{nickname} (@{username})")
            };
            json!({
                "id": "account",
                "symbol": "person.crop.circle.fill",
                "tooltip": label,
                "avatar": avatar.map_or("", String::as_str),
                "menu": [
                    {"t": "item", "id": 0, "label": label, "enabled": false},
                    {"t": "sep"},
                    {"t": "item", "id": 1, "label": self.profile, "symbol": "person.crop.circle"},
                    {"t": "item", "id": 2, "label": self.sign_out,
                     "symbol": "rectangle.portrait.and.arrow.right"},
                ],
            })
        };
        let header = match (&self.email_detail, &self.initial) {
            (None, None) => None,
            (Some(detail), Some(initial)) if !name.is_empty() => {
                let label = if nickname.is_empty() {
                    name
                } else {
                    display_name
                };
                Some(json!({
                    "name": label,
                    "handle": format!("@{name} · {detail}"),
                    "initial": initial,
                }))
            }
            _ => return Err(Status::Stale),
        };
        Ok(json!({"id": "account", "tool": tool, "header": header, "avatar": avatar}))
    }
}

#[cfg(test)]
mod tests {
    use super::{Context, CurrentUser, Status};
    use serde_json::{json, Value};

    fn context() -> Context {
        serde_json::from_value(json!({
            "login": "Sign in",
            "profile": "Profile",
            "signOut": "Sign out",
        }))
        .unwrap()
    }

    #[test]
    fn login_and_disabled_tools_match_dart() {
        let context = context();
        assert_eq!(
            context.project(None, false).unwrap(),
            json!({"id": "account", "tool": {
                "id": "login",
                "symbol": "person.crop.circle",
                "tooltip": "Sign in",
            }, "header": null, "avatar": null})
        );
        assert_eq!(
            context.project(None, true).unwrap(),
            json!({"id": "account", "tool": null, "header": null, "avatar": null})
        );
    }

    #[test]
    fn profile_header_and_menu_match_dart() {
        let mut context = context();
        context.initial = Some("E\u{301}".to_owned());
        let user: CurrentUser = serde_json::from_value(json!({
            "name": "sample",
            "display_name": "  e\u{301}xample  ",
        }))
        .unwrap();
        for detail in ["Loading…", "No email set", "", "sample@example.invalid"] {
            context.email_detail = Some(detail.to_owned());
            let snapshot = context.project(Some(&user), false).unwrap();
            assert_eq!(
                snapshot,
                json!({
                    "id": "account",
                    "tool": {
                        "id": "account",
                        "symbol": "person.crop.circle.fill",
                        "tooltip": "e\u{301}xample (@sample)",
                        "avatar": "",
                        "menu": [
                            {"t": "item", "id": 0, "label": "e\u{301}xample (@sample)", "enabled": false},
                            {"t": "sep"},
                            {"t": "item", "id": 1, "label": "Profile", "symbol": "person.crop.circle"},
                            {"t": "item", "id": 2, "label": "Sign out",
                             "symbol": "rectangle.portrait.and.arrow.right"},
                        ],
                    },
                    "header": {
                        "name": "  e\u{301}xample  ",
                        "handle": format!("@sample · {detail}"),
                        "initial": "E\u{301}",
                    },
                    "avatar": null,
                })
            );
        }
        let old_profile = serde_json::from_value(json!({"name": "sample"})).unwrap();
        context.initial = Some("S".to_owned());
        let snapshot = context.project(Some(&old_profile), false).unwrap();
        assert_eq!(snapshot["tool"]["tooltip"], "sample");
        assert_eq!(snapshot["header"]["name"], "sample");
        assert_eq!(snapshot["header"]["initial"], "S");
    }

    #[test]
    fn avatar_reference_tracks_the_current_profile() {
        let mut context = context();
        let avatar = concat!(
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1Pe",
            "AAAADElEQVR4nGMwjXgPAAJCAX2nQRxAAAAAAElFTkSuQmCC"
        );
        let user = serde_json::from_value(json!({"name": "sample", "avatar": avatar})).unwrap();
        let other = serde_json::from_value(json!({"name": "sample", "avatar": ""})).unwrap();
        assert_eq!(
            context.project(Some(&user), false).unwrap()["avatar"],
            Value::Null
        );

        context.avatar_key = Some("avatar-1".to_owned());
        context.avatar_digest =
            Some("c63a09d224ba76cd414b0256ab5a7d8607e0e9f181d7412371e5bc1a45f11c34".to_owned());
        assert_eq!(
            context.project(Some(&user), false).unwrap()["avatar"],
            "avatar-1"
        );
        assert_eq!(
            context.project(Some(&user), false).unwrap()["tool"]["avatar"],
            "avatar-1"
        );
        assert_eq!(context.project(Some(&other), false), Err(Status::Stale));
        assert_eq!(context.project(None, false), Err(Status::Stale));
    }
}
