//! ChatGPT / Codex 账号汇总采集器骨架。
//!
//! 凭证仅在请求瞬间读入内存，绝不打印、绝不转存进 SQLite 或日志。

use std::path::PathBuf;
use std::time::Duration;

use serde::Deserialize;

use crate::cache::UsageCacheStore;
use crate::models::{DailyBucket, ProviderSnapshot, UsageSource, WeeklyBucket};

pub const PROFILE_ENDPOINT: &str = "https://chatgpt.com/backend-api/wham/profiles/me";
pub const MIN_AUTO_REFRESH_SECS: f64 = 60.0;
pub const REQUEST_TIMEOUT_SECS: u64 = 15;

pub struct ChatGptCollector {
    pub auth_file_path: Option<PathBuf>,
}

impl Default for ChatGptCollector {
    fn default() -> Self {
        Self::new(Self::default_auth_file_path())
    }
}

impl ChatGptCollector {
    pub fn new(auth_file_path: Option<PathBuf>) -> Self {
        Self { auth_file_path }
    }

    /// 优先 `$CODEX_HOME/auth.json`，其次 `%USERPROFILE%\.codex\auth.json`（或 `$HOME/.codex/auth.json`）。
    pub fn default_auth_file_path() -> Option<PathBuf> {
        if let Some(codex_home) = std::env::var_os("CODEX_HOME")
            && !codex_home.is_empty()
        {
            return Some(PathBuf::from(codex_home).join("auth.json"));
        }
        std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .map(|home| PathBuf::from(home).join(".codex").join("auth.json"))
    }

    /// 预留：构建配置了 Windows 系统代理与 Schannel 的同步 `ureq::Agent`。
    pub fn build_http_agent() -> ureq::Agent {
        let tls = ureq::tls::TlsConfig::builder()
            .provider(ureq::tls::TlsProvider::NativeTls)
            .build();
        ureq::Agent::config_builder()
            .tls_config(tls)
            .timeout_global(Some(Duration::from_secs(REQUEST_TIMEOUT_SECS)))
            .build()
            .new_agent()
    }

    /// TODO(win-m1): 补齐 `auth.json` 读取 + Windows Credential Manager (`CredReadW`) 回退、
    /// 60 秒自动节流、401/403/网络异常回退缓存逻辑。
    pub fn collect(
        &self,
        cache: &UsageCacheStore,
        force_refresh: bool,
        now_unix: f64,
    ) -> ProviderSnapshot {
        let _ = (force_refresh, now_unix);
        if let Ok(Some(mut cached)) = cache.load_snapshot(UsageSource::ChatGpt) {
            cached.is_stale_cache = true;
            cached.status_note = Some("ChatGPT 采集器骨架（展示本地缓存）".to_string());
            return cached;
        }
        ProviderSnapshot::empty(
            UsageSource::ChatGpt,
            Some("ChatGPT 采集器骨架待实现".to_string()),
        )
    }

    /// 将 `GET /backend-api/wham/profiles/me` 的 JSON 响应解码为统一 `ProviderSnapshot`。
    pub fn decode_profile_response(
        data: &[u8],
        fetched_at_unix: f64,
    ) -> Result<ProviderSnapshot, serde_json::Error> {
        let payload: WhamProfileResponse = serde_json::from_slice(data)?;
        let stats = payload.stats;

        let mut daily_buckets: Vec<DailyBucket> = stats
            .daily_usage_buckets
            .unwrap_or_default()
            .into_iter()
            .map(|b| DailyBucket::new(b.start_date, b.tokens, 0, b.tokens))
            .collect();
        daily_buckets.sort_by(|a, b| a.date.cmp(&b.date));

        let mut weekly_buckets: Vec<WeeklyBucket> = stats
            .weekly_usage_buckets
            .unwrap_or_default()
            .into_iter()
            .map(|b| WeeklyBucket::new(b.start_date, b.tokens, 0, b.tokens))
            .collect();
        weekly_buckets.sort_by(|a, b| a.start_date.cmp(&b.start_date));

        let cumulative_buckets = match stats.cumulative_daily_usage_buckets {
            Some(raw) if !raw.is_empty() => {
                let mut list: Vec<DailyBucket> = raw
                    .into_iter()
                    .map(|b| DailyBucket::new(b.start_date, b.tokens, 0, b.tokens))
                    .collect();
                list.sort_by(|a, b| a.date.cmp(&b.date));
                list
            }
            _ => {
                let mut running = 0i64;
                daily_buckets
                    .iter()
                    .map(|b| {
                        running += b.tokens;
                        DailyBucket::new(b.date.clone(), running, 0, running)
                    })
                    .collect()
            }
        };

        let computed_peak = daily_buckets.iter().map(|b| b.tokens).max().unwrap_or(0);
        let lifetime = stats
            .lifetime_tokens
            .or_else(|| cumulative_buckets.last().map(|b| b.tokens))
            .unwrap_or_else(|| daily_buckets.iter().map(|b| b.tokens).sum());

        Ok(ProviderSnapshot {
            source: UsageSource::ChatGpt,
            lifetime_tokens: lifetime,
            peak_daily_tokens: stats.peak_daily_tokens.unwrap_or(0).max(computed_peak),
            longest_running_turn_sec: stats.longest_running_turn_sec.unwrap_or(0),
            longest_streak_days: stats.longest_streak_days.unwrap_or(0),
            current_streak_days: stats.current_streak_days.unwrap_or(0),
            total_threads: stats.total_threads.unwrap_or(0),
            daily_buckets,
            weekly_buckets,
            cumulative_buckets,
            input_tokens: None,
            cache_read_tokens: None,
            output_tokens: None,
            top_models: Vec::new(),
            fetched_at_unix,
            stats_as_of: payload.metadata.and_then(|m| m.stats_as_of),
            status_note: None,
            is_stale_cache: false,
        })
    }

    /// TODO(win-m1): 仅在 `auth.json` 缺失时通过 Win32 `CredReadW` 瞬时读取 Codex 登录凭据。
    #[cfg(windows)]
    #[allow(dead_code)]
    pub fn load_credentials_from_windows_keyring() -> Option<(String, String)> {
        None
    }
}

#[derive(Debug, Deserialize)]
struct WhamProfileResponse {
    stats: WhamStats,
    metadata: Option<WhamMetadata>,
}

#[derive(Debug, Deserialize)]
struct WhamMetadata {
    stats_as_of: Option<String>,
}

#[derive(Debug, Deserialize)]
struct WhamBucket {
    start_date: String,
    tokens: i64,
}

#[derive(Debug, Deserialize)]
struct WhamStats {
    lifetime_tokens: Option<i64>,
    peak_daily_tokens: Option<i64>,
    current_streak_days: Option<i64>,
    longest_streak_days: Option<i64>,
    total_threads: Option<i64>,
    longest_running_turn_sec: Option<i64>,
    daily_usage_buckets: Option<Vec<WhamBucket>>,
    weekly_usage_buckets: Option<Vec<WhamBucket>>,
    cumulative_daily_usage_buckets: Option<Vec<WhamBucket>>,
}
