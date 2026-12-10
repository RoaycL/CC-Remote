use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Context {
    id: String,
    method: Method,
    service_stopped: bool,
    service_requested: Option<bool>,
    setup: Setup,
    device: DeviceLabels,
    partner: PartnerLabels,
}

#[derive(Clone, Copy, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Method {
    Temporary,
    Permanent,
    Both,
}

impl Method {
    fn index(self) -> usize {
        match self {
            Self::Temporary => 0,
            Self::Permanent => 1,
            Self::Both => 2,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Setup {
    other: Vec<SetupRow>,
    screen_recording: Option<SetupLabels>,
    accessibility: Option<SetupLabels>,
    input_monitoring: Option<SetupLabels>,
    install_service: Option<SetupLabels>,
}

#[derive(Deserialize, Serialize)]
struct SetupRow {
    symbol: String,
    #[serde(flatten)]
    labels: SetupLabels,
}

#[derive(Deserialize, Serialize)]
struct SetupLabels {
    title: String,
    body: String,
    action: String,
}

impl Setup {
    fn project(self) -> Vec<SetupRow> {
        let mut rows = self.other;
        rows.extend(
            [
                self.screen_recording,
                self.accessibility,
                self.input_monitoring,
                self.install_service,
            ]
            .into_iter()
            .flatten()
            .map(|labels| SetupRow {
                symbol: "exclamationmark.triangle.fill".to_owned(),
                labels,
            }),
        );
        rows
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceLabels {
    title: String,
    allow: String,
    id_label: String,
    method_label: String,
    methods: [String; 3],
    show: String,
    hide: String,
    code_settings: String,
    refresh: String,
    share: String,
    change: String,
    copy_id: String,
    temporary_caption: String,
    permanent_caption: String,
}

#[derive(Deserialize, Serialize)]
struct PartnerLabels {
    title: String,
    subtitle: String,
    label: String,
    placeholder: String,
    connect: String,
}

pub(super) struct Actions {
    setup_count: usize,
    service: bool,
    service_pending: bool,
    shows_temp: bool,
}

impl Context {
    pub(super) fn project(self) -> (Actions, Value) {
        let shows_temp = self.method != Method::Permanent;
        let service = self.service_requested.unwrap_or(!self.service_stopped);
        let setup = self.setup.project();
        let d = self.device;
        let selected = self.method.index();
        let methods: Vec<_> = d
            .methods
            .iter()
            .enumerate()
            .map(|(i, label)| json!({"t": "item", "id": i, "label": label, "checked": i == selected}))
            .collect();
        let caption = if shows_temp {
            d.temporary_caption
        } else {
            d.permanent_caption
        };
        let actions = Actions {
            setup_count: setup.len(),
            service,
            service_pending: self.service_requested.is_some(),
            shows_temp,
        };
        // The hosts bind the live code at paint time. It must stay out of this
        // reply and the revisioned state used for action validation.
        let page = json!({
            "kind": "assist",
            "setup": setup,
            "device": {
                "title": d.title, "allow": d.allow, "service": service,
                "idLabel": d.id_label, "id": self.id,
                "methodLabel": d.method_label, "method": d.methods[selected], "methods": methods,
                "temp": shows_temp, "show": d.show, "hide": d.hide,
                "codeSettings": d.code_settings,
                "codeMenu": [{"t": "item", "id": 0, "label": d.refresh, "symbol": "arrow.clockwise"}],
                "share": d.share, "change": d.change, "copyId": d.copy_id, "caption": caption,
            },
            "partner": self.partner,
        });
        (actions, page)
    }
}

#[derive(Deserialize, Serialize)]
pub(super) struct Action {
    id: String,
    #[serde(default, skip_serializing_if = "Value::is_null")]
    value: Value,
}

impl Action {
    pub(super) fn is_connect(&self) -> bool {
        self.id == "connect"
    }
}

impl Actions {
    pub(super) fn accepts(&self, action: &Action) -> bool {
        match (action.id.as_str(), &action.value) {
            ("setup", value) => value.as_u64().is_some_and(|i| i < self.setup_count as u64),
            ("connect", Value::String(id)) => !id.trim().is_empty(),
            ("service", Value::Bool(on)) => !self.service_pending && *on != self.service,
            ("method", value) => value.as_u64().is_some_and(|i| i < 3),
            ("codeMenu", value) => self.shows_temp && value.as_u64() == Some(0),
            ("share" | "toggleCode", Value::Null) => self.shows_temp,
            ("change" | "copyId", Value::Null) => !self.shows_temp,
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Controller, Status};
    use serde_json::{json, Value};

    fn context(method: &str, requested: Option<bool>) -> Value {
        json!({
            "id": "123 456 789",
            "method": method,
            "serviceStopped": true,
            "serviceRequested": requested,
            "setup": {
                "other": [],
                "accessibility": {"title": "Accessibility", "body": "Control input", "action": "Open Settings"},
                "screenRecording": {"title": "Screen Recording", "body": "Share the screen", "action": "Open Settings"},
            },
            "device": {
                "title": "This device", "allow": "Allow remote assistance", "idLabel": "Device ID",
                "methodLabel": "Verification method:", "methods": ["Temporary", "Permanent", "Both"],
                "show": "Show", "hide": "Hide", "codeSettings": "Code settings",
                "refresh": "Refresh", "share": "Share", "change": "Change", "copyId": "Copy ID",
                "temporaryCaption": "Refreshes automatically", "permanentCaption": "Use your own code",
            },
            "partner": {
                "title": "Connect to a partner", "subtitle": "Enter the partner ID", "label": "Partner ID",
                "placeholder": "Enter device ID", "connect": "Connect",
            },
        })
    }

    fn send(
        core: &mut Controller,
        op: &str,
        revision: u64,
        payload: Value,
    ) -> Result<Value, Status> {
        core.event(
            serde_json::from_value(json!({"op": op, "revision": revision, "payload": payload}))
                .unwrap(),
        )
    }

    #[test]
    fn projects_modes_and_setup_in_display_order() {
        let mut core = Controller::default();
        for (index, (mode, label, temp, caption)) in [
            ("temporary", "Temporary", true, "Refreshes automatically"),
            ("permanent", "Permanent", false, "Use your own code"),
            ("both", "Both", true, "Refreshes automatically"),
        ]
        .into_iter()
        .enumerate()
        {
            let input = context(mode, Some(true));
            let page = &send(
                &mut core,
                "assist_page_context",
                index as u64 + 1,
                input.clone(),
            )
            .unwrap()["payload"];
            let device = &page["device"];
            assert_eq!(page["kind"], "assist");
            assert_eq!(page["setup"][0]["title"], "Screen Recording");
            assert_eq!(page["setup"][1]["title"], "Accessibility");
            assert_eq!(page["partner"], input["partner"]);
            assert_eq!(device["id"], input["id"]);
            assert_eq!(device["service"], true);
            assert_eq!(device["temp"], temp);
            assert_eq!(device["method"], label);
            assert_eq!(device["caption"], caption);
            assert_eq!(device["methods"][index]["checked"], true);
            assert!(device.get("code").is_none());
        }
    }

    #[test]
    fn actions_match_the_displayed_revision_and_controls() {
        let mut core = Controller::default();
        let project = |core: &mut Controller, rev, method, requested| {
            send(core, "assist_page_context", rev, context(method, requested)).unwrap();
        };
        let activate = |core: &mut Controller, rev, id, value: Value| {
            let mut action = json!({"id": id});
            if !value.is_null() {
                action["value"] = value;
            }
            send(core, "assist_page_activate", rev, action)
        };
        let rejected = json!({"rejected": true});

        project(&mut core, 7, "both", None);
        for (id, value) in [
            ("setup", json!(1)),
            ("service", json!(true)),
            ("method", json!(1)),
            ("codeMenu", json!(0)),
            ("toggleCode", Value::Null),
            ("share", Value::Null),
            ("connect", json!("test-peer@127.0.0.1:21116/r")),
        ] {
            assert_eq!(
                activate(&mut core, 7, id, value).unwrap()["payload"]["id"],
                id
            );
        }
        for (id, value) in [
            ("setup", json!(2)),
            ("service", json!("true")),
            ("method", json!(-1)),
            ("codeMenu", json!(1)),
            ("copyId", Value::Null),
            ("connect", json!("  ")),
        ] {
            assert_eq!(
                activate(&mut core, 7, id, value).unwrap()["payload"],
                rejected
            );
        }

        project(&mut core, 8, "permanent", Some(true));
        assert_eq!(
            activate(&mut core, 7, "setup", json!(0)),
            Err(Status::Stale)
        );
        for (id, value) in [
            ("service", json!(false)),
            ("codeMenu", json!(0)),
            ("share", Value::Null),
        ] {
            assert_eq!(
                activate(&mut core, 8, id, value).unwrap()["payload"],
                rejected
            );
        }
        assert_eq!(
            activate(&mut core, 8, "change", Value::Null).unwrap()["payload"]["id"],
            "change"
        );
    }
}
