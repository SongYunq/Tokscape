use serde::{Deserialize, Serialize};

/// 统计来源视图，顺序与 macOS 版保持一致。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UsageSource {
    All,
    Agy,
    ChatGpt,
}

impl UsageSource {
    pub const ALL: [Self; 3] = [Self::All, Self::Agy, Self::ChatGpt];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Agy => "agy",
            Self::ChatGpt => "chatgpt",
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::All => "Totally",
            Self::Agy => "Antigravity",
            Self::ChatGpt => "ChatGPT",
        }
    }
}

/// 活动图表模式切换。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ActivityMode {
    Daily,
    Weekly,
    Cumulative,
}

impl ActivityMode {
    pub const ALL: [Self; 3] = [Self::Daily, Self::Weekly, Self::Cumulative];

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Daily => "每天",
            Self::Weekly => "每周",
            Self::Cumulative => "累计总量",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyBucket {
    pub date: String,
    pub tokens: i64,
    #[serde(default)]
    pub agy_tokens: i64,
    #[serde(default)]
    pub chatgpt_tokens: i64,
}

impl DailyBucket {
    pub fn new(date: impl Into<String>, tokens: i64, agy_tokens: i64, chatgpt_tokens: i64) -> Self {
        Self {
            date: date.into(),
            tokens,
            agy_tokens,
            chatgpt_tokens,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WeeklyBucket {
    pub start_date: String,
    pub tokens: i64,
    #[serde(default)]
    pub agy_tokens: i64,
    #[serde(default)]
    pub chatgpt_tokens: i64,
}

impl WeeklyBucket {
    pub fn new(
        start_date: impl Into<String>,
        tokens: i64,
        agy_tokens: i64,
        chatgpt_tokens: i64,
    ) -> Self {
        Self {
            start_date: start_date.into(),
            tokens,
            agy_tokens,
            chatgpt_tokens,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelBreakdown {
    pub model: String,
    pub tokens: i64,
    pub input_tokens: i64,
    pub cache_read_tokens: i64,
    pub output_tokens: i64,
    pub steps: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderSnapshot {
    pub source: UsageSource,
    pub lifetime_tokens: i64,
    pub peak_daily_tokens: i64,
    pub longest_running_turn_sec: i64,
    pub longest_streak_days: i64,
    pub current_streak_days: i64,
    pub total_threads: i64,
    pub daily_buckets: Vec<DailyBucket>,
    pub weekly_buckets: Vec<WeeklyBucket>,
    pub cumulative_buckets: Vec<DailyBucket>,
    pub input_tokens: Option<i64>,
    pub cache_read_tokens: Option<i64>,
    pub output_tokens: Option<i64>,
    pub top_models: Vec<ModelBreakdown>,
    /// Unix 秒时间戳（与 macOS `Date` 序列化口径独立，统一使用 epoch 秒）。
    pub fetched_at_unix: f64,
    pub stats_as_of: Option<String>,
    pub status_note: Option<String>,
    pub is_stale_cache: bool,
}

impl ProviderSnapshot {
    pub fn empty(source: UsageSource, status_note: Option<String>) -> Self {
        Self {
            source,
            lifetime_tokens: 0,
            peak_daily_tokens: 0,
            longest_running_turn_sec: 0,
            longest_streak_days: 0,
            current_streak_days: 0,
            total_threads: 0,
            daily_buckets: Vec::new(),
            weekly_buckets: Vec::new(),
            cumulative_buckets: Vec::new(),
            input_tokens: None,
            cache_read_tokens: None,
            output_tokens: None,
            top_models: Vec::new(),
            fetched_at_unix: 0.0,
            stats_as_of: None,
            status_note,
            is_stale_cache: false,
        }
    }

    pub fn today_tokens(&self, today_date_key: &str) -> i64 {
        self.daily_buckets
            .iter()
            .find(|b| b.date == today_date_key)
            .map(|b| b.tokens)
            .unwrap_or(0)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsageDashboardState {
    pub combined: ProviderSnapshot,
    pub agy: ProviderSnapshot,
    pub chatgpt: ProviderSnapshot,
    pub updated_at_unix: f64,
}

impl UsageDashboardState {
    pub fn empty() -> Self {
        Self {
            combined: ProviderSnapshot::empty(UsageSource::All, None),
            agy: ProviderSnapshot::empty(UsageSource::Agy, None),
            chatgpt: ProviderSnapshot::empty(UsageSource::ChatGpt, None),
            updated_at_unix: 0.0,
        }
    }

    pub fn snapshot(&self, source: UsageSource) -> &ProviderSnapshot {
        match source {
            UsageSource::All => &self.combined,
            UsageSource::Agy => &self.agy,
            UsageSource::ChatGpt => &self.chatgpt,
        }
    }
}
