use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const FPS_MIN_WINDOW: Duration = Duration::from_millis(800);
const FREEZE_THRESHOLD: Duration = Duration::from_millis(500);
const FREEZE_WINDOW: Duration = Duration::from_secs(60);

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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    Rendezvous,
    LanWon,
    Transport,
    Secure,
    Login,
    FirstFrameRx,
    FirstFrameDec,
}

impl Phase {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Phase::Rendezvous => "rendezvous",
            Phase::LanWon => "lan_won",
            Phase::Transport => "transport",
            Phase::Secure => "secure",
            Phase::Login => "login",
            Phase::FirstFrameRx => "first_frame_rx",
            Phase::FirstFrameDec => "first_frame_dec",
        }
    }
}

pub(crate) fn classify_path(stream_type: &str, direct: bool, is_direct_ip: bool) -> &'static str {
    if stream_type == "LAN" || stream_type == "LAN (unverified)" {
        "lan"
    } else if stream_type == "WebRTC" || stream_type == "WebRTC/IPv6" {
        "webrtc"
    } else if stream_type == "IPv6" {
        "ipv6"
    } else if stream_type == "Relay" || stream_type == "WebSocket" {
        "relay"
    } else if is_direct_ip {
        "direct-ip"
    } else if direct {
        "p2p"
    } else {
        "relay"
    }
}

#[derive(Default, Clone, Copy)]
pub(crate) struct LegMarks {
    pub rendezvous: Option<Instant>,
    pub transport: Option<Instant>,
    pub secure: Option<Instant>,
}

impl LegMarks {
    pub(crate) fn mark_rendezvous(&mut self, now: Instant) {
        self.rendezvous.get_or_insert(now);
    }

    pub(crate) fn set_transport(&mut self, now: Instant) {
        self.transport = Some(now);
        self.secure = None;
    }

    pub(crate) fn set_secure(&mut self, now: Instant) {
        self.secure = Some(now);
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(crate) struct TimelineSnapshot {
    pub path: Option<&'static str>,
    pub total_ms: Option<u64>,
    pub phases_json: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct Timeline {
    started_at: Instant,
    path: Option<&'static str>,
    rendezvous: Option<Instant>,
    lan_won: Option<Instant>,
    transport: Option<Instant>,
    secure: Option<Instant>,
    login: Option<Instant>,
    first_frame_rx: Option<Instant>,
    first_frame_dec: Option<Instant>,
    logged: bool,
}

impl Default for Timeline {
    fn default() -> Self {
        Self::new(Instant::now())
    }
}

impl Timeline {
    pub(crate) fn new(started_at: Instant) -> Self {
        Self {
            started_at,
            path: None,
            rendezvous: None,
            lan_won: None,
            transport: None,
            secure: None,
            login: None,
            first_frame_rx: None,
            first_frame_dec: None,
            logged: false,
        }
    }

    pub(crate) fn mark_once(&mut self, phase: Phase, now: Instant) {
        let slot = match phase {
            Phase::Rendezvous => &mut self.rendezvous,
            Phase::LanWon => &mut self.lan_won,
            Phase::Transport => &mut self.transport,
            Phase::Secure => &mut self.secure,
            Phase::Login => &mut self.login,
            Phase::FirstFrameRx => &mut self.first_frame_rx,
            Phase::FirstFrameDec => &mut self.first_frame_dec,
        };
        slot.get_or_insert(now);
    }

    pub(crate) fn commit_leg(&mut self, leg: LegMarks) {
        if let Some(t) = leg.rendezvous {
            self.rendezvous.get_or_insert(t);
        }
        if let Some(t) = leg.transport {
            self.transport = Some(t);
        }
        if let Some(t) = leg.secure {
            self.secure = Some(t);
        }
    }

    pub(crate) fn record_connected(
        &mut self,
        stream_type: &str,
        direct: bool,
        is_direct_ip: bool,
        is_secured: bool,
        now: Instant,
    ) {
        let path = classify_path(stream_type, direct, is_direct_ip);
        self.path = Some(path);
        if path == "lan" {
            self.lan_won.get_or_insert(now);
            self.transport = Some(now);
            self.secure = is_secured.then_some(now);
        } else {
            self.transport.get_or_insert(now);
            if is_secured {
                self.secure.get_or_insert(now);
            }
        }
    }

    pub(crate) fn record_first_frame_decoded(&mut self, now: Instant) -> Option<String> {
        self.first_frame_dec.get_or_insert(now);
        if self.logged {
            return None;
        }
        self.logged = true;
        Some(self.format_log_line())
    }

    pub(crate) fn phases_ms(&self) -> Vec<(&'static str, u64)> {
        let entries = [
            (Phase::Rendezvous, self.rendezvous),
            (Phase::LanWon, self.lan_won),
            (Phase::Transport, self.transport),
            (Phase::Secure, self.secure),
            (Phase::Login, self.login),
            (Phase::FirstFrameRx, self.first_frame_rx),
            (Phase::FirstFrameDec, self.first_frame_dec),
        ];
        entries
            .into_iter()
            .filter_map(|(phase, ts)| {
                ts.map(|t| {
                    (
                        phase.name(),
                        t.saturating_duration_since(self.started_at).as_millis() as u64,
                    )
                })
            })
            .collect()
    }

    pub(crate) fn total_ms(&self) -> Option<u64> {
        self.first_frame_dec
            .map(|t| t.saturating_duration_since(self.started_at).as_millis() as u64)
    }

    pub(crate) fn format_log_line(&self) -> String {
        let path = self.path.unwrap_or("unknown");
        let total_ms = self.total_ms().unwrap_or(0);
        let phases = self
            .phases_ms()
            .into_iter()
            .map(|(name, ms)| format!("{name}:{ms}"))
            .collect::<Vec<_>>()
            .join(",");
        format!("md-timeline path={path} total_ms={total_ms} phases={phases}")
    }

    pub(crate) fn phases_json(&self) -> Option<String> {
        let phases = self.phases_ms();
        if phases.is_empty() {
            return None;
        }
        let body = phases
            .into_iter()
            .map(|(name, ms)| format!("\"{name}\":{ms}"))
            .collect::<Vec<_>>()
            .join(",");
        Some(format!("{{{body}}}"))
    }

    pub(crate) fn snapshot(&self) -> TimelineSnapshot {
        TimelineSnapshot {
            path: self.path,
            total_ms: self.total_ms(),
            phases_json: self.phases_json(),
        }
    }
}

pub(crate) struct TimelineSlot(Mutex<Arc<Mutex<Timeline>>>);

impl Default for TimelineSlot {
    fn default() -> Self {
        Self(Mutex::new(Arc::new(Mutex::new(Timeline::default()))))
    }
}

impl TimelineSlot {
    pub(crate) fn start_round(&self, now: Instant) -> Arc<Mutex<Timeline>> {
        let timeline = Arc::new(Mutex::new(Timeline::new(now)));
        *self.0.lock().unwrap() = timeline.clone();
        timeline
    }

    pub(crate) fn current(&self) -> Arc<Mutex<Timeline>> {
        self.0.lock().unwrap().clone()
    }
}

#[derive(Default)]
pub(super) struct FpsWindow {
    window_start: Option<Instant>,
    count: u64,
    last_fps: Option<f64>,
}

impl FpsWindow {
    pub fn record(&mut self, now: Instant) {
        self.window_start.get_or_insert(now);
        self.count += 1;
    }

    pub fn sample(&mut self, now: Instant) -> Option<f64> {
        match self.window_start {
            None => {
                self.window_start = Some(now);
                self.last_fps
            }
            Some(start) => {
                let elapsed = now.saturating_duration_since(start);
                if elapsed < FPS_MIN_WINDOW {
                    return self.last_fps;
                }
                let fps = self.count as f64 / elapsed.as_secs_f64();
                self.count = 0;
                self.window_start = Some(now);
                self.last_fps = Some(fps);
                self.last_fps
            }
        }
    }

    pub fn value(&self) -> Option<f64> {
        self.last_fps
    }
}

#[derive(Default)]
struct FreezeWindow {
    saw_frame: bool,
    waiting_since: Option<Instant>,
    completed: VecDeque<(Instant, Instant)>,
}

impl FreezeWindow {
    fn received(&mut self, now: Instant) {
        if self.saw_frame {
            self.waiting_since.get_or_insert(now);
        }
    }

    fn ready(&mut self, now: Instant) {
        self.saw_frame = true;
        if let Some(start) = self.waiting_since.take() {
            if now.saturating_duration_since(start) >= FREEZE_THRESHOLD {
                self.completed.push_back((start, now));
            }
        }
    }

    fn sample(&mut self, now: Instant) -> (usize, u64) {
        while self.completed.front().is_some_and(|(_, end)| {
            now.saturating_duration_since(*end) >= FREEZE_WINDOW
        }) {
            self.completed.pop_front();
        }
        let mut count = 0;
        let mut longest = Duration::ZERO;
        let ongoing = self.waiting_since.map(|start| (start, now));
        for (start, end) in self.completed.iter().copied().chain(ongoing) {
            let elapsed = end.saturating_duration_since(start);
            if elapsed >= FREEZE_THRESHOLD {
                count += 1;
                let overlap = FREEZE_WINDOW.saturating_sub(now.saturating_duration_since(end));
                longest = longest.max(elapsed.min(overlap));
            }
        }
        (count, longest.as_millis() as u64)
    }
}

#[derive(Debug)]
pub(crate) struct Snapshot {
    pub delay_avg: Option<f64>,
    pub delay_max: Option<u32>,
    pub packet_loss: Option<f64>,
    pub frame_delay: Option<f64>,
    pub decoder: Option<&'static str>,
    pub decoder_backend: Option<String>,
    pub decoder_hw: Option<bool>,
    pub cpu_readback: Option<bool>,
    pub target_fps: Option<u32>,
    pub received_fps: Option<f64>,
    pub decoded_fps: Option<f64>,
    pub freeze_count_60s: usize,
    pub longest_freeze_ms_60s: u64,
    pub conn_path: Option<&'static str>,
    pub timeline_total_ms: Option<u64>,
    pub timeline_phases: Option<String>,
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

    pub fn snapshot(
        &self,
        video: &VideoStats,
        target_fps: Option<u32>,
        timeline: TimelineSnapshot,
    ) -> Snapshot {
        Snapshot {
            delay_avg: self.delay.value(),
            delay_max: self.max_delay,
            packet_loss: self.probes.loss_percent(),
            frame_delay: video.delay.value(),
            decoder: video.decoder,
            decoder_backend: video.decoder_backend.clone(),
            decoder_hw: video.decoder.map(|kind| kind == "hw"),
            cpu_readback: video.cpu_readback,
            target_fps,
            received_fps: video.received_fps.value(),
            decoded_fps: video.decoded_fps.value(),
            freeze_count_60s: video.freeze_summary.0,
            longest_freeze_ms_60s: video.freeze_summary.1,
            conn_path: timeline.path,
            timeline_total_ms: timeline.total_ms,
            timeline_phases: timeline.phases_json,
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
    decoder_backend: Option<String>,
    cpu_readback: Option<bool>,
    received_fps: FpsWindow,
    decoded_fps: FpsWindow,
    freezes: FreezeWindow,
    freeze_summary: (usize, u64),
}

impl VideoStats {
    pub fn frame_received(&mut self, now: Instant) {
        self.received_fps.record(now);
        self.freezes.received(now);
    }

    pub fn frame_ready(
        &mut self,
        elapsed: Duration,
        decoder: Option<&'static str>,
        decoder_backend: Option<&str>,
        cpu_readback: bool,
        now: Instant,
    ) {
        // Through the render handoff. Presentation by Flutter or the compositor is asynchronous.
        self.delay.add(elapsed.as_micros() as f64 / 1000.0);
        self.decoder = decoder;
        if self.decoder_backend.as_deref() != decoder_backend {
            self.decoder_backend = decoder_backend.map(str::to_owned);
        }
        self.cpu_readback = Some(cpu_readback);
        self.decoded_fps.record(now);
        self.freezes.ready(now);
    }

    pub fn sample(&mut self, now: Instant) {
        self.received_fps.sample(now);
        self.decoded_fps.sample(now);
        self.freeze_summary = self.freezes.sample(now);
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
        assert_eq!(
            stats.snapshot(&video, None, TimelineSnapshot::default()).delay_avg,
            None
        );

        for delay in [20, 70, 0] {
            stats.record_peer_delay(delay);
        }
        let snapshot = stats.snapshot(&video, None, TimelineSnapshot::default());
        assert_eq!(snapshot.delay_avg, Some(30.0));
        assert_eq!(snapshot.delay_max, Some(70));
    }

    #[test]
    fn averages_frame_latency_in_milliseconds() {
        let mut video = VideoStats::default();
        let now = Instant::now();
        video.frame_ready(
            Duration::from_micros(1500),
            Some("sw"),
            Some("libvpx"),
            true,
            now,
        );
        video.frame_ready(
            Duration::from_micros(3000),
            Some("hw"),
            Some("h264/videotoolbox"),
            true,
            now + Duration::from_millis(16),
        );

        let snapshot = NetworkStats::default().snapshot(&video, Some(60), TimelineSnapshot::default());
        assert_eq!(snapshot.frame_delay, Some(2.25));
        assert_eq!(snapshot.decoder, Some("hw"));
        assert_eq!(snapshot.decoder_backend.as_deref(), Some("h264/videotoolbox"));
        assert_eq!(snapshot.decoder_hw, Some(true));
        assert_eq!(snapshot.cpu_readback, Some(true));
        assert_eq!(snapshot.target_fps, Some(60));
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

    #[test]
    fn classifies_winning_connection_paths() {
        assert_eq!(classify_path("LAN", true, false), "lan");
        assert_eq!(classify_path("LAN (unverified)", true, false), "lan");
        assert_eq!(classify_path("IPv6", true, false), "ipv6");
        assert_eq!(classify_path("TCP", true, false), "p2p");
        assert_eq!(classify_path("UDP", true, false), "p2p");
        assert_eq!(classify_path("TCP", true, true), "direct-ip");
        assert_eq!(classify_path("Relay", false, false), "relay");
        assert_eq!(classify_path("WebSocket", false, false), "relay");
        assert_eq!(classify_path("WebRTC", true, false), "webrtc");
        assert_eq!(classify_path("WebRTC/IPv6", true, false), "webrtc");
        assert_eq!(classify_path("WebRTC", false, false), "webrtc");
    }

    #[test]
    fn records_p2p_timeline_phases_and_logs_once_on_first_decode() {
        let t0 = Instant::now();
        let mut timeline = Timeline::new(t0);
        let mut leg = LegMarks::default();
        leg.mark_rendezvous(t0 + Duration::from_millis(35));
        leg.set_transport(t0 + Duration::from_millis(110));
        leg.set_secure(t0 + Duration::from_millis(140));
        timeline.commit_leg(leg);
        timeline.record_connected("UDP", true, false, true, t0 + Duration::from_millis(145));
        timeline.mark_once(Phase::Login, t0 + Duration::from_millis(190));
        timeline.mark_once(Phase::FirstFrameRx, t0 + Duration::from_millis(250));

        let first_log = timeline.record_first_frame_decoded(t0 + Duration::from_millis(265));
        assert_eq!(
            first_log.as_deref(),
            Some("md-timeline path=p2p total_ms=265 phases=rendezvous:35,transport:110,secure:140,login:190,first_frame_rx:250,first_frame_dec:265")
        );
        // Subsequent decoded frames must not emit another log line or move first_frame_dec.
        assert_eq!(
            timeline.record_first_frame_decoded(t0 + Duration::from_millis(400)),
            None
        );
        let snap = timeline.snapshot();
        assert_eq!(snap.path, Some("p2p"));
        assert_eq!(snap.total_ms, Some(265));
        assert_eq!(
            snap.phases_json.as_deref(),
            Some("{\"rendezvous\":35,\"transport\":110,\"secure\":140,\"login\":190,\"first_frame_rx\":250,\"first_frame_dec\":265}")
        );
    }

    #[test]
    fn records_lan_race_win_and_direct_ip_without_rendezvous() {
        let t0 = Instant::now();
        let mut lan = Timeline::new(t0);
        lan.record_connected("LAN", true, false, true, t0 + Duration::from_millis(18));
        lan.mark_once(Phase::Login, t0 + Duration::from_millis(42));
        lan.mark_once(Phase::FirstFrameRx, t0 + Duration::from_millis(70));
        let line = lan.record_first_frame_decoded(t0 + Duration::from_millis(80));
        assert_eq!(
            line.as_deref(),
            Some("md-timeline path=lan total_ms=80 phases=lan_won:18,transport:18,secure:18,login:42,first_frame_rx:70,first_frame_dec:80")
        );

        let mut direct_ip = Timeline::new(t0);
        direct_ip.record_connected("TCP", true, true, false, t0 + Duration::from_millis(12));
        direct_ip.mark_once(Phase::Login, t0 + Duration::from_millis(30));
        direct_ip.mark_once(Phase::FirstFrameRx, t0 + Duration::from_millis(55));
        let line = direct_ip.record_first_frame_decoded(t0 + Duration::from_millis(62));
        assert_eq!(
            line.as_deref(),
            Some("md-timeline path=direct-ip total_ms=62 phases=transport:12,login:30,first_frame_rx:55,first_frame_dec:62")
        );
    }

    #[test]
    fn leg_transport_fallback_overwrites_earlier_failed_attempt() {
        let t0 = Instant::now();
        let mut leg = LegMarks::default();
        leg.mark_rendezvous(t0 + Duration::from_millis(30));
        leg.set_transport(t0 + Duration::from_millis(120));
        leg.set_secure(t0 + Duration::from_millis(150));
        // WebRTC secure handshake failed; relay fallback re-established transport and security.
        leg.set_transport(t0 + Duration::from_millis(240));
        assert_eq!(leg.secure, None);
        leg.set_secure(t0 + Duration::from_millis(275));

        let mut timeline = Timeline::new(t0);
        timeline.commit_leg(leg);
        timeline.record_connected("Relay", false, false, true, t0 + Duration::from_millis(276));
        assert_eq!(
            timeline.phases_ms(),
            vec![("rendezvous", 30), ("transport", 240), ("secure", 275)]
        );
    }

    #[test]
    fn reports_receive_backed_freezes_and_clips_them_to_the_last_minute() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let mut video = VideoStats::default();
        let ready = |video: &mut VideoStats, ms| {
            video.frame_ready(Duration::ZERO, None, None, true, at(ms));
        };
        let snapshot = |video: &mut VideoStats, ms| {
            video.sample(at(ms));
            let stats = NetworkStats::default().snapshot(video, None, TimelineSnapshot::default());
            (stats.freeze_count_60s, stats.longest_freeze_ms_60s)
        };

        video.frame_received(at(0));
        assert_eq!(snapshot(&mut video, 1000), (0, 0));
        ready(&mut video, 1000);
        assert_eq!(snapshot(&mut video, 9000), (0, 0));
        video.frame_received(at(10000));
        assert_eq!(snapshot(&mut video, 10499), (0, 0));
        assert_eq!(snapshot(&mut video, 10500), (1, 500));
        ready(&mut video, 11000);
        video.frame_received(at(12000));
        ready(&mut video, 12750);
        assert_eq!(snapshot(&mut video, 12750), (2, 1000));
        assert_eq!(snapshot(&mut video, 70500), (2, 750));
        assert_eq!(snapshot(&mut video, 71000), (1, 750));
        assert_eq!(snapshot(&mut video, 72750), (0, 0));
    }

    #[test]
    fn windows_received_and_decoded_fps_over_one_second_intervals() {
        let t0 = Instant::now();
        let mut video = VideoStats::default();

        // 60 frames received, 45 decoded across 1s.
        for i in 0..60 {
            video.frame_received(t0 + Duration::from_millis(i * 16));
        }
        for i in 0..45 {
            video.frame_ready(
                Duration::from_millis(5),
                Some("hw"),
                Some("vram"),
                false,
                t0 + Duration::from_millis(i * 20),
            );
        }

        // Sampling before the minimum window keeps accumulating without emitting noise.
        video.sample(t0 + Duration::from_millis(400));
        let early = NetworkStats::default().snapshot(&video, Some(60), TimelineSnapshot::default());
        assert_eq!(early.received_fps, None);
        assert_eq!(early.decoded_fps, None);

        // Sampling at 1.0s computes both rates and resets counters for the next window.
        video.sample(t0 + Duration::from_secs(1));
        let snap1 = NetworkStats::default().snapshot(&video, Some(60), TimelineSnapshot::default());
        assert_eq!(snap1.received_fps, Some(60.0));
        assert_eq!(snap1.decoded_fps, Some(45.0));
        assert_eq!(snap1.decoder_backend.as_deref(), Some("vram"));
        assert_eq!(snap1.decoder_hw, Some(true));
        assert_eq!(snap1.cpu_readback, Some(false));

        // Next 1.0s with no frames drops both sampled rates cleanly to 0.0.
        video.sample(t0 + Duration::from_secs(2));
        let snap2 = NetworkStats::default().snapshot(&video, Some(60), TimelineSnapshot::default());
        assert_eq!(snap2.received_fps, Some(0.0));
        assert_eq!(snap2.decoded_fps, Some(0.0));
    }
}
