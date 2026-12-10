use super::{locale::Locale, Context, Selection};
use serde_json::{json, Value};

pub(crate) fn encode_launch_query(value: &str) -> String {
    url::form_urlencoded::byte_serialize(value.as_bytes()).collect()
}

pub(super) fn shell(locale: Locale) -> Value {
    let tr = |source| locale.translate(source, &[]);
    let assist = Context {
        locale,
        selected: Selection::Assist,
        open: true,
    };
    let mut section = assist.section();
    if let Some(items) = section["items"].as_array_mut() {
        items.truncate(1);
    }
    json!({
        "on": true,
        "hideFlutter": true,
        "appName": tr("CC远程"),
        "sections": [section],
        "bar": {"title": tr("开始协助")},
        "tools": [{
            "id": "bootstrapHome",
            "symbol": "rectangle.on.rectangle",
            "tooltip": tr("显示主界面"),
        }],
        "page": {
            "kind": "assist",
            "partnerOnly": true,
            "partner": {
                "title": tr("远控伙伴设备"),
                "subtitle": tr("输入对方的设备 ID，连接时再输入对方的验证码"),
                "label": tr("伙伴的设备 ID"),
                "placeholder": tr("请输入设备 ID"),
                "connect": tr("连接"),
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Case {
        locale: Locale,
        dart: Value,
    }

    #[test]
    fn startup_labels_match_dart_assist() {
        let cases: Vec<Case> =
            serde_json::from_str(include_str!("bootstrap_fixtures.json")).unwrap();
        for case in cases {
            let report = shell(case.locale);
            assert_eq!(
                json!([
                    report["appName"],
                    report["bar"]["title"],
                    report["sections"][0]["title"],
                    report["tools"][0]["tooltip"],
                    report["page"]["partner"],
                ]),
                case.dart
            );
        }
    }

    #[test]
    fn forwarded_launch_query_preserves_one_opaque_credential() {
        let password = " a+%&#?台 ";
        let query = format!("password={}", encode_launch_query(password));
        let values: Vec<_> = url::form_urlencoded::parse(query.as_bytes()).collect();
        assert_eq!(values, [("password".into(), password.into())]);
    }
}
