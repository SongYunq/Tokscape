//! Windows 11 系统主题（深/浅色）与透明效果开关读取。

use windows::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RegGetValueW};
use windows::core::w;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SystemAppearance {
    pub is_dark: bool,
    pub transparency_enabled: bool,
}

impl Default for SystemAppearance {
    fn default() -> Self {
        Self {
            is_dark: true,
            transparency_enabled: true,
        }
    }
}

impl SystemAppearance {
    /// 读取 `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`。
    pub fn query() -> Self {
        let is_dark = read_personalize_dword(w!("AppsUseLightTheme"))
            .map(|v| v == 0)
            .unwrap_or(true);
        let transparency_enabled = read_personalize_dword(w!("EnableTransparency"))
            .map(|v| v != 0)
            .unwrap_or(true);
        Self {
            is_dark,
            transparency_enabled,
        }
    }
}

fn read_personalize_dword(value_name: windows::core::PCWSTR) -> Option<u32> {
    let mut value: u32 = 0;
    let mut size: u32 = std::mem::size_of::<u32>() as u32;
    let err = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            w!(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"),
            value_name,
            RRF_RT_REG_DWORD,
            None,
            Some((&raw mut value).cast()),
            Some(&mut size),
        )
    };
    if err.0 == 0 { Some(value) } else { None }
}
