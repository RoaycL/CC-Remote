use hbb_common::tokio::{self, sync::mpsc};
use std::{
    sync::{Arc, Mutex},
    thread,
};

const MAX_QUERY_IDS: usize = 20; // Flutter autocomplete's _maxQueryOnlineOptions.
static RUNNER: Mutex<Option<Runner>> = Mutex::new(None);

struct Runner {
    #[cfg(feature = "flutter")]
    flutter: mpsc::Sender<Vec<String>>,
    bridge: mpsc::Sender<()>,
    bridge_ids: Arc<Mutex<Vec<String>>>,
}

impl Runner {
    fn spawn() -> Result<Self, String> {
        let (flutter, flutter_rx) = mpsc::channel(1);
        let (bridge, bridge_rx) = mpsc::channel(1);
        let bridge_ids = Arc::new(Mutex::new(Vec::new()));
        let pending = Arc::clone(&bridge_ids);
        thread::Builder::new()
            .name("mydesk-peer-onlines".to_owned())
            .spawn(move || run(flutter_rx, bridge_rx, pending))
            .map_err(|err| format!("failed to start online query worker: {err}"))?;
        #[cfg(not(feature = "flutter"))]
        drop(flutter);
        Ok(Self {
            #[cfg(feature = "flutter")]
            flutter,
            bridge,
            bridge_ids,
        })
    }
}

fn ensure_runner(slot: &mut Option<Runner>) -> Result<&Runner, String> {
    if slot
        .as_ref()
        .is_some_and(|runner| runner.bridge.is_closed())
    {
        *slot = None;
    }
    Ok(match slot {
        Some(runner) => runner,
        None => slot.insert(Runner::spawn()?),
    })
}

pub(crate) fn query(ids: Vec<String>) -> Result<(), String> {
    let ids = validate_ids(ids);
    if ids.is_empty() {
        return Err("no valid peer IDs".to_owned());
    }

    let mut slot = RUNNER.lock().unwrap();
    let runner = ensure_runner(&mut slot)?;
    let mut pending = runner.bridge_ids.lock().unwrap();
    if pending.is_empty() {
        runner.bridge.try_send(()).map_err(|err| err.to_string())?;
        *pending = ids;
        Ok(())
    } else {
        merge_ids(&mut pending, ids)
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn start_flutter() {
    if let Err(err) = ensure_runner(&mut RUNNER.lock().unwrap()) {
        hbb_common::log::warn!("Could not start online query worker: {err}");
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn stop_flutter() {
    let _ = RUNNER.lock().unwrap().take();
}

#[cfg(feature = "flutter")]
pub(crate) fn query_flutter(ids: Vec<String>) -> hbb_common::ResultType<()> {
    let slot = RUNNER.lock().unwrap();
    let runner = slot
        .as_ref()
        .ok_or_else(|| hbb_common::anyhow::anyhow!("No tx_query_onlines"))?;
    runner.flutter.try_send(ids)?;
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn run(
    mut flutter: mpsc::Receiver<Vec<String>>,
    mut bridge: mpsc::Receiver<()>,
    bridge_ids: Arc<Mutex<Vec<String>>>,
) {
    loop {
        let (ids, from_bridge) = tokio::select! {
            Some(ids) = flutter.recv() => (ids, false),
            Some(()) = bridge.recv() => (std::mem::take(&mut *bridge_ids.lock().unwrap()), true),
            else => break,
        };
        crate::client::peer_online::query_online_states(ids, move |onlines, offlines| {
            let event = from_bridge.then(|| {
                serde_json::json!({
                    "type": "peers_online",
                    "onlines": onlines,
                    "offlines": offlines,
                })
            });
            #[cfg(feature = "flutter")]
            crate::flutter::async_tasks::handle_query_onlines(onlines, offlines);
            if let Some(event) = event {
                // Keep the batch in flight while the serial queue delivers it.
                crate::md_bridge_events::event_queue()
                    .exec_sync(move || crate::md_swift_bridge::emit_event(&event));
            }
        })
        .await;
    }
}

fn validate_ids(ids: Vec<String>) -> Vec<String> {
    let mut validated = Vec::new();
    for id in ids {
        // Flutter's callback uses comma-separated ID lists.
        if crate::common::is_valid_untrusted_peer_id(&id)
            && !id.contains(',')
            && !validated.contains(&id)
        {
            validated.push(id);
            if validated.len() == MAX_QUERY_IDS {
                break;
            }
        }
    }
    validated
}

fn merge_ids(pending: &mut Vec<String>, validated: Vec<String>) -> Result<(), String> {
    let new_ids: Vec<_> = validated
        .into_iter()
        .filter(|id| !pending.contains(id))
        .collect();
    if pending.len() + new_ids.len() > MAX_QUERY_IDS {
        return Err("pending online query batch is full".to_owned());
    }
    pending.extend(new_ids);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_and_deduplicates_in_input_order() {
        let ids = [
            "peer-beta",
            "",
            "peer beta",
            "peer-beta",
            "peer,alpha",
            "peer-alpha",
        ]
        .map(str::to_owned)
        .to_vec();
        assert_eq!(validate_ids(ids), ["peer-beta", "peer-alpha"]);
    }

    #[test]
    fn caps_the_batch_after_validation_and_deduplication() {
        let distinct: Vec<_> = (0..MAX_QUERY_IDS + 1)
            .map(|i| format!("peer-{i}"))
            .collect();
        let mut ids = vec![String::new(), distinct[0].clone()];
        ids.extend(distinct.iter().cloned());
        assert_eq!(validate_ids(ids), distinct[..MAX_QUERY_IDS]);
    }

    #[test]
    fn merges_pending_queries_and_preserves_the_batch_on_overflow() {
        let mut pending: Vec<_> = (0..MAX_QUERY_IDS - 1)
            .map(|i| format!("peer-{i}"))
            .collect();
        let first = pending[0].clone();
        merge_ids(&mut pending, vec![first, "peer-last".to_owned()]).unwrap();
        let expected: Vec<_> = (0..MAX_QUERY_IDS - 1)
            .map(|i| format!("peer-{i}"))
            .chain(["peer-last".to_owned()])
            .collect();
        assert_eq!(pending, expected);
        assert!(merge_ids(&mut pending, vec!["peer-extra".to_owned()]).is_err());
        assert_eq!(pending, expected);
    }
}
