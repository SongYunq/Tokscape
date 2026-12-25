//! Direct2D + DirectWrite 四段式界面与单画布图表渲染器骨架。

use windows::Win32::Graphics::Direct2D::Common::D2D1_COLOR_F;
use windows::Win32::Graphics::Direct2D::{D2D1_ROUNDED_RECT, ID2D1DeviceContext};
use windows::core::Result;

use crate::app::AppState;
use crate::graphics::context::GpuContext;
use crate::layout::{LayoutMetrics, Rect};
use crate::theme::{Rgba, ThemePalette};

pub struct Renderer;

impl Renderer {
    pub fn render(gpu: &GpuContext, state: &AppState, layout: &LayoutMetrics) -> Result<()> {
        let palette = ThemePalette::for_source(state.selected_source, state.is_dark);
        let ctx = &gpu.d2d_context;

        unsafe {
            ctx.BeginDraw();
            // 透明清屏，让底层 DWM 原生 Mica / Acrylic 透出来。
            ctx.Clear(Some(&D2D1_COLOR_F {
                r: 0.0,
                g: 0.0,
                b: 0.0,
                a: 0.0,
            }));

            // 占位绘制三张原生玻璃质感卡片轮廓（header 无底卡片 + KPI + 详情条 + 活动面板）
            draw_glass_card(ctx, layout.kpi_strip, 20.0, &palette)?;
            draw_glass_card(ctx, layout.breakdown_bar, 16.0, &palette)?;
            draw_glass_card(ctx, layout.activity_panel, 22.0, &palette)?;

            // TODO(win-m2):
            // 1. 双层 RadialGradient 环境柔光
            // 2. DirectWrite 文字排版（Segoe UI Variable + Microsoft YaHei UI + tnum 等宽数字）
            // 3. 单画布热力图（53×7 圆点 + O(1) 命中测试）、周柱状图、Fritsch-Carlson 单调三次样条累计曲线
            // 4. 顶部来源切换胶囊、模式切换胶囊与悬浮 Tooltip

            ctx.EndDraw(None, None)?;
        }

        gpu.present_and_commit()
    }
}

fn to_d2d_color(c: Rgba) -> D2D1_COLOR_F {
    D2D1_COLOR_F {
        r: c.r,
        g: c.g,
        b: c.b,
        a: c.a,
    }
}

unsafe fn draw_glass_card(
    ctx: &ID2D1DeviceContext,
    rect: Rect,
    radius: f32,
    palette: &ThemePalette,
) -> Result<()> {
    let rounded = D2D1_ROUNDED_RECT {
        rect: windows::Win32::Graphics::Direct2D::Common::D2D_RECT_F {
            left: rect.x,
            top: rect.y,
            right: rect.right(),
            bottom: rect.bottom(),
        },
        radiusX: radius,
        radiusY: radius,
    };

    unsafe {
        let fill_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_fill), None)?;
        let stroke_brush = ctx.CreateSolidColorBrush(&to_d2d_color(palette.surface_stroke), None)?;
        ctx.FillRoundedRectangle(&rounded, &fill_brush);
        ctx.DrawRoundedRectangle(&rounded, &stroke_brush, 1.0, None);
    }
    Ok(())
}
