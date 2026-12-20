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

    pub fn refresh(&mut self, force_remote: bool, now_unix: f64) -> UsageDashboardState {
        let agy = self.agy_collector.collect(&mut self.cache, now_unix);
        let chatgpt = self
            .chatgpt_collector
            .collect(&self.cache, force_remote, now_unix);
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
    use super::*;
    use crate::chart_series::ChartSeriesHelper;
    use crate::formatters::UsageFormatters;

    #[test]
    fn source_display_names_match_macos() {
        assert_eq!(UsageSource::All.display_name(), "Totally");
        assert_eq!(UsageSource::Agy.display_name(), "Antigravity");
        assert_eq!(UsageSource::ChatGpt.display_name(), "ChatGPT");
    }

    #[test]
    fn compact_exact_and_duration_formatting() {
        assert_eq!(UsageFormatters::format_compact_tokens(2_857_814_734), "28.6亿");
        assert_eq!(UsageFormatters::format_compact_tokens(945_419_535), "9.5亿");
        assert_eq!(UsageFormatters::format_compact_tokens(1_000_000_000), "10亿");
        assert_eq!(UsageFormatters::format_compact_tokens(15_400), "1.5万");
        assert_eq!(UsageFormatters::format_compact_tokens(8_420), "8,420");

        assert_eq!(UsageFormatters::format_duration(6119), "1 小时 42 分");
        assert_eq!(UsageFormatters::format_duration(3600), "1 小时");
        assert_eq!(UsageFormatters::format_duration(300), "5 分");
        assert_eq!(UsageFormatters::format_duration(42), "42 秒");
        assert_eq!(UsageFormatters::format_streak(32), "32 天");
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
    fn nice_y_axis_empty_and_large_values() {
        let empty = ChartSeriesHelper::nice_y_axis(0, 4);
        assert_eq!(empty.max_value, 1.0);
        assert_eq!(empty.ticks, vec![0]);

        let scale = ChartSeriesHelper::nice_y_axis(3_825_718_014, 4);
        assert!(scale.max_value >= 3_825_718_014.0);
        assert_eq!(scale.ticks.first().copied(), Some(0));
    }
}
