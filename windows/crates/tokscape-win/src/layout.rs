//! 纯函数四段式布局计算器、图表几何与 O(1) 命中测试。

use tokscape_core::chart_series::{HEATMAP_COLUMNS, HEATMAP_ROWS};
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

    pub const fn center_x(self) -> f32 {
        self.x + self.width * 0.5
    }

    pub const fn center_y(self) -> f32 {
        self.y + self.height * 0.5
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
    KpiCell(usize),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HitRegion {
    pub rect: Rect,
    pub target: HitTarget,
}

#[derive(Debug, Clone, PartialEq)]
pub struct LayoutMetrics {
    pub window: Rect,
    pub caption_height: f32,
    pub caption_controls: [Rect; 3], // [min, max, close]
    pub header: Rect,
    pub source_track: Rect,
    pub source_segments: [Rect; 3],
    pub refresh_button: Rect,
    pub kpi_strip: Rect,
    pub kpi_cells: [Rect; 5],
    pub breakdown_bar: Rect,
    pub activity_panel: Rect,
    pub mode_track: Rect,
    pub mode_segments: [Rect; 3],
    pub chart_area: Rect,
    pub hit_regions: Vec<HitRegion>,
}

impl LayoutMetrics {
    pub fn compute(width: f32, height: f32) -> Self {
        let w = width.max(MIN_WINDOW_WIDTH);
        let h = height.max(MIN_WINDOW_HEIGHT);
        let pad_x = 28.0;
        let top_pad = 14.0;
        let bottom_pad = 22.0;
        let gap = 16.0;
        let caption_height = 38.0;
        let content_w = (w - pad_x * 2.0).max(200.0);

        let btn_w = 46.0;
        let btn_h = 32.0;
        let min_btn = Rect::new(w - btn_w * 3.0, 0.0, btn_w, btn_h);
        let max_btn = Rect::new(w - btn_w * 2.0, 0.0, btn_w, btn_h);
        let close_btn = Rect::new(w - btn_w, 0.0, btn_w, btn_h);

        let header = Rect::new(pad_x, top_pad + 22.0, content_w, 48.0);
        let kpi_strip = Rect::new(pad_x, header.bottom() + gap, content_w, 92.0);
        let breakdown_bar = Rect::new(pad_x, kpi_strip.bottom() + gap, content_w, 58.0);
        let panel_y = breakdown_bar.bottom() + gap;
        let panel_h = (h - panel_y - bottom_pad).max(220.0);
        let activity_panel = Rect::new(pad_x, panel_y, content_w, panel_h);
        let chart_area = Rect::new(
            activity_panel.x + 24.0,
            activity_panel.y + 72.0,
            (activity_panel.width - 48.0).max(160.0),
            (activity_panel.height - 96.0).max(120.0),
        );

        let refresh_size = 34.0;
        let refresh_button = Rect::new(
            header.right() - refresh_size,
            header.y + (header.height - refresh_size) * 0.5,
            refresh_size,
            refresh_size,
        );

        let seg_pad = 3.0;
        let seg_h = 30.0;
        let seg_widths = [74.0f32, 98.0, 82.0];
        let total_seg_w: f32 = seg_widths.iter().sum();
        let source_track = Rect::new(
            refresh_button.x - 12.0 - total_seg_w - seg_pad * 2.0,
            header.y + (header.height - (seg_h + seg_pad * 2.0)) * 0.5,
            total_seg_w + seg_pad * 2.0,
            seg_h + seg_pad * 2.0,
        );
        let mut cursor_x = source_track.x + seg_pad;
        let mut source_segments = [Rect::default(); 3];
        for (i, seg_w) in seg_widths.into_iter().enumerate() {
            source_segments[i] = Rect::new(cursor_x, source_track.y + seg_pad, seg_w, seg_h);
            cursor_x += seg_w;
        }

        let mode_pad = 3.0;
        let mode_h = 28.0;
        let mode_widths = [54.0f32, 54.0, 76.0];
        let total_mode_w: f32 = mode_widths.iter().sum();
        let mode_track = Rect::new(
            activity_panel.right() - 24.0 - total_mode_w - mode_pad * 2.0,
            activity_panel.y + 20.0,
            total_mode_w + mode_pad * 2.0,
            mode_h + mode_pad * 2.0,
        );
        let mut mode_x = mode_track.x + mode_pad;
        let mut mode_segments = [Rect::default(); 3];
        for (i, mode_w) in mode_widths.into_iter().enumerate() {
            mode_segments[i] = Rect::new(mode_x, mode_track.y + mode_pad, mode_w, mode_h);
            mode_x += mode_w;
        }

        let cell_w = (kpi_strip.width - 20.0) / 5.0;
        let mut kpi_cells = [Rect::default(); 5];
        for (i, slot) in kpi_cells.iter_mut().enumerate() {
            *slot = Rect::new(
                kpi_strip.x + 10.0 + i as f32 * cell_w,
                kpi_strip.y + 6.0,
                cell_w,
                kpi_strip.height - 12.0,
            );
        }

        let mut hit_regions = Vec::with_capacity(16);
        hit_regions.push(HitRegion {
            rect: close_btn,
            target: HitTarget::WindowClose,
        });
        hit_regions.push(HitRegion {
            rect: max_btn,
            target: HitTarget::WindowMaximize,
        });
        hit_regions.push(HitRegion {
            rect: min_btn,
            target: HitTarget::WindowMinimize,
        });
        hit_regions.push(HitRegion {
            rect: refresh_button,
            target: HitTarget::Refresh,
        });
        for (source, rect) in UsageSource::ALL.into_iter().zip(source_segments) {
            hit_regions.push(HitRegion {
                rect,
                target: HitTarget::SelectSource(source),
            });
        }
        for (mode, rect) in ActivityMode::ALL.into_iter().zip(mode_segments) {
            hit_regions.push(HitRegion {
                rect,
                target: HitTarget::SelectMode(mode),
            });
        }
        for (idx, rect) in kpi_cells.into_iter().enumerate() {
            hit_regions.push(HitRegion {
                rect,
                target: HitTarget::KpiCell(idx),
            });
        }

        Self {
            window: Rect::new(0.0, 0.0, w, h),
            caption_height,
            caption_controls: [min_btn, max_btn, close_btn],
            header,
            source_track,
            source_segments,
            refresh_button,
            kpi_strip,
            kpi_cells,
            breakdown_bar,
            activity_panel,
            mode_track,
            mode_segments,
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

    #[allow(dead_code)]
    pub fn rect_for_source(&self, source: UsageSource) -> Rect {
        match source {
            UsageSource::All => self.source_segments[0],
            UsageSource::Agy => self.source_segments[1],
            UsageSource::ChatGpt => self.source_segments[2],
        }
    }

    #[allow(dead_code)]
    pub fn rect_for_mode(&self, mode: ActivityMode) -> Rect {
        match mode {
            ActivityMode::Daily => self.mode_segments[0],
            ActivityMode::Weekly => self.mode_segments[1],
            ActivityMode::Cumulative => self.mode_segments[2],
        }
    }
}

/// 53×7 热力图几何布局与 `O(1)` 命中反算。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HeatmapLayout {
    pub cell_size: f32,
    pub gap: f32,
    pub step: f32,
    pub origin_x: f32,
    pub origin_y: f32,
    pub grid_width: f32,
    pub grid_height: f32,
    pub legend_y: f32,
}

impl HeatmapLayout {
    pub fn compute(area: Rect) -> Self {
        let cols = HEATMAP_COLUMNS as f32;
        let rows = HEATMAP_ROWS as f32;
        let gap_ratio = 0.28f32;
        let label_height = 24.0;
        let legend_height = 22.0;

        let avail_w = area.width.max(200.0);
        let avail_h = (area.height - label_height - legend_height).max(70.0);

        let max_by_w = avail_w / (cols + (cols - 1.0) * gap_ratio);
        let max_by_h = avail_h / (rows + (rows - 1.0) * gap_ratio);
        let cell_size = max_by_w.min(max_by_h).clamp(5.0, 16.5);
        let gap = cell_size * gap_ratio;
        let step = cell_size + gap;

        let grid_width = cols * cell_size + (cols - 1.0) * gap;
        let grid_height = rows * cell_size + (rows - 1.0) * gap;
        let origin_x = area.x + ((area.width - grid_width) * 0.5).max(0.0);
        let origin_y =
            area.y + ((area.height - label_height - legend_height - grid_height) * 0.5).max(0.0);
        let legend_y = area.bottom() - 16.0;

        Self {
            cell_size,
            gap,
            step,
            origin_x,
            origin_y,
            grid_width,
            grid_height,
            legend_y,
        }
    }

    /// `O(1)` 坐标除法反算单元格索引（`col * 7 + row`）。
    pub fn hit_test(self, px: f32, py: f32) -> Option<usize> {
        let rel_x = px - self.origin_x;
        let rel_y = py - self.origin_y;
        if rel_x < 0.0 || rel_y < 0.0 || rel_x > self.grid_width || rel_y > self.grid_height {
            return None;
        }
        let col = (rel_x / self.step) as usize;
        let row = (rel_y / self.step) as usize;
        if col >= HEATMAP_COLUMNS || row >= HEATMAP_ROWS {
            return None;
        }
        let in_x = rel_x - col as f32 * self.step;
        let in_y = rel_y - row as f32 * self.step;
        if in_x > self.cell_size + self.gap * 0.6 || in_y > self.cell_size + self.gap * 0.6 {
            return None;
        }
        Some(col * HEATMAP_ROWS + row)
    }
}

/// 周柱状图与累计曲线共享绘图区域。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ChartPlotLayout {
    pub readout_pill_y: f32,
    pub plot: Rect,
}

impl ChartPlotLayout {
    pub fn compute(area: Rect) -> Self {
        let readout_h = 34.0;
        let left_axis_w = 56.0;
        let bottom_axis_h = 24.0;
        let top_gap = 12.0;
        let right_pad = 10.0;

        let plot_y = area.y + readout_h + top_gap;
        let plot_w = (area.width - left_axis_w - right_pad).max(60.0);
        let plot_h = (area.bottom() - plot_y - bottom_axis_h).max(50.0);

        Self {
            readout_pill_y: area.y,
            plot: Rect::new(area.x + left_axis_w, plot_y, plot_w, plot_h),
        }
    }

    pub fn hit_test_weekly_bar(self, px: f32, py: f32, count: usize) -> Option<usize> {
        if count == 0 || !self.plot.contains(px, py) {
            return None;
        }
        let slot = self.plot.width / count as f32;
        let idx = ((px - self.plot.x) / slot) as usize;
        Some(idx.min(count - 1))
    }

    pub fn hit_test_cumulative_day(self, px: f32, py: f32, count: usize) -> Option<usize> {
        if count == 0 || !self.plot.contains(px, py) {
            return None;
        }
        if count == 1 {
            return Some(0);
        }
        let ratio = ((px - self.plot.x) / self.plot.width).clamp(0.0, 1.0);
        let idx = (ratio * (count - 1) as f32).round() as usize;
        Some(idx.min(count - 1))
    }
}
