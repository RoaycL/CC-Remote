use super::{account_events, device_http, device_metadata, power_wake, sessions, wallpaper};

pub(crate) fn submit(key: &str, raw: &str) -> bool {
    match key {
        "md-native-account-events" => account_events::subscribe(),
        "md-native-account-events-bump" => account_events::bump(raw),
        "md-native-remote-session-ended" => sessions::report_ended(raw),
        _ => {
            let Some((event, id)) = key.split_once(':') else {
                return false;
            };
            let handler = match event {
                device_metadata::EVENT => device_metadata::submit,
                wallpaper::EVENT => wallpaper::submit,
                sessions::EVENT => sessions::submit,
                power_wake::EVENT => power_wake::submit,
                _ => return false,
            };
            if let Ok(id) = id.parse() {
                handler(id, raw);
            }
        }
    }
    true
}

pub(crate) fn control(key: &str) -> Option<String> {
    match key {
        "md-native-device-services-available" => return Some("Y".to_owned()),
        "md-native-device-services-scope" => return Some(device_http::current_scope()),
        "md-native-device-services-api-scope" => return Some(device_http::current_api_scope()),
        _ => {}
    }
    let (event, input) = key.split_once(':')?;
    match event {
        "md-native-remote-sessions-watch" => sessions::set_watch(input),
        "md-native-power-wake-cancel" => power_wake::cancel(input),
        power_wake::EVENT => {
            if let Some((id, raw)) = input.split_once(':') {
                if let Ok(id) = id.parse() {
                    power_wake::submit(id, raw);
                }
            }
        }
        "md-native-wallpaper" => {} // Session image loads must use the asynchronous FFI worker.
        _ => return None,
    }
    Some(String::new())
}
