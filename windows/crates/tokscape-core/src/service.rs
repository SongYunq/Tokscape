//! 核心服务门面：协调缓存冷启动直读与双源并发刷新。

use crate::aggregator::Aggregator;
use crate::cache::UsageCacheStore;
use crate::collectors::{AgyCollector, ChatGptCollector};
use crate::formatters::DateKeyHelper;
use crate::models::{ProviderSnapshot, UsageDashboardState, UsageSource};

pub struct UsageService {
    pub cache: UsageCacheStore,
    pub agy_collector: AgyCollector,
    pub chatgpt_collector: ChatGptCollector,
    pub utc_offset_seconds: i64,
}

impl UsageService {
    pub fn new(
        cache: UsageCacheStore,
        agy_collector: AgyCollector,
        chatgpt_collector: ChatGptCollector,
        utc_offset_seconds: i64,
    ) -> Self {
        Self {
            cache,
            agy_collector,
            chatgpt_collector,
            utc_offset_seconds,
        }
    }

    /// 使用本机默认缓存路径、默认 Antigravity 目录、默认 Codex 凭证路径与本机时区初始化。
    pub fn open_default() -> rusqlite::Result<Self> {
        let utc_offset = DateKeyHelper::local_utc_offset_seconds();
        let cache_path = UsageCacheStore::default_database_path();
        let cache = UsageCacheStore::open(&cache_path)?;
        let agy_collector = AgyCollector::new(AgyCollector::default_brain_roots(), utc_offset);
        let chatgpt_collector = ChatGptCollector::default();
        Ok(Self::new(
            cache,
            agy_collector,
            chatgpt_collector,
            utc_offset,
        ))
    }

    pub fn load_cached_dashboard(&self, now_unix: f64) -> Option<UsageDashboardState> {
        let cached_agy = self.cache.load_snapshot(UsageSource::Agy).ok().flatten();
        let cached_gpt = self
            .cache
            .load_snapshot(UsageSource::ChatGpt)
            .ok()
            .flatten();

        if cached_agy.is_none() && cached_gpt.is_none() {
            return None;
        }

        let agy = cached_agy.unwrap_or_else(|| ProviderSnapshot::empty(UsageSource::Agy, None));
        let chatgpt =
            cached_gpt.unwrap_or_else(|| ProviderSnapshot::empty(UsageSource::ChatGpt, None));
        let today = DateKeyHelper::date_str_from_unix_seconds(now_unix, self.utc_offset_seconds);
        let combined = Aggregator::merge(&agy, &chatgpt, &today);
        let updated_at_unix = agy.fetched_at_unix.max(chatgpt.fetched_at_unix);

        Some(UsageDashboardState {
            combined,
            agy,
            chatgpt,
            updated_at_unix,
        })
    }

    /// 并发执行 Antigravity 本地增量扫描与 ChatGPT 云端拉取，汇聚后统一落库合并。
    pub fn refresh(&mut self, force_remote: bool, now_unix: f64) -> UsageDashboardState {
        let cached_gpt = self
            .cache
            .load_snapshot(UsageSource::ChatGpt)
            .ok()
            .flatten();
        let agy_collector = &self.agy_collector;
        let chatgpt_collector = &self.chatgpt_collector;
        let cache = &mut self.cache;

        let (agy, (chatgpt, should_save_gpt)) = std::thread::scope(|scope| {
            let gpt_handle = scope.spawn(move || {
                chatgpt_collector.fetch_with_cache(cached_gpt, force_remote, now_unix)
            });
            let agy_snap = agy_collector.collect(cache, now_unix);
            let gpt_res = gpt_handle.join().unwrap_or_else(|_| {
                (
                    ProviderSnapshot::empty(
                        UsageSource::ChatGpt,
                        Some("ChatGPT 刷新线程异常终止".to_string()),
                    ),
                    false,
                )
            });
            (agy_snap, gpt_res)
        });

        if should_save_gpt {
            let _ = self.cache.save_snapshot(&chatgpt);
        }

        let today = DateKeyHelper::date_str_from_unix_seconds(now_unix, self.utc_offset_seconds);
        let combined = Aggregator::merge(&agy, &chatgpt, &today);

        UsageDashboardState {
            combined,
            agy,
            chatgpt,
            updated_at_unix: now_unix,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    use super::*;
    use crate::aggregator::SingleSourceInput;
    use crate::chart_series::{ChartSeriesHelper, HEATMAP_COLUMNS, HEATMAP_ROWS, HeatmapGridModel};
    use crate::collectors::AgyTranscriptFastScanner;
    use crate::formatters::UsageFormatters;
    use crate::models::DailyBucket;

    const SHANGHAI_OFFSET: i64 = 8 * 3600;

    fn unique_temp_dir(prefix: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("{prefix}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[test]
    fn compact_exact_and_duration_formatting() {
        assert_eq!(UsageFormatters::format_compact_tokens(2_857_814_734), "28.6亿");
        assert_eq!(UsageFormatters::format_compact_tokens(945_419_535), "9.5亿");
        assert_eq!(UsageFormatters::format_compact_tokens(1_000_000_000), "10亿");
        assert_eq!(UsageFormatters::format_compact_tokens(128_347_076), "1.3亿");
        assert_eq!(UsageFormatters::format_compact_tokens(15_400), "1.5万");
        assert_eq!(UsageFormatters::format_compact_tokens(8_420), "8,420");

        assert_eq!(UsageFormatters::format_duration(6119), "1 小时 42 分");
        assert_eq!(UsageFormatters::format_duration(8200), "2 小时 17 分");
        assert_eq!(UsageFormatters::format_duration(3600), "1 小时");
        assert_eq!(UsageFormatters::format_duration(300), "5 分");
        assert_eq!(UsageFormatters::format_duration(42), "42 秒");
        assert_eq!(UsageFormatters::format_streak(32), "32 天");
    }

    #[test]
    fn agy_scanner_token_sum_and_nested_quote_safety() {
        let jsonl = concat!(
            r#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-12-19T16:30:00Z","content":"hello {\"input_tokens\": 99999, \"cache_read_tokens\": 88888, \"output_tokens\": 77777}"}"#,
            "\n",
            r#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-19T16:31:00Z","model":"gemini-4-neon-xhigh","input_tokens":1000,"cache_read_tokens":2000,"output_tokens":300,"thinking":"nested \"output_tokens\": 55555"}"#,
            "\n",
            r#"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"2026-12-19T16:32:30Z","content":"tool output"}"#,
            "\n",
            r#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-19T16:33:00Z","model":"gemini-4-neon-xhigh","input_tokens":500,"cache_read_tokens":4000,"output_tokens":200}"#,
            "\n",
        );

        let summary = AgyTranscriptFastScanner::scan_bytes(jsonl.as_bytes(), SHANGHAI_OFFSET);
        assert_eq!(summary.input_tokens, 1500);
        assert_eq!(summary.cache_read_tokens, 6000);
        assert_eq!(summary.output_tokens, 500);
        assert_eq!(summary.total_tokens(), 8000);
        // 2026-12-19T16:30Z == 2026-12-20T00:30+08:00
        assert_eq!(summary.daily_tokens.get("2026-12-20").copied(), Some(8000));
        assert_eq!(summary.longest_turn_sec, 180);
        assert_eq!(summary.models["gemini-4-neon-xhigh"].steps, 2);
        assert_eq!(summary.models["gemini-4-neon-xhigh"].tokens, 8000);
    }

    #[test]
    fn agy_scanner_splits_idle_gaps_over_600_seconds() {
        let jsonl = concat!(
            r#"{"type":"USER_INPUT","created_at":"2026-12-18T10:00:00Z"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-12-18T10:04:00Z","input_tokens":100,"cache_read_tokens":0,"output_tokens":10}"#,
            "\n",
            r#"{"type":"GENERIC","created_at":"2026-12-18T18:00:00Z"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-12-18T18:02:00Z","input_tokens":100,"cache_read_tokens":0,"output_tokens":10}"#,
            "\n",
        );

        let summary = AgyTranscriptFastScanner::scan_bytes(jsonl.as_bytes(), SHANGHAI_OFFSET);
        assert_eq!(summary.longest_turn_sec, 240);
        assert_eq!(summary.total_tokens(), 220);
    }

    #[test]
    fn chatgpt_profile_fixture_decoding() {
        let fixture = r#"{
          "profile": {
            "username": "tester",
            "display_name": "Tester"
          },
          "stats": {
            "lifetime_tokens": 2857814734,
            "peak_daily_tokens": 128347076,
            "current_streak_days": 5,
            "longest_streak_days": 32,
            "total_threads": 778,
            "longest_running_turn_sec": 6119,
            "daily_usage_buckets": [
              {"start_date": "2026-12-17", "tokens": 100},
              {"start_date": "2026-12-18", "tokens": 200}
            ],
            "cumulative_daily_usage_buckets": [
              {"start_date": "2026-12-17", "tokens": 100},
              {"start_date": "2026-12-18", "tokens": 300}
            ],
            "weekly_usage_buckets": [
              {"start_date": "2026-12-14", "tokens": 300}
            ]
          },
          "metadata": {
            "stats_as_of": "2026-12-18T23:59:59Z"
          }
        }"#;

        let snapshot =
            ChatGptCollector::decode_profile_response(fixture.as_bytes(), 1_700_000_000.0)
                .expect("decode fixture");
        assert_eq!(snapshot.source, UsageSource::ChatGpt);
        assert_eq!(snapshot.lifetime_tokens, 2_857_814_734);
        assert_eq!(snapshot.peak_daily_tokens, 128_347_076);
        assert_eq!(snapshot.current_streak_days, 5);
        assert_eq!(snapshot.longest_streak_days, 32);
        assert_eq!(snapshot.total_threads, 778);
        assert_eq!(snapshot.longest_running_turn_sec, 6119);
        assert_eq!(snapshot.daily_buckets.len(), 2);
        assert_eq!(snapshot.daily_buckets[0].chatgpt_tokens, 100);
        assert_eq!(snapshot.stats_as_of.as_deref(), Some("2026-12-18T23:59:59Z"));
    }

    #[test]
    fn cross_source_merge_peak_streaks_and_buckets() {
        let mut agy_daily = BTreeMap::new();
        agy_daily.insert("2026-12-18".to_string(), 100);
        agy_daily.insert("2026-12-20".to_string(), 60);
        let agy = Aggregator::build_single_source_snapshot(SingleSourceInput {
            source: Some(UsageSource::Agy),
            lifetime_tokens: 160,
            daily_map: agy_daily,
            longest_running_turn_sec: 900,
            total_threads: 2,
            today_date_key: "2026-12-20".to_string(),
            ..Default::default()
        });

        let mut gpt_daily = BTreeMap::new();
        gpt_daily.insert("2026-12-18".to_string(), 90);
        gpt_daily.insert("2026-12-19".to_string(), 100);
        let gpt = Aggregator::build_single_source_snapshot(SingleSourceInput {
            source: Some(UsageSource::ChatGpt),
            lifetime_tokens: 190,
            daily_map: gpt_daily,
            longest_running_turn_sec: 1200,
            total_threads: 3,
            today_date_key: "2026-12-20".to_string(),
            ..Default::default()
        });

        let merged = Aggregator::merge(&agy, &gpt, "2026-12-20");
        assert_eq!(merged.lifetime_tokens, 350);
        assert_eq!(merged.peak_daily_tokens, 190);
        assert_eq!(merged.longest_running_turn_sec, 1200);
        assert_eq!(merged.total_threads, 5);
        assert_eq!(merged.longest_streak_days, 3);
        assert_eq!(merged.current_streak_days, 3);
        assert_eq!(merged.cumulative_buckets.last().map(|b| b.tokens), Some(350));
        assert_eq!(
            merged.weekly_buckets.iter().map(|b| b.tokens).sum::<i64>(),
            350
        );
        let day18 = merged
            .daily_buckets
            .iter()
            .find(|b| b.date == "2026-12-18")
            .unwrap();
        assert_eq!(day18.agy_tokens, 100);
        assert_eq!(day18.chatgpt_tokens, 90);
    }

    #[test]
    fn sqlite_incremental_cache_and_prune() {
        let root = unique_temp_dir("tokscape-cache-test");
        let db_path = root.join("cache.sqlite");
        let brain_root = root.join("brain");
        let conv_dir = brain_root.join("conv-1").join(".system_generated").join("logs");
        fs::create_dir_all(&conv_dir).expect("create conv dir");

        let transcript = conv_dir.join("transcript.jsonl");
        let line1 = concat!(
            r#"{"type":"USER_INPUT","created_at":"2026-12-19T08:00:00Z"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-12-19T08:01:00Z","model":"gemini-4-neon-xhigh","input_tokens":100,"cache_read_tokens":50,"output_tokens":20}"#,
            "\n",
        );
        fs::write(&transcript, line1).expect("write transcript");

        let mut cache = UsageCacheStore::open(&db_path).expect("open sqlite");
        let collector = AgyCollector::new(vec![brain_root.clone()], SHANGHAI_OFFSET);
        let now = DateKeyHelper::parse_rfc3339_seconds(b"2026-12-20T01:00:00+08:00").unwrap();

        let snap1 = collector.collect(&mut cache, now);
        assert_eq!(snap1.lifetime_tokens, 170);
        assert_eq!(snap1.total_threads, 1);

        // 第二次扫描未变化 -> 命中缓存
        let snap2 = collector.collect(&mut cache, now);
        assert_eq!(snap2.lifetime_tokens, 170);
        assert!(snap2.status_note.is_none());

        // 追加内容 -> 增量重扫
        let line2 = format!(
            "{line1}{}",
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-12-19T08:02:00Z","model":"gemini-4-neon-xhigh","input_tokens":200,"cache_read_tokens":100,"output_tokens":30}"#
        );
        fs::write(&transcript, format!("{line2}\n")).expect("update transcript");
        let snap3 = collector.collect(&mut cache, now);
        assert_eq!(snap3.lifetime_tokens, 500);
        assert!(snap3.status_note.is_some());

        // 删除会话目录 -> 清理缓存
        fs::remove_dir_all(brain_root.join("conv-1")).expect("remove conv");
        let snap4 = collector.collect(&mut cache, now);
        assert_eq!(snap4.lifetime_tokens, 0);
        assert!(cache.load_agy_file_entries().unwrap().is_empty());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn totally_display_name_and_chart_series_helper() {
        assert_eq!(UsageSource::All.display_name(), "Totally");
        assert_eq!(UsageSource::Agy.display_name(), "Antigravity");
        assert_eq!(UsageSource::ChatGpt.display_name(), "ChatGPT");

        let empty_scale = ChartSeriesHelper::nice_y_axis(0, 4);
        assert_eq!(empty_scale.max_value, 1.0);
        assert_eq!(empty_scale.ticks, vec![0]);

        let scale = ChartSeriesHelper::nice_y_axis(3_825_718_014, 4);
        assert!(scale.max_value >= 3_825_718_014.0);
        assert_eq!(scale.ticks.first().copied(), Some(0));
        assert_eq!(scale.ticks.last().copied().unwrap() as f64, scale.max_value);
        assert!((3..=6).contains(&scale.ticks.len()));

        let sparse = vec![
            DailyBucket::new("2026-12-01", 100, 60, 40),
            DailyBucket::new("2026-12-04", 250, 150, 100),
            DailyBucket::new("2026-12-05", 200, 120, 80),
        ];
        let dense = ChartSeriesHelper::densify_cumulative(&sparse);
        assert_eq!(dense.len(), 5);
        assert_eq!(
            dense.iter().map(|b| b.tokens).collect::<Vec<_>>(),
            vec![100, 100, 100, 250, 250]
        );

        let samples = ChartSeriesHelper::sample_normalized(&dense, 500.0, 160);
        assert_eq!(samples.len(), 160);
        assert!((samples[0] - 0.2).abs() < 1e-9);
        assert!((samples[159] - 0.5).abs() < 1e-9);
        for w in samples.windows(2) {
            assert!(w[1] >= w[0]);
            assert!((0.0..=1.0).contains(&w[1]));
        }
    }

    #[test]
    fn civil_date_and_week_start() {
        let day = DateKeyHelper::day_number_from_date_str("2026-12-20").unwrap();
        assert_eq!(DateKeyHelper::date_str_from_day_number(day), "2026-12-20");
        assert_eq!(DateKeyHelper::chinese_weekday_name("2026-12-20"), "周日");
        assert_eq!(
            DateKeyHelper::week_start_date("2026-12-20").as_deref(),
            Some("2026-12-14")
        );
    }

    #[test]
    fn sqlite_wal_cache_migrates_tables() {
        let store = UsageCacheStore::open_in_memory().expect("open in-memory sqlite");
        let tables = store.table_names().expect("list tables");
        assert!(tables.contains(&"agy_file_cache".to_string()));
        assert!(tables.contains(&"provider_snapshot_cache".to_string()));
    }

    #[test]
    fn monotone_cubic_spline_has_no_overshoot() {
        let pts = [(0.0f32, 100.0), (10.0, 100.0), (20.0, 20.0), (30.0, 20.0)];
        let segs = ChartSeriesHelper::monotone_cubic_segments(&pts);
        assert_eq!(segs.len(), 3);
        for seg in segs {
            let min_y = seg.p0.1.min(seg.p1.1) - 1e-3;
            let max_y = seg.p0.1.max(seg.p1.1) + 1e-3;
            assert!(seg.c1.1 >= min_y && seg.c1.1 <= max_y);
            assert!(seg.c2.1 >= min_y && seg.c2.1 <= max_y);
        }
    }

    #[test]
    fn heatmap_grid_and_lerp_samples() {
        let daily = vec![
            DailyBucket::new("2026-12-18", 100, 40, 60),
            DailyBucket::new("2026-12-19", 500, 200, 300),
            DailyBucket::new("2026-12-20", 1000, 500, 500),
        ];
        let grid = HeatmapGridModel::build(&daily, "2026-12-20");
        assert_eq!(grid.cells.len(), HEATMAP_COLUMNS * HEATMAP_ROWS);
        assert!(!grid.month_labels.is_empty());
        let future_cells = grid.cells.iter().filter(|c| c.is_future).count();
        // 2026-12-20 是周日，后面周一到周六共 6 天标记为 future
        assert_eq!(future_cells, 6);

        let a = vec![0.0, 0.2, 0.4];
        let b = vec![0.2, 0.6, 1.0];
        let mid = ChartSeriesHelper::lerp_samples(&a, &b, 0.5);
        assert!((mid[0] - 0.1).abs() < 1e-9);
        assert!((mid[1] - 0.4).abs() < 1e-9);
        assert!((mid[2] - 0.7).abs() < 1e-9);
    }
}
