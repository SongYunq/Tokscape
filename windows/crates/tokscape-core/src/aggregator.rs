//! 跨源聚合引擎（与 macOS `Aggregator.swift` 保持同构合并口径）。

use std::collections::{BTreeMap, BTreeSet};

use crate::formatters::DateKeyHelper;
use crate::models::{DailyBucket, ModelBreakdown, ProviderSnapshot, UsageSource, WeeklyBucket};

pub struct Aggregator;

#[derive(Debug, Default)]
pub struct SingleSourceInput {
    pub source: Option<UsageSource>,
    pub lifetime_tokens: i64,
    pub daily_map: BTreeMap<String, i64>,
    pub longest_running_turn_sec: i64,
    pub total_threads: i64,
    pub input_tokens: Option<i64>,
    pub cache_read_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub top_models: Vec<ModelBreakdown>,
    pub fetched_at_unix: f64,
    pub today_date_key: String,
    pub status_note: Option<String>,
}

impl Aggregator {
    pub fn build_single_source_snapshot(input: SingleSourceInput) -> ProviderSnapshot {
        let source = input.source.unwrap_or(UsageSource::Agy);
        let daily_buckets: Vec<DailyBucket> = input
            .daily_map
            .into_iter()
            .filter(|(_, tokens)| *tokens > 0)
            .map(|(date, tokens)| {
                let agy = if source == UsageSource::Agy {
                    tokens
                } else {
                    0
                };
                let gpt = if source == UsageSource::ChatGpt {
                    tokens
                } else {
                    0
                };
                DailyBucket::new(date, tokens, agy, gpt)
            })
            .collect();

        let weekly_buckets = Self::compute_weekly_buckets(&daily_buckets);
        let cumulative_buckets = Self::compute_cumulative_buckets(&daily_buckets);
        let peak = daily_buckets.iter().map(|b| b.tokens).max().unwrap_or(0);
        let active_dates: Vec<&str> = daily_buckets.iter().map(|b| b.date.as_str()).collect();
        let (longest_streak, current_streak) =
            Self::compute_streaks(&active_dates, &input.today_date_key);

        ProviderSnapshot {
            source,
            lifetime_tokens: input.lifetime_tokens,
            peak_daily_tokens: peak,
            longest_running_turn_sec: input.longest_running_turn_sec,
            longest_streak_days: longest_streak,
            current_streak_days: current_streak,
            total_threads: input.total_threads,
            daily_buckets,
            weekly_buckets,
            cumulative_buckets,
            input_tokens: input.input_tokens,
            cache_read_tokens: input.cache_read_tokens,
            output_tokens: input.output_tokens,
            top_models: input.top_models,
            fetched_at_unix: input.fetched_at_unix,
            stats_as_of: None,
            status_note: input.status_note,
            is_stale_cache: false,
        }
    }

    pub fn merge(
        agy: &ProviderSnapshot,
        chatgpt: &ProviderSnapshot,
        today_date_key: &str,
    ) -> ProviderSnapshot {
        let mut by_date: BTreeMap<String, (i64, i64)> = BTreeMap::new();

        for b in agy.daily_buckets.iter().filter(|b| b.tokens > 0) {
            by_date.entry(b.date.clone()).or_default().0 += b.tokens;
        }
        for b in chatgpt.daily_buckets.iter().filter(|b| b.tokens > 0) {
            by_date.entry(b.date.clone()).or_default().1 += b.tokens;
        }

        let merged_daily: Vec<DailyBucket> = by_date
            .into_iter()
            .map(|(date, (agy_tok, gpt_tok))| {
                DailyBucket::new(date, agy_tok + gpt_tok, agy_tok, gpt_tok)
            })
            .collect();

        let merged_weekly = Self::compute_weekly_buckets(&merged_daily);
        let merged_cumulative = Self::compute_cumulative_buckets(&merged_daily);

        let merged_peak = merged_daily
            .iter()
            .map(|b| b.tokens)
            .max()
            .unwrap_or(0)
            .max(agy.peak_daily_tokens)
            .max(chatgpt.peak_daily_tokens);

        let active_dates: Vec<&str> = merged_daily.iter().map(|b| b.date.as_str()).collect();
        let (longest_streak, current_streak) =
            Self::compute_streaks(&active_dates, today_date_key);

        let mut notes = Vec::new();
        if chatgpt.is_stale_cache {
            notes.push("ChatGPT 显示缓存数据");
        } else if chatgpt.lifetime_tokens == 0
            && let Some(note) = chatgpt.status_note.as_deref()
        {
            notes.push(note);
        }
        if agy.lifetime_tokens == 0
            && let Some(note) = agy.status_note.as_deref()
        {
            notes.push(note);
        }

        ProviderSnapshot {
            source: UsageSource::All,
            lifetime_tokens: agy.lifetime_tokens + chatgpt.lifetime_tokens,
            peak_daily_tokens: merged_peak,
            longest_running_turn_sec: agy
                .longest_running_turn_sec
                .max(chatgpt.longest_running_turn_sec),
            longest_streak_days: longest_streak
                .max(agy.longest_streak_days)
                .max(chatgpt.longest_streak_days),
            current_streak_days: current_streak,
            total_threads: agy.total_threads + chatgpt.total_threads,
            daily_buckets: merged_daily,
            weekly_buckets: merged_weekly,
            cumulative_buckets: merged_cumulative,
            input_tokens: agy.input_tokens,
            cache_read_tokens: agy.cache_read_tokens,
            output_tokens: agy.output_tokens,
            top_models: agy.top_models.clone(),
            fetched_at_unix: agy.fetched_at_unix.max(chatgpt.fetched_at_unix),
            stats_as_of: chatgpt.stats_as_of.clone(),
            status_note: if notes.is_empty() {
                None
            } else {
                Some(notes.join(" · "))
            },
            is_stale_cache: chatgpt.is_stale_cache || agy.is_stale_cache,
        }
    }

    pub fn compute_weekly_buckets(daily_buckets: &[DailyBucket]) -> Vec<WeeklyBucket> {
        let mut weekly_map: BTreeMap<String, (i64, i64)> = BTreeMap::new();
        for bucket in daily_buckets.iter().filter(|b| b.tokens > 0) {
            let Some(week_start) = DateKeyHelper::week_start_date(&bucket.date) else {
                continue;
            };
            let entry = weekly_map.entry(week_start).or_default();
            entry.0 += bucket.agy_tokens;
            entry.1 += bucket.chatgpt_tokens;
            if bucket.agy_tokens == 0 && bucket.chatgpt_tokens == 0 && bucket.tokens > 0 {
                entry.0 += bucket.tokens;
            }
        }
        weekly_map
            .into_iter()
            .map(|(start_date, (agy, gpt))| WeeklyBucket::new(start_date, agy + gpt, agy, gpt))
            .collect()
    }

    pub fn compute_cumulative_buckets(daily_buckets: &[DailyBucket]) -> Vec<DailyBucket> {
        let mut sorted = daily_buckets.to_vec();
        sorted.sort_by(|a, b| a.date.cmp(&b.date));

        let mut running_total = 0i64;
        let mut running_agy = 0i64;
        let mut running_gpt = 0i64;
        sorted
            .into_iter()
            .map(|b| {
                running_total += b.tokens;
                running_agy += b.agy_tokens;
                running_gpt += b.chatgpt_tokens;
                DailyBucket::new(b.date, running_total, running_agy, running_gpt)
            })
            .collect()
    }

    /// 计算 `(longest_streak, current_streak)`；当前连续允许锚定在今天或昨天，避免凌晨清零。
    pub fn compute_streaks(active_dates: &[&str], today_date_key: &str) -> (i64, i64) {
        let day_numbers: Vec<i64> = active_dates
            .iter()
            .filter_map(|d| DateKeyHelper::day_number_from_date_str(d))
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();

        let Some(&last_active) = day_numbers.last() else {
            return (0, 0);
        };

        let mut longest = 1i64;
        let mut run = 1i64;
        for pair in day_numbers.windows(2) {
            if pair[1] == pair[0] + 1 {
                run += 1;
                longest = longest.max(run);
            } else {
                run = 1;
            }
        }

        let Some(today_num) = DateKeyHelper::day_number_from_date_str(today_date_key) else {
            return (longest, 0);
        };

        let current = if today_num - last_active <= 1 {
            let mut streak = 1i64;
            let mut idx = day_numbers.len() - 1;
            while idx > 0 && day_numbers[idx] == day_numbers[idx - 1] + 1 {
                streak += 1;
                idx -= 1;
            }
            streak
        } else {
            0
        };

        (longest, current)
    }
}
