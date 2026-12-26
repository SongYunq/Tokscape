//! ChatGPT / Codex 账号汇总采集器。
//!
//! 凭证仅在请求瞬间读入内存，绝不打印、绝不转存进 SQLite 或日志。

use std::fs;
use std::path::PathBuf;
use std::time::Duration;

use serde::Deserialize;

use crate::cache::UsageCacheStore;
use crate::models::{DailyBucket, ProviderSnapshot, UsageSource, WeeklyBucket};

pub const PROFILE_ENDPOINT: &str = "https://chatgpt.com/backend-api/wham/profiles/me";
pub const MIN_AUTO_REFRESH_SECS: f64 = 60.0;
pub const REQUEST_TIMEOUT_SECS: u64 = 15;

struct Credentials {
    access_token: String,
    account_id: String,
}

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

    /// 构建配置了 Windows 系统代理与 Schannel 的同步 `ureq::Agent`。
    pub fn build_http_agent() -> ureq::Agent {
        let tls = ureq::tls::TlsConfig::builder()
            .provider(ureq::tls::TlsProvider::NativeTls)
            .build();
        ureq::Agent::config_builder()
            .tls_config(tls)
            .http_status_as_error(false)
            .timeout_global(Some(Duration::from_secs(REQUEST_TIMEOUT_SECS)))
            .build()
            .new_agent()
    }

    /// 采集 ChatGPT 账号汇总；可传入预加载缓存以支持在并发刷新中避免重复读 SQLite。
    pub fn collect(
        &self,
        cache: &UsageCacheStore,
        force_refresh: bool,
        now_unix: f64,
    ) -> ProviderSnapshot {
        let cached = cache.load_snapshot(UsageSource::ChatGpt).ok().flatten();
        let (snapshot, should_save) = self.fetch_with_cache(cached, force_refresh, now_unix);
        if should_save {
            let _ = cache.save_snapshot(&snapshot);
        }
        snapshot
    }

    /// 无 DB 句柄的纯网络/节流采集函数，便于 `UsageService::refresh` 并发执行。
    /// 返回 `(snapshot, should_persist_to_cache)`。
    pub(crate) fn fetch_with_cache(
        &self,
        cached: Option<ProviderSnapshot>,
        force_refresh: bool,
        now_unix: f64,
    ) -> (ProviderSnapshot, bool) {
        if !force_refresh
            && let Some(ref c) = cached
            && now_unix - c.fetched_at_unix < MIN_AUTO_REFRESH_SECS
        {
            return (c.clone(), false);
        }

        let Some(creds) = self.load_credentials() else {
            return (Self::fallback(cached, "未检测到 Codex 登录凭证"), false);
        };

        let agent = Self::build_http_agent();
        let response = agent
            .get(PROFILE_ENDPOINT)
            .header("Authorization", &format!("Bearer {}", creds.access_token))
            .header("ChatGPT-Account-ID", &creds.account_id)
            .header("originator", "Codex Desktop")
            .header("Accept", "application/json")
            .call();

        let mut resp = match response {
            Ok(r) => r,
            Err(_) => {
                return (Self::fallback(cached, "无法连接 ChatGPT 用量服务"), false);
            }
        };

        let status = resp.status().as_u16();
        if status == 401 || status == 403 {
            return (
                Self::fallback(cached, "ChatGPT 登录凭证已过期，请打开 Codex 客户端刷新登录"),
                false,
            );
        }
        if !(200..=299).contains(&status) {
            return (
                Self::fallback(cached, &format!("接口请求失败（HTTP {status}）")),
                false,
            );
        }

        let Ok(body) = resp.body_mut().read_to_vec() else {
            return (Self::fallback(cached, "网络响应读取失败"), false);
        };

        match Self::decode_profile_response(&body, now_unix) {
            Ok(snapshot) => (snapshot, true),
            Err(_) => (
                Self::fallback(cached, "ChatGPT 接口返回字段格式发生变化"),
                false,
            ),
        }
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

    fn load_credentials(&self) -> Option<Credentials> {
        if let Some(ref path) = self.auth_file_path
            && let Ok(data) = fs::read(path)
            && let Some(creds) = parse_credentials_json(&data)
        {
            return Some(creds);
        }

        #[cfg(windows)]
        {
            if let Some(creds) = load_credentials_from_windows_keyring() {
                return Some(creds);
            }
        }

        None
    }

    fn fallback(cached: Option<ProviderSnapshot>, reason: &str) -> ProviderSnapshot {
        if let Some(mut snap) = cached {
            snap.is_stale_cache = true;
            snap.status_note = Some(format!("{reason}（当前展示本地缓存）"));
            snap
        } else {
            ProviderSnapshot::empty(UsageSource::ChatGpt, Some(reason.to_string()))
        }
    }
}

fn parse_credentials_json(data: &[u8]) -> Option<Credentials> {
    let auth: CodexAuthFile = serde_json::from_slice(data).ok()?;
    let tokens = auth.tokens?;
    let access_token = tokens.access_token?;
    let account_id = tokens.account_id?;
    if access_token.is_empty() || account_id.is_empty() {
        return None;
    }
    Some(Credentials {
        access_token,
        account_id,
    })
}

/// 当 Codex 使用 `cli_auth_credentials_store = "keyring" | "auto"` 时，
/// 从 Windows 凭据管理器枚举 `"Codex Auth"` 条目并瞬时读入内存（不落盘、不打印）。
#[cfg(windows)]
fn load_credentials_from_windows_keyring() -> Option<Credentials> {
    use windows::Win32::Security::Credentials::{CREDENTIALW, CredEnumerateW, CredFree};
    use windows::core::w;

    let mut count: u32 = 0;
    let mut list_ptr: *mut *mut CREDENTIALW = std::ptr::null_mut();

    unsafe {
        if CredEnumerateW(w!("*Codex Auth*"), None, &mut count, &mut list_ptr).is_err() {
            return None;
        }
        if list_ptr.is_null() || count == 0 {
            if !list_ptr.is_null() {
                CredFree(list_ptr.cast());
            }
            return None;
        }

        let slice = std::slice::from_raw_parts(list_ptr, count as usize);
        let mut best: Option<(u64, Credentials)> = None;

        for &cred_ptr in slice {
            if cred_ptr.is_null() {
                continue;
            }
            let cred = &*cred_ptr;
            if cred.CredentialBlob.is_null() || cred.CredentialBlobSize == 0 {
                continue;
            }
            let blob = std::slice::from_raw_parts(
                cred.CredentialBlob,
                cred.CredentialBlobSize as usize,
            );
            let parsed = parse_credentials_json(blob).or_else(|| {
                // 部分版本的 keyring 以 UTF-16LE 存储 JSON 载荷
                if blob.len() >= 2 && blob.len().is_multiple_of(2) {
                    let units: Vec<u16> = blob
                        .as_chunks::<2>()
                        .0
                        .iter()
                        .map(|&c| u16::from_le_bytes(c))
                        .collect();
                    let text = String::from_utf16(&units).ok()?;
                    let trimmed = text.trim_end_matches('\0');
                    parse_credentials_json(trimmed.as_bytes())
                } else {
                    None
                }
            });

            if let Some(creds) = parsed {
                let ft = cred.LastWritten;
                let stamp = ((ft.dwHighDateTime as u64) << 32) | (ft.dwLowDateTime as u64);
                let replace = best
                    .as_ref()
                    .map(|(prev_stamp, _)| stamp >= *prev_stamp)
                    .unwrap_or(true);
                if replace {
                    best = Some((stamp, creds));
                }
            }
        }

        CredFree(list_ptr.cast());
        best.map(|(_, creds)| creds)
    }
}

#[derive(Debug, Deserialize)]
struct CodexAuthFile {
    tokens: Option<CodexTokens>,
}

#[derive(Debug, Deserialize)]
struct CodexTokens {
    access_token: Option<String>,
    account_id: Option<String>,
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
