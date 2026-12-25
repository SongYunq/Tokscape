//! 应用状态机：持有双源快照、预计算视觉模型、主题与后台刷新节流状态。

use std::collections::HashMap;
use std::time::{Duration, Instant};

use tokscape_core::{
    ActivityMode, PreparedSourceVisuals, ProviderSnapshot, UsageDashboardState, UsageSource,
};

pub const MANUAL_REFRESH_DEBOUNCE: Duration = Duration::from_secs(3);

#[allow(dead_code)]
pub struct AppState {
    pub dashboard: UsageDashboardState,
    pub visuals_by_source: HashMap<UsageSource, PreparedSourceVisuals>,
    pub selected_source: UsageSource,
    pub selected_mode: ActivityMode,
    pub hovered_index: Option<usize>,
    pub is_dark: bool,
    pub is_refreshing: bool,
    pub last_manual_refresh: Option<Instant>,
    /// 曲线/指示器过渡动画进度（`0.0..=1.0`，静止时恒为 `1.0`）。
    pub transition_progress: f32,
}

#[allow(dead_code)]
impl AppState {
    pub fn new(is_dark: bool) -> Self {
        let dashboard = UsageDashboardState::empty();
        let mut visuals_by_source = HashMap::with_capacity(3);
        for source in UsageSource::ALL {
            visuals_by_source.insert(source, PreparedSourceVisuals::empty());
        }
        Self {
            dashboard,
            visuals_by_source,
            selected_source: UsageSource::All,
            selected_mode: ActivityMode::Daily,
            hovered_index: None,
            is_dark,
            is_refreshing: false,
            last_manual_refresh: None,
            transition_progress: 1.0,
        }
    }

    pub fn current_snapshot(&self) -> &ProviderSnapshot {
        self.dashboard.snapshot(self.selected_source)
    }

    pub fn current_visuals(&self) -> Option<&PreparedSourceVisuals> {
        self.visuals_by_source.get(&self.selected_source)
    }

    pub fn select_source(&mut self, source: UsageSource) -> bool {
        if self.selected_source == source {
            return false;
        }
        self.selected_source = source;
        self.hovered_index = None;
        self.transition_progress = 0.0;
        true
    }

    pub fn select_mode(&mut self, mode: ActivityMode) -> bool {
        if self.selected_mode == mode {
            return false;
        }
        self.selected_mode = mode;
        self.hovered_index = None;
        true
    }

    pub fn can_manual_refresh(&self) -> bool {
        if self.is_refreshing {
            return false;
        }
        match self.last_manual_refresh {
            Some(prev) => prev.elapsed() >= MANUAL_REFRESH_DEBOUNCE,
            None => true,
        }
    }

    pub fn apply_dashboard(&mut self, next: UsageDashboardState, today_date_key: &str) {
        self.visuals_by_source.insert(
            UsageSource::All,
            PreparedSourceVisuals::build(&next.combined, today_date_key),
        );
        self.visuals_by_source.insert(
            UsageSource::Agy,
            PreparedSourceVisuals::build(&next.agy, today_date_key),
        );
        self.visuals_by_source.insert(
            UsageSource::ChatGpt,
            PreparedSourceVisuals::build(&next.chatgpt, today_date_key),
        );
        self.dashboard = next;
    }
}
