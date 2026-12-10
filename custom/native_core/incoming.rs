use super::Status;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    count: i64,
    expanded: bool,
    windows: bool,
    busy: bool,
    notice: Option<String>,
    sessions: Option<Vec<Session>>,
    labels: Labels,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Session {
    id: i32,
    peer_id: String,
    name: String,
    kind: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Labels {
    title: String,
    subtitle: String,
    tooltip: String,
    collapse: String,
    disconnect_all: String,
    heading: String,
    remote: String,
    disconnect: String,
    count_only: String,
    trailing: String,
    duration: String,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Action {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<i32>,
}

#[derive(Deserialize)]
pub(super) struct Clock {
    elapsed: i64,
    rows: Vec<i64>,
}

impl Context {
    fn count(&self) -> i64 {
        self.sessions
            .as_ref()
            .map_or(self.count, |rows| rows.len() as i64)
    }

    pub(super) fn is_covering(&self) -> bool {
        self.expanded && self.count() > 0
    }

    pub(super) fn snapshot(&self) -> Value {
        let count = self.count();
        let labels = &self.labels;
        let subtitle = labels.subtitle.replace("{0}", &count.to_string());
        let banner = (count > 0 && (!self.expanded || self.windows)).then(
            || json!({"title": labels.title, "subtitle": subtitle, "tooltip": labels.tooltip}),
        );
        let full = (count > 0 && self.expanded).then(|| {
            let mut page = json!({
                "kind": "incoming",
                "subtitle": subtitle,
                "collapse": labels.collapse,
                "busy": self.busy,
                "heading": labels.heading,
            });
            if let Some(notice) = &self.notice {
                page["notice"] = json!(notice);
            }
            page["sessions"] = if let Some(rows) = &self.sessions {
                page["disconnectAll"] = json!(labels.disconnect_all);
                Value::Array(rows.iter().map(|row| {
                    let web = row.peer_id.starts_with("web-");
                    let blank = row.name.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}').is_empty();
                    json!({
                        "id": row.id,
                        "symbol": if web { "globe" } else { "desktopcomputer" },
                        "title": if blank { &row.peer_id } else { &row.name },
                        "kind": if row.kind == "remote" { &labels.remote } else { &row.kind },
                        "disconnect": labels.disconnect,
                    })
                }).collect())
            } else {
                json!([{
                    "id": -1,
                    "symbol": "desktopcomputer",
                    "title": labels.count_only.replace("{0}", &count.to_string()),
                    "kind": labels.remote,
                    "trailing": labels.trailing,
                }])
            };
            page
        });
        json!({"banner": banner, "full": full})
    }

    pub(super) fn accepts(&self, action: &Action) -> bool {
        if self.count() <= 0 {
            return false;
        }
        match (action.id.as_str(), action.value) {
            ("banner", None) => !self.expanded || self.windows,
            ("collapse", None) => self.expanded,
            ("disconnectAll", None) => self.expanded && !self.busy && self.sessions.is_some(),
            ("disconnect", Some(id)) => {
                self.expanded
                    && !self.busy
                    && self
                        .sessions
                        .as_ref()
                        .is_some_and(|rows| rows.iter().any(|row| row.id == id))
            }
            _ => false,
        }
    }

    pub(super) fn timers(&self, clock: Clock) -> Result<Value, Status> {
        if !self.expanded || self.count() <= 0 {
            return Err(Status::Stale);
        }
        let title = format!("{} {}", self.labels.title, format_duration(clock.elapsed));
        let duration = |seconds| {
            self.labels
                .duration
                .replace("{0}", &format_duration(seconds))
        };
        let mut durations = Map::new();
        match &self.sessions {
            Some(rows) if rows.len() == clock.rows.len() => {
                for (row, seconds) in rows.iter().zip(clock.rows) {
                    durations.insert(row.id.to_string(), json!(duration(seconds)));
                }
            }
            None if clock.rows.is_empty() => {
                durations.insert("-1".to_owned(), json!(duration(clock.elapsed)));
            }
            _ => return Err(Status::Invalid),
        }
        Ok(json!({"title": title, "durations": durations}))
    }
}

fn format_duration(total: i64) -> String {
    let hours = total / 3600;
    let minutes = total.rem_euclid(3600) / 60;
    let seconds = total.rem_euclid(60);
    format!("{hours:02}:{minutes:02}:{seconds:02}")
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Status};
    use serde_json::{json, Value};

    #[test]
    fn incoming_surfaces_match_dart_and_validate_actions_and_timers() {
        let fixture: Value = serde_json::from_str(include_str!("incoming_fixtures.json")).unwrap();
        let mut controller = Controller::default();
        for case in fixture.as_array().unwrap() {
            let request = case["context"].clone();
            let revision = request["revision"].clone();
            let snapshot = controller
                .event(serde_json::from_value(request).unwrap())
                .unwrap();
            assert_eq!(snapshot["payload"], case["dart"]);
            for action in case["actions"].as_array().unwrap() {
                let event = json!({"op": "incoming_activate", "revision": revision, "payload": action["payload"]});
                let reply = controller
                    .event(serde_json::from_value(event).unwrap())
                    .unwrap();
                assert_eq!(reply["payload"], action["reply"]);
            }
            if let Some(timers) = case.get("timers") {
                let event = json!({"op": "incoming_timers", "revision": revision, "payload": timers["clock"]});
                let reply = controller
                    .event(serde_json::from_value(event).unwrap())
                    .unwrap();
                assert_eq!(reply["payload"], timers["dart"]);
            }
        }
        let stale = json!({"op": "incoming_activate", "revision": 4,
            "payload": {"id": "disconnect", "value": 20}});
        assert_eq!(
            controller.event(serde_json::from_value(stale).unwrap()),
            Err(Status::Stale)
        );
    }
}
