use std::{
    io,
    time::{Duration, Instant},
};

pub(crate) const DROP_STOP_TIMEOUT: Duration = Duration::from_secs(1);
pub(crate) const DROP_STOP_POLL_INTERVAL: Duration = Duration::from_millis(10);

pub(crate) fn cg_error_to_io_error(operation: &str, name: &str, code: i32) -> io::Error {
    io::Error::new(
        io::ErrorKind::Other,
        format!("{operation} failed: {name} (CGError {code})"),
    )
}

pub(crate) fn stopped_stream_error(stopped: bool, display_id: u32) -> Option<io::Error> {
    if stopped {
        Some(io::Error::new(
            io::ErrorKind::BrokenPipe,
            format!("CGDisplayStream stopped for display {display_id}"),
        ))
    } else {
        None
    }
}

pub(crate) fn wait_until_stopped_with<F, N, S>(
    timeout: Duration,
    poll_interval: Duration,
    mut is_stopped: F,
    mut now: N,
    mut sleep: S,
) -> bool
where
    F: FnMut() -> bool,
    N: FnMut() -> Instant,
    S: FnMut(Duration),
{
    let deadline = now() + timeout;
    loop {
        if is_stopped() {
            return true;
        }
        let current = now();
        if current >= deadline {
            return false;
        }
        let remaining = deadline.saturating_duration_since(current);
        let step = if poll_interval.is_zero() {
            remaining
        } else {
            remaining.min(poll_interval)
        };
        sleep(step);
    }
}

pub(crate) fn wait_until_stopped<F>(
    timeout: Duration,
    poll_interval: Duration,
    is_stopped: F,
) -> bool
where
    F: FnMut() -> bool,
{
    wait_until_stopped_with(
        timeout,
        poll_interval,
        is_stopped,
        Instant::now,
        std::thread::sleep,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        cell::Cell,
        sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        },
        thread,
    };

    #[test]
    fn wait_returns_immediately_when_already_stopped() {
        let now = Cell::new(Instant::now());
        let mut sleeps = Vec::new();
        let stopped = wait_until_stopped_with(
            DROP_STOP_TIMEOUT,
            DROP_STOP_POLL_INTERVAL,
            || true,
            || now.get(),
            |d| {
                sleeps.push(d);
                now.set(now.get() + d);
            },
        );
        assert!(stopped);
        assert!(sleeps.is_empty());
    }

    #[test]
    fn wait_succeeds_when_stopped_before_timeout() {
        let now = Cell::new(Instant::now());
        let mut polls = 0usize;
        let mut sleeps = Vec::new();
        let stopped = wait_until_stopped_with(
            Duration::from_millis(100),
            Duration::from_millis(10),
            || {
                polls += 1;
                polls >= 4
            },
            || now.get(),
            |d| {
                sleeps.push(d);
                now.set(now.get() + d);
            },
        );
        assert!(stopped);
        assert_eq!(sleeps, vec![Duration::from_millis(10); 3]);
    }

    #[test]
    fn wait_times_out_with_bounded_sleeps() {
        let now = Cell::new(Instant::now());
        let mut sleeps = Vec::new();
        let stopped = wait_until_stopped_with(
            Duration::from_millis(25),
            Duration::from_millis(10),
            || false,
            || now.get(),
            |d| {
                sleeps.push(d);
                now.set(now.get() + d);
            },
        );
        assert!(!stopped);
        assert_eq!(
            sleeps,
            vec![
                Duration::from_millis(10),
                Duration::from_millis(10),
                Duration::from_millis(5),
            ]
        );
    }

    #[test]
    fn wait_with_real_atomic_flag_succeeds_and_bounds_timeout() {
        let flag = Arc::new(AtomicBool::new(false));
        let worker_flag = flag.clone();
        let handle = thread::spawn(move || {
            thread::sleep(Duration::from_millis(15));
            worker_flag.store(true, Ordering::Release);
        });
        assert!(wait_until_stopped(
            Duration::from_millis(500),
            Duration::from_millis(5),
            || flag.load(Ordering::Acquire),
        ));
        let _ = handle.join();

        let started = Instant::now();
        let never = AtomicBool::new(false);
        assert!(!wait_until_stopped(
            Duration::from_millis(30),
            Duration::from_millis(5),
            || never.load(Ordering::Acquire),
        ));
        assert!(started.elapsed() >= Duration::from_millis(25));
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn cg_error_preserves_code_and_stopped_stream_is_not_would_block() {
        let err = cg_error_to_io_error("CGDisplayStream", "CannotComplete", 1004);
        assert_eq!(err.kind(), io::ErrorKind::Other);
        let msg = err.to_string();
        assert!(msg.contains("CGDisplayStream"));
        assert!(msg.contains("CannotComplete"));
        assert!(msg.contains("1004"));

        assert!(stopped_stream_error(false, 42).is_none());
        let stopped_err = stopped_stream_error(true, 42).expect("stopped stream must return error");
        assert_ne!(stopped_err.kind(), io::ErrorKind::WouldBlock);
        assert!(stopped_err.to_string().contains("42"));
    }
}
