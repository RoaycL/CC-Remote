use super::{emit_event, BridgeWorker, WorkerJob};
use base::fs;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    path::Path,
    sync::{mpsc::TrySendError, Mutex},
};
use uuid::Uuid;

pub(super) const OPTION: &str = "md-native-file-transfer-bridge";
pub(super) const NATIVE_OPTION: &str = "md-native-file-transfer";

// The presentation option applies to new windows. An attached window keeps
// its local-directory capability until it closes.
static WINDOWS: Mutex<BTreeSet<Uuid>> = Mutex::new(BTreeSet::new());

pub(super) fn set_window(args: Value, enabled: bool) -> Result<Value, String> {
    #[derive(Deserialize)]
    struct WindowArgs {
        window_id: String,
        open: bool,
    }
    let args: WindowArgs =
        serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
    let id = Uuid::parse_str(&args.window_id).map_err(|err| format!("invalid window_id: {err}"))?;
    if args.open && !enabled {
        return Err("native file transfer is disabled".to_owned());
    }
    let mut windows = WINDOWS.lock().unwrap();
    if args.open {
        windows.insert(id);
    } else {
        windows.remove(&id);
    }
    Ok(Value::Bool(true))
}

pub(super) fn has_window(args: &Value) -> bool {
    let Some(id) = args["window_id"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok())
    else {
        return false;
    };
    WINDOWS.lock().unwrap().contains(&id)
}

static DIRECTORY_WORKER: Mutex<Option<BridgeWorker>> = Mutex::new(None);

#[derive(Deserialize)]
struct LocalDirectoryArgs {
    request_id: String,
    path: String,
    include_hidden: bool,
}

pub(super) fn sessions() -> Value {
    let mut sessions = crate::flutter::sessions::md_file_transfer_sessions();
    sessions.sort_unstable();
    json!(sessions
        .into_iter()
        .map(|(session_id, peer_id)| json!({
            "session_id": session_id.to_string(),
            "peer_id": peer_id,
        }))
        .collect::<Vec<_>>())
}

pub(super) fn request_local_directory(args: Value) -> Result<Value, String> {
    let args: LocalDirectoryArgs =
        serde_json::from_value(args).map_err(|err| format!("invalid args: {err}"))?;
    let request_id =
        Uuid::parse_str(&args.request_id).map_err(|err| format!("invalid request_id: {err}"))?;
    if !Path::new(&args.path).is_absolute() || args.path.contains('\0') {
        return Err("path must be an absolute local path without NUL characters".to_owned());
    }

    let work: WorkerJob = Box::new(move || {
        emit_event(&local_directory_event(
            request_id,
            &args.path,
            args.include_hidden,
        ));
    });
    let mut slot = DIRECTORY_WORKER.lock().unwrap();
    if slot.is_none() {
        *slot = Some(BridgeWorker::spawn("md-file-transfer-directory")?);
    }
    let worker = slot.as_ref().ok_or("directory worker is unavailable")?;
    worker.tx.try_send(work).map_err(|err| match err {
        TrySendError::Full(_) => "directory worker queue is full",
        TrySendError::Disconnected(_) => "directory worker is unavailable",
    })?;
    Ok(Value::Bool(true))
}

fn local_directory_event(request_id: Uuid, path: &str, include_hidden: bool) -> Value {
    let mut event = json!({
        "type": "file_transfer_local_directory",
        "request_id": request_id.to_string(),
    });
    match fs::read_dir(Path::new(path), include_hidden) {
        Ok(directory) => {
            event["directory"] = Value::Object(crate::common::_make_fd_to_json(
                directory.id,
                directory.path,
                &directory.entries,
            ));
        }
        Err(err) => event["error"] = Value::String(err.to_string()),
    }
    event
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md_file_transfer_local_directory_returns_entries() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/custom/macos/bridge_smoke");
        let request_id = Uuid::new_v4();
        let event = local_directory_event(request_id, path, false);
        assert_eq!(event["type"], "file_transfer_local_directory");
        assert_eq!(event["request_id"], request_id.to_string().as_str());
        assert_eq!(event["directory"]["path"], path);
        let entries = event["directory"]["entries"].as_array().unwrap();
        assert!(entries.iter().any(|entry| entry["name"] == "main.swift"));
    }

    #[test]
    fn md_file_transfer_local_directory_reports_read_failure() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml/not-a-directory");
        let request_id = Uuid::new_v4();
        let event = local_directory_event(request_id, path, false);
        assert_eq!(event["request_id"], request_id.to_string().as_str());
        assert!(event["error"].as_str().is_some_and(|err| !err.is_empty()));
        assert!(event.get("directory").is_none());
    }
}
