//! SQLite WAL 增量缓存层，表结构与 macOS `UsageCacheStore` 完全同构。

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::models::{ProviderSnapshot, UsageSource};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyModelAccumulator {
    pub tokens: i64,
    pub input_tokens: i64,
    pub cache_read_tokens: i64,
    pub output_tokens: i64,
    pub steps: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyFileSummary {
    pub daily_tokens: BTreeMap<String, i64>,
    pub models: BTreeMap<String, AgyModelAccumulator>,
    pub input_tokens: i64,
    pub cache_read_tokens: i64,
    pub output_tokens: i64,
    pub longest_turn_sec: i64,
}

impl AgyFileSummary {
    pub const fn total_tokens(&self) -> i64 {
        self.input_tokens + self.cache_read_tokens + self.output_tokens
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgyCacheEntry {
    pub conv_id: String,
    pub path: String,
    pub mtime_ms: i64,
    pub file_size: i64,
    pub summary: AgyFileSummary,
}

pub struct UsageCacheStore {
    conn: Connection,
}

impl UsageCacheStore {
    /// Windows 默认位于 `%LOCALAPPDATA%\Tokscape\cache.sqlite`。
    pub fn default_database_path() -> PathBuf {
        if let Ok(local_app_data) = std::env::var("LOCALAPPDATA")
            && !local_app_data.is_empty()
        {
            return PathBuf::from(local_app_data)
                .join("Tokscape")
                .join("cache.sqlite");
        }
        if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME"))
            && !home.is_empty()
        {
            return PathBuf::from(home).join(".tokscape").join("cache.sqlite");
        }
        PathBuf::from("cache.sqlite")
    }

    pub fn open(database_path: &Path) -> rusqlite::Result<Self> {
        if let Some(parent) = database_path.parent()
            && !parent.as_os_str().is_empty()
        {
            let _ = fs::create_dir_all(parent);
        }
        let conn = Connection::open(database_path)?;
        Self::configure_and_migrate(&conn)?;
        Ok(Self { conn })
    }

    pub fn open_in_memory() -> rusqlite::Result<Self> {
        let conn = Connection::open_in_memory()?;
        Self::configure_and_migrate(&conn)?;
        Ok(Self { conn })
    }

    fn configure_and_migrate(conn: &Connection) -> rusqlite::Result<()> {
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS agy_file_cache (
                conv_id TEXT PRIMARY KEY,
                path TEXT NOT NULL,
                mtime_ms INTEGER NOT NULL,
                file_size INTEGER NOT NULL,
                longest_turn_sec INTEGER NOT NULL,
                input_tokens INTEGER NOT NULL,
                cache_read_tokens INTEGER NOT NULL,
                output_tokens INTEGER NOT NULL,
                daily_json TEXT NOT NULL,
                models_json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS provider_snapshot_cache (
                source TEXT PRIMARY KEY,
                payload_json TEXT NOT NULL,
                fetched_at REAL NOT NULL
            );
            ",
        )
    }

    pub fn load_agy_file_entries(&self) -> rusqlite::Result<HashMap<String, AgyCacheEntry>> {
        let mut stmt = self.conn.prepare(
            "SELECT conv_id, path, mtime_ms, file_size, longest_turn_sec,
                    input_tokens, cache_read_tokens, output_tokens, daily_json, models_json
             FROM agy_file_cache;",
        )?;

        let mut result = HashMap::new();
        let rows = stmt.query_map([], |row| {
            let conv_id: String = row.get(0)?;
            let path: String = row.get(1)?;
            let mtime_ms: i64 = row.get(2)?;
            let file_size: i64 = row.get(3)?;
            let longest_turn_sec: i64 = row.get(4)?;
            let input_tokens: i64 = row.get(5)?;
            let cache_read_tokens: i64 = row.get(6)?;
            let output_tokens: i64 = row.get(7)?;
            let daily_json: String = row.get(8)?;
            let models_json: String = row.get(9)?;
            Ok((
                conv_id,
                path,
                mtime_ms,
                file_size,
                longest_turn_sec,
                input_tokens,
                cache_read_tokens,
                output_tokens,
                daily_json,
                models_json,
            ))
        })?;

        for row in rows.flatten() {
            let daily_tokens = serde_json::from_str(&row.8).unwrap_or_default();
            let models = serde_json::from_str(&row.9).unwrap_or_default();
            let entry = AgyCacheEntry {
                conv_id: row.0.clone(),
                path: row.1,
                mtime_ms: row.2,
                file_size: row.3,
                summary: AgyFileSummary {
                    daily_tokens,
                    models,
                    input_tokens: row.5,
                    cache_read_tokens: row.6,
                    output_tokens: row.7,
                    longest_turn_sec: row.4,
                },
            };
            result.insert(row.0, entry);
        }
        Ok(result)
    }

    pub fn upsert_agy_file_entries(&mut self, entries: &[AgyCacheEntry]) -> rusqlite::Result<()> {
        if entries.is_empty() {
            return Ok(());
        }
        let tx = self.conn.transaction()?;
        {
            let mut stmt = tx.prepare(
                "INSERT INTO agy_file_cache (
                    conv_id, path, mtime_ms, file_size, longest_turn_sec,
                    input_tokens, cache_read_tokens, output_tokens, daily_json, models_json
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                ON CONFLICT(conv_id) DO UPDATE SET
                    path = excluded.path,
                    mtime_ms = excluded.mtime_ms,
                    file_size = excluded.file_size,
                    longest_turn_sec = excluded.longest_turn_sec,
                    input_tokens = excluded.input_tokens,
                    cache_read_tokens = excluded.cache_read_tokens,
                    output_tokens = excluded.output_tokens,
                    daily_json = excluded.daily_json,
                    models_json = excluded.models_json;",
            )?;
            for entry in entries {
                let daily_json =
                    serde_json::to_string(&entry.summary.daily_tokens).unwrap_or_default();
                let models_json = serde_json::to_string(&entry.summary.models).unwrap_or_default();
                stmt.execute(params![
                    entry.conv_id,
                    entry.path,
                    entry.mtime_ms,
                    entry.file_size,
                    entry.summary.longest_turn_sec,
                    entry.summary.input_tokens,
                    entry.summary.cache_read_tokens,
                    entry.summary.output_tokens,
                    daily_json,
                    models_json,
                ])?;
            }
        }
        tx.commit()
    }

    pub fn prune_agy_entries(&mut self, active_ids: &HashSet<String>) -> rusqlite::Result<()> {
        let existing_ids: Vec<String> = self
            .conn
            .prepare("SELECT conv_id FROM agy_file_cache;")?
            .query_map([], |row| row.get(0))?
            .filter_map(Result::ok)
            .collect();

        let stale_ids: Vec<String> = existing_ids
            .into_iter()
            .filter(|id| !active_ids.contains(id))
            .collect();
        if stale_ids.is_empty() {
            return Ok(());
        }

        let tx = self.conn.transaction()?;
        {
            let mut stmt = tx.prepare("DELETE FROM agy_file_cache WHERE conv_id = ?1;")?;
            for id in stale_ids {
                stmt.execute(params![id])?;
            }
        }
        tx.commit()
    }

    pub fn load_snapshot(&self, source: UsageSource) -> rusqlite::Result<Option<ProviderSnapshot>> {
        let json: Option<String> = self
            .conn
            .query_row(
                "SELECT payload_json FROM provider_snapshot_cache WHERE source = ?1;",
                params![source.as_str()],
                |row| row.get(0),
            )
            .optional()?;
        Ok(json.and_then(|s| serde_json::from_str(&s).ok()))
    }

    pub fn save_snapshot(&self, snapshot: &ProviderSnapshot) -> rusqlite::Result<()> {
        let Ok(json) = serde_json::to_string(snapshot) else {
            return Ok(());
        };
        self.conn.execute(
            "INSERT INTO provider_snapshot_cache (source, payload_json, fetched_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(source) DO UPDATE SET
                 payload_json = excluded.payload_json,
                 fetched_at = excluded.fetched_at;",
            params![snapshot.source.as_str(), json, snapshot.fetched_at_unix],
        )?;
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn table_names(&self) -> rusqlite::Result<Vec<String>> {
        let mut stmt = self
            .conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name;")?;
        let names = stmt
            .query_map([], |row| row.get(0))?
            .collect::<rusqlite::Result<Vec<String>>>()?;
        Ok(names)
    }
}
