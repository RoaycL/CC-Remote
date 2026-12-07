use hbb_common::{bytes::Bytes, tokio::time::sleep as presence_sleep};
use std::{
    collections::VecDeque,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

struct CachedPresence {
    server: String,
    ids: Vec<String>,
    states: Bytes,
    can_watch: bool,
    fetched: Instant,
}

static PRESENCE_CACHE: OnceLock<Mutex<VecDeque<CachedPresence>>> = OnceLock::new();

async fn previous_presence(server: &str, ids: &[String]) -> Bytes {
    let (states, delay) = {
        let cache = PRESENCE_CACHE.get_or_init(Default::default).lock().unwrap();
        match cache
            .iter()
            .find(|entry| entry.server == server && entry.ids == ids)
        {
            Some(entry) if entry.can_watch => (entry.states.clone(), Duration::ZERO),
            Some(entry) => (
                Bytes::new(),
                Duration::from_secs(5).saturating_sub(entry.fetched.elapsed()),
            ),
            None => (Bytes::new(), Duration::ZERO),
        }
    };
    if !delay.is_zero() {
        presence_sleep(delay).await;
    }
    states
}

fn save_presence(server: &str, ids: &[String], states: &Bytes, can_watch: bool) {
    let mut cache = PRESENCE_CACHE.get_or_init(Default::default).lock().unwrap();
    cache.retain(|entry| entry.server != server || entry.ids != ids);
    if cache.len() == 16 {
        cache.pop_front();
    }
    cache.push_back(CachedPresence {
        server: server.to_owned(),
        ids: ids.to_vec(),
        states: states.clone(),
        can_watch,
        fetched: Instant::now(),
    });
}
