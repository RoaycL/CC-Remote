use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
pub(super) struct Context {
    locked: bool,
    busy: bool,
    failed: bool,
    title: String,
    desc: String,
    unlock: String,
    error: String,
}

impl Context {
    pub(super) fn bootstrap(
        busy: bool,
        failed: bool,
        title: String,
        desc: String,
        unlock: String,
        error: String,
    ) -> Value {
        let mut snapshot = Self {
            locked: true,
            busy,
            failed,
            title,
            desc,
            unlock,
            error,
        }
        .snapshot();
        snapshot["full"].take()
    }

    pub(super) fn snapshot(&self) -> Value {
        let full = self.locked.then(|| {
            let mut full = json!({
                "kind": "lock",
                "symbol": "lock.fill",
                "title": self.title,
                "desc": self.desc,
                "unlock": self.unlock,
                "busy": self.busy,
            });
            if self.failed {
                full["error"] = json!(self.error);
            }
            full
        });
        json!({"full": full})
    }

    pub(super) fn accepts(&self, id: &str) -> bool {
        self.locked && !self.busy && id == "unlock"
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Status};
    use serde_json::{json, Value};

    #[test]
    fn lock_cover_matches_dart_and_only_accepts_unlock_while_idle_and_locked() {
        let fixture: Value =
            serde_json::from_str(include_str!("lock_cover_fixtures.json")).unwrap();
        let mut controller = Controller::default();
        for case in fixture.as_array().unwrap() {
            let request = case["context"].clone();
            let revision = request["revision"].clone();
            let reply = controller.event(serde_json::from_value(request).unwrap());
            assert_eq!(reply.unwrap()["payload"], case["dart"]);
            let event = json!({"op": "lock_cover_activate", "revision": revision, "payload": {"id": "unlock"}});
            let reply = controller
                .event(serde_json::from_value(event).unwrap())
                .unwrap();
            let expected = if case["actionable"] == true {
                json!({"id": "unlock"})
            } else {
                json!({"rejected": true})
            };
            assert_eq!(reply["payload"], expected);
        }
        let stale =
            json!({"op": "lock_cover_activate", "revision": 1, "payload": {"id": "unlock"}});
        assert_eq!(
            controller.event(serde_json::from_value(stale).unwrap()),
            Err(Status::Stale)
        );
    }
}
