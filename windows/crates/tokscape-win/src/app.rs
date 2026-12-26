//! 应用状态机：持有双源快照、预计算视觉模型、悬停状态、按需驱动动画与后台刷新节流。

use std::collections::HashMap;
use std::time::{Duration, Instant};

use tokscape_core::chart_series::{CURVE_SAMPLE_COUNT, ChartSeriesHelper};
use tokscape_core::{
    ActivityMode, PreparedSourceVisuals, ProviderSnapshot, UsageDashboardState, UsageSource,
};

use crate::layout::HitTarget;

pub const MANUAL_REFRESH_DEBOUNCE: Duration = Duration::from_secs(3);
const CURVE_ANIM_DURATION: Duration = Duration::from_millis(260);
const PILL_ANIM_DURATION: Duration = Duration::from_millis(200);
const REFRESH_SPIN_PERIOD_SECS: f32 = 0.9;

#[allow(dead_code)]
pub struct AppState {
    pub dashboard: UsageDashboardState,
    pub visuals_by_source: HashMap<UsageSource, PreparedSourceVisuals>,
    pub selected_source: UsageSource,
    pub selected_mode: ActivityMode,
    pub hovered_target: Option<HitTarget>,
    pub hovered_chart_index: Option<usize>,
    pub is_dark: bool,
    pub transparency_enabled: bool,
    pub is_maximized: bool,
    pub is_refreshing: bool,
    pub has_loaded_once: bool,
    pub last_updated_unix: f64,
    pub today_date_key: String,
    pub last_manual_refresh: Option<Instant>,
    pub refresh_started_at: Option<Instant>,
    pub refresh_angle_deg: f32,
    // 来源切换胶囊滑动插值
    pub source_pill_from: usize,
    pub source_pill_to: usize,
    pub source_pill_anim_start: Option<Instant>,
    // 模式切换胶囊滑动插值
    pub mode_pill_from: usize,
    pub mode_pill_to: usize,
    pub mode_pill_anim_start: Option<Instant>,
    // 累计曲线单调 160 点变形插值（easeOutCubic 无过冲）
    pub curve_from: Vec<f64>,
    pub curve_to: Vec<f64>,
    pub curve_anim_start: Option<Instant>,
}

#[allow(dead_code)]
impl AppState {
    pub fn new(is_dark: bool, transparency_enabled: bool, today_date_key: String) -> Self {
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
            hovered_target: None,
            hovered_chart_index: None,
            is_dark,
            transparency_enabled,
            is_maximized: false,
            is_refreshing: false,
            has_loaded_once: false,
            last_updated_unix: 0.0,
            today_date_key,
            last_manual_refresh: None,
            refresh_started_at: None,
            refresh_angle_deg: 0.0,
            source_pill_from: 0,
            source_pill_to: 0,
            source_pill_anim_start: None,
            mode_pill_from: 0,
            mode_pill_to: 0,
            mode_pill_anim_start: None,
            curve_from: vec![0.0; CURVE_SAMPLE_COUNT],
            curve_to: vec![0.0; CURVE_SAMPLE_COUNT],
            curve_anim_start: None,
        }
    }

    pub fn current_snapshot(&self) -> &ProviderSnapshot {
        self.dashboard.snapshot(self.selected_source)
    }

    pub fn current_visuals(&self) -> Option<&PreparedSourceVisuals> {
        self.visuals_by_source.get(&self.selected_source)
    }

    pub fn source_index(source: UsageSource) -> usize {
        match source {
            UsageSource::All => 0,
            UsageSource::Agy => 1,
            UsageSource::ChatGpt => 2,
        }
    }

    pub fn mode_index(mode: ActivityMode) -> usize {
        match mode {
            ActivityMode::Daily => 0,
            ActivityMode::Weekly => 1,
            ActivityMode::Cumulative => 2,
        }
    }

    pub fn current_curve_samples(&self, now: Instant) -> Vec<f64> {
        let Some(start) = self.curve_anim_start else {
            return self.curve_to.clone();
        };
        let t = ease_out_cubic(progress(start, CURVE_ANIM_DURATION, now));
        ChartSeriesHelper::lerp_samples(&self.curve_from, &self.curve_to, t as f64)
    }

    pub fn source_pill_position(&self, now: Instant) -> f32 {
        match self.source_pill_anim_start {
            Some(start) => {
                let t = ease_out_cubic(progress(start, PILL_ANIM_DURATION, now));
                self.source_pill_from as f32
                    + (self.source_pill_to as f32 - self.source_pill_from as f32) * t
            }
            None => self.source_pill_to as f32,
        }
    }

    pub fn mode_pill_position(&self, now: Instant) -> f32 {
        match self.mode_pill_anim_start {
            Some(start) => {
                let t = ease_out_cubic(progress(start, PILL_ANIM_DURATION, now));
                self.mode_pill_from as f32
                    + (self.mode_pill_to as f32 - self.mode_pill_from as f32) * t
            }
            None => self.mode_pill_to as f32,
        }
    }

    pub fn select_source(&mut self, source: UsageSource, now: Instant) -> bool {
        if self.selected_source == source {
            return false;
        }
        let prev_curve = self.current_curve_samples(now);
        self.source_pill_from = self.source_index_current(now).round() as usize;
        self.source_pill_to = Self::source_index(source);
        self.source_pill_anim_start = Some(now);

        self.selected_source = source;
        self.hovered_chart_index = None;

        if let Some(visuals) = self.visuals_by_source.get(&source) {
            self.curve_from = prev_curve;
            self.curve_to = visuals.cumulative_normalized_samples.clone();
            self.curve_anim_start = Some(now);
        }
        true
    }

    pub fn select_mode(&mut self, mode: ActivityMode, now: Instant) -> bool {
        if self.selected_mode == mode {
            return false;
        }
        self.mode_pill_from = self.mode_pill_position(now).round() as usize;
        self.mode_pill_to = Self::mode_index(mode);
        self.mode_pill_anim_start = Some(now);
        self.selected_mode = mode;
        self.hovered_chart_index = None;

        if mode == ActivityMode::Cumulative
            && let Some(visuals) = self.visuals_by_source.get(&self.selected_source)
        {
            self.curve_to = visuals.cumulative_normalized_samples.clone();
            self.curve_from = self.curve_to.clone();
            self.curve_anim_start = None;
        }
        true
    }

    pub fn begin_refresh(&mut self, is_manual: bool, now: Instant) -> bool {
        if self.is_refreshing {
            return false;
        }
        if is_manual
            && let Some(prev) = self.last_manual_refresh
            && now.duration_since(prev) < MANUAL_REFRESH_DEBOUNCE
        {
            return false;
        }
        if is_manual {
            self.last_manual_refresh = Some(now);
        }
        self.is_refreshing = true;
        self.refresh_started_at = Some(now);
        true
    }

    pub fn apply_dashboard(
        &mut self,
        next: UsageDashboardState,
        today_date_key: String,
        is_final_refresh: bool,
        now: Instant,
    ) {
        let prev_curve = self.current_curve_samples(now);
        self.today_date_key = today_date_key.clone();
        self.last_updated_unix = next.updated_at_unix;
        self.has_loaded_once = true;
        if is_final_refresh {
            self.is_refreshing = false;
            self.refresh_started_at = None;
            self.refresh_angle_deg = 0.0;
        }

        self.visuals_by_source.insert(
            UsageSource::All,
            PreparedSourceVisuals::build(&next.combined, &today_date_key),
        );
        self.visuals_by_source.insert(
            UsageSource::Agy,
            PreparedSourceVisuals::build(&next.agy, &today_date_key),
        );
        self.visuals_by_source.insert(
            UsageSource::ChatGpt,
            PreparedSourceVisuals::build(&next.chatgpt, &today_date_key),
        );
        self.dashboard = next;

        if let Some(visuals) = self.visuals_by_source.get(&self.selected_source) {
            self.curve_from = prev_curve;
            self.curve_to = visuals.cumulative_normalized_samples.clone();
            self.curve_anim_start = Some(now);
        }
    }

    pub fn needs_animation(&self) -> bool {
        self.is_refreshing
            || self.curve_anim_start.is_some()
            || self.source_pill_anim_start.is_some()
            || self.mode_pill_anim_start.is_some()
    }

    /// 推进活跃动画；返回 `true` 表示需要立即重绘本帧。
    pub fn advance_animations(&mut self, now: Instant) -> bool {
        let mut dirty = false;

        if let Some(start) = self.curve_anim_start {
            dirty = true;
            if now.duration_since(start) >= CURVE_ANIM_DURATION {
                self.curve_from = self.curve_to.clone();
                self.curve_anim_start = None;
            }
        }
        if let Some(start) = self.source_pill_anim_start {
            dirty = true;
            if now.duration_since(start) >= PILL_ANIM_DURATION {
                self.source_pill_from = self.source_pill_to;
                self.source_pill_anim_start = None;
            }
        }
        if let Some(start) = self.mode_pill_anim_start {
            dirty = true;
            if now.duration_since(start) >= PILL_ANIM_DURATION {
                self.mode_pill_from = self.mode_pill_to;
                self.mode_pill_anim_start = None;
            }
        }
        if self.is_refreshing
            && let Some(start) = self.refresh_started_at
        {
            dirty = true;
            let elapsed = now.duration_since(start).as_secs_f32();
            self.refresh_angle_deg = ((elapsed / REFRESH_SPIN_PERIOD_SECS) * 360.0) % 360.0;
        }

        dirty
    }

    fn source_index_current(&self, now: Instant) -> f32 {
        self.source_pill_position(now)
    }
}

fn progress(start: Instant, duration: Duration, now: Instant) -> f32 {
    let elapsed = now.saturating_duration_since(start).as_secs_f32();
    let total = duration.as_secs_f32().max(0.001);
    (elapsed / total).clamp(0.0, 1.0)
}

fn ease_out_cubic(t: f32) -> f32 {
    let inv = 1.0 - t.clamp(0.0, 1.0);
    1.0 - inv * inv * inv
}
