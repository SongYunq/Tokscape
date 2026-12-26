//! Direct2D 单画布三大图表：53×7 热力图、周渐变柱状图与 Fritsch-Carlson 单调累计曲线。

use std::time::Instant;

use tokscape_core::chart_series::{ChartSeriesHelper, HEATMAP_ROWS};
use tokscape_core::{ActivityMode, DateKeyHelper, UsageFormatters, UsageSource};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_BEZIER_SEGMENT, D2D1_COLOR_F, D2D1_FIGURE_BEGIN_FILLED, D2D1_FIGURE_BEGIN_HOLLOW,
    D2D1_FIGURE_END_CLOSED, D2D1_FIGURE_END_OPEN, D2D1_GRADIENT_STOP,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1_ELLIPSE, D2D1_EXTEND_MODE_CLAMP, D2D1_GAMMA_2_2, D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES,
    D2D1_ROUNDED_RECT, ID2D1Brush, ID2D1RenderTarget,
};
use windows::core::{Interface, Result};
use windows_numerics::Vector2;

use crate::app::AppState;
use crate::graphics::context::GpuContext;
use crate::graphics::text::{AlignX, TextStyle};
use crate::layout::{ChartPlotLayout, HeatmapLayout, Rect};
use crate::theme::{Rgba, ThemePalette};

pub fn draw_active_chart(
    gpu: &GpuContext,
    state: &AppState,
    chart_area: Rect,
    palette: &ThemePalette,
    now: Instant,
) -> Result<()> {
    match state.selected_mode {
        ActivityMode::Daily => draw_heatmap(gpu, state, chart_area, palette),
        ActivityMode::Weekly => draw_weekly_bars(gpu, state, chart_area, palette),
        ActivityMode::Cumulative => draw_cumulative_area(gpu, state, chart_area, palette, now),
    }
}

fn draw_heatmap(
    gpu: &GpuContext,
    state: &AppState,
    area: Rect,
    palette: &ThemePalette,
) -> Result<()> {
    let Some(visuals) = state.current_visuals() else {
        return Ok(());
    };
    let grid = &visuals.heatmap_grid;
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let hl = HeatmapLayout::compute(area);
    let corner = hl.cell_size * 0.36;

    unsafe {
        let empty_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.empty_cell), None)?;
        let level_brushes = [
            ctx.CreateSolidColorBrush(&d2d_color(palette.level_colors[0]), None)?,
            ctx.CreateSolidColorBrush(&d2d_color(palette.level_colors[1]), None)?,
            ctx.CreateSolidColorBrush(&d2d_color(palette.level_colors[2]), None)?,
            ctx.CreateSolidColorBrush(&d2d_color(palette.level_colors[3]), None)?,
            ctx.CreateSolidColorBrush(&d2d_color(palette.level_colors[4]), None)?,
        ];
        let hover_stroke =
            ctx.CreateSolidColorBrush(&d2d_color(palette.text_primary.with_alpha(0.72)), None)?;
        let sec_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;

        // 一次 GPU 遍历绘制全部 371 个圆点（零模糊开销）
        for cell in &grid.cells {
            if cell.is_future {
                continue;
            }
            let x = hl.origin_x + cell.col as f32 * hl.step;
            let y = hl.origin_y + cell.row as f32 * hl.step;
            let rounded = D2D1_ROUNDED_RECT {
                rect: crate::graphics::text::to_d2d_rect(Rect::new(
                    x,
                    y,
                    hl.cell_size,
                    hl.cell_size,
                )),
                radiusX: corner,
                radiusY: corner,
            };
            let brush = if cell.level == 0 {
                &empty_brush
            } else {
                &level_brushes[(cell.level as usize - 1).min(4)]
            };
            ctx.FillRoundedRectangle(&rounded, brush);

            if state.hovered_chart_index == Some(cell.col * HEATMAP_ROWS + cell.row) {
                ctx.DrawRoundedRectangle(&rounded, &hover_stroke, 1.5, None);
            }
        }

        // 中文月份刻度
        let label_y = hl.origin_y + hl.grid_height + 6.0;
        for label in &grid.month_labels {
            let x = hl.origin_x + label.col as f32 * hl.step;
            text.draw(
                ctx,
                &label.text,
                Rect::new(x, label_y, 38.0, 18.0),
                TextStyle::Caption,
                AlignX::Leading,
                true,
                false,
                false,
                &sec_brush.cast::<ID2D1Brush>()?,
            );
        }

        // 右下角「少 □□□□□□ 多」图例
        let swatch = 10.0f32;
        let gap = 5.0f32;
        let more_w = text.measure_width("多", TextStyle::Micro, false);
        let less_w = text.measure_width("少", TextStyle::Micro, false);
        let mut lx = area.right() - more_w;
        text.draw(
            ctx,
            "多",
            Rect::new(lx, hl.legend_y - 2.0, more_w + 4.0, 14.0),
            TextStyle::Micro,
            AlignX::Leading,
            true,
            false,
            false,
            &sec_brush.cast::<ID2D1Brush>()?,
        );
        lx -= gap + swatch;
        for idx in (0..5).rev() {
            let r = D2D1_ROUNDED_RECT {
                rect: crate::graphics::text::to_d2d_rect(Rect::new(
                    lx,
                    hl.legend_y,
                    swatch,
                    swatch,
                )),
                radiusX: 3.0,
                radiusY: 3.0,
            };
            ctx.FillRoundedRectangle(&r, &level_brushes[idx]);
            lx -= swatch + gap;
        }
        let r0 = D2D1_ROUNDED_RECT {
            rect: crate::graphics::text::to_d2d_rect(Rect::new(lx, hl.legend_y, swatch, swatch)),
            radiusX: 3.0,
            radiusY: 3.0,
        };
        ctx.FillRoundedRectangle(&r0, &empty_brush);
        lx -= gap + less_w + 2.0;
        text.draw(
            ctx,
            "少",
            Rect::new(lx, hl.legend_y - 2.0, less_w + 4.0, 14.0),
            TextStyle::Micro,
            AlignX::Leading,
            true,
            false,
            false,
            &sec_brush.cast::<ID2D1Brush>()?,
        );

        // 悬浮单元格 Fluent Tooltip
        if let Some(idx) = state.hovered_chart_index
            && let Some(cell) = grid.cells.get(idx)
            && !cell.is_future
        {
            draw_heatmap_tooltip(gpu, cell, state.selected_source, hl, area, palette)?;
        }
    }
    Ok(())
}

fn draw_heatmap_tooltip(
    gpu: &GpuContext,
    cell: &tokscape_core::HeatmapCellData,
    source: UsageSource,
    hl: HeatmapLayout,
    area: Rect,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;

    let date_title = format!(
        "{}  {}",
        DateKeyHelper::format_display_date(&cell.date),
        DateKeyHelper::chinese_weekday_name(&cell.date)
    );
    let has_tokens = cell.tokens > 0;
    let compact_str = UsageFormatters::format_compact_tokens(cell.tokens);
    let exact_str = format!("({})", UsageFormatters::format_exact_tokens(cell.tokens));
    let gpt_str = format!(
        "ChatGPT {}",
        UsageFormatters::format_compact_tokens(cell.chatgpt_tokens)
    );
    let agy_str = format!(
        "Antigravity {}",
        UsageFormatters::format_compact_tokens(cell.agy_tokens)
    );

    let line1_w = text.measure_width(&date_title, TextStyle::CaptionSemiBold, false);
    let line2_w = if has_tokens {
        text.measure_width(&compact_str, TextStyle::ReadoutValue, true)
            + 8.0
            + text.measure_width(&exact_str, TextStyle::Micro, true)
    } else {
        text.measure_width("无 Token 活动", TextStyle::Caption, false)
    };
    let line3_w = if has_tokens && source == UsageSource::All {
        10.0 + text.measure_width(&gpt_str, TextStyle::Micro, true)
            + 12.0
            + 10.0
            + text.measure_width(&agy_str, TextStyle::Micro, true)
    } else {
        0.0
    };

    let pad_x = 12.0;
    let pad_y = 9.0;
    let tip_w = line1_w.max(line2_w).max(line3_w) + pad_x * 2.0;
    let tip_h = if has_tokens && source == UsageSource::All {
        76.0
    } else {
        56.0
    };

    let cell_cx = hl.origin_x + cell.col as f32 * hl.step + hl.cell_size * 0.5;
    let cell_top = hl.origin_y + cell.row as f32 * hl.step;
    let tip_x = (cell_cx - tip_w * 0.5).clamp(area.x + 2.0, (area.right() - tip_w - 2.0).max(area.x));
    let prefer_above = cell_top - tip_h - 10.0;
    let tip_y = if prefer_above >= area.y {
        prefer_above
    } else {
        (cell_top + hl.cell_size + 10.0).min(area.bottom() - tip_h)
    };

    let tip_rect = Rect::new(tip_x, tip_y, tip_w, tip_h);
    unsafe {
        let fill = ctx.CreateSolidColorBrush(&d2d_color(palette.tooltip_fill), None)?;
        let stroke = ctx.CreateSolidColorBrush(&d2d_color(palette.surface_stroke_top), None)?;
        let pri = ctx.CreateSolidColorBrush(&d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;
        let acc = ctx.CreateSolidColorBrush(&d2d_color(palette.accent), None)?;

        let rounded = D2D1_ROUNDED_RECT {
            rect: crate::graphics::text::to_d2d_rect(tip_rect),
            radiusX: 12.0,
            radiusY: 12.0,
        };
        ctx.FillRoundedRectangle(&rounded, &fill);
        ctx.DrawRoundedRectangle(&rounded, &stroke, 1.0, None);

        text.draw(
            ctx,
            &date_title,
            Rect::new(tip_x + pad_x, tip_y + pad_y, tip_w - pad_x * 2.0, 16.0),
            TextStyle::CaptionSemiBold,
            AlignX::Leading,
            true,
            false,
            false,
            &pri.cast::<ID2D1Brush>()?,
        );

        if has_tokens {
            let cw = text.measure_width(&compact_str, TextStyle::ReadoutValue, true);
            text.draw(
                ctx,
                &compact_str,
                Rect::new(tip_x + pad_x, tip_y + pad_y + 19.0, cw + 4.0, 20.0),
                TextStyle::ReadoutValue,
                AlignX::Leading,
                true,
                true,
                false,
                &acc.cast::<ID2D1Brush>()?,
            );
            text.draw(
                ctx,
                &exact_str,
                Rect::new(
                    tip_x + pad_x + cw + 6.0,
                    tip_y + pad_y + 21.0,
                    tip_w - pad_x * 2.0,
                    16.0,
                ),
                TextStyle::Micro,
                AlignX::Leading,
                true,
                true,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );

            if source == UsageSource::All {
                let row_y = tip_y + pad_y + 44.0;
                let gpt_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.chatgpt_dot), None)?;
                let agy_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.agy_dot), None)?;

                ctx.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: Vector2::new(tip_x + pad_x + 3.0, row_y + 7.0),
                        radiusX: 3.0,
                        radiusY: 3.0,
                    },
                    &gpt_brush,
                );
                let gw = text.measure_width(&gpt_str, TextStyle::Micro, true);
                text.draw(
                    ctx,
                    &gpt_str,
                    Rect::new(tip_x + pad_x + 10.0, row_y, gw + 4.0, 14.0),
                    TextStyle::Micro,
                    AlignX::Leading,
                    true,
                    true,
                    false,
                    &sec.cast::<ID2D1Brush>()?,
                );

                let agy_x = tip_x + pad_x + 10.0 + gw + 12.0;
                ctx.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: Vector2::new(agy_x + 3.0, row_y + 7.0),
                        radiusX: 3.0,
                        radiusY: 3.0,
                    },
                    &agy_brush,
                );
                text.draw(
                    ctx,
                    &agy_str,
                    Rect::new(agy_x + 10.0, row_y, tip_w, 14.0),
                    TextStyle::Micro,
                    AlignX::Leading,
                    true,
                    true,
                    false,
                    &sec.cast::<ID2D1Brush>()?,
                );
            }
        } else {
            text.draw(
                ctx,
                "无 Token 活动",
                Rect::new(tip_x + pad_x, tip_y + pad_y + 20.0, tip_w - pad_x * 2.0, 16.0),
                TextStyle::Caption,
                AlignX::Leading,
                true,
                false,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
    }
    Ok(())
}

fn draw_weekly_bars(
    gpu: &GpuContext,
    state: &AppState,
    area: Rect,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let snapshot = state.current_snapshot();
    let buckets = &snapshot.weekly_buckets;
    let layout = ChartPlotLayout::compute(area);
    let plot = layout.plot;

    if buckets.is_empty() {
        unsafe {
            let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;
            text.draw(
                ctx,
                "暂无每周活动数据",
                area,
                TextStyle::Body,
                AlignX::Center,
                true,
                false,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
        return Ok(());
    }

    let max_raw = buckets.iter().map(|b| b.tokens).max().unwrap_or(0);
    let y_scale = state
        .current_visuals()
        .map(|v| v.weekly_y_scale.clone())
        .filter(|s| s.max_value > 1.0)
        .unwrap_or_else(|| ChartSeriesHelper::nice_y_axis(max_raw, 4));

    let active_idx = state
        .hovered_chart_index
        .filter(|&i| i < buckets.len())
        .unwrap_or(buckets.len() - 1);
    let active = &buckets[active_idx];
    let split = if state.selected_source == UsageSource::All {
        Some(format!(
            "ChatGPT {}  ·  Antigravity {}",
            UsageFormatters::format_compact_tokens(active.chatgpt_tokens),
            UsageFormatters::format_compact_tokens(active.agy_tokens)
        ))
    } else {
        None
    };
    draw_readout_pill(
        gpu,
        area.x,
        layout.readout_pill_y,
        &DateKeyHelper::format_week_range(&active.start_date),
        &UsageFormatters::format_compact_tokens(active.tokens),
        split.as_deref(),
        palette,
    )?;

    draw_y_axis(gpu, plot, &y_scale.ticks, y_scale.max_value, palette)?;

    let count = buckets.len();
    let slot_w = plot.width / count as f32;
    let bar_w = (slot_w * 0.68).clamp(3.0, 32.0);
    let has_hover = state.hovered_chart_index.is_some();

    unsafe {
        let stops = [
            D2D1_GRADIENT_STOP {
                position: 0.0,
                color: d2d_color(palette.accent),
            },
            D2D1_GRADIENT_STOP {
                position: 1.0,
                color: d2d_color(palette.accent.with_alpha(0.58)),
            },
        ];
        let stop_col = ID2D1RenderTarget::CreateGradientStopCollection(
            ctx,
            &stops,
            D2D1_GAMMA_2_2,
            D2D1_EXTEND_MODE_CLAMP,
        )?;
        let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;

        for (i, bucket) in buckets.iter().enumerate() {
            let norm = if y_scale.max_value > 0.0 {
                (bucket.tokens as f64 / y_scale.max_value).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let bar_h = if bucket.tokens > 0 {
                (norm as f32 * plot.height).max(2.0)
            } else {
                0.0
            };
            let cx = plot.x + (i as f32 + 0.5) * slot_w;
            let bar_rect = Rect::new(cx - bar_w * 0.5, plot.bottom() - bar_h, bar_w, bar_h);
            let radius = 5.0f32.min(bar_w * 0.35).min(bar_h * 0.5);
            let rounded = D2D1_ROUNDED_RECT {
                rect: crate::graphics::text::to_d2d_rect(bar_rect),
                radiusX: radius,
                radiusY: radius,
            };

            let brush = ctx.CreateLinearGradientBrush(
                &D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES {
                    startPoint: Vector2::new(cx, bar_rect.y),
                    endPoint: Vector2::new(cx, bar_rect.bottom()),
                },
                None,
                &stop_col,
            )?;
            let alpha = if !has_hover || state.hovered_chart_index == Some(i) {
                1.0
            } else {
                0.32
            };
            brush.SetOpacity(alpha);
            ctx.FillRoundedRectangle(&rounded, &brush);
        }

        let ticks = ChartSeriesHelper::evenly_spaced_indices(count, 6);
        for idx in ticks {
            let cx = plot.x + (idx as f32 + 0.5) * slot_w;
            let label = DateKeyHelper::format_short_date(&buckets[idx].start_date);
            let (rx, align) = if idx == 0 {
                (cx - bar_w * 0.5, AlignX::Leading)
            } else if idx + 1 == count {
                (cx - 56.0 + bar_w * 0.5, AlignX::Trailing)
            } else {
                (cx - 32.0, AlignX::Center)
            };
            text.draw(
                ctx,
                &label,
                Rect::new(rx, plot.bottom() + 6.0, 64.0, 16.0),
                TextStyle::Micro,
                align,
                true,
                false,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
    }
    Ok(())
}

fn draw_cumulative_area(
    gpu: &GpuContext,
    state: &AppState,
    area: Rect,
    palette: &ThemePalette,
    now: Instant,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let Some(visuals) = state.current_visuals() else {
        return Ok(());
    };
    let dense = &visuals.cumulative_dense_days;
    let layout = ChartPlotLayout::compute(area);
    let plot = layout.plot;

    if dense.is_empty() {
        unsafe {
            let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;
            text.draw(
                ctx,
                "暂无累计数据",
                area,
                TextStyle::Body,
                AlignX::Center,
                true,
                false,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
        return Ok(());
    }

    let y_scale = &visuals.cumulative_y_scale;
    let active_idx = state
        .hovered_chart_index
        .filter(|&i| i < dense.len())
        .unwrap_or(dense.len() - 1);
    let active = &dense[active_idx];
    let split = if state.selected_source == UsageSource::All {
        Some(format!(
            "ChatGPT {}  ·  Antigravity {}",
            UsageFormatters::format_compact_tokens(active.chatgpt_tokens),
            UsageFormatters::format_compact_tokens(active.agy_tokens)
        ))
    } else {
        None
    };
    draw_readout_pill(
        gpu,
        area.x,
        layout.readout_pill_y,
        &DateKeyHelper::format_display_date(&active.date),
        &format!(
            "累计 {}",
            UsageFormatters::format_compact_tokens(active.tokens)
        ),
        split.as_deref(),
        palette,
    )?;

    draw_y_axis(gpu, plot, &y_scale.ticks, y_scale.max_value, palette)?;

    let samples = state.current_curve_samples(now);
    let step_x = if samples.len() > 1 {
        plot.width / (samples.len() - 1) as f32
    } else {
        plot.width
    };
    let points: Vec<(f32, f32)> = samples
        .iter()
        .enumerate()
        .map(|(i, &val)| {
            let clamped = val.clamp(0.0, 1.0) as f32;
            (plot.x + i as f32 * step_x, plot.bottom() - clamped * plot.height)
        })
        .collect();
    let segments = ChartSeriesHelper::monotone_cubic_segments(&points);

    unsafe {
        if let (Some(first), Some(last)) = (points.first(), points.last())
            && !segments.is_empty()
        {
            // 折线几何
            let line_geo = gpu.d2d_factory.CreatePathGeometry()?;
            let line_sink = line_geo.Open()?;
            line_sink.BeginFigure(Vector2::new(first.0, first.1), D2D1_FIGURE_BEGIN_HOLLOW);
            for seg in &segments {
                line_sink.AddBezier(&D2D1_BEZIER_SEGMENT {
                    point1: Vector2::new(seg.c1.0, seg.c1.1),
                    point2: Vector2::new(seg.c2.0, seg.c2.1),
                    point3: Vector2::new(seg.p1.0, seg.p1.1),
                });
            }
            line_sink.EndFigure(D2D1_FIGURE_END_OPEN);
            line_sink.Close()?;

            // 面积填充几何
            let area_geo = gpu.d2d_factory.CreatePathGeometry()?;
            let area_sink = area_geo.Open()?;
            area_sink.BeginFigure(Vector2::new(first.0, first.1), D2D1_FIGURE_BEGIN_FILLED);
            for seg in &segments {
                area_sink.AddBezier(&D2D1_BEZIER_SEGMENT {
                    point1: Vector2::new(seg.c1.0, seg.c1.1),
                    point2: Vector2::new(seg.c2.0, seg.c2.1),
                    point3: Vector2::new(seg.p1.0, seg.p1.1),
                });
            }
            area_sink.AddLine(Vector2::new(last.0, plot.bottom()));
            area_sink.AddLine(Vector2::new(first.0, plot.bottom()));
            area_sink.EndFigure(D2D1_FIGURE_END_CLOSED);
            area_sink.Close()?;

            let stops = [
                D2D1_GRADIENT_STOP {
                    position: 0.0,
                    color: d2d_color(palette.chart_top),
                },
                D2D1_GRADIENT_STOP {
                    position: 1.0,
                    color: d2d_color(palette.chart_bottom),
                },
            ];
            let stop_col = ID2D1RenderTarget::CreateGradientStopCollection(
                ctx,
                &stops,
                D2D1_GAMMA_2_2,
                D2D1_EXTEND_MODE_CLAMP,
            )?;
            let area_brush = ctx.CreateLinearGradientBrush(
                &D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES {
                    startPoint: Vector2::new(plot.center_x(), plot.y),
                    endPoint: Vector2::new(plot.center_x(), plot.bottom()),
                },
                None,
                &stop_col,
            )?;
            let line_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.accent), None)?;

            ctx.FillGeometry(&area_geo, &area_brush, None);
            ctx.DrawGeometry(&line_geo, &line_brush, 2.2, &gpu.round_stroke);
        }

        // X 轴日期刻度
        let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;
        let ticks = ChartSeriesHelper::evenly_spaced_indices(dense.len(), 6);
        let total_ticks = ticks.len();
        for (pos, idx) in ticks.into_iter().enumerate() {
            let ratio = if dense.len() > 1 {
                idx as f32 / (dense.len() - 1) as f32
            } else {
                0.0
            };
            let x = plot.x + ratio * plot.width;
            let label = DateKeyHelper::format_short_date(&dense[idx].date);
            let (rx, align) = if pos == 0 {
                (x, AlignX::Leading)
            } else if pos + 1 == total_ticks {
                (x - 64.0, AlignX::Trailing)
            } else {
                (x - 32.0, AlignX::Center)
            };
            text.draw(
                ctx,
                &label,
                Rect::new(rx, plot.bottom() + 6.0, 64.0, 16.0),
                TextStyle::Micro,
                align,
                true,
                false,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }

        // 悬停竖向参考线与发光圆点
        if let Some(h_idx) = state.hovered_chart_index
            && let Some(bucket) = dense.get(h_idx)
            && y_scale.max_value > 0.0
        {
            let rx = if dense.len() > 1 {
                h_idx as f32 / (dense.len() - 1) as f32
            } else {
                0.5
            };
            let ry = (bucket.tokens as f64 / y_scale.max_value).clamp(0.0, 1.0) as f32;
            let hx = plot.x + rx * plot.width;
            let hy = plot.bottom() - ry * plot.height;

            let rule_brush =
                ctx.CreateSolidColorBrush(&d2d_color(palette.accent.with_alpha(0.45)), None)?;
            ctx.DrawLine(
                Vector2::new(hx, plot.y),
                Vector2::new(hx, plot.bottom()),
                &rule_brush,
                1.0,
                &gpu.dashed_rule_stroke,
            );

            let halo_brush =
                ctx.CreateSolidColorBrush(&d2d_color(palette.accent.with_alpha(0.22)), None)?;
            let dot_brush = ctx.CreateSolidColorBrush(&d2d_color(palette.accent), None)?;
            let white_brush =
                ctx.CreateSolidColorBrush(&d2d_color(Rgba::new(1.0, 1.0, 1.0, 0.92)), None)?;

            ctx.FillEllipse(
                &D2D1_ELLIPSE {
                    point: Vector2::new(hx, hy),
                    radiusX: 8.0,
                    radiusY: 8.0,
                },
                &halo_brush,
            );
            let dot = D2D1_ELLIPSE {
                point: Vector2::new(hx, hy),
                radiusX: 4.2,
                radiusY: 4.2,
            };
            ctx.FillEllipse(&dot, &dot_brush);
            ctx.DrawEllipse(&dot, &white_brush, 1.5, None);
        }
    }
    Ok(())
}

fn draw_y_axis(
    gpu: &GpuContext,
    plot: Rect,
    ticks: &[i64],
    max_value: f64,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    unsafe {
        let grid_brush =
            ctx.CreateSolidColorBrush(&d2d_color(palette.text_primary.with_alpha(0.08)), None)?;
        let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;

        for &tick in ticks {
            let ratio = if max_value > 0.0 {
                (tick as f64 / max_value).clamp(0.0, 1.0) as f32
            } else {
                0.0
            };
            let y = plot.bottom() - ratio * plot.height;
            ctx.DrawLine(
                Vector2::new(plot.x, y),
                Vector2::new(plot.right(), y),
                &grid_brush,
                0.65,
                &gpu.dashed_grid_stroke,
            );
            let label = UsageFormatters::format_compact_tokens(tick);
            text.draw(
                ctx,
                &label,
                Rect::new(plot.x - 54.0, y - 8.0, 46.0, 16.0),
                TextStyle::Micro,
                AlignX::Trailing,
                true,
                true,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
    }
    Ok(())
}

fn draw_readout_pill(
    gpu: &GpuContext,
    x: f32,
    y: f32,
    date_label: &str,
    value_label: &str,
    split_label: Option<&str>,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;

    let date_w = text.measure_width(date_label, TextStyle::Caption, false);
    let val_w = text.measure_width(value_label, TextStyle::ReadoutValue, true);
    let split_w = split_label
        .map(|s| 12.0 + text.measure_width(s, TextStyle::Caption, true))
        .unwrap_or(0.0);

    let pad_x = 12.0;
    let pill_h = 30.0;
    let pill_w = pad_x * 2.0 + date_w + 12.0 + val_w + split_w;
    let rounded = D2D1_ROUNDED_RECT {
        rect: crate::graphics::text::to_d2d_rect(Rect::new(x, y, pill_w, pill_h)),
        radiusX: pill_h * 0.5,
        radiusY: pill_h * 0.5,
    };

    unsafe {
        let fill = ctx.CreateSolidColorBrush(&d2d_color(palette.surface_fill), None)?;
        let stroke = ctx.CreateSolidColorBrush(&d2d_color(palette.surface_stroke), None)?;
        let sec = ctx.CreateSolidColorBrush(&d2d_color(palette.text_secondary), None)?;
        let acc = ctx.CreateSolidColorBrush(&d2d_color(palette.accent), None)?;

        ctx.FillRoundedRectangle(&rounded, &fill);
        ctx.DrawRoundedRectangle(&rounded, &stroke, 1.0, None);

        let mut cx = x + pad_x;
        text.draw(
            ctx,
            date_label,
            Rect::new(cx, y, date_w + 4.0, pill_h),
            TextStyle::Caption,
            AlignX::Leading,
            true,
            false,
            false,
            &sec.cast::<ID2D1Brush>()?,
        );
        cx += date_w + 12.0;
        text.draw(
            ctx,
            value_label,
            Rect::new(cx, y, val_w + 4.0, pill_h),
            TextStyle::ReadoutValue,
            AlignX::Leading,
            true,
            true,
            false,
            &acc.cast::<ID2D1Brush>()?,
        );
        if let Some(split) = split_label {
            cx += val_w + 12.0;
            text.draw(
                ctx,
                split,
                Rect::new(cx, y, split_w + 4.0, pill_h),
                TextStyle::Caption,
                AlignX::Leading,
                true,
                true,
                false,
                &sec.cast::<ID2D1Brush>()?,
            );
        }
    }
    Ok(())
}

fn d2d_color(c: Rgba) -> D2D1_COLOR_F {
    D2D1_COLOR_F {
        r: c.r,
        g: c.g,
        b: c.b,
        a: c.a,
    }
}
