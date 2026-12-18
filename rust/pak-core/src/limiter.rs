use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::Mutex;

/// Async token-bucket / pacing speed limiter (bytes/sec, 0 = unlimited).
pub struct SpeedLimiter {
    rate_bps: AtomicU64,
    next_slot: Mutex<Option<Instant>>,
}

impl SpeedLimiter {
    pub fn new(rate_bps: u64) -> Self {
        Self {
            rate_bps: AtomicU64::new(rate_bps),
            next_slot: Mutex::new(None),
        }
    }

    pub fn set_rate(&self, rate_bps: u64) {
        self.rate_bps.store(rate_bps, Ordering::Relaxed);
    }

    pub fn rate(&self) -> u64 {
        self.rate_bps.load(Ordering::Relaxed)
    }

    /// Waits if needed to respect the configured byte-per-second limit.
    pub async fn throttle(&self, bytes: u64) {
        let rate = self.rate_bps.load(Ordering::Relaxed);
        if rate == 0 || bytes == 0 {
            return;
        }

        let wait_until = {
            let mut guard = self.next_slot.lock().await;
            let now = Instant::now();
            let base = guard.unwrap_or(now).max(now);
            let step = Duration::from_secs_f64(bytes as f64 / rate as f64);
            *guard = Some(base + step);
            base
        };

        let now = Instant::now();
        if wait_until > now {
            tokio::time::sleep(wait_until - now).await;
        }
    }
}
