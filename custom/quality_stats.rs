use std::time::{Duration, Instant};

const PROBE_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Default)]
struct Average {
    total: f64,
    count: u64,
}

impl Average {
    fn add(&mut self, value: f64) {
        self.total += value;
        self.count += 1;
    }

    fn value(&self) -> Option<f64> {
        (self.count != 0).then(|| self.total / self.count as f64)
    }
}

#[derive(Debug)]
pub(crate) struct Snapshot {
    pub delay_avg: Option<f64>,
    pub delay_max: Option<u32>,
    pub packet_loss: Option<f64>,
    pub frame_delay: Option<f64>,
    pub decoder: Option<&'static str>,
}

#[derive(Default)]
pub(super) struct NetworkStats {
    saw_peer_probe: bool,
    delay: Average,
    max_delay: Option<u32>,
    pub probes: Probes,
}

impl NetworkStats {
    pub fn record_peer_delay(&mut self, delay_ms: u32) {
        // The first peer probe can carry the initial zero before any RTT was measured.
        if self.saw_peer_probe || delay_ms != 0 {
            self.delay.add(f64::from(delay_ms));
            self.max_delay = Some(self.max_delay.unwrap_or_default().max(delay_ms));
        }
        self.saw_peer_probe = true;
    }

    pub fn snapshot(&self, video: &VideoStats) -> Snapshot {
        Snapshot {
            delay_avg: self.delay.value(),
            delay_max: self.max_delay,
            packet_loss: self.probes.loss_percent(),
            frame_delay: video.delay.value(),
            decoder: video.decoder,
        }
    }
}

#[derive(Default)]
pub(super) struct Probes {
    next_id: i64,
    pending: Option<(i64, Instant)>,
    received: u64,
    missed: u64,
}

impl Probes {
    pub fn start(&mut self, now: Instant) -> Option<i64> {
        if self.pending.is_some() {
            return None;
        }
        self.next_id = self.next_id.wrapping_add(1);
        self.pending = Some((self.next_id, now));
        Some(self.next_id)
    }

    pub fn expire(&mut self, now: Instant) {
        if let Some((_, sent)) = self.pending {
            if now.saturating_duration_since(sent) >= PROBE_TIMEOUT {
                self.pending = None;
                self.missed += 1;
            }
        }
    }

    pub fn reply(&mut self, id: i64, now: Instant) {
        self.expire(now);
        if self.pending.map(|(pending_id, _)| pending_id) == Some(id) {
            self.pending = None;
            self.received += 1;
        }
    }

    pub fn send_failed(&mut self) {
        self.pending = None;
    }

    fn loss_percent(&self) -> Option<f64> {
        // Share of completed client TestDelay probes that missed the reply deadline.
        // Reliable transports can recover dropped packets, and queueing can cause late replies.
        // Wait for one timely echo to establish that the peer supports these probes.
        (self.received != 0).then(|| {
            let missed = self.missed as f64;
            100.0 * missed / (missed + self.received as f64)
        })
    }
}

#[derive(Default)]
pub(super) struct VideoStats {
    delay: Average,
    decoder: Option<&'static str>,
}

impl VideoStats {
    pub fn frame_ready(&mut self, elapsed: Duration, decoder: Option<&'static str>) {
        // Through the render handoff. Presentation by Flutter or the compositor is asynchronous.
        self.delay.add(elapsed.as_micros() as f64 / 1000.0);
        self.decoder = decoder;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn averages_reported_rtt_and_keeps_the_maximum() {
        let mut stats = NetworkStats::default();
        let video = VideoStats::default();
        stats.record_peer_delay(0);
        assert_eq!(stats.snapshot(&video).delay_avg, None);

        for delay in [20, 70, 0] {
            stats.record_peer_delay(delay);
        }
        let snapshot = stats.snapshot(&video);
        assert_eq!(snapshot.delay_avg, Some(30.0));
        assert_eq!(snapshot.delay_max, Some(70));
    }

    #[test]
    fn averages_frame_latency_in_milliseconds() {
        let mut video = VideoStats::default();
        video.frame_ready(Duration::from_micros(1500), Some("sw"));
        video.frame_ready(Duration::from_micros(3000), Some("hw"));

        let snapshot = NetworkStats::default().snapshot(&video);
        assert_eq!(snapshot.frame_delay, Some(2.25));
        assert_eq!(snapshot.decoder, Some("hw"));
    }

    #[test]
    fn counts_expired_probes_and_ignores_late_or_unmatched_echoes() {
        let mut probes = Probes::default();
        let now = Instant::now();
        assert_eq!(probes.loss_percent(), None);
        let first = probes.start(now).unwrap();
        probes.reply(first, now);
        assert_eq!(probes.loss_percent(), Some(0.0));

        let second = probes.start(now).unwrap();
        let before_deadline = now + PROBE_TIMEOUT - Duration::from_millis(1);
        probes.reply(first, before_deadline);
        assert_eq!(probes.loss_percent(), Some(0.0));

        let deadline = now + PROBE_TIMEOUT;
        probes.expire(deadline);
        probes.reply(second, deadline);
        assert_eq!(probes.loss_percent(), Some(50.0));
    }
}
