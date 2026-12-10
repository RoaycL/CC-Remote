use super::{
    address_book,
    address_book_write::{Edit, Writer},
    directory,
    profile::Scope,
};
use crate::common::md_account_data_http::{self as http, Response};
use base::config::keys::{OPTION_ACCESS_TOKEN, OPTION_DISABLE_GROUP_PANEL, OPTION_MD_NATIVE_CORE};
use hbb_common::{
    config::{self, LocalConfig},
    tokio::{self, sync::mpsc},
};
use reqwest::Method;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{sync::Mutex, time::Instant};
use url::Url;

const EVENT: &str = "md-native-account-data";

#[derive(Deserialize)]
struct Request {
    scope: String,
    #[serde(flatten)]
    op: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "op", content = "value", rename_all = "camelCase")]
enum Operation {
    AbCatalog {
        settings: bool,
    },
    LegacyAb {
        reset_on_unauthorized: bool,
    },
    AbBook {
        guid: String,
        reset_on_unauthorized: bool,
    },
    LoadAbCache,
    SaveAbCache(Vec<Value>),
    WriteAb(Edit),
    GroupDirectory {
        previous_status: u16,
    },
    LoadGroupCache,
    SaveGroupCache(Value),
    OwnedDevices(String),
}

impl Operation {
    fn directory(&self) -> bool {
        matches!(
            self,
            Self::GroupDirectory { .. }
                | Self::LoadGroupCache
                | Self::SaveGroupCache(_)
                | Self::OwnedDevices(_)
        )
    }
}

pub(super) struct Failure {
    pub(super) status: Option<u16>,
    pub(super) message: String,
}

impl Failure {
    pub(super) fn status(status: u16) -> Self {
        Self {
            status: Some(status),
            message: format!("HTTP {status}"),
        }
    }

    pub(super) fn decode(response: &Response) -> Self {
        let message = if !response.body.is_empty() && response.body.chars().count() < 128 {
            response.body.as_str()
        } else {
            "Invalid server response"
        };
        let status = response.status;
        Self {
            status: Some(status),
            message: if status == 200 {
                message.to_owned()
            } else {
                format!("HTTP {status}, {message}")
            },
        }
    }

    pub(super) fn unavailable() -> Self {
        Self {
            status: None,
            message: "Failed to connect".to_owned(),
        }
    }
}

pub(super) async fn send(
    scope: &Scope,
    url: Url,
    method: Method,
    body: Option<String>,
    address_book: bool,
) -> Result<Response, Failure> {
    http::request(url, method, &scope.token, body, address_book, || {
        scope.is_current(false)
    })
    .await
    .filter(|_| scope.is_current(false))
    .ok_or_else(Failure::unavailable)
}

pub(super) struct Data {
    pub(super) value: Value,
    pub(super) expire: bool,
}

impl Data {
    pub(super) fn new(value: Value) -> Self {
        Self {
            value,
            expire: false,
        }
    }
}

async fn run(request: Request, writer: &mut Writer) -> (&'static str, Value) {
    let Some(scope) = Scope::read().filter(|scope| scope.stamp() == request.scope) else {
        return ("stale", Value::Null);
    };
    writer.set_scope(&request.scope);
    let data = match request.op {
        Operation::LoadAbCache => address_book::load_cache(&scope).await,
        Operation::SaveAbCache(entries) => address_book::save_cache(&scope, entries).await,
        Operation::LoadGroupCache => directory::load_cache(&scope).await,
        Operation::SaveGroupCache(cache) => directory::save_cache(&scope, cache).await,
        Operation::GroupDirectory { previous_status } => {
            if LocalConfig::get_option(OPTION_DISABLE_GROUP_PANEL) == "Y" {
                return ("unavailable", Value::Null);
            }
            directory::groups(&scope, previous_status).await
        }
        Operation::OwnedDevices(username) => {
            if username != scope.name {
                return ("stale", Value::Null);
            }
            directory::owned(&scope).await
        }
        _ if config::is_disable_ab() => return ("unavailable", Value::Null),
        Operation::AbCatalog { settings } => {
            let catalog = address_book::catalog(&scope, settings).await;
            writer.catalog(&catalog.value);
            catalog
        }
        Operation::LegacyAb {
            reset_on_unauthorized,
        } => {
            let book = address_book::legacy(&scope, reset_on_unauthorized).await;
            writer.when_read(None, &book.value);
            book
        }
        Operation::AbBook {
            guid,
            reset_on_unauthorized,
        } => {
            let book = address_book::book(&scope, &guid, reset_on_unauthorized).await;
            writer.when_read(Some(&guid), &book.value);
            book
        }
        Operation::WriteAb(edit) => writer.edit(&scope, edit).await,
    };
    let Some(mut current) = Scope::read().filter(|current| current.stamp() == request.scope) else {
        return ("stale", Value::Null);
    };
    if data.expire {
        if current.expire().await {
            return ("reset", Value::Null);
        }
        return ("unavailable", Value::Null);
    }
    if !scope.is_current(false) {
        return ("stale", Value::Null);
    }
    ("ok", data.value)
}

type Job = (u64, Request, Instant);

struct Queue {
    sender: mpsc::Sender<Job>,
    receiver: Mutex<Option<mpsc::Receiver<Job>>>,
}

impl Queue {
    fn new() -> Self {
        let (sender, receiver) = mpsc::channel(16);
        Self {
            sender,
            receiver: Mutex::new(Some(receiver)),
        }
    }

    fn start(&self) {
        if let Some(mut receiver) = self.receiver.lock().unwrap().take() {
            tokio::spawn(async move {
                let mut writer = Writer::default();
                while let Some((id, request, queued)) = receiver.recv().await {
                    let stamp = request.scope.clone();
                    let (result, value) = if queued.elapsed().as_secs() >= 60 {
                        ("unavailable", Value::Null)
                    } else {
                        run(request, &mut writer).await
                    };
                    publish(id, &stamp, result, value);
                }
            });
        }
    }
}

hbb_common::lazy_static::lazy_static! {
    static ref AB: Queue = Queue::new();
    static ref DIRECTORY: Queue = Queue::new();
}

pub(crate) fn start() {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) == "Y" {
        AB.start();
        DIRECTORY.start();
    }
}

pub(crate) fn clear_cache_on_sign_out(clear: impl FnOnce()) -> bool {
    LocalConfig::with_option_values(
        [OPTION_MD_NATIVE_CORE, OPTION_ACCESS_TOKEN],
        |[enabled, token]| {
            if enabled != "Y" {
                return false;
            }
            if token.is_empty() {
                clear();
            }
            true
        },
    )
}

pub(crate) fn cache_matches_scope(stamp: &str) -> bool {
    stamp.is_empty()
        || LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y"
        || Scope::read().is_some_and(|scope| scope.stamp() == stamp)
}

pub(crate) fn submit(id: u64, raw: &str) {
    if LocalConfig::get_option(OPTION_MD_NATIVE_CORE) != "Y" {
        publish(id, "", "stale", Value::Null);
        return;
    }
    let Ok(request) = serde_json::from_str::<Request>(raw) else {
        publish(id, "", "unavailable", Value::Null);
        return;
    };
    let queue = if request.op.directory() {
        &*DIRECTORY
    } else {
        &*AB
    };
    if let Err(error) = queue.sender.try_send((id, request, Instant::now())) {
        publish(id, &error.into_inner().1.scope, "unavailable", Value::Null);
    }
}

fn publish(id: u64, scope: &str, result: &str, value: Value) {
    let event = json!({
        "name": EVENT, "requestId": id,
        "reply": {"scope": scope, "result": result, "value": value}
    });
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string());
    if result == "reset" {
        crate::flutter_ffi::notify_native_core_account_changed();
    }
}
