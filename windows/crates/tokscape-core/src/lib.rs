//! Tokscape 跨平台核心库。
//!
//! 职责与 macOS `TokscapeCore` 1:1 对齐：领域模型、中文格式化与日期工具、
//! 图表数值预计算、SQLite WAL 增量缓存、Antigravity / ChatGPT 采集器、
//! 跨源聚合引擎与服务门面。

pub mod aggregator;
pub mod cache;
pub mod chart_series;
pub mod collectors;
pub mod formatters;
pub mod models;
pub mod service;

pub use aggregator::Aggregator;
pub use cache::{AgyCacheEntry, AgyFileSummary, AgyModelAccumulator, UsageCacheStore};
pub use chart_series::{
    ChartSeriesHelper, HeatmapCellData, HeatmapGridModel, MonthLabelData, NiceYAxisScale,
    PreparedSourceVisuals, SplineSegment,
};
pub use collectors::{AgyCollector, AgyTranscriptFastScanner, ChatGptCollector};
pub use formatters::{DateKeyHelper, UsageFormatters};
pub use models::{
    ActivityMode, DailyBucket, ModelBreakdown, ProviderSnapshot, UsageDashboardState, UsageSource,
    WeeklyBucket,
};
pub use service::UsageService;
