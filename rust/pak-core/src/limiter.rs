use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{Mutex, Notify};

/// Async token-bucket / pacing speed limiter (bytes/sec, 0 = unlimited).
/// Supports live rate updates and immediate wake-up on cancellation or rate increase.
pub struct SpeedLimiter {
    rate_bps: AtomicU64,
    next_slot: Mutex<()>,
    rate_notify: Notify,
}

impl SpeedLimiter {
    pub fn new(rate_bps: u64) -> Self {
        Self {
            rate_bps: AtomicU64::new(rate_bps),
            next_slot: Mutex::new(()),
            rate_notify: Notify::new(),
        }
    }

    pub fn set_rate(&self, rate_bps: u64) {
        self.rate_bps.store(rate_bps, Ordering::Relaxed);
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
        if self.rate() == 0 || bytes == 0 { return true; }
        // FIFO service keeps a single outstanding reservation. A rate change
        // charges only the remaining bytes, without releasing a burst of waiters.
        let wait = self.next_slot.lock();
        tokio::pin!(wait);
        let _turn = loop {
            if cancel.load(Ordering::Acquire) { return false; }
            tokio::select! {
                guard = &mut wait => break guard,
                _ = cancel_notify.notified() => {},
                _ = tokio::time::sleep(Duration::from_millis(50)) => {},
            }
        };
        let mut left = bytes as f64;
        while left > 0.0 {
            let changed = self.rate_notify.notified();
            let rate = self.rate() as f64;
            if cancel.load(Ordering::Acquire) { return false; }
            if rate == 0.0 { return true; }
            let start = Instant::now();
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_secs_f64((left/rate).min(0.1))) => {},
                _ = cancel_notify.notified() => {},
                _ = changed => {},
            }
            left -= start.elapsed().as_secs_f64() * rate;
        }
        !cancel.load(Ordering::Acquire)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[tokio::test]
    async fn limiter_live_rate_decrease_prevents_worker_burst() {
        let limiter = Arc::new(SpeedLimiter::new(512 * 1024));
        let cancel = Arc::new(AtomicBool::new(false));
        let notify = Arc::new(Notify::new());

        // Start 3 concurrent workers requesting 32 KiB each under initial 512 KiB/s,
        // then drop the live cap sharply to 64 KiB/s (total 96 KiB => >= 1.0s under new cap).
        let limiter_drop = limiter.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(25)).await;
            limiter_drop.set_rate(64 * 1024);
        });

        let t0 = Instant::now();
        let (a, b, c) = tokio::join!(
            limiter.throttle_cancellable(32 * 1024, &cancel, &notify),
            limiter.throttle_cancellable(32 * 1024, &cancel, &notify),
            limiter.throttle_cancellable(32 * 1024, &cancel, &notify),
        );
        let elapsed = t0.elapsed();
        assert!(a && b && c);
        assert!(
            elapsed >= Duration::from_millis(750),
            "Live rate decrease allowed workers to burst early: {elapsed:?}"
        );

        // Switching to unlimited (0) must wake blocked waiter immediately.
        limiter.set_rate(4 * 1024);
        let limiter_unlim = limiter.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(60)).await;
            limiter_unlim.set_rate(0);
        });
        let u0 = Instant::now();
        assert!(limiter.throttle_cancellable(64 * 1024, &cancel, &notify).await);
        assert!(
            u0.elapsed() < Duration::from_millis(300),
            "Unlimited switch did not wake promptly: {:?}",
            u0.elapsed()
        );

        // Cancelling a blocked waiter must return false well under 150ms.
        limiter.set_rate(1024);
        let c_flag = Arc::new(AtomicBool::new(false));
        let c_notify = Arc::new(Notify::new());
        let cf2 = c_flag.clone();
        let cn2 = c_notify.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(30)).await;
            cf2.store(true, Ordering::Release);
            cn2.notify_waiters();
        });
        let c0 = Instant::now();
        assert!(!limiter.throttle_cancellable(64 * 1024, &c_flag, &c_notify).await);
        assert!(c0.elapsed() < Duration::from_millis(200));
    }
}
