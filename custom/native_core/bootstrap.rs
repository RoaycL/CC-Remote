use super::{locale::Locale, Context, Selection};
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Request {
    locale: Locale,
    windows: bool,
    incoming_only: bool,
    locked: bool,
    unlocking: bool,
    unlock_failed: bool,
    assist: Option<super::assist_page::Context>,
    assist_revision: u64,
}

impl Request {
    pub(super) fn project(self) -> Value {
        let tr = |source| self.locale.translate(source, &[]);
        if self.locked {
            let brand = tr("CC远程");
            let cover = super::lock_cover::Context::bootstrap(
                self.unlocking,
                self.unlock_failed,
                tr("已安全锁定").into_owned(),
                self.locale.translate(
                    "{0} 已锁定，解锁前无法在本机操作。远程连接服务仍在运行，不影响他人连接本机。",
                    &[brand.as_ref()],
                ).into_owned(),
                tr("解锁").into_owned(),
                tr("解锁未成功，请重试").into_owned(),
            );
            let key = if self.windows { "page" } else { "full" };
            let mut report = json!({
                "on": true,
                "hideFlutter": true,
                "appName": brand,
                "sections": [],
                "bar": {"minimize": tr("最小化"), "close": tr("关闭")},
                "tools": [],
            });
            report[key] = cover;
            return report;
        }

        let mut report = shell(self.locale);
        report["bar"]["minimize"] = json!(tr("最小化"));
        report["bar"]["close"] = json!(tr("关闭"));
        if let Some(assist) = self.assist {
            let (_, mut page) = assist.project();
            page["nativeCoreAssistRevision"] = json!(self.assist_revision);
            page["bootstrapAssist"] = json!(true);
            report["page"] = page;
        }
        if self.incoming_only {
            if let Some(fields) = report["page"].as_object_mut() {
                fields.remove("partner");
            }
        }
        report
    }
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
}
