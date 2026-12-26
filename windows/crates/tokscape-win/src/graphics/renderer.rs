//! Direct2D + DirectWrite 四段式 Windows 11 原生 Fluent 界面渲染器。

use std::time::Instant;

use tokscape_core::{ActivityMode, DateKeyHelper, UsageFormatters, UsageSource};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D_SIZE_F, D2D1_COLOR_F, D2D1_FIGURE_BEGIN_HOLLOW, D2D1_FIGURE_END_OPEN, D2D1_GRADIENT_STOP,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1_ARC_SEGMENT, D2D1_ARC_SIZE_LARGE, D2D1_ELLIPSE, D2D1_EXTEND_MODE_CLAMP, D2D1_GAMMA_2_2,
    D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES, D2D1_RADIAL_GRADIENT_BRUSH_PROPERTIES,
    D2D1_ROUNDED_RECT, D2D1_SWEEP_DIRECTION_CLOCKWISE, ID2D1Brush, ID2D1DeviceContext,
    ID2D1RenderTarget,
};
use windows::core::{Interface, Result};
use windows_numerics::{Matrix3x2, Vector2};

use crate::app::AppState;
use crate::graphics::charts::draw_active_chart;
use crate::graphics::context::GpuContext;
use crate::graphics::text::{AlignX, TextStyle, to_d2d_rect};
use crate::layout::{HitTarget, LayoutMetrics, Rect};
use crate::theme::{Rgba, ThemePalette};

pub struct Renderer;

impl Renderer {
    pub fn render(gpu: &GpuContext, state: &AppState, layout: &LayoutMetrics) -> Result<()> {
        let now = Instant::now();
        let palette = ThemePalette::for_source(state.selected_source, state.is_dark);
        let ctx = &gpu.d2d_context;

        unsafe {
            ctx.BeginDraw();
            ctx.SetTransform(&Matrix3x2::identity());

            // 透明开启时清为完全透明以透出 DWM 原生 Mica；否则回退纯色背景。
            let clear = if state.transparency_enabled {
                D2D1_COLOR_F {
                    r: 0.0,
                    g: 0.0,
                    b: 0.0,
                    a: 0.0,
                }
            } else {
                to_d2d_color(palette.fallback_backdrop)
            };
            ctx.Clear(Some(&clear));

            draw_ambient_halos(ctx, layout.window, &palette)?;
            draw_caption_controls(ctx, state, layout, &palette)?;
            draw_header(gpu, state, layout, &palette, now)?;
            draw_kpi_strip(gpu, state, layout, &palette)?;
            draw_breakdown_bar(gpu, state, layout, &palette)?;
            draw_activity_panel(gpu, state, layout, &palette, now)?;
            draw_kpi_tooltip_if_hovered(gpu, state, layout, &palette)?;

            ctx.EndDraw(None, None)?;
        }

        gpu.present_and_commit()
    }
}

fn draw_ambient_halos(
    ctx: &ID2D1DeviceContext,
    win: Rect,
    palette: &ThemePalette,
) -> Result<()> {
    unsafe {
        for (cx, cy, rx, ry, color) in [
            (
                win.width * 0.22,
                win.height * 0.16,
                340.0,
                320.0,
                palette.halo_primary,
            ),
            (
                win.width * 0.80,
                win.height * 0.82,
                360.0,
                340.0,
                palette.halo_secondary,
            ),
        ] {
            let stops = [
                D2D1_GRADIENT_STOP {
                    position: 0.0,
                    color: to_d2d_color(color),
                },
                D2D1_GRADIENT_STOP {
                    position: 1.0,
                    color: to_d2d_color(color.with_alpha(0.0)),
                },
            ];
            let col = ID2D1RenderTarget::CreateGradientStopCollection(
                ctx,
                &stops,
                D2D1_GAMMA_2_2,
                D2D1_EXTEND_MODE_CLAMP,
            )?;
            let brush = ctx.CreateRadialGradientBrush(
                &D2D1_RADIAL_GRADIENT_BRUSH_PROPERTIES {
                    center: Vector2::new(cx, cy),
                    gradientOriginOffset: Vector2::zero(),
                    radiusX: rx,
                    radiusY: ry,
                },
                None,
                &col,
            )?;
            ctx.FillRectangle(&to_d2d_rect(win), &brush);
        }
    }
    Ok(())
}

fn draw_caption_controls(
    ctx: &ID2D1DeviceContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
) -> Result<()> {
    let [min_rc, max_rc, close_rc] = layout.caption_controls;
    unsafe {
        let hover_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.hover_fill), None)?;
        let close_hover = ctx.CreateSolidColorBrush(&to_d2d_color(palette.close_hover_fill), None)?;
        let icon_brush =
            ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary.with_alpha(0.85)), None)?;
        let white_brush = ctx.CreateSolidColorBrush(&to_d2d_color(Rgba::rgb(1.0, 1.0, 1.0)), None)?;

        // 最小化
        if state.hovered_target == Some(HitTarget::WindowMinimize) {
            ctx.FillRectangle(&to_d2d_rect(min_rc), &hover_brush);
        }
        ctx.DrawLine(
            Vector2::new(min_rc.center_x() - 5.0, min_rc.center_y()),
            Vector2::new(min_rc.center_x() + 5.0, min_rc.center_y()),
            &icon_brush,
            1.0,
            None,
        );

        // 最大化 / 还原
        if state.hovered_target == Some(HitTarget::WindowMaximize) {
            ctx.FillRectangle(&to_d2d_rect(max_rc), &hover_brush);
        }
        let mx = max_rc.center_x();
        let my = max_rc.center_y();
        if state.is_maximized {
            ctx.DrawRectangle(
                &to_d2d_rect(Rect::new(mx - 3.5, my - 5.5, 8.0, 8.0)),
                &icon_brush,
                1.0,
                None,
            );
            ctx.DrawRectangle(
                &to_d2d_rect(Rect::new(mx - 5.5, my - 3.0, 8.0, 8.0)),
                &icon_brush,
                1.0,
                None,
            );
        } else {
            ctx.DrawRectangle(
                &to_d2d_rect(Rect::new(mx - 5.0, my - 5.0, 10.0, 10.0)),
                &icon_brush,
                1.0,
                None,
            );
        }

        // 关闭
        let is_close_hover = state.hovered_target == Some(HitTarget::WindowClose);
        if is_close_hover {
            ctx.FillRectangle(&to_d2d_rect(close_rc), &close_hover);
        }
        let close_fg = if is_close_hover {
            &white_brush
        } else {
            &icon_brush
        };
        let cx = close_rc.center_x();
        let cy = close_rc.center_y();
        ctx.DrawLine(
            Vector2::new(cx - 4.8, cy - 4.8),
            Vector2::new(cx + 4.8, cy + 4.8),
            close_fg,
            1.1,
            None,
        );
        ctx.DrawLine(
            Vector2::new(cx + 4.8, cy - 4.8),
            Vector2::new(cx - 4.8, cy + 4.8),
            close_fg,
            1.1,
            None,
        );
    }
    Ok(())
}

fn draw_header(
    gpu: &GpuContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
    now: Instant,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let snap = state.current_snapshot();

    unsafe {
        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;

        let title_w = text.measure_width("Tokscape", TextStyle::BrandTitle, false);
        text.draw(
            ctx,
            "Tokscape",
            Rect::new(layout.header.x, layout.header.y, title_w + 6.0, 26.0),
            TextStyle::BrandTitle,
            AlignX::Leading,
            true,
            false,
            false,
            &pri.cast::<ID2D1Brush>()?,
        );

        if snap.is_stale_cache {
            let bx = layout.header.x + title_w + 10.0;
            let by = layout.header.y + 4.0;
            let bw = 34.0;
            let bh = 18.0;
            let badge_fill =
                ctx.CreateSolidColorBrush(&to_d2d_color(palette.warning.with_alpha(0.16)), None)?;
            let badge_fg = ctx.CreateSolidColorBrush(&to_d2d_color(palette.warning), None)?;
            ctx.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: to_d2d_rect(Rect::new(bx, by, bw, bh)),
                    radiusX: bh * 0.5,
                    radiusY: bh * 0.5,
                },
                &badge_fill,
            );
            text.draw(
                ctx,
                "缓存",
                Rect::new(bx, by, bw, bh),
                TextStyle::Badge,
                AlignX::Center,
                true,
                false,
                false,
                &badge_fg.cast::<ID2D1Brush>()?,
            );
        }

        let subtitle = if state.is_refreshing && !state.has_loaded_once {
            "正在同步 Antigravity 与 ChatGPT 用量...".to_string()
        } else if state.is_refreshing {
            "正在增量刷新...".to_string()
        } else if let Some(note) = snap.status_note.as_deref() {
            note.to_string()
        } else if state.last_updated_unix > 0.0 {
            format!(
                "更新于 {}",
                UsageFormatters::format_relative_time(
                    state.last_updated_unix,
                    DateKeyHelper::now_unix_seconds()
                )
            )
        } else {
            "单窗口 · 零后台常驻".to_string()
        };

        let sub_w = (layout.source_track.x - layout.header.x - 16.0).max(120.0);
        text.draw(
            ctx,
            &subtitle,
            Rect::new(layout.header.x, layout.header.y + 27.0, sub_w, 18.0),
            TextStyle::Caption,
            AlignX::Leading,
            true,
            false,
            true,
            &sec.cast::<ID2D1Brush>()?,
        );

        // 来源分段胶囊
        draw_segmented_capsule(
            gpu,
            layout.source_track,
            &layout.source_segments,
            &["Totally", "Antigravity", "ChatGPT"],
            state.source_pill_position(now),
            AppState::source_index(state.selected_source),
            palette,
            state.hovered_target.and_then(|t| match t {
                HitTarget::SelectSource(s) => Some(AppState::source_index(s)),
                _ => None,
            }),
        )?;

        // 圆形刷新按钮
        let rb = layout.refresh_button;
        let is_hover = state.hovered_target == Some(HitTarget::Refresh);
        let fill_color = if is_hover {
            palette.hover_fill
        } else {
            palette.surface_fill
        };
        let btn_fill = ctx.CreateSolidColorBrush(&to_d2d_color(fill_color), None)?;
        let btn_stroke = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_stroke), None)?;
        let ellipse = D2D1_ELLIPSE {
            point: Vector2::new(rb.center_x(), rb.center_y()),
            radiusX: rb.width * 0.5,
            radiusY: rb.height * 0.5,
        };
        ctx.FillEllipse(&ellipse, &btn_fill);
        ctx.DrawEllipse(&ellipse, &btn_stroke, 1.0, None);

        draw_refresh_icon(
            gpu,
            rb.center_x(),
            rb.center_y(),
            state.refresh_angle_deg,
            if state.is_refreshing {
                palette.accent
            } else {
                palette.text_primary
            },
        )?;
    }
    Ok(())
}

fn draw_refresh_icon(
    gpu: &GpuContext,
    cx: f32,
    cy: f32,
    angle_deg: f32,
    color: Rgba,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let r = 6.2f32;
    unsafe {
        let prev = Matrix3x2::identity();
        if angle_deg.abs() > 0.01 {
            ctx.SetTransform(&Matrix3x2::rotation_around(angle_deg, Vector2::new(cx, cy)));
        }
        let brush = ctx.CreateSolidColorBrush(&to_d2d_color(color), None)?;
        let geo = gpu.d2d_factory.CreatePathGeometry()?;
        let sink = geo.Open()?;
        let start = Vector2::new(cx, cy - r);
        let end = Vector2::new(cx - r * 0.92, cy - r * 0.35);
        sink.BeginFigure(start, D2D1_FIGURE_BEGIN_HOLLOW);
        sink.AddArc(&D2D1_ARC_SEGMENT {
            point: end,
            size: D2D_SIZE_F {
                width: r,
                height: r,
            },
            rotationAngle: 0.0,
            sweepDirection: D2D1_SWEEP_DIRECTION_CLOCKWISE,
            arcSize: D2D1_ARC_SIZE_LARGE,
        });
        sink.EndFigure(D2D1_FIGURE_END_OPEN);
        sink.Close()?;
        ctx.DrawGeometry(&geo, &brush, 1.6, &gpu.round_stroke);

        // 箭头尖端
        ctx.DrawLine(
            Vector2::new(end.x - 1.2, end.y - 3.0),
            end,
            &brush,
            1.6,
            &gpu.round_stroke,
        );
        ctx.DrawLine(
            Vector2::new(end.x + 2.8, end.y - 0.8),
            end,
            &brush,
            1.6,
            &gpu.round_stroke,
        );
        ctx.SetTransform(&prev);
    }
    Ok(())
}

fn draw_kpi_strip(
    gpu: &GpuContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let snap = state.current_snapshot();

    unsafe {
        draw_fluent_card(ctx, layout.kpi_strip, 20.0, palette)?;

        let items = [
            (
                UsageFormatters::format_compact_tokens(snap.lifetime_tokens),
                "累计 Token 数",
                true,
            ),
            (
                UsageFormatters::format_compact_tokens(snap.peak_daily_tokens),
                "Token 使用峰值",
                false,
            ),
            (
                UsageFormatters::format_duration(snap.longest_running_turn_sec),
                "最长任务用时",
                false,
            ),
            (
                UsageFormatters::format_streak(snap.longest_streak_days),
                "最长连续天数",
                false,
            ),
            (
                UsageFormatters::format_streak(snap.current_streak_days),
                "当前连续天数",
                false,
            ),
        ];

        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;
        let acc = ctx.CreateSolidColorBrush(&to_d2d_color(palette.accent), None)?;
        let div = ctx.CreateSolidColorBrush(&to_d2d_color(palette.divider), None)?;
        let hover_bg =
            ctx.CreateSolidColorBrush(&to_d2d_color(palette.hover_fill.with_alpha(0.05)), None)?;

        for (i, (val, label, is_accent)) in items.iter().enumerate() {
            let cell = layout.kpi_cells[i];
            if state.hovered_target == Some(HitTarget::KpiCell(i)) {
                ctx.FillRoundedRectangle(
                    &D2D1_ROUNDED_RECT {
                        rect: to_d2d_rect(Rect::new(
                            cell.x + 6.0,
                            cell.y + 4.0,
                            cell.width - 12.0,
                            cell.height - 8.0,
                        )),
                        radiusX: 12.0,
                        radiusY: 12.0,
                    },
                    &hover_bg,
                );
            }

            let val_brush = if *is_accent {
                acc.cast::<ID2D1Brush>()?
            } else {
                pri.cast::<ID2D1Brush>()?
            };
            text.draw(
                ctx,
                val,
                Rect::new(cell.x + 4.0, cell.y + 14.0, cell.width - 8.0, 28.0),
                TextStyle::KpiValue,
                AlignX::Center,
                true,
                true,
                true,
                &val_brush,
            );
            text.draw(
                ctx,
                label,
                Rect::new(cell.x + 4.0, cell.y + 46.0, cell.width - 8.0, 18.0),
                TextStyle::Caption,
                AlignX::Center,
                true,
                false,
                true,
                &sec.cast::<ID2D1Brush>()?,
            );

            if i < 4 {
                let x = cell.right();
                ctx.DrawLine(
                    Vector2::new(x, layout.kpi_strip.center_y() - 17.0),
                    Vector2::new(x, layout.kpi_strip.center_y() + 17.0),
                    &div,
                    1.0,
                    None,
                );
            }
        }
    }
    Ok(())
}

fn draw_kpi_tooltip_if_hovered(
    gpu: &GpuContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
) -> Result<()> {
    let Some(HitTarget::KpiCell(idx)) = state.hovered_target else {
        return Ok(());
    };
    let snap = state.current_snapshot();
    let msg = match idx {
        0 => format!(
            "精确值：{} tokens",
            UsageFormatters::format_exact_tokens(snap.lifetime_tokens)
        ),
        1 => format!(
            "单日最高：{} tokens",
            UsageFormatters::format_exact_tokens(snap.peak_daily_tokens)
        ),
        2 => format!(
            "总计 {} 秒（Antigravity 剔除 >10 分钟休眠间隔）",
            snap.longest_running_turn_sec
        ),
        3 => format!("历史最长连续活跃 {} 天", snap.longest_streak_days),
        4 => format!("当前连续活跃 {} 天", snap.current_streak_days),
        _ => return Ok(()),
    };

    let cell = layout.kpi_cells[idx];
    let text = &gpu.text;
    let w = text.measure_width(&msg, TextStyle::Micro, true) + 20.0;
    let h = 26.0;
    let x = (cell.center_x() - w * 0.5).clamp(16.0, layout.window.width - w - 16.0);
    let y = layout.kpi_strip.bottom() + 4.0;
    let tip = Rect::new(x, y, w, h);

    let ctx = &gpu.d2d_context;
    unsafe {
        let fill = ctx.CreateSolidColorBrush(&to_d2d_color(palette.tooltip_fill), None)?;
        let stroke = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_stroke_top), None)?;
        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        ctx.FillRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(tip),
                radiusX: 8.0,
                radiusY: 8.0,
            },
            &fill,
        );
        ctx.DrawRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(tip),
                radiusX: 8.0,
                radiusY: 8.0,
            },
            &stroke,
            1.0,
            None,
        );
        text.draw(
            ctx,
            &msg,
            tip,
            TextStyle::Micro,
            AlignX::Center,
            true,
            true,
            false,
            &pri.cast::<ID2D1Brush>()?,
        );
    }
    Ok(())
}

fn draw_breakdown_bar(
    gpu: &GpuContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let bar = layout.breakdown_bar;

    unsafe {
        draw_fluent_card(ctx, bar, 16.0, palette)?;
        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;
        let div = ctx.CreateSolidColorBrush(&to_d2d_color(palette.divider), None)?;

        match state.selected_source {
            UsageSource::All => {
                let total = state.dashboard.combined.lifetime_tokens.max(1);
                let has_data = state.dashboard.combined.lifetime_tokens > 0;
                let gpt_ratio = if has_data {
                    state.dashboard.chatgpt.lifetime_tokens as f32 / total as f32
                } else {
                    0.0
                };
                let agy_ratio = if has_data {
                    state.dashboard.agy.lifetime_tokens as f32 / total as f32
                } else {
                    0.0
                };

                let right_stats_w = 186.0;
                let share_w = (bar.width - 40.0 - right_stats_w - 22.0).max(160.0);
                let left_x = bar.x + 20.0;
                let top_y = bar.y + 12.0;

                let gpt_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.chatgpt_dot), None)?;
                let agy_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.agy_dot), None)?;
                let track_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.track_fill), None)?;

                let gpt_label = format!(
                    "ChatGPT {} · {}",
                    UsageFormatters::format_compact_tokens(state.dashboard.chatgpt.lifetime_tokens),
                    UsageFormatters::format_percentage(gpt_ratio as f64)
                );
                let agy_label = format!(
                    "Antigravity {} · {}",
                    UsageFormatters::format_compact_tokens(state.dashboard.agy.lifetime_tokens),
                    UsageFormatters::format_percentage(agy_ratio as f64)
                );

                ctx.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: Vector2::new(left_x + 4.0, top_y + 8.0),
                        radiusX: 4.0,
                        radiusY: 4.0,
                    },
                    &gpt_brush,
                );
                let gw = text.measure_width(&gpt_label, TextStyle::Caption, true);
                text.draw(
                    ctx,
                    &gpt_label,
                    Rect::new(left_x + 12.0, top_y, gw + 4.0, 16.0),
                    TextStyle::Caption,
                    AlignX::Leading,
                    true,
                    true,
                    false,
                    &pri.cast::<ID2D1Brush>()?,
                );

                let agy_x = left_x + 12.0 + gw + 18.0;
                ctx.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: Vector2::new(agy_x + 4.0, top_y + 8.0),
                        radiusX: 4.0,
                        radiusY: 4.0,
                    },
                    &agy_brush,
                );
                let aw = text.measure_width(&agy_label, TextStyle::Caption, true);
                text.draw(
                    ctx,
                    &agy_label,
                    Rect::new(agy_x + 12.0, top_y, aw + 4.0, 16.0),
                    TextStyle::Caption,
                    AlignX::Leading,
                    true,
                    true,
                    false,
                    &pri.cast::<ID2D1Brush>()?,
                );

                // 占比进度条
                let prog_y = bar.y + 37.0;
                let prog_h = 6.0;
                ctx.FillRoundedRectangle(
                    &D2D1_ROUNDED_RECT {
                        rect: to_d2d_rect(Rect::new(left_x, prog_y, share_w, prog_h)),
                        radiusX: 3.0,
                        radiusY: 3.0,
                    },
                    &track_brush,
                );
                if gpt_ratio > 0.0 {
                    let seg_w = (share_w * gpt_ratio).max(6.0).min(share_w);
                    ctx.FillRoundedRectangle(
                        &D2D1_ROUNDED_RECT {
                            rect: to_d2d_rect(Rect::new(left_x, prog_y, seg_w, prog_h)),
                            radiusX: 3.0,
                            radiusY: 3.0,
                        },
                        &gpt_brush,
                    );
                    if agy_ratio > 0.0 && seg_w + 2.0 < share_w {
                        ctx.FillRoundedRectangle(
                            &D2D1_ROUNDED_RECT {
                                rect: to_d2d_rect(Rect::new(
                                    left_x + seg_w + 2.0,
                                    prog_y,
                                    share_w - seg_w - 2.0,
                                    prog_h,
                                )),
                                radiusX: 3.0,
                                radiusY: 3.0,
                            },
                            &agy_brush,
                        );
                    }
                } else if agy_ratio > 0.0 {
                    ctx.FillRoundedRectangle(
                        &D2D1_ROUNDED_RECT {
                            rect: to_d2d_rect(Rect::new(left_x, prog_y, share_w, prog_h)),
                            radiusX: 3.0,
                            radiusY: 3.0,
                        },
                        &agy_brush,
                    );
                }

                let div_x = left_x + share_w + 18.0;
                ctx.DrawLine(
                    Vector2::new(div_x, bar.center_y() - 14.0),
                    Vector2::new(div_x, bar.center_y() + 14.0),
                    &div,
                    1.0,
                    None,
                );

                draw_mini_stat(
                    gpu,
                    div_x + 18.0,
                    bar.y + 11.0,
                    "今日总计",
                    &UsageFormatters::format_compact_tokens(
                        state.dashboard.combined.today_tokens(&state.today_date_key),
                    ),
                    palette,
                )?;
                draw_mini_stat(
                    gpu,
                    div_x + 108.0,
                    bar.y + 11.0,
                    "总会话数",
                    &state.dashboard.combined.total_threads.to_string(),
                    palette,
                )?;
            }
            UsageSource::Agy => {
                let agy = &state.dashboard.agy;
                let input = agy.input_tokens.unwrap_or(0);
                let cache = agy.cache_read_tokens.unwrap_or(0);
                let output = agy.output_tokens.unwrap_or(0);
                let sum = (input + cache + output).max(1);
                let hit_rate = if input + cache > 0 {
                    cache as f64 / (input + cache) as f64
                } else {
                    0.0
                };

                let mut cx = bar.x + 20.0;
                for (title, val) in [
                    ("Input", UsageFormatters::format_compact_tokens(input)),
                    ("Cache Read", UsageFormatters::format_compact_tokens(cache)),
                    ("Output", UsageFormatters::format_compact_tokens(output)),
                    ("缓存命中率", UsageFormatters::format_percentage(hit_rate)),
                    ("会话数", agy.total_threads.to_string()),
                ] {
                    let w = draw_mini_stat(gpu, cx, bar.y + 11.0, title, &val, palette)?;
                    cx += w + 20.0;
                }

                // 右侧 Top 3 模型胶囊
                let pill_fill = ctx.CreateSolidColorBrush(
                    &to_d2d_color(palette.accent.with_alpha(0.13)),
                    None,
                )?;
                let mut rx = bar.right() - 18.0;
                for item in agy.top_models.iter().take(3).rev() {
                    let mname = UsageFormatters::friendly_model_name(&item.model);
                    let pct = UsageFormatters::format_percentage(item.tokens as f64 / sum as f64);
                    let mw = text.measure_width(&mname, TextStyle::Micro, false);
                    let pw = text.measure_width(&pct, TextStyle::Micro, true);
                    let pill_w = mw + pw + 24.0;
                    if rx - pill_w < cx + 6.0 {
                        break;
                    }
                    let pr = Rect::new(rx - pill_w, bar.center_y() - 12.0, pill_w, 24.0);
                    ctx.FillRoundedRectangle(
                        &D2D1_ROUNDED_RECT {
                            rect: to_d2d_rect(pr),
                            radiusX: 12.0,
                            radiusY: 12.0,
                        },
                        &pill_fill,
                    );
                    text.draw(
                        ctx,
                        &mname,
                        Rect::new(pr.x + 10.0, pr.y, mw + 2.0, pr.height),
                        TextStyle::Micro,
                        AlignX::Leading,
                        true,
                        false,
                        false,
                        &pri.cast::<ID2D1Brush>()?,
                    );
                    text.draw(
                        ctx,
                        &pct,
                        Rect::new(pr.x + 10.0 + mw + 4.0, pr.y, pw + 2.0, pr.height),
                        TextStyle::Micro,
                        AlignX::Leading,
                        true,
                        true,
                        false,
                        &sec.cast::<ID2D1Brush>()?,
                    );
                    rx -= pill_w + 6.0;
                }
            }
            UsageSource::ChatGpt => {
                let gpt = &state.dashboard.chatgpt;
                let mut cx = bar.x + 20.0;
                cx += draw_mini_stat(
                    gpu,
                    cx,
                    bar.y + 11.0,
                    "今日用量",
                    &UsageFormatters::format_compact_tokens(
                        gpt.today_tokens(&state.today_date_key),
                    ),
                    palette,
                )? + 24.0;
                cx += draw_mini_stat(
                    gpu,
                    cx,
                    bar.y + 11.0,
                    "总会话数",
                    &gpt.total_threads.to_string(),
                    palette,
                )? + 24.0;

                if let Some(as_of) = gpt.stats_as_of.as_deref() {
                    let short = if as_of.len() >= 10 {
                        DateKeyHelper::format_short_date(&as_of[..10])
                    } else {
                        as_of.to_string()
                    };
                    cx += draw_mini_stat(gpu, cx, bar.y + 11.0, "统计截止", &short, palette)? + 20.0;
                }

                let note = gpt
                    .status_note
                    .as_deref()
                    .unwrap_or("已通过 Codex 登录态同步全账号汇总");
                let note_w = text
                    .measure_width(note, TextStyle::Body, false)
                    .min((bar.right() - 24.0 - cx - 14.0).max(80.0));
                let dot_color = if gpt.is_stale_cache {
                    palette.warning
                } else if gpt.lifetime_tokens > 0 {
                    palette.success
                } else {
                    palette.text_secondary
                };
                let dot_brush = ctx.CreateSolidColorBrush(&to_d2d_color(dot_color), None)?;
                let note_x = bar.right() - 20.0 - note_w;
                ctx.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: Vector2::new(note_x - 10.0, bar.center_y()),
                        radiusX: 3.5,
                        radiusY: 3.5,
                    },
                    &dot_brush,
                );
                text.draw(
                    ctx,
                    note,
                    Rect::new(note_x, bar.y, note_w + 4.0, bar.height),
                    TextStyle::Caption,
                    AlignX::Leading,
                    true,
                    false,
                    true,
                    &sec.cast::<ID2D1Brush>()?,
                );
            }
        }
    }
    Ok(())
}

fn draw_mini_stat(
    gpu: &GpuContext,
    x: f32,
    y: f32,
    title: &str,
    value: &str,
    palette: &ThemePalette,
) -> Result<f32> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let vw = text.measure_width(value, TextStyle::MiniValue, true);
    let tw = text.measure_width(title, TextStyle::Micro, false);
    let w = vw.max(tw).max(48.0);
    unsafe {
        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;
        text.draw(
            ctx,
            value,
            Rect::new(x, y, w + 4.0, 20.0),
            TextStyle::MiniValue,
            AlignX::Leading,
            true,
            true,
            false,
            &pri.cast::<ID2D1Brush>()?,
        );
        text.draw(
            ctx,
            title,
            Rect::new(x, y + 20.0, w + 4.0, 15.0),
            TextStyle::Micro,
            AlignX::Leading,
            true,
            false,
            false,
            &sec.cast::<ID2D1Brush>()?,
        );
    }
    Ok(w)
}

fn draw_activity_panel(
    gpu: &GpuContext,
    state: &AppState,
    layout: &LayoutMetrics,
    palette: &ThemePalette,
    now: Instant,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;
    let panel = layout.activity_panel;
    let snap = state.current_snapshot();

    unsafe {
        draw_fluent_card(ctx, panel, 24.0, palette)?;

        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;

        text.draw(
            ctx,
            "Token 活动",
            Rect::new(panel.x + 24.0, panel.y + 18.0, 160.0, 22.0),
            TextStyle::PanelTitle,
            AlignX::Leading,
            true,
            false,
            false,
            &pri.cast::<ID2D1Brush>()?,
        );

        let sub = match state.selected_mode {
            ActivityMode::Daily => {
                let active_days = snap.daily_buckets.iter().filter(|b| b.tokens > 0).count();
                format!("最近一年 · 活跃 {active_days} 天")
            }
            ActivityMode::Weekly => {
                format!(
                    "按周汇总（每周一为起始日）· 共 {} 周",
                    snap.weekly_buckets.len()
                )
            }
            ActivityMode::Cumulative => "历史累计消耗增长曲线".to_string(),
        };
        text.draw(
            ctx,
            &sub,
            Rect::new(panel.x + 24.0, panel.y + 42.0, 360.0, 16.0),
            TextStyle::Caption,
            AlignX::Leading,
            true,
            false,
            false,
            &sec.cast::<ID2D1Brush>()?,
        );

        draw_segmented_capsule(
            gpu,
            layout.mode_track,
            &layout.mode_segments,
            &["每天", "每周", "累计总量"],
            state.mode_pill_position(now),
            AppState::mode_index(state.selected_mode),
            palette,
            state.hovered_target.and_then(|t| match t {
                HitTarget::SelectMode(m) => Some(AppState::mode_index(m)),
                _ => None,
            }),
        )?;
    }

    draw_active_chart(gpu, state, layout.chart_area, palette, now)
}

#[allow(clippy::too_many_arguments)]
fn draw_segmented_capsule(
    gpu: &GpuContext,
    track: Rect,
    segments: &[Rect; 3],
    labels: &[&str; 3],
    pill_pos: f32,
    selected_idx: usize,
    palette: &ThemePalette,
    hovered_idx: Option<usize>,
) -> Result<()> {
    let ctx = &gpu.d2d_context;
    let text = &gpu.text;

    unsafe {
        let track_fill = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_fill), None)?;
        let track_stroke = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_stroke), None)?;
        ctx.FillRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(track),
                radiusX: track.height * 0.5,
                radiusY: track.height * 0.5,
            },
            &track_fill,
        );
        ctx.DrawRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(track),
                radiusX: track.height * 0.5,
                radiusY: track.height * 0.5,
            },
            &track_stroke,
            1.0,
            None,
        );

        // 悬浮底色（未选中项）
        if let Some(h) = hovered_idx
            && h != selected_idx
        {
            let hrc = segments[h];
            let hb = ctx.CreateSolidColorBrush(&to_d2d_color(palette.hover_fill), None)?;
            ctx.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: to_d2d_rect(hrc),
                    radiusX: hrc.height * 0.5,
                    radiusY: hrc.height * 0.5,
                },
                &hb,
            );
        }

        // 平滑滑动的选中胶囊指示器
        let k = pill_pos.clamp(0.0, 2.0);
        let lo = k.floor() as usize;
        let hi = (lo + 1).min(2);
        let frac = k - lo as f32;
        let a = segments[lo];
        let b = segments[hi];
        let pill_rect = Rect::new(
            a.x + (b.x - a.x) * frac,
            a.y,
            a.width + (b.width - a.width) * frac,
            a.height,
        );
        let pill_fill =
            ctx.CreateSolidColorBrush(&to_d2d_color(palette.accent.with_alpha(0.18)), None)?;
        let pill_stroke =
            ctx.CreateSolidColorBrush(&to_d2d_color(palette.accent.with_alpha(0.32)), None)?;
        ctx.FillRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(pill_rect),
                radiusX: pill_rect.height * 0.5,
                radiusY: pill_rect.height * 0.5,
            },
            &pill_fill,
        );
        ctx.DrawRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: to_d2d_rect(pill_rect),
                radiusX: pill_rect.height * 0.5,
                radiusY: pill_rect.height * 0.5,
            },
            &pill_stroke,
            1.0,
            None,
        );

        let pri = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_primary), None)?;
        let sec = ctx.CreateSolidColorBrush(&to_d2d_color(palette.text_secondary), None)?;
        for i in 0..3 {
            let is_sel = i == selected_idx;
            text.draw(
                ctx,
                labels[i],
                segments[i],
                if is_sel {
                    TextStyle::BodySemiBold
                } else {
                    TextStyle::BodyMedium
                },
                AlignX::Center,
                true,
                false,
                false,
                &if is_sel {
                    pri.cast::<ID2D1Brush>()?
                } else {
                    sec.cast::<ID2D1Brush>()?
                },
            );
        }
    }
    Ok(())
}

/// Win11 原生 Fluent 卡片：半透明填充 + 顶部高光渐变 1px 描边。
unsafe fn draw_fluent_card(
    ctx: &ID2D1DeviceContext,
    rect: Rect,
    radius: f32,
    palette: &ThemePalette,
) -> Result<()> {
    let rounded = D2D1_ROUNDED_RECT {
        rect: to_d2d_rect(rect),
        radiusX: radius,
        radiusY: radius,
    };

    unsafe {
        let fill_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_fill), None)?;
        let stops = [
            D2D1_GRADIENT_STOP {
                position: 0.0,
                color: to_d2d_color(palette.surface_stroke_top),
            },
            D2D1_GRADIENT_STOP {
                position: 0.35,
                color: to_d2d_color(palette.surface_stroke),
            },
            D2D1_GRADIENT_STOP {
                position: 1.0,
                color: to_d2d_color(palette.surface_stroke.with_alpha(palette.surface_stroke.a * 0.7)),
            },
        ];
        let stop_col = ID2D1RenderTarget::CreateGradientStopCollection(
            ctx,
            &stops,
            D2D1_GAMMA_2_2,
            D2D1_EXTEND_MODE_CLAMP,
        )?;
        let stroke_brush = ctx.CreateLinearGradientBrush(
            &D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES {
                startPoint: Vector2::new(rect.center_x(), rect.y),
                endPoint: Vector2::new(rect.center_x(), rect.bottom()),
            },
            None,
            &stop_col,
        )?;
        ctx.FillRoundedRectangle(&rounded, &fill_brush);
        ctx.DrawRoundedRectangle(&rounded, &stroke_brush, 1.0, None);
    }
    Ok(())
}

fn to_d2d_color(c: Rgba) -> D2D1_COLOR_F {
    D2D1_COLOR_F {
        r: c.r,
        g: c.g,
        b: c.b,
        a: c.a,
    }
}
