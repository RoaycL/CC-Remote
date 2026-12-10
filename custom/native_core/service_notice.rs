use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    needed: bool,
    dismissed: bool,
    busy: bool,
    title: String,
    body: String,
    reload: String,
    reloading: String,
    later: String,
}

impl Context {
    fn visible(&self) -> bool {
        self.needed && !self.dismissed
    }

    pub(super) fn snapshot(&self) -> Value {
        let notice = self.visible().then(|| {
            json!({
                "title": self.title,
                "body": self.body,
                "reload": if self.busy { &self.reloading } else { &self.reload },
                "later": self.later,
                "busy": self.busy,
            })
        });
        json!({"notice": notice})
    }

    pub(super) fn accepts(&self, id: &str) -> bool {
        self.visible() && !self.busy && matches!(id, "reload" | "later")
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Status};
    use serde_json::{json, Value};

    #[test]
    fn service_notice_matches_dart_and_only_enables_idle_visible_actions() {
        let fixture: Value =
            serde_json::from_str(include_str!("service_notice_fixtures.json")).unwrap();
        let mut controller = Controller::default();
        for case in fixture.as_array().unwrap() {
            let request = case["context"].clone();
            let revision = request["revision"].clone();
            let reply = controller.event(serde_json::from_value(request).unwrap());
            assert_eq!(reply.unwrap()["payload"], case["dart"]);
            for id in ["later", "reload"] {
                let action = json!({
                    "op": "service_notice_activate", "revision": revision, "payload": {"id": id}
                });
                let reply = controller.event(serde_json::from_value(action).unwrap());
                let expected = if case["actionable"] == true {
                    json!({"id": id})
                } else {
                    json!({"rejected": true})
                };
                assert_eq!(reply.unwrap()["payload"], expected);
            }
        }
        let stale =
            json!({"op": "service_notice_activate", "revision": 1, "payload": {"id": "later"}});
        assert_eq!(
            controller.event(serde_json::from_value(stale).unwrap()),
            Err(Status::Stale)
        );
    }
}
