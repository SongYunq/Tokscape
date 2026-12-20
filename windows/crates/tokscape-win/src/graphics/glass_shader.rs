//! v2 预留：基于 D3D11 + HLSL Pixel Shader 的液态玻璃折射后处理通道。
//!
//! v1 默认直通（零开销），仅使用 Windows 11 原生 DWM Mica / Acrylic 与 Direct2D 半透明卡片。

use crate::layout::Rect;

#[allow(dead_code)]
pub struct GlassRegion {
    pub bounds: Rect,
    pub corner_radius: f32,
    pub tint_strength: f32,
}

#[allow(dead_code)]
pub trait LiquidGlassPass {
    /// TODO(win-v2): 接收底层共享 `ID3D11Texture2D`，运行 SDF 圆角折射、菲涅耳高光与轻微色散 shader。
    fn apply(&mut self, regions: &[GlassRegion]);
}

#[allow(dead_code)]
#[derive(Default)]
pub struct NoopGlassPass;

impl LiquidGlassPass for NoopGlassPass {
    fn apply(&mut self, _regions: &[GlassRegion]) {}
}
