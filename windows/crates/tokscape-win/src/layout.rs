//! 纯函数四段式布局计算器与扁平命中热区（渲染与鼠标命中共享同一份几何坐标）。

use tokscape_core::{ActivityMode, UsageSource};

pub const DEFAULT_WINDOW_WIDTH: f32 = 980.0;
pub const DEFAULT_WINDOW_HEIGHT: f32 = 670.0;
pub const MIN_WINDOW_WIDTH: f32 = 840.0;
pub const MIN_WINDOW_HEIGHT: f32 = 560.0;

#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl Rect {
    pub const fn new(x: f32, y: f32, width: f32, height: f32) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    pub const fn right(self) -> f32 {
        self.x + self.width
    }

    pub const fn bottom(self) -> f32 {
        self.y + self.height
    }

    pub fn contains(self, px: f32, py: f32) -> bool {
        px >= self.x && px <= self.right() && py >= self.y && py <= self.bottom()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HitTarget {
    WindowMinimize,
    WindowMaximize,
    WindowClose,
    SelectSource(UsageSource),
    Refresh,
    SelectMode(ActivityMode),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HitRegion {
    pub rect: Rect,
    pub target: HitTarget,
}

#[derive(Debug, Clone, PartialEq)]
pub struct LayoutMetrics {
    pub window: Rect,
    /// 自定义无边框标题栏拖动区高度（DIP）。
    pub caption_height: f32,
    pub header: Rect,
    pub kpi_strip: Rect,
    pub breakdown_bar: Rect,
    pub activity_panel: Rect,
    pub chart_area: Rect,
    pub hit_regions: Vec<HitRegion>,
}

impl LayoutMetrics {
    /// 根据窗口逻辑尺寸（DIP）一次性计算四段式布局与所有交互热区。
    pub fn compute(width: f32, height: f32) -> Self {
        let w = width.max(MIN_WINDOW_WIDTH);
        let h = height.max(MIN_WINDOW_HEIGHT);
        let pad_x = 28.0;
        let top_pad = 18.0;
        let bottom_pad = 24.0;
        let gap = 18.0;
        let caption_height = 40.0;
        let content_w = (w - pad_x * 2.0).max(200.0);

        let header = Rect::new(pad_x, top_pad + 18.0, content_w, 48.0);
        let kpi_strip = Rect::new(pad_x, header.bottom() + gap, content_w, 92.0);
        let breakdown_bar = Rect::new(pad_x, kpi_strip.bottom() + gap, content_w, 56.0);
        let panel_y = breakdown_bar.bottom() + gap;
        let panel_h = (h - panel_y - bottom_pad).max(180.0);
        let activity_panel = Rect::new(pad_x, panel_y, content_w, panel_h);
        let chart_area = Rect::new(
            activity_panel.x + 24.0,
            activity_panel.y + 72.0,
            (activity_panel.width - 48.0).max(100.0),
            (activity_panel.height - 96.0).max(80.0),
        );

        let mut hit_regions = Vec::with_capacity(10);

        // 右上角窗口控制按钮（最小化 / 最大化 / 关闭）
        let btn_w = 46.0;
        let btn_h = 32.0;
        hit_regions.push(HitRegion {
            rect: Rect::new(w - btn_w, 0.0, btn_w, btn_h),
            target: HitTarget::WindowClose,
        });
        hit_regions.push(HitRegion {
            rect: Rect::new(w - btn_w * 2.0, 0.0, btn_w, btn_h),
            target: HitTarget::WindowMaximize,
        });
        hit_regions.push(HitRegion {
            rect: Rect::new(w - btn_w * 3.0, 0.0, btn_w, btn_h),
            target: HitTarget::WindowMinimize,
        });

        // 顶部刷新按钮与来源切换胶囊
        let refresh_size = 34.0;
        let refresh_rect = Rect::new(
            header.right() - refresh_size,
            header.y + (header.height - refresh_size) * 0.5,
            refresh_size,
            refresh_size,
        );
        hit_regions.push(HitRegion {
            rect: refresh_rect,
            target: HitTarget::Refresh,
        });

        let seg_h = 34.0;
        let seg_y = header.y + (header.height - seg_h) * 0.5;
        let seg_widths = [76.0f32, 98.0, 82.0];
        let total_seg_w: f32 = seg_widths.iter().sum();
        let mut cursor_x = refresh_rect.x - 12.0 - total_seg_w;
        for (source, seg_w) in UsageSource::ALL.into_iter().zip(seg_widths) {
            hit_regions.push(HitRegion {
                rect: Rect::new(cursor_x, seg_y, seg_w, seg_h),
                target: HitTarget::SelectSource(source),
            });
            cursor_x += seg_w;
        }

        // 活动面板右上角模式切换胶囊（每天 / 每周 / 累计总量）
        let mode_h = 30.0;
        let mode_y = activity_panel.y + 20.0;
        let mode_widths = [56.0f32, 56.0, 78.0];
        let total_mode_w: f32 = mode_widths.iter().sum();
        let mut mode_x = activity_panel.right() - 24.0 - total_mode_w;
        for (mode, mode_w) in ActivityMode::ALL.into_iter().zip(mode_widths) {
            hit_regions.push(HitRegion {
                rect: Rect::new(mode_x, mode_y, mode_w, mode_h),
                target: HitTarget::SelectMode(mode),
            });
            mode_x += mode_w;
        }

        Self {
            window: Rect::new(0.0, 0.0, w, h),
            caption_height,
            header,
            kpi_strip,
            breakdown_bar,
            activity_panel,
            chart_area,
            hit_regions,
        }
    }

    pub fn hit_test(&self, px: f32, py: f32) -> Option<HitTarget> {
        self.hit_regions
            .iter()
            .find(|region| region.rect.contains(px, py))
            .map(|region| region.target)
    }
}
