use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{Mutex, Notify};

/// Async token-bucket / pacing speed limiter (bytes/sec, 0 = unlimited).
/// Supports live rate updates and immediate wake-up on cancellation or rate increase.
pub struct SpeedLimiter {
    rate_bps: AtomicU64,
    next_slot: Mutex<Option<Instant>>,
    rate_notify: Notify,
}

impl SpeedLimiter {
    pub fn new(rate_bps: u64) -> Self {
        Self {
            rate_bps: AtomicU64::new(rate_bps),
            next_slot: Mutex::new(None),
            rate_notify: Notify::new(),
        }
    }

    pub fn set_rate(&self, rate_bps: u64) {
        self.rate_bps.store(rate_bps, Ordering::Relaxed);
        // Reset accumulated pacing debt on rate change and wake sleeping tasks immediately.
        if let Ok(mut guard) = self.next_slot.try_lock() {
            *guard = None;
        }
        self.rate_notify.notify_waiters();
    }

    pub fn rate(&self) -> u64 {
        self.rate_bps.load(Ordering::Relaxed)
    }

    /// Waits if needed to respect the configured byte-per-second limit.
    pub async fn throttle(&self, bytes: u64) {
        let cancel = AtomicBool::new(false);
        let dummy = Notify::new();
        let _ = self.throttle_cancellable(bytes, &cancel, &dummy).await;
    }

    /// Waits to respect the configured limit, waking immediately if `cancel`
    /// is triggered, `cancel_notify` fires, or the rate is changed to unlimited.
    /// Returns `false` if cancelled while waiting.
    pub async fn throttle_cancellable(
        &self,
        bytes: u64,
        cancel: &AtomicBool,
        cancel_notify: &Notify,
    ) -> bool {
        if cancel.load(Ordering::Relaxed) {
            return false;
        }
        let rate = self.rate_bps.load(Ordering::Relaxed);
        if rate == 0 || bytes == 0 {
            return true;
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
            tokio::select! {
                _ = tokio::time::sleep(wait_until - now) => {}
                _ = cancel_notify.notified() => {
                    return !cancel.load(Ordering::Relaxed);
                }
                _ = self.rate_notify.notified() => {
                    return !cancel.load(Ordering::Relaxed);
                }
            }
        }
        !cancel.load(Ordering::Relaxed)
    }
}
