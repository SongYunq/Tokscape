//! DirectWrite 字体与等宽数字排版资源缓存。

use windows::Win32::Graphics::Direct2D::Common::D2D_RECT_F;
use windows::Win32::Graphics::Direct2D::{
    D2D1_DRAW_TEXT_OPTIONS_CLIP, D2D1_DRAW_TEXT_OPTIONS_NONE, ID2D1Brush, ID2D1DeviceContext,
};
use windows::Win32::Graphics::DirectWrite::{
    DWRITE_FONT_FEATURE, DWRITE_FONT_FEATURE_TAG_TABULAR_FIGURES, DWRITE_FONT_STRETCH_NORMAL,
    DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT, DWRITE_FONT_WEIGHT_BOLD,
    DWRITE_FONT_WEIGHT_MEDIUM, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_WEIGHT_SEMI_BOLD,
    DWRITE_PARAGRAPH_ALIGNMENT, DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_PARAGRAPH_ALIGNMENT_NEAR,
    DWRITE_TEXT_ALIGNMENT, DWRITE_TEXT_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING,
    DWRITE_TEXT_ALIGNMENT_TRAILING, DWRITE_TEXT_METRICS, DWRITE_TEXT_RANGE,
    DWRITE_WORD_WRAPPING_NO_WRAP, IDWriteFactory, IDWriteTextFormat, IDWriteTypography,
};
use windows::core::{PCWSTR, Result, w};
use windows_numerics::Vector2;

use crate::layout::Rect;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextStyle {
    BrandTitle,
    PanelTitle,
    KpiValue,
    ReadoutValue,
    MiniValue,
    Body,
    BodySemiBold,
    BodyMedium,
    Caption,
    CaptionSemiBold,
    Micro,
    Badge,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlignX {
    Leading,
    Center,
    Trailing,
}

pub struct TextResources {
    pub factory: IDWriteFactory,
    pub tabular: IDWriteTypography,
    brand_title: IDWriteTextFormat,
    panel_title: IDWriteTextFormat,
    kpi_value: IDWriteTextFormat,
    readout_value: IDWriteTextFormat,
    mini_value: IDWriteTextFormat,
    body: IDWriteTextFormat,
    body_semibold: IDWriteTextFormat,
    body_medium: IDWriteTextFormat,
    caption: IDWriteTextFormat,
    caption_semibold: IDWriteTextFormat,
    micro: IDWriteTextFormat,
    badge: IDWriteTextFormat,
}

impl TextResources {
    pub fn new(factory: IDWriteFactory) -> Result<Self> {
        let tabular = unsafe { factory.CreateTypography()? };
        unsafe {
            tabular.AddFontFeature(DWRITE_FONT_FEATURE {
                nameTag: DWRITE_FONT_FEATURE_TAG_TABULAR_FIGURES,
                parameter: 1,
            })?;
        }

        let display_font = w!("Segoe UI Variable Display");
        let text_font = w!("Segoe UI Variable Text");

        Ok(Self {
            brand_title: create_fmt(&factory, display_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 20.0)?,
            panel_title: create_fmt(&factory, display_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 16.0)?,
            kpi_value: create_fmt(&factory, display_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 20.0)?,
            readout_value: create_fmt(&factory, display_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 14.5)?,
            mini_value: create_fmt(&factory, display_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 14.0)?,
            body: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_NORMAL, 12.5)?,
            body_semibold: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 12.5)?,
            body_medium: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_MEDIUM, 12.5)?,
            caption: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_NORMAL, 11.5)?,
            caption_semibold: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_SEMI_BOLD, 11.5)?,
            micro: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_NORMAL, 10.5)?,
            badge: create_fmt(&factory, text_font, DWRITE_FONT_WEIGHT_BOLD, 10.0)?,
            tabular,
            factory,
        })
    }

    fn format_for(&self, style: TextStyle) -> &IDWriteTextFormat {
        match style {
            TextStyle::BrandTitle => &self.brand_title,
            TextStyle::PanelTitle => &self.panel_title,
            TextStyle::KpiValue => &self.kpi_value,
            TextStyle::ReadoutValue => &self.readout_value,
            TextStyle::MiniValue => &self.mini_value,
            TextStyle::Body => &self.body,
            TextStyle::BodySemiBold => &self.body_semibold,
            TextStyle::BodyMedium => &self.body_medium,
            TextStyle::Caption => &self.caption,
            TextStyle::CaptionSemiBold => &self.caption_semibold,
            TextStyle::Micro => &self.micro,
            TextStyle::Badge => &self.badge,
        }
    }

    /// 测量单行文本逻辑宽度（DIP），用于胶囊/徽标/Tooltip 自适应排版。
    pub fn measure_width(&self, text: &str, style: TextStyle, use_tabular: bool) -> f32 {
        let utf16: Vec<u16> = text.encode_utf16().collect();
        if utf16.is_empty() {
            return 0.0;
        }
        let fmt = self.format_for(style);
        let Ok(layout) = (unsafe { self.factory.CreateTextLayout(&utf16, fmt, 4096.0, 200.0) })
        else {
            return 0.0;
        };
        unsafe {
            let _ = layout.SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
            if use_tabular {
                let _ = layout.SetTypography(
                    &self.tabular,
                    DWRITE_TEXT_RANGE {
                        startPosition: 0,
                        length: utf16.len() as u32,
                    },
                );
            }
            let mut metrics = DWRITE_TEXT_METRICS::default();
            if layout.GetMetrics(&mut metrics).is_ok() {
                metrics.widthIncludingTrailingWhitespace
            } else {
                0.0
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn draw(
        &self,
        ctx: &ID2D1DeviceContext,
        text: &str,
        rect: Rect,
        style: TextStyle,
        align_x: AlignX,
        center_y: bool,
        use_tabular: bool,
        clip: bool,
        brush: &ID2D1Brush,
    ) {
        let utf16: Vec<u16> = text.encode_utf16().collect();
        if utf16.is_empty() {
            return;
        }
        let fmt = self.format_for(style);
        let Ok(layout) = (unsafe {
            self.factory
                .CreateTextLayout(&utf16, fmt, rect.width.max(1.0), rect.height.max(1.0))
        }) else {
            return;
        };

        let tx_align: DWRITE_TEXT_ALIGNMENT = match align_x {
            AlignX::Leading => DWRITE_TEXT_ALIGNMENT_LEADING,
            AlignX::Center => DWRITE_TEXT_ALIGNMENT_CENTER,
            AlignX::Trailing => DWRITE_TEXT_ALIGNMENT_TRAILING,
        };
        let para_align: DWRITE_PARAGRAPH_ALIGNMENT = if center_y {
            DWRITE_PARAGRAPH_ALIGNMENT_CENTER
        } else {
            DWRITE_PARAGRAPH_ALIGNMENT_NEAR
        };

        unsafe {
            let _ = layout.SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
            let _ = layout.SetTextAlignment(tx_align);
            let _ = layout.SetParagraphAlignment(para_align);
            if use_tabular {
                let _ = layout.SetTypography(
                    &self.tabular,
                    DWRITE_TEXT_RANGE {
                        startPosition: 0,
                        length: utf16.len() as u32,
                    },
                );
            }
            let options = if clip {
                D2D1_DRAW_TEXT_OPTIONS_CLIP
            } else {
                D2D1_DRAW_TEXT_OPTIONS_NONE
            };
            ctx.DrawTextLayout(Vector2::new(rect.x, rect.y), &layout, brush, options);
        }
    }
}

fn create_fmt(
    factory: &IDWriteFactory,
    font_family: PCWSTR,
    weight: DWRITE_FONT_WEIGHT,
    size: f32,
) -> Result<IDWriteTextFormat> {
    unsafe {
        factory.CreateTextFormat(
            font_family,
            None,
            weight,
            DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,
            size,
            w!("zh-CN"),
        )
    }
}

#[allow(dead_code)]
pub const fn to_d2d_rect(r: Rect) -> D2D_RECT_F {
    D2D_RECT_F {
        left: r.x,
        top: r.y,
        right: r.right(),
        bottom: r.bottom(),
    }
}
