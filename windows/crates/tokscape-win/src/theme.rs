//! 三套来源主题色表（1:1 复刻 macOS `ContentView.swift`）与 Win11 原生 Fluent 视觉令牌。

use tokscape_core::UsageSource;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rgba {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

impl Rgba {
    pub const fn new(r: f32, g: f32, b: f32, a: f32) -> Self {
        Self { r, g, b, a }
    }

    pub const fn rgb(r: f32, g: f32, b: f32) -> Self {
        Self::new(r, g, b, 1.0)
    }

    pub const fn with_alpha(self, a: f32) -> Self {
        Self { a, ..self }
    }

    #[allow(dead_code)]
    pub fn lerp(self, other: Self, t: f32) -> Self {
        let k = t.clamp(0.0, 1.0);
        Self {
            r: self.r + (other.r - self.r) * k,
            g: self.g + (other.g - self.g) * k,
            b: self.b + (other.b - self.b) * k,
            a: self.a + (other.a - self.a) * k,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ThemePalette {
    pub accent: Rgba,
    pub empty_cell: Rgba,
    pub level_colors: [Rgba; 5],
    pub chart_top: Rgba,
    pub chart_bottom: Rgba,
    pub halo_primary: Rgba,
    pub halo_secondary: Rgba,
    /// Win11 原生 Mica 之上的半透明 Fluent 卡片填充色。
    pub surface_fill: Rgba,
    /// 卡片内嵌套胶囊轨道底色。
    pub track_fill: Rgba,
    /// 1px 顶部/四周高光渐变描边色。
    pub surface_stroke: Rgba,
    /// 顶部微弱高光边缘（强化 Win11 层级感）。
    pub surface_stroke_top: Rgba,
    /// 悬浮高亮底色。
    pub hover_fill: Rgba,
    /// 关闭按钮悬浮红（Win11 标准 `#C42B1C`）。
    pub close_hover_fill: Rgba,
    /// 悬浮 Tooltip 卡片底色（更高不透明度以保证文字清晰可读）。
    pub tooltip_fill: Rgba,
    /// 用户关闭系统透明效果或省电模式时的降级纯色背景。
    pub fallback_backdrop: Rgba,
    pub text_primary: Rgba,
    pub text_secondary: Rgba,
    pub divider: Rgba,
    pub chatgpt_dot: Rgba,
    pub agy_dot: Rgba,
    pub warning: Rgba,
    pub success: Rgba,
}

impl ThemePalette {
    pub fn for_source(source: UsageSource, is_dark: bool) -> Self {
        let (
            surface_fill,
            track_fill,
            surface_stroke,
            surface_stroke_top,
            hover_fill,
            tooltip_fill,
            fallback_backdrop,
            text_primary,
            text_secondary,
            divider,
            empty_cell,
        ) = if is_dark {
            (
                Rgba::new(0.145, 0.155, 0.185, 0.62),
                Rgba::new(1.0, 1.0, 1.0, 0.065),
                Rgba::new(1.0, 1.0, 1.0, 0.09),
                Rgba::new(1.0, 1.0, 1.0, 0.16),
                Rgba::new(1.0, 1.0, 1.0, 0.085),
                Rgba::new(0.14, 0.15, 0.18, 0.94),
                Rgba::rgb(0.11, 0.115, 0.135),
                Rgba::new(1.0, 1.0, 1.0, 0.94),
                Rgba::new(1.0, 1.0, 1.0, 0.60),
                Rgba::new(1.0, 1.0, 1.0, 0.09),
                Rgba::new(1.0, 1.0, 1.0, 0.08),
            )
        } else {
            (
                Rgba::new(1.0, 1.0, 1.0, 0.72),
                Rgba::new(0.0, 0.0, 0.0, 0.045),
                Rgba::new(0.0, 0.0, 0.0, 0.065),
                Rgba::new(1.0, 1.0, 1.0, 0.85),
                Rgba::new(0.0, 0.0, 0.0, 0.055),
                Rgba::new(0.99, 0.99, 1.0, 0.96),
                Rgba::rgb(0.955, 0.960, 0.972),
                Rgba::new(0.08, 0.09, 0.12, 0.92),
                Rgba::new(0.12, 0.14, 0.18, 0.58),
                Rgba::new(0.0, 0.0, 0.0, 0.09),
                Rgba::new(0.0, 0.0, 0.0, 0.055),
            )
        };

        let chatgpt_dot = Rgba::rgb(0.90, 0.39, 0.12);
        let agy_dot = Rgba::rgb(0.09, 0.52, 0.86);
        let close_hover_fill = Rgba::rgb(0.769, 0.169, 0.110);
        let warning = Rgba::rgb(0.96, 0.58, 0.12);
        let success = Rgba::rgb(0.16, 0.76, 0.42);

        let (accent, level_colors, chart_top, chart_bottom, halo_primary, halo_secondary) =
            match (source, is_dark) {
                (UsageSource::All, true) => (
                    Rgba::rgb(0.655, 0.545, 0.980),
                    [
                        Rgba::rgb(0.24, 0.18, 0.39),
                        Rgba::rgb(0.36, 0.25, 0.62),
                        Rgba::rgb(0.52, 0.36, 0.86),
                        Rgba::rgb(0.68, 0.55, 0.98),
                        Rgba::rgb(0.84, 0.77, 1.00),
                    ],
                    Rgba::new(0.655, 0.545, 0.980, 0.42),
                    Rgba::new(0.655, 0.545, 0.980, 0.02),
                    Rgba::new(0.55, 0.32, 0.96, 0.16),
                    Rgba::new(0.40, 0.52, 0.98, 0.12),
                ),
                (UsageSource::All, false) => (
                    Rgba::rgb(0.486, 0.227, 0.929),
                    [
                        Rgba::rgb(0.93, 0.90, 0.99),
                        Rgba::rgb(0.80, 0.72, 0.98),
                        Rgba::rgb(0.64, 0.46, 0.96),
                        Rgba::rgb(0.49, 0.23, 0.93),
                        Rgba::rgb(0.32, 0.12, 0.64),
                    ],
                    Rgba::new(0.486, 0.227, 0.929, 0.30),
                    Rgba::new(0.486, 0.227, 0.929, 0.02),
                    Rgba::new(0.55, 0.32, 0.96, 0.14),
                    Rgba::new(0.40, 0.52, 0.98, 0.10),
                ),
                (UsageSource::Agy, true) => (
                    Rgba::rgb(0.25, 0.72, 0.98),
                    [
                        Rgba::rgb(0.14, 0.33, 0.48),
                        Rgba::rgb(0.16, 0.47, 0.68),
                        Rgba::rgb(0.20, 0.62, 0.88),
                        Rgba::rgb(0.32, 0.77, 0.99),
                        Rgba::rgb(0.60, 0.89, 1.00),
                    ],
                    Rgba::new(0.25, 0.72, 0.98, 0.42),
                    Rgba::new(0.25, 0.72, 0.98, 0.02),
                    Rgba::new(0.20, 0.65, 0.98, 0.16),
                    Rgba::new(0.35, 0.85, 0.80, 0.12),
                ),
                (UsageSource::Agy, false) => (
                    Rgba::rgb(0.08, 0.50, 0.85),
                    [
                        Rgba::rgb(0.84, 0.93, 0.99),
                        Rgba::rgb(0.61, 0.83, 0.96),
                        Rgba::rgb(0.29, 0.67, 0.91),
                        Rgba::rgb(0.09, 0.49, 0.80),
                        Rgba::rgb(0.05, 0.31, 0.56),
                    ],
                    Rgba::new(0.09, 0.49, 0.80, 0.30),
                    Rgba::new(0.09, 0.49, 0.80, 0.02),
                    Rgba::new(0.20, 0.65, 0.98, 0.14),
                    Rgba::new(0.35, 0.85, 0.80, 0.10),
                ),
                (UsageSource::ChatGpt, true) => (
                    Rgba::rgb(0.98, 0.52, 0.25),
                    [
                        Rgba::rgb(0.40, 0.23, 0.14),
                        Rgba::rgb(0.61, 0.32, 0.15),
                        Rgba::rgb(0.82, 0.42, 0.17),
                        Rgba::rgb(0.96, 0.56, 0.25),
                        Rgba::rgb(1.00, 0.74, 0.44),
                    ],
                    Rgba::new(0.98, 0.52, 0.25, 0.42),
                    Rgba::new(0.98, 0.52, 0.25, 0.02),
                    Rgba::new(0.98, 0.56, 0.28, 0.16),
                    Rgba::new(0.95, 0.72, 0.38, 0.12),
                ),
                (UsageSource::ChatGpt, false) => (
                    Rgba::rgb(0.90, 0.39, 0.12),
                    [
                        Rgba::rgb(0.99, 0.89, 0.82),
                        Rgba::rgb(0.97, 0.76, 0.60),
                        Rgba::rgb(0.95, 0.56, 0.30),
                        Rgba::rgb(0.85, 0.34, 0.09),
                        Rgba::rgb(0.58, 0.18, 0.04),
                    ],
                    Rgba::new(0.92, 0.42, 0.14, 0.30),
                    Rgba::new(0.92, 0.42, 0.14, 0.02),
                    Rgba::new(0.98, 0.56, 0.28, 0.14),
                    Rgba::new(0.95, 0.72, 0.38, 0.10),
                ),
            };

        Self {
            accent,
            empty_cell,
            level_colors,
            chart_top,
            chart_bottom,
            halo_primary,
            halo_secondary,
            surface_fill,
            track_fill,
            surface_stroke,
            surface_stroke_top,
            hover_fill,
            close_hover_fill,
            tooltip_fill,
            fallback_backdrop,
            text_primary,
            text_secondary,
            divider,
            chatgpt_dot,
            agy_dot,
            warning,
            success,
        }
    }
}
