use hbb_common::tokio::{
    self,
    sync::{mpsc, oneshot},
};
use std::{
    sync::{Arc, Mutex},
    thread,
};

const MAX_QUERY_IDS: usize = 20; // Flutter autocomplete's _maxQueryOnlineOptions.
static RUNNER: Mutex<Option<Runner>> = Mutex::new(None);

struct Runner {
    #[cfg(feature = "flutter")]
    flutter: mpsc::Sender<Vec<String>>,
    #[cfg(feature = "flutter")]
    flutter_started: bool,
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
            #[cfg(feature = "flutter")]
            flutter_started: false,
            bridge,
            bridge_ids,
        })
    }
}

fn ensure_runner(slot: &mut Option<Runner>) -> Result<&mut Runner, String> {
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
    match ensure_runner(&mut RUNNER.lock().unwrap()) {
        Ok(runner) => runner.flutter_started = true,
        Err(err) => hbb_common::log::warn!("Could not start online query worker: {err}"),
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn stop_flutter() {
    if let Some(runner) = RUNNER.lock().unwrap().as_mut() {
        runner.flutter_started = false;
    }
}

#[cfg(feature = "flutter")]
pub(crate) fn query_flutter(ids: Vec<String>) -> hbb_common::ResultType<()> {
    let slot = RUNNER.lock().unwrap();
    let runner = slot
        .as_ref()
        .filter(|runner| runner.flutter_started)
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
    let mut delivery = None;
    while let Some((ids, from_bridge)) =
        next_query(&mut flutter, &mut bridge, &bridge_ids, &mut delivery).await
    {
        let mut result = None;
        crate::client::peer_online::query_online_states(ids, |onlines, offlines| {
            result = Some((onlines, offlines));
        })
        .await;

        let event = from_bridge.then(|| terminal_event(result.as_ref()));
        #[cfg(feature = "flutter")]
        if let Some((onlines, offlines)) = result {
            crate::flutter::async_tasks::handle_query_onlines(onlines, offlines);
        }
        if let Some(event) = event {
            delivery = Some(crate::md_bridge_events::queue_peers_online(event));
        }
    }
}

async fn next_query(
    flutter: &mut mpsc::Receiver<Vec<String>>,
    bridge: &mut mpsc::Receiver<()>,
    bridge_ids: &Mutex<Vec<String>>,
    delivery: &mut Option<oneshot::Receiver<()>>,
) -> Option<(Vec<String>, bool)> {
    tokio::select! {
        biased;
        Some(ids) = flutter.recv() => Some((ids, false)),
        Some(()) = async {
            // Leave the next Swift batch mergeable until the previous callback returns.
            if let Some(done) = delivery {
                let _ = done.await;
                *delivery = None;
            }
            bridge.recv().await
        } => Some((std::mem::take(&mut *bridge_ids.lock().unwrap()), true)),
        else => None,
    }
}

fn terminal_event(result: Option<&(Vec<String>, Vec<String>)>) -> serde_json::Value {
    match result {
        Some((onlines, offlines)) => serde_json::json!({
            "type": "peers_online",
            "onlines": onlines,
            "offlines": offlines,
        }),
        None => serde_json::json!({
            "type": "peers_online",
            "error": "No online query result",
        }),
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
    use hbb_common::futures::FutureExt;

    #[tokio::test]
    async fn flutter_has_priority_and_swift_waits_for_delivery() {
        let (flutter_tx, mut flutter) = mpsc::channel(1);
        let (bridge_tx, mut bridge) = mpsc::channel(1);
        let (delivered, done) = oneshot::channel();
        let mut delivery = Some(done);
        let bridge_ids = Mutex::new(vec!["peer-a".to_owned()]);
        bridge_tx.try_send(()).unwrap();

        assert!(
            next_query(&mut flutter, &mut bridge, &bridge_ids, &mut delivery)
                .now_or_never()
                .is_none()
        );
        let ids = vec!["peer-flutter".to_owned()];
        flutter_tx.try_send(ids.clone()).unwrap();
        assert_eq!(
            next_query(&mut flutter, &mut bridge, &bridge_ids, &mut delivery).now_or_never(),
            Some(Some((ids.clone(), false)))
        );

        merge_ids(&mut bridge_ids.lock().unwrap(), vec!["peer-b".to_owned()]).unwrap();
        delivered.send(()).unwrap();
        flutter_tx.try_send(ids.clone()).unwrap();
        assert_eq!(
            next_query(&mut flutter, &mut bridge, &bridge_ids, &mut delivery).now_or_never(),
            Some(Some((ids, false)))
        );
        assert_eq!(
            next_query(&mut flutter, &mut bridge, &bridge_ids, &mut delivery).now_or_never(),
            Some(Some((vec!["peer-a".to_owned(), "peer-b".to_owned()], true)))
        );
    }

    #[test]
    fn swift_batch_has_a_terminal_event_with_or_without_a_result() {
        let result = (vec!["peer-a".to_owned()], vec!["peer-b".to_owned()]);
        assert_eq!(
            terminal_event(Some(&result)),
            serde_json::json!({
                "type": "peers_online",
                "onlines": ["peer-a"],
                "offlines": ["peer-b"],
            })
        );
        assert_eq!(
            terminal_event(None),
            serde_json::json!({
                "type": "peers_online",
                "error": "No online query result",
            })
        );
    }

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
