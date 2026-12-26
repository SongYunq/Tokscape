//! Antigravity 本地日志增量并发采集器（使用 `rayon` 并发解析）。

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use rayon::prelude::*;

use crate::aggregator::{Aggregator, SingleSourceInput};
use crate::cache::{AgyCacheEntry, AgyFileSummary, AgyModelAccumulator, UsageCacheStore};
use crate::collectors::agy_scanner::AgyTranscriptFastScanner;
use crate::formatters::DateKeyHelper;
use crate::models::{ModelBreakdown, ProviderSnapshot, UsageSource};

struct DiscoveredFile {
    conv_id: String,
    path: PathBuf,
    mtime_ms: i64,
    file_size: i64,
}

pub struct AgyCollector {
    pub brain_roots: Vec<PathBuf>,
    pub utc_offset_seconds: i64,
}

impl AgyCollector {
    pub fn new(brain_roots: Vec<PathBuf>, utc_offset_seconds: i64) -> Self {
        Self {
            brain_roots,
            utc_offset_seconds,
        }
    }

    /// 默认扫描路径（Windows 下对应 `%USERPROFILE%\.gemini\antigravity*\brain`）。
    pub fn default_brain_roots() -> Vec<PathBuf> {
        let Some(home) = std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .map(PathBuf::from)
        else {
            return Vec::new();
        };
        let gemini = home.join(".gemini");
        vec![
            gemini.join("antigravity").join("brain"),
            gemini.join("antigravity-cli").join("brain"),
            gemini.join("antigravity-ide").join("brain"),
        ]
    }

    /// 默认并发解析线程数（与 `rayon` 全局线程池对齐）。
    #[allow(dead_code)]
    pub fn worker_count() -> usize {
        rayon::current_num_threads()
    }

    /// 打开正在被 Antigravity 写入的日志时，Windows 必须显式允许共享读/写/删除，避免文件锁冲突。
    pub fn open_shared_read(path: &Path) -> io::Result<File> {
        #[cfg(windows)]
        {
            use std::fs::OpenOptions;
            use std::os::windows::fs::OpenOptionsExt;

            const FILE_SHARE_READ: u32 = 0x0000_0001;
            const FILE_SHARE_WRITE: u32 = 0x0000_0002;
            const FILE_SHARE_DELETE: u32 = 0x0000_0004;

            OpenOptions::new()
                .read(true)
                .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
                .open(path)
        }
        #[cfg(not(windows))]
        {
            File::open(path)
        }
    }

    /// 扫描全部 Antigravity 会话日志，仅增量解析变动文件并自动清理已删会话缓存。
    pub fn collect(&self, cache: &mut UsageCacheStore, now_unix: f64) -> ProviderSnapshot {
        let discovered = self.discover_transcript_files();
        if discovered.is_empty() {
            let _ = cache.prune_agy_entries(&HashSet::new());
            let mut empty = ProviderSnapshot::empty(
                UsageSource::Agy,
                Some("未在本地找到 Antigravity 会话日志".to_string()),
            );
            empty.fetched_at_unix = now_unix;
            let _ = cache.save_snapshot(&empty);
            return empty;
        }

        let cached_entries = cache.load_agy_file_entries().unwrap_or_default();
        let mut resolved_summaries: Vec<AgyFileSummary> = Vec::with_capacity(discovered.len());
        let mut to_parse: Vec<&DiscoveredFile> = Vec::new();

        for file in &discovered {
            if let Some(hit) = cached_entries.get(&file.conv_id)
                && hit.mtime_ms == file.mtime_ms
                && hit.file_size == file.file_size
            {
                resolved_summaries.push(hit.summary.clone());
            } else {
                to_parse.push(file);
            }
        }

        let updated_count = to_parse.len();
        if !to_parse.is_empty() {
            let tz_offset = self.utc_offset_seconds;
            let newly_parsed: Vec<AgyCacheEntry> = to_parse
                .par_iter()
                .filter_map(|file| {
                    let summary = AgyTranscriptFastScanner::scan_file(&file.path, tz_offset)?;
                    Some(AgyCacheEntry {
                        conv_id: file.conv_id.clone(),
                        path: file.path.to_string_lossy().into_owned(),
                        mtime_ms: file.mtime_ms,
                        file_size: file.file_size,
                        summary,
                    })
                })
                .collect();

            if !newly_parsed.is_empty() {
                let _ = cache.upsert_agy_file_entries(&newly_parsed);
                for entry in newly_parsed {
                    resolved_summaries.push(entry.summary);
                }
            }
        }

        let active_ids: HashSet<String> = discovered.iter().map(|f| f.conv_id.clone()).collect();
        let _ = cache.prune_agy_entries(&active_ids);

        let mut daily_map: BTreeMap<String, i64> = BTreeMap::new();
        let mut models_map: HashMap<String, AgyModelAccumulator> = HashMap::new();
        let mut total_input = 0i64;
        let mut total_cache_read = 0i64;
        let mut total_output = 0i64;
        let mut longest_turn_sec = 0i64;

        for summary in &resolved_summaries {
            total_input += summary.input_tokens;
            total_cache_read += summary.cache_read_tokens;
            total_output += summary.output_tokens;
            longest_turn_sec = longest_turn_sec.max(summary.longest_turn_sec);

            for (day, &tokens) in &summary.daily_tokens {
                *daily_map.entry(day.clone()).or_insert(0) += tokens;
            }
            for (model, acc) in &summary.models {
                let target = models_map.entry(model.clone()).or_default();
                target.tokens += acc.tokens;
                target.input_tokens += acc.input_tokens;
                target.cache_read_tokens += acc.cache_read_tokens;
                target.output_tokens += acc.output_tokens;
                target.steps += acc.steps;
            }
        }

        let mut top_models: Vec<ModelBreakdown> = models_map
            .into_iter()
            .map(|(model, acc)| ModelBreakdown {
                model,
                tokens: acc.tokens,
                input_tokens: acc.input_tokens,
                cache_read_tokens: acc.cache_read_tokens,
                output_tokens: acc.output_tokens,
                steps: acc.steps,
            })
            .collect();
        top_models.sort_by(|a, b| b.tokens.cmp(&a.tokens).then_with(|| b.steps.cmp(&a.steps)));

        let lifetime_tokens = total_input + total_cache_read + total_output;
        let today_date_key =
            DateKeyHelper::date_str_from_unix_seconds(now_unix, self.utc_offset_seconds);
        let status_note = if updated_count > 0 {
            Some(format!("已增量更新 {updated_count} 个会话"))
        } else {
            None
        };

        let snapshot = Aggregator::build_single_source_snapshot(SingleSourceInput {
            source: Some(UsageSource::Agy),
            lifetime_tokens,
            daily_map,
            longest_running_turn_sec: longest_turn_sec,
            total_threads: discovered.len() as i64,
            input_tokens: Some(total_input),
            cache_read_tokens: Some(total_cache_read),
            output_tokens: Some(total_output),
            top_models,
            fetched_at_unix: now_unix,
            today_date_key,
            status_note,
        });

        let _ = cache.save_snapshot(&snapshot);
        snapshot
    }

    fn discover_transcript_files(&self) -> Vec<DiscoveredFile> {
        let mut by_conv_id: HashMap<String, DiscoveredFile> = HashMap::new();

        for root in &self.brain_roots {
            let Ok(entries) = fs::read_dir(root) else {
                continue;
            };
            for entry in entries.flatten() {
                let name = entry.file_name();
                let conv_id = name.to_string_lossy();
                if conv_id.starts_with('.') {
                    continue;
                }
                let transcript_path = entry
                    .path()
                    .join(".system_generated")
                    .join("logs")
                    .join("transcript.jsonl");

                let Ok(meta) = fs::metadata(&transcript_path) else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }

                let mtime_ms = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0);
                let file_size = meta.len() as i64;

                let candidate = DiscoveredFile {
                    conv_id: conv_id.into_owned(),
                    path: transcript_path,
                    mtime_ms,
                    file_size,
                };

                match by_conv_id.get(&candidate.conv_id) {
                    Some(existing)
                        if candidate.file_size < existing.file_size
                            || (candidate.file_size == existing.file_size
                                && candidate.mtime_ms <= existing.mtime_ms) => {}
                    _ => {
                        by_conv_id.insert(candidate.conv_id.clone(), candidate);
                    }
                }
            }
        }

        by_conv_id.into_values().collect()
    }
}
