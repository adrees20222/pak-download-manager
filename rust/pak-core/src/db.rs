use crate::diagnostics::{redact_url, DiagnosticEvent};
use crate::error::PakError;
use crate::identity::DownloadIdentity;
use crate::persistence::{AppStateFile, DownloadRecord, DownloadStatus};
use crate::planner::Segment;
use rusqlite::{params, Connection, OptionalExtension};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn status_to_str(s: DownloadStatus) -> &'static str {
    match s {
        DownloadStatus::Queued => "queued",
        DownloadStatus::Running => "running",
        DownloadStatus::Paused => "paused",
        DownloadStatus::Completed => "completed",
        DownloadStatus::Failed => "failed",
    }
}

fn str_to_status(s: &str) -> DownloadStatus {
    match s {
        "queued" => DownloadStatus::Queued,
        "running" => DownloadStatus::Running,
        "paused" => DownloadStatus::Paused,
        "completed" => DownloadStatus::Completed,
        "failed" => DownloadStatus::Failed,
        _ => DownloadStatus::Paused,
    }
}

#[derive(Clone, Debug)]
pub struct DomainProfile {
    pub host: String,
    pub optimal_conns: usize,
    pub success_count: u64,
    pub fail_count: u64,
    pub avg_bps: u64,
}

/// Authoritative SQLite (WAL) persistence for `pak-core`.
#[derive(Clone)]
pub struct EngineDb {
    conn: Arc<Mutex<Connection>>,
}

impl EngineDb {
    pub fn open(path: &Path) -> Result<Self, PakError> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(path)?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;

        conn.execute_batch(
            "
            CREATE TABLE IF NOT EXISTS schema_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS tasks (
                id INTEGER PRIMARY KEY,
                url TEXT NOT NULL,
                final_url TEXT NOT NULL DEFAULT '',
                filename TEXT NOT NULL,
                save_dir TEXT NOT NULL,
                category TEXT NOT NULL DEFAULT 'General',
                total_size INTEGER,
                downloaded INTEGER NOT NULL DEFAULT 0,
                resumable INTEGER NOT NULL DEFAULT 0,
                etag TEXT NOT NULL DEFAULT '',
                is_weak_etag INTEGER NOT NULL DEFAULT 0,
                last_modified TEXT NOT NULL DEFAULT '',
                expected_sha256 TEXT,
                status TEXT NOT NULL DEFAULT 'paused',
                error TEXT,
                created_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status);
            CREATE INDEX IF NOT EXISTS idx_tasks_filename ON tasks(filename);

            CREATE TABLE IF NOT EXISTS segments (
                task_id INTEGER NOT NULL,
                seg_id INTEGER NOT NULL,
                start_byte INTEGER NOT NULL,
                pos_byte INTEGER NOT NULL,
                end_byte INTEGER NOT NULL,
                PRIMARY KEY (task_id, seg_id),
                FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS domain_profiles (
                host TEXT PRIMARY KEY,
                optimal_conns INTEGER NOT NULL DEFAULT 8,
                success_count INTEGER NOT NULL DEFAULT 0,
                fail_count INTEGER NOT NULL DEFAULT 0,
                avg_bps INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS diagnostics_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                task_id INTEGER NOT NULL,
                ts_ms INTEGER NOT NULL,
                stage TEXT NOT NULL,
                detail TEXT NOT NULL,
                FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_diag_task ON diagnostics_events(task_id, id);
            ",
        )?;

        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        db.ensure_schema_v2()?;
        Ok(db)
    }

    pub fn open_in_memory() -> Result<Self, PakError> {
        let conn = Connection::open_in_memory()?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        let db = Self {
            conn: Arc::new(Mutex::new(conn)),
        };
        db.init_schema_for_test()?;
        db.ensure_schema_v2()?;
        Ok(db)
    }

    /// Idempotent additive Schema v2 migration:
    /// 1. Adds `task_uuid`, `checkpoint_revision`, `generation`, `locked_filename`,
    ///    `resource_snapshot_json`, `recovery_state`, and `task_checkpoints_prev` backup table.
    /// 2. Redacts any legacy plaintext signed `url` / `final_url` values and checkpoints WAL
    ///    so zero legacy URL secrets linger in `.db` or `.db-wal`.
    fn ensure_schema_v2(&self) -> Result<(), PakError> {
        let mut conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let mut existing_cols = std::collections::HashSet::new();
        {
            let mut stmt = conn.prepare("PRAGMA table_info(tasks)")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
            for name in rows.flatten() {
                existing_cols.insert(name);
            }
        }
        let additions = [
            ("task_uuid", "ALTER TABLE tasks ADD COLUMN task_uuid TEXT NOT NULL DEFAULT ''"),
            ("checkpoint_revision", "ALTER TABLE tasks ADD COLUMN checkpoint_revision INTEGER NOT NULL DEFAULT 0"),
            ("generation", "ALTER TABLE tasks ADD COLUMN generation INTEGER NOT NULL DEFAULT 1"),
            ("locked_filename", "ALTER TABLE tasks ADD COLUMN locked_filename TEXT NOT NULL DEFAULT ''"),
            ("resource_snapshot_json", "ALTER TABLE tasks ADD COLUMN resource_snapshot_json TEXT NOT NULL DEFAULT ''"),
            ("recovery_state", "ALTER TABLE tasks ADD COLUMN recovery_state TEXT"),
        ];
        for (col, sql) in additions {
            if !existing_cols.contains(col) {
                conn.execute(sql, [])?;
            }
        }
        conn.execute_batch(
            "
            CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_uuid ON tasks(task_uuid) WHERE task_uuid != '';
            CREATE TABLE IF NOT EXISTS task_checkpoints_prev (
                task_id INTEGER PRIMARY KEY,
                checkpoint_revision INTEGER NOT NULL,
                downloaded INTEGER NOT NULL,
                segments_json TEXT NOT NULL,
                saved_at INTEGER NOT NULL,
                FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS deleted_tasks (
                id INTEGER NOT NULL,
                task_uuid TEXT NOT NULL DEFAULT '',
                generation INTEGER NOT NULL DEFAULT 0,
                deleted_at INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (id, task_uuid)
            );
            ",
        )?;

        let redacted_done: Option<String> = conn
            .query_row(
                "SELECT value FROM schema_meta WHERE key = 'url_redaction_v2'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        if redacted_done.is_none() {
            let legacy_rows: Vec<(i64, String, String)> = {
                let mut stmt = conn.prepare("SELECT id, url, final_url FROM tasks")?;
                let iter = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
                iter.filter_map(|r| r.ok()).collect()
            };
            let tx = conn.transaction()?;
            for (id, u, fu) in legacy_rows {
                let ru = if u.is_empty() { String::new() } else { redact_url(&u) };
                let rfu = if fu.is_empty() { String::new() } else { redact_url(&fu) };
                tx.execute(
                    "UPDATE tasks SET url = ?1, final_url = ?2 WHERE id = ?3",
                    params![ru, rfu, id],
                )?;
            }
            tx.execute(
                "INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('url_redaction_v2', '1')",
                [],
            )?;
            tx.execute(
                "INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('schema_version', '2')",
                [],
            )?;
            tx.commit()?;
            let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        Ok(())
    }

    fn init_schema_for_test(&self) -> Result<(), PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        conn.execute_batch(
            "
            CREATE TABLE IF NOT EXISTS schema_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS tasks (
                id INTEGER PRIMARY KEY, url TEXT NOT NULL, final_url TEXT NOT NULL DEFAULT '',
                filename TEXT NOT NULL, save_dir TEXT NOT NULL, category TEXT NOT NULL DEFAULT 'General',
                total_size INTEGER, downloaded INTEGER NOT NULL DEFAULT 0, resumable INTEGER NOT NULL DEFAULT 0,
                etag TEXT NOT NULL DEFAULT '', is_weak_etag INTEGER NOT NULL DEFAULT 0,
                last_modified TEXT NOT NULL DEFAULT '', expected_sha256 TEXT,
                status TEXT NOT NULL DEFAULT 'paused', error TEXT,
                created_at INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS segments (
                task_id INTEGER NOT NULL, seg_id INTEGER NOT NULL,
                start_byte INTEGER NOT NULL, pos_byte INTEGER NOT NULL, end_byte INTEGER NOT NULL,
                PRIMARY KEY (task_id, seg_id),
                FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS domain_profiles (
                host TEXT PRIMARY KEY, optimal_conns INTEGER NOT NULL DEFAULT 8,
                success_count INTEGER NOT NULL DEFAULT 0, fail_count INTEGER NOT NULL DEFAULT 0,
                avg_bps INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS diagnostics_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL,
                ts_ms INTEGER NOT NULL, stage TEXT NOT NULL, detail TEXT NOT NULL,
                FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            );
            ",
        )?;
        Ok(())
    }

    pub fn upsert_task(&self, rec: &DownloadRecord, identity: Option<&DownloadIdentity>) -> Result<(), PakError> {
        self.upsert_task_durable(rec, identity, false)
    }

    /// Transactional checkpoint commit with:
    /// - Automatic allowlist-first redaction of `url` and `final_url` before SQLite/WAL write.
    /// - Monotonic `checkpoint_revision` enforcement (stale lower revisions never clobber newer state).
    /// - Prior known-good checkpoint backup into `task_checkpoints_prev`.
    /// - Optional `PRAGMA synchronous = FULL` durability flush for acknowledged pauses & critical commits.
    pub fn upsert_task_durable(
        &self,
        rec: &DownloadRecord,
        identity: Option<&DownloadIdentity>,
        sync_full: bool,
    ) -> Result<(), PakError> {
        let mut conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        if sync_full {
            let _ = conn.pragma_update(None, "synchronous", "FULL");
        }
        let tx = conn.transaction()?;
        let ts = now_ms();

        // Prevent resurrection of deleted tasks by late worker/flush writes.
        // Tombstone is keyed by (id, task_uuid) and NEVER cleared inside
        // upsert_task_durable; numeric ID reuse with a distinct new task_uuid
        // is allowed while the old (id, old_uuid, generation) stays permanently fenced.
        let tombstone_gen: Option<i64> = if !rec.task_uuid.is_empty() {
            tx.query_row(
                "SELECT generation FROM deleted_tasks WHERE task_uuid = ?1",
                params![rec.task_uuid],
                |r| r.get(0),
            )
            .optional()?
        } else {
            tx.query_row(
                "SELECT generation FROM deleted_tasks WHERE id = ?1 AND task_uuid = ''",
                params![rec.id as i64],
                |r| r.get(0),
            )
            .optional()?
        };
        if let Some(dead_gen) = tombstone_gen {
            if (rec.generation as i64) <= dead_gen || !rec.task_uuid.is_empty() {
                tx.commit()?;
                if sync_full {
                    let _ = conn.pragma_update(None, "synchronous", "NORMAL");
                }
                return Ok(());
            }
        }

        // Enforce monotonic revision & preserve prior valid checkpoint before overwriting.
        let existing: Option<(i64, i64)> = tx
            .query_row(
                "SELECT checkpoint_revision, downloaded FROM tasks WHERE id = ?1",
                params![rec.id as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((prev_rev, prev_dl)) = existing {
            if rec.checkpoint_revision > 0 && (rec.checkpoint_revision as i64) < prev_rev {
                // Reject stale out-of-order checkpoint without failing caller.
                tx.commit()?;
                if sync_full {
                    let _ = conn.pragma_update(None, "synchronous", "NORMAL");
                }
                return Ok(());
            }
            // Snapshot previous segments into `task_checkpoints_prev` when advancing revision.
            if prev_rev > 0 || prev_dl > 0 {
                let prev_segs: Vec<Segment> = {
                    let mut st = tx.prepare(
                        "SELECT seg_id, start_byte, pos_byte, end_byte FROM segments WHERE task_id = ?1 ORDER BY seg_id ASC",
                    )?;
                    let it = st.query_map(params![rec.id as i64], |sr| {
                        Ok(Segment {
                            id: sr.get::<_, i64>(0)?.max(0) as usize,
                            start: sr.get::<_, i64>(1)?.max(0) as u64,
                            pos: sr.get::<_, i64>(2)?.max(0) as u64,
                            end: sr.get::<_, i64>(3)?.max(0) as u64,
                            busy: false,
                            last_progress_ms: 0,
                        })
                    })?;
                    it.filter_map(|r| r.ok()).collect()
                };
                if let Ok(segs_json) = serde_json::to_string(&prev_segs) {
                    let _ = tx.execute(
                        "INSERT OR REPLACE INTO task_checkpoints_prev (task_id, checkpoint_revision, downloaded, segments_json, saved_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                        params![rec.id as i64, prev_rev, prev_dl, segs_json, ts],
                    );
                }
            }
        }

        let safe_url = if rec.url.is_empty() {
            String::new()
        } else {
            redact_url(&rec.url)
        };
        let safe_final_url = identity
            .map(|i| {
                if i.final_url.is_empty() {
                    String::new()
                } else {
                    redact_url(&i.final_url)
                }
            })
            .unwrap_or_default();
        let is_weak = identity
            .map(|i| i.is_weak_etag)
            .unwrap_or_else(|| rec.etag.starts_with("W/"));
        let locked_name = if rec.locked_filename.is_empty() {
            rec.filename.as_str()
        } else {
            rec.locked_filename.as_str()
        };

        tx.execute(
            "INSERT INTO tasks (
                id, task_uuid, url, final_url, filename, locked_filename, save_dir, category,
                total_size, downloaded, resumable, etag, is_weak_etag, last_modified,
                expected_sha256, status, error, checkpoint_revision, generation, recovery_state,
                created_at, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)
            ON CONFLICT(id) DO UPDATE SET
                task_uuid=CASE WHEN excluded.task_uuid != '' THEN excluded.task_uuid ELSE tasks.task_uuid END,
                url=excluded.url, final_url=excluded.final_url, filename=excluded.filename,
                locked_filename=CASE WHEN tasks.locked_filename != '' THEN tasks.locked_filename ELSE excluded.locked_filename END,
                save_dir=excluded.save_dir, category=excluded.category, total_size=excluded.total_size,
                downloaded=excluded.downloaded, resumable=excluded.resumable, etag=excluded.etag,
                is_weak_etag=excluded.is_weak_etag, last_modified=excluded.last_modified,
                expected_sha256=excluded.expected_sha256, status=excluded.status, error=excluded.error,
                checkpoint_revision=MAX(tasks.checkpoint_revision, excluded.checkpoint_revision),
                generation=MAX(tasks.generation, excluded.generation),
                recovery_state=excluded.recovery_state,
                updated_at=excluded.updated_at",
            params![
                rec.id as i64,
                rec.task_uuid,
                safe_url,
                safe_final_url,
                rec.filename,
                locked_name,
                rec.save_dir.to_string_lossy().as_ref(),
                rec.category,
                rec.total_size.map(|v| v as i64),
                rec.downloaded as i64,
                i32::from(rec.resumable),
                rec.etag,
                i32::from(is_weak),
                rec.last_modified,
                rec.expected_sha256,
                status_to_str(rec.status),
                rec.error,
                rec.checkpoint_revision as i64,
                rec.generation.max(1) as i64,
                rec.recovery_state,
                rec.created_at,
                ts,
            ],
        )?;

        tx.execute("DELETE FROM segments WHERE task_id = ?1", params![rec.id as i64])?;
        for seg in &rec.segments {
            tx.execute(
                "INSERT INTO segments (task_id, seg_id, start_byte, pos_byte, end_byte) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![
                    rec.id as i64,
                    seg.id as i64,
                    seg.start as i64,
                    seg.pos as i64,
                    seg.end as i64,
                ],
            )?;
        }
        tx.commit()?;
        if sync_full {
            let _ = conn.pragma_update(None, "synchronous", "NORMAL");
        }
        Ok(())
    }

    pub fn get_task_by_uuid(
        &self,
        task_uuid: &str,
    ) -> Result<Option<(DownloadRecord, DownloadIdentity)>, PakError> {
        let trimmed = task_uuid.trim();
        if trimmed.is_empty() {
            return Ok(None);
        }
        let id_opt: Option<i64> = {
            let conn = self.conn.lock().map_err(|_| {
                PakError::Io(std::io::Error::other("DB lock poisoned"))
            })?;
            conn.query_row(
                "SELECT id FROM tasks WHERE task_uuid = ?1",
                params![trimmed],
                |r| r.get(0),
            )
            .optional()?
        };
        match id_opt {
            Some(id) if id >= 0 => self.get_task(id as u64),
            _ => Ok(None),
        }
    }

    pub fn get_prev_checkpoint(
        &self,
        task_id: u64,
    ) -> Result<Option<(u64, u64, Vec<Segment>)>, PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let row: Option<(i64, i64, String)> = conn
            .query_row(
                "SELECT checkpoint_revision, downloaded, segments_json FROM task_checkpoints_prev WHERE task_id = ?1",
                params![task_id as i64],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        match row {
            Some((rev, dl, json)) => {
                let segs: Vec<Segment> = serde_json::from_str(&json).unwrap_or_default();
                Ok(Some((rev.max(0) as u64, dl.max(0) as u64, segs)))
            }
            None => Ok(None),
        }
    }

    pub fn get_task(
        &self,
        task_id: u64,
    ) -> Result<Option<(DownloadRecord, DownloadIdentity)>, PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other(
                "DB lock poisoned",
            ))
        })?;
        let row = conn
            .query_row(
                "SELECT id, task_uuid, url, final_url, filename, locked_filename, save_dir, category,
                        total_size, downloaded, resumable, etag, is_weak_etag, last_modified,
                        expected_sha256, status, error, checkpoint_revision, generation, recovery_state, created_at
                 FROM tasks WHERE id = ?1",
                params![task_id as i64],
                |r| {
                    let id: i64 = r.get(0)?;
                    let task_uuid: String = r.get(1)?;
                    let url: String = r.get(2)?;
                    let final_url: String = r.get(3)?;
                    let filename: String = r.get(4)?;
                    let locked_filename: String = r.get(5)?;
                    let save_dir: String = r.get(6)?;
                    let category: String = r.get(7)?;
                    let total_size: Option<i64> = r.get(8)?;
                    let downloaded: i64 = r.get(9)?;
                    let resumable: i32 = r.get(10)?;
                    let etag: String = r.get(11)?;
                    let is_weak_etag: i32 = r.get(12)?;
                    let last_modified: String = r.get(13)?;
                    let expected_sha256: Option<String> = r.get(14)?;
                    let status_s: String = r.get(15)?;
                    let error: Option<String> = r.get(16)?;
                    let cp_rev: i64 = r.get(17)?;
                    let gen_val: i64 = r.get(18)?;
                    let recovery_state: Option<String> = r.get(19)?;
                    let created_at: i64 = r.get(20)?;

                    let rec = DownloadRecord {
                        id: id.max(0) as u64,
                        task_uuid,
                        url: url.clone(),
                        filename,
                        locked_filename,
                        save_dir: std::path::PathBuf::from(save_dir),
                        category,
                        total_size: total_size.map(|v| v.max(0) as u64),
                        downloaded: downloaded.max(0) as u64,
                        resumable: resumable != 0,
                        etag: etag.clone(),
                        last_modified: last_modified.clone(),
                        expected_sha256,
                        status: str_to_status(&status_s),
                        error,
                        checkpoint_revision: cp_rev.max(0) as u64,
                        generation: gen_val.max(1) as u64,
                        recovery_state,
                        segments: Vec::new(),
                        created_at,
                    };
                    let identity = DownloadIdentity {
                        canonical_url: url,
                        final_url,
                        total_size: rec.total_size,
                        etag: if etag.is_empty() { None } else { Some(etag) },
                        is_weak_etag: is_weak_etag != 0,
                        last_modified: if last_modified.is_empty() {
                            None
                        } else {
                            Some(last_modified)
                        },
                        accept_ranges: rec.resumable,
                        locked_filename: rec.locked_filename.clone(),
                        ..Default::default()
                    };
                    Ok((rec, identity))
                },
            )
            .optional()?;

        let Some((mut rec, identity)) = row else {
            return Ok(None);
        };

        let mut seg_stmt = conn.prepare(
            "SELECT seg_id, start_byte, pos_byte, end_byte FROM segments WHERE task_id = ?1 ORDER BY seg_id ASC",
        )?;
        let segs = seg_stmt.query_map(params![rec.id as i64], |sr| {
            Ok(Segment {
                id: sr.get::<_, i64>(0)?.max(0) as usize,
                start: sr.get::<_, i64>(1)?.max(0) as u64,
                pos: sr.get::<_, i64>(2)?.max(0) as u64,
                end: sr.get::<_, i64>(3)?.max(0) as u64,
                busy: false,
                last_progress_ms: 0,
            })
        })?;
        for s in segs {
            rec.segments.push(s?);
        }
        Ok(Some((rec, identity)))
    }

    pub fn delete_task(&self, task_id: u64) -> Result<(), PakError> {
        let mut conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other(
                "DB lock poisoned",
            ))
        })?;
        let tx = conn.transaction()?;
        let existing: (String, i64) = tx
            .query_row(
                "SELECT task_uuid, generation FROM tasks WHERE id = ?1",
                params![task_id as i64],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .unwrap_or_else(|| (String::new(), 1));
        tx.execute(
            "INSERT OR REPLACE INTO deleted_tasks (id, task_uuid, generation, deleted_at) VALUES (?1, ?2, ?3, ?4)",
            params![task_id as i64, existing.0, existing.1, now_ms()],
        )?;
        tx.execute("DELETE FROM tasks WHERE id = ?1", params![task_id as i64])?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_tasks(&self, query: Option<&str>, limit: usize, offset: usize) -> Result<Vec<DownloadRecord>, PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let pattern = query
            .map(|q| format!("%{}%", q.trim()))
            .unwrap_or_else(|| "%".to_string());
        let mut stmt = conn.prepare(
            "SELECT id, task_uuid, url, filename, locked_filename, save_dir, category, total_size,
                    downloaded, resumable, etag, last_modified, expected_sha256, status, error,
                    checkpoint_revision, generation, recovery_state, created_at
             FROM tasks
             WHERE filename LIKE ?1 OR url LIKE ?1
             ORDER BY created_at DESC, id DESC
             LIMIT ?2 OFFSET ?3",
        )?;
        let rows = stmt.query_map(params![pattern, limit as i64, offset as i64], |r| {
            let id: i64 = r.get(0)?;
            let total_size: Option<i64> = r.get(7)?;
            let downloaded: i64 = r.get(8)?;
            let resumable: i32 = r.get(9)?;
            let status_s: String = r.get(13)?;
            let cp_rev: i64 = r.get(15)?;
            let gen_val: i64 = r.get(16)?;
            Ok(DownloadRecord {
                id: id.max(0) as u64,
                task_uuid: r.get(1)?,
                url: r.get(2)?,
                filename: r.get(3)?,
                locked_filename: r.get(4)?,
                save_dir: std::path::PathBuf::from(r.get::<_, String>(5)?),
                category: r.get(6)?,
                total_size: total_size.map(|v| v.max(0) as u64),
                downloaded: downloaded.max(0) as u64,
                resumable: resumable != 0,
                etag: r.get(10)?,
                last_modified: r.get(11)?,
                expected_sha256: r.get(12)?,
                status: str_to_status(&status_s),
                error: r.get(14)?,
                checkpoint_revision: cp_rev.max(0) as u64,
                generation: gen_val.max(1) as u64,
                recovery_state: r.get(17)?,
                segments: Vec::new(),
                created_at: r.get(18)?,
            })
        })?;

        let mut out = Vec::new();
        for row in rows {
            let mut rec = row?;
            let mut seg_stmt = conn.prepare(
                "SELECT seg_id, start_byte, pos_byte, end_byte FROM segments WHERE task_id = ?1 ORDER BY seg_id ASC",
            )?;
            let segs = seg_stmt.query_map(params![rec.id as i64], |sr| {
                Ok(Segment {
                    id: sr.get::<_, i64>(0)?.max(0) as usize,
                    start: sr.get::<_, i64>(1)?.max(0) as u64,
                    pos: sr.get::<_, i64>(2)?.max(0) as u64,
                    end: sr.get::<_, i64>(3)?.max(0) as u64,
                    busy: false,
                    last_progress_ms: 0,
                })
            })?;
            for s in segs {
                rec.segments.push(s?);
            }
            out.push(rec);
        }
        Ok(out)
    }

    pub fn append_diagnostic(&self, task_id: u64, stage: &str, detail: &str) -> Result<(), PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        conn.execute(
            "INSERT INTO diagnostics_events (task_id, ts_ms, stage, detail) VALUES (?1, ?2, ?3, ?4)",
            params![task_id as i64, now_ms(), stage, redact_url(detail)],
        )?;
        Ok(())
    }

    pub fn get_diagnostics(&self, task_id: u64) -> Result<Vec<DiagnosticEvent>, PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let mut stmt = conn.prepare(
            "SELECT ts_ms, stage, detail FROM diagnostics_events WHERE task_id = ?1 ORDER BY id ASC",
        )?;
        let rows = stmt.query_map(params![task_id as i64], |r| {
            Ok(DiagnosticEvent {
                ts_ms: r.get(0)?,
                stage: r.get(1)?,
                detail: r.get(2)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_optimal_conns(&self, host: &str) -> Result<Option<usize>, PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let res: Option<i64> = conn
            .query_row(
                "SELECT optimal_conns FROM domain_profiles WHERE host = ?1",
                params![host],
                |r| r.get(0),
            )
            .optional()?;
        Ok(res.map(|v| v.clamp(1, 32) as usize))
    }

    pub fn record_domain_outcome(
        &self,
        host: &str,
        conns_used: usize,
        avg_bps: u64,
        success: bool,
    ) -> Result<(), PakError> {
        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        let ts = now_ms();
        let existing: Option<(i64, i64, i64, i64)> = conn
            .query_row(
                "SELECT optimal_conns, success_count, fail_count, avg_bps FROM domain_profiles WHERE host = ?1",
                params![host],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;

        let (opt, succ, fail, new_bps) = match existing {
            Some((old_opt, s, f, old_bps)) => {
                let next_opt = if success {
                    conns_used.clamp(1, 32) as i64
                } else {
                    (old_opt / 2).max(2)
                };
                let avg = if old_bps == 0 {
                    avg_bps as i64
                } else {
                    (old_bps + avg_bps as i64) / 2
                };
                (
                    next_opt,
                    s + i64::from(success),
                    f + i64::from(!success),
                    avg,
                )
            }
            None => (
                conns_used.clamp(1, 32) as i64,
                i64::from(success),
                i64::from(!success),
                avg_bps as i64,
            ),
        };

        conn.execute(
            "INSERT INTO domain_profiles (host, optimal_conns, success_count, fail_count, avg_bps, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(host) DO UPDATE SET
                optimal_conns=excluded.optimal_conns,
                success_count=excluded.success_count,
                fail_count=excluded.fail_count,
                avg_bps=excluded.avg_bps,
                updated_at=excluded.updated_at",
            params![host, opt, succ, fail, new_bps, ts],
        )?;
        Ok(())
    }

    /// One-time atomic migration from legacy `AppStateFile` JSON.
    pub fn migrate_from_legacy_json(&self, legacy_json: &Path) -> Result<usize, PakError> {
        if !legacy_json.exists() {
            return Ok(0);
        }
        let already = {
            let conn = self.conn.lock().map_err(|_| {
                PakError::Io(std::io::Error::other("DB lock poisoned"))
            })?;
            let val: Option<String> = conn
                .query_row(
                    "SELECT value FROM schema_meta WHERE key = 'migrated_legacy_json'",
                    [],
                    |r| r.get(0),
                )
                .optional()?;
            val.is_some()
        };
        if already {
            return Ok(0);
        }

        let bytes = std::fs::read(legacy_json)?;
        let state: AppStateFile = serde_json::from_slice(&bytes)?;
        let count = state.downloads.len();
        for rec in &state.downloads {
            self.upsert_task(rec, None)?;
        }

        let conn = self.conn.lock().map_err(|_| {
            PakError::Io(std::io::Error::other("DB lock poisoned"))
        })?;
        conn.execute(
            "INSERT OR REPLACE INTO schema_meta (key, value) VALUES ('migrated_legacy_json', '1')",
            [],
        )?;
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn sqlite_roundtrip_and_domain_profile() {
        let db = EngineDb::open_in_memory().unwrap();
        let rec = DownloadRecord {
            id: 7,
            url: "https://cdn.example.com/file.zip?token=abc".into(),
            filename: "file.zip".into(),
            save_dir: PathBuf::from("."),
            total_size: Some(1024),
            downloaded: 512,
            resumable: true,
            etag: "\"v1\"".into(),
            status: DownloadStatus::Paused,
            segments: vec![Segment {
                id: 0,
                start: 0,
                pos: 512,
                end: 1024,
                busy: false,
                last_progress_ms: 0,
            }],
            created_at: 100,
            ..Default::default()
        };
        db.upsert_task(&rec, None).unwrap();
        let (loaded, loaded_id) = db.get_task(7).unwrap().expect("task 7 should exist");
        assert_eq!(loaded.segments.len(), 1);
        assert_eq!(loaded.segments[0].pos, 512);
        assert_eq!(loaded_id.etag.as_deref(), Some("\"v1\""));

        let listed = db.list_tasks(Some("file"), 10, 0).unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].segments.len(), 1);
        assert_eq!(listed[0].segments[0].pos, 512);

        db.append_diagnostic(7, "probe", "https://cdn.example.com/file.zip?token=secret999")
            .unwrap();
        let diags = db.get_diagnostics(7).unwrap();
        assert!(!diags[0].detail.contains("secret999"));

        db.delete_task(7).unwrap();
        assert!(db.get_task(7).unwrap().is_none());

        // Late checkpoint write for deleted task 7 must NOT resurrect it.
        db.upsert_task(&rec, None).unwrap();
        assert!(db.get_task(7).unwrap().is_none());

        // Reusing numeric id 7 with a distinct new task_uuid succeeds while old UUID stays fenced.
        let mut reused = rec.clone();
        reused.task_uuid = "uuid-new-reused-7".to_string();
        reused.generation = 1;
        db.upsert_task(&reused, None).unwrap();
        let loaded_new = db.get_task(7).unwrap().unwrap().0;
        assert_eq!(loaded_new.task_uuid, "uuid-new-reused-7");
        db.upsert_task(&rec, None).unwrap();
        assert_eq!(db.get_task(7).unwrap().unwrap().0.task_uuid, "uuid-new-reused-7");

        db.record_domain_outcome("cdn.example.com", 12, 5_000_000, true)
            .unwrap();
        assert_eq!(db.get_optimal_conns("cdn.example.com").unwrap(), Some(12));
        db.record_domain_outcome("cdn.example.com", 12, 0, false)
            .unwrap();
        assert_eq!(db.get_optimal_conns("cdn.example.com").unwrap(), Some(6));
    }

    #[test]
    fn sqlite_redacts_canaries_across_db_and_wal_and_enforces_monotonic_revisions() {
        let dir = std::env::temp_dir().join(format!("pak_db_sec_v2_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("pakdm_test.db");

        const CANARY_URL: &str = "CANARY_SECRET_AMZ_SIG_9876543210";
        const CANARY_FINAL: &str = "CANARY_FINAL_CUSTOM_KEY_11223344";

        let db = EngineDb::open(&db_path).unwrap();
        let rec1 = DownloadRecord {
            id: 42,
            task_uuid: "uuid-task-0042".into(),
            url: format!("https://cdn.example/f.bin?X-Amz-Signature={CANARY_URL}&id=9"),
            filename: "movie.mkv".into(),
            locked_filename: "movie.mkv".into(),
            save_dir: dir.clone(),
            total_size: Some(8000),
            downloaded: 5000,
            resumable: true,
            checkpoint_revision: 14,
            generation: 2,
            status: DownloadStatus::Paused,
            segments: vec![Segment {
                id: 0,
                start: 0,
                pos: 5000,
                end: 8000,
                busy: false,
                last_progress_ms: 0,
            }],
            ..Default::default()
        };
        let id_info = DownloadIdentity {
            canonical_url: rec1.url.clone(),
            final_url: format!("https://storage.example/obj?custom_tok={CANARY_FINAL}"),
            total_size: Some(8000),
            etag: Some("\"strong-e\"".into()),
            is_weak_etag: false,
            last_modified: None,
            accept_ranges: true,
            ..Default::default()
        };
        db.upsert_task_durable(&rec1, Some(&id_info), true).unwrap();

        // Stale lower revision (rev 12 < 14) must be ignored!
        let stale = DownloadRecord {
            downloaded: 4800,
            checkpoint_revision: 12,
            ..rec1.clone()
        };
        db.upsert_task(&stale, None).unwrap();
        let (loaded, loaded_id) = db.get_task_by_uuid("uuid-task-0042").unwrap().unwrap();
        assert_eq!(loaded.downloaded, 5000);
        assert_eq!(loaded.checkpoint_revision, 14);
        assert_eq!(loaded.locked_filename, "movie.mkv");
        assert!(!loaded.url.contains(CANARY_URL));
        assert!(!loaded_id.final_url.contains(CANARY_FINAL));

        // Advance to rev 15 -> rev 14 preserved in task_checkpoints_prev
        let rec2 = DownloadRecord {
            downloaded: 6000,
            checkpoint_revision: 15,
            ..rec1
        };
        db.upsert_task_durable(&rec2, Some(&id_info), true).unwrap();
        let (prev_rev, prev_dl, prev_segs) = db.get_prev_checkpoint(42).unwrap().unwrap();
        assert_eq!(prev_rev, 14);
        assert_eq!(prev_dl, 5000);
        assert_eq!(prev_segs.len(), 1);
        drop(db);

        // Scan raw SQLite DB + WAL + SHM bytes for zero plaintext canary leaks!
        for fname in ["pakdm_test.db", "pakdm_test.db-wal", "pakdm_test.db-shm"] {
            let p = dir.join(fname);
            if p.exists() {
                let raw = std::fs::read(&p).unwrap();
                let as_lossy = String::from_utf8_lossy(&raw);
                assert!(!as_lossy.contains(CANARY_URL), "Plaintext URL canary leaked in {fname}!");
                assert!(!as_lossy.contains(CANARY_FINAL), "Plaintext final_url canary leaked in {fname}!");
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
