use serde::{Deserialize, Serialize};

/// Minimum remaining bytes before a segment can be split in half for another worker.
pub const DEFAULT_MIN_SPLIT_BYTES: u64 = 512 * 1024; // 512 KiB

/// Represents a byte range `[start, end)` being downloaded.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Segment {
    pub id: usize,
    pub start: u64,
    pub pos: u64,
    pub end: u64,
    #[serde(skip)]
    pub busy: bool,
    #[serde(skip)]
    pub last_progress_ms: u64,
}

impl Segment {
    pub fn remaining(&self) -> u64 {
        self.end.saturating_sub(self.pos)
    }

    pub fn is_done(&self) -> bool {
        self.pos >= self.end
    }
}

/// Pure segment planner: claims idle segments, dynamically splits the largest active
/// segment, and identifies stalled workers for takeover.
#[derive(Debug, Default)]
pub struct SegmentPlanner {
    pub segments: Vec<Segment>,
    next_id: usize,
}

impl SegmentPlanner {
    pub fn new(total_size: Option<u64>) -> Self {
        let end = total_size.unwrap_or(u64::MAX);
        Self {
            segments: vec![Segment {
                id: 0,
                start: 0,
                pos: 0,
                end,
                busy: false,
                last_progress_ms: 0,
            }],
            next_id: 1,
        }
    }

    pub fn from_saved(mut segments: Vec<Segment>) -> Self {
        for seg in &mut segments {
            seg.busy = false;
            seg.last_progress_ms = 0;
        }
        let next_id = segments.iter().map(|s| s.id).max().unwrap_or(0) + 1;
        Self { segments, next_id }
    }

    pub fn all_done(&self) -> bool {
        !self.segments.is_empty() && self.segments.iter().all(Segment::is_done)
    }

    pub fn total_downloaded(&self) -> u64 {
        self.segments
            .iter()
            .map(|s| s.pos.saturating_sub(s.start))
            .sum()
    }

    /// Claims an idle unfinished segment, or splits the largest active segment in half.
    pub fn claim_or_split(&mut self, now_ms: u64, min_split_bytes: u64) -> Option<usize> {
        if let Some(idx) = self.segments.iter().position(|s| !s.busy && !s.is_done()) {
            self.segments[idx].busy = true;
            self.segments[idx].last_progress_ms = now_ms;
            return Some(idx);
        }

        // Find the largest bounded segment that still has enough bytes to split.
        let (idx, rem) = self
            .segments
            .iter()
            .enumerate()
            .filter(|(_, s)| s.end != u64::MAX && !s.is_done())
            .map(|(i, s)| (i, s.remaining()))
            .max_by_key(|&(_, r)| r)?;

        if rem < min_split_bytes {
            return None;
        }

        let mid = self.segments[idx].pos + rem / 2;
        let old_end = self.segments[idx].end;
        self.segments[idx].end = mid;

        let new_id = self.next_id;
        self.next_id += 1;
        self.segments.push(Segment {
            id: new_id,
            start: mid,
            pos: mid,
            end: old_end,
            busy: true,
            last_progress_ms: now_ms,
        });
        Some(self.segments.len() - 1)
    }

    /// Returns indices of busy segments that have made no progress for `stall_timeout_ms`
    /// while other segments are actively downloading.
    pub fn find_stalled(&self, now_ms: u64, stall_timeout_ms: u64) -> Vec<usize> {
        let any_recent = self
            .segments
            .iter()
            .any(|s| s.busy && now_ms.saturating_sub(s.last_progress_ms) < stall_timeout_ms / 2);

        if !any_recent {
            return Vec::new();
        }

        self.segments
            .iter()
            .enumerate()
            .filter(|(_, s)| {
                s.busy
                    && !s.is_done()
                    && now_ms.saturating_sub(s.last_progress_ms) >= stall_timeout_ms
            })
            .map(|(i, _)| i)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_largest_segment_cleanly() {
        let mut p = SegmentPlanner::new(Some(10 * 1024 * 1024));
        let i0 = p.claim_or_split(100, DEFAULT_MIN_SPLIT_BYTES).unwrap();
        assert_eq!(i0, 0);

        let i1 = p.claim_or_split(100, DEFAULT_MIN_SPLIT_BYTES).unwrap();
        assert_eq!(i1, 1);
        assert_eq!(p.segments[0].end, 5 * 1024 * 1024);
        assert_eq!(p.segments[1].start, 5 * 1024 * 1024);
        assert_eq!(p.segments[1].end, 10 * 1024 * 1024);
    }

    #[test]
    fn refuses_split_below_minimum() {
        let mut p = SegmentPlanner::new(Some(256 * 1024));
        assert!(p.claim_or_split(0, DEFAULT_MIN_SPLIT_BYTES).is_some());
        assert!(p.claim_or_split(0, DEFAULT_MIN_SPLIT_BYTES).is_none());
    }
}
