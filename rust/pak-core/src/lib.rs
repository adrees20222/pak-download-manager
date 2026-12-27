//! Core download engine for Pak Download Manager.
//! Strictly safe Rust (`unsafe_code` denied at workspace level).

pub mod adblock_engine;
pub mod archive_guard;
pub mod db;
pub mod diagnostics;
pub mod dns;
pub mod engine;
pub mod error;
pub mod identity;
pub mod limiter;
pub mod multi_source;
pub mod persistence;
pub mod planner;
pub mod rules;
pub mod security;
pub mod torrent;
pub mod verifier;

pub use archive_guard::{safe_extract_zip, ArchiveGuardLimits};
pub use db::{DomainProfile, EngineDb};
pub use diagnostics::{redact_header, redact_url, DiagnosticEvent};
pub use engine::{
    download_file, probe_candidate, probe_url, verify_existing_partial_against_candidate,
    DownloadConfig, HeldCandidateStream, ProbeInfo, ProgressSnapshot,
};
pub use error::{InterruptionReason, PakError};
pub use identity::{CandidateProbeResult, DownloadIdentity, ReplacementDecision};
pub use limiter::SpeedLimiter;
pub use multi_source::validate_verified_mirrors;
pub use persistence::{load_state, save_state_atomic, AppStateFile, DownloadRecord, DownloadStatus};
pub use planner::{Segment, SegmentPlanner};
pub use rules::{verify_signed_rules, DeclarativeSiteRule, SignedRulesBundle};
pub use torrent::{download_torrent, TorrentProgress};
pub use verifier::{verify_file_digests, TrustState, VerificationReport};
