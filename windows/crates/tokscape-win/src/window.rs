//! Win32 无边框窗口、DWM 原生 Mica / Acrylic 材质与事件驱动消息循环骨架。

use std::ffi::c_void;
use std::mem::size_of;

use tokscape_core::{ActivityMode, UsageSource};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{
    DWM_SYSTEMBACKDROP_TYPE, DWMSBT_MAINWINDOW, DWMSBT_TRANSIENTWINDOW,
    DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE, DwmExtendFrameIntoClientArea,
    DwmSetWindowAttribute,
};
use windows::Win32::Graphics::Gdi::{
    GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow, ScreenToClient,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{
    AdjustWindowRectExForDpi, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, GetDpiForWindow,
    SetProcessDpiAwarenessContext,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetKeyState, VK_CONTROL, VK_F5};
use windows::Win32::UI::WindowsAndMessaging::{
    CW_USEDEFAULT, CreateWindowExW, DefWindowProcW, DispatchMessageW, GWLP_USERDATA, GetClientRect,
    GetMessageW, GetWindowLongPtrW, HTBOTTOM, HTBOTTOMLEFT, HTBOTTOMRIGHT, HTCAPTION, HTCLIENT,
    HTLEFT, HTMAXBUTTON, HTRIGHT, HTTOP, HTTOPLEFT, HTTOPRIGHT, IsZoomed, LoadCursorW, MINMAXINFO,
    MSG, NCCALCSIZE_PARAMS, PostQuitMessage, RegisterClassExW, SW_SHOW, SWP_FRAMECHANGED,
    SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, SetWindowLongPtrW, SetWindowPos, ShowWindow,
    TranslateMessage, WM_CREATE, WM_DESTROY, WM_DPICHANGED, WM_GETMINMAXINFO, WM_KEYDOWN,
    WM_NCCALCSIZE, WM_NCHITTEST, WM_SETTINGCHANGE, WM_SIZE, WNDCLASSEXW,
    WS_EX_NOREDIRECTIONBITMAP, WS_OVERLAPPEDWINDOW,
};
use windows::core::{BOOL, PCWSTR, Result, w};

use crate::app::AppState;
use crate::graphics::{GpuContext, Renderer};
use crate::layout::{
    DEFAULT_WINDOW_HEIGHT, DEFAULT_WINDOW_WIDTH, HitTarget, LayoutMetrics, MIN_WINDOW_HEIGHT,
    MIN_WINDOW_WIDTH,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum BackdropKind {
    /// Windows 11 主窗口默认 Mica 材质。
    Mica,
    /// Windows 11 瞬态/半透明亚克力材质。
    Acrylic,
}

struct WindowData {
    state: AppState,
    gpu: Option<GpuContext>,
    layout: LayoutMetrics,
    dpi: f32,
}

pub fn run() -> Result<()> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let instance = GetModuleHandleW(None)?;
        let class_name: PCWSTR = w!("TokscapeMainWindow");

        let wc = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(wnd_proc),
            hInstance: instance.into(),
            hCursor: LoadCursorW(None, windows::Win32::UI::WindowsAndMessaging::IDC_ARROW)?,
            lpszClassName: class_name,
            ..Default::default()
        };
        RegisterClassExW(&wc);

        let initial_dpi = 96u32;
        let mut rect = RECT {
            left: 0,
            top: 0,
            right: DEFAULT_WINDOW_WIDTH as i32,
            bottom: DEFAULT_WINDOW_HEIGHT as i32,
        };
        let _ = AdjustWindowRectExForDpi(
            &mut rect,
            WS_OVERLAPPEDWINDOW,
            false,
            WS_EX_NOREDIRECTIONBITMAP,
            initial_dpi,
        );

        let hwnd = CreateWindowExW(
            WS_EX_NOREDIRECTIONBITMAP,
            class_name,
            w!("Tokscape"),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            None,
            None,
            Some(instance.into()),
            None,
        )?;

        apply_dwm_backdrop(hwnd, true, BackdropKind::Mica);
        let _ = SetWindowPos(
            hwnd,
            None,
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED,
        );

        let _ = ShowWindow(hwnd, SW_SHOW);

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).into() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    Ok(())
}

/// 启用 Windows 11 原生深浅主题边框与 Mica / Acrylic 背景材质。
pub fn apply_dwm_backdrop(hwnd: HWND, is_dark: bool, kind: BackdropKind) {
    let dark_val = BOOL::from(is_dark);
    let backdrop: DWM_SYSTEMBACKDROP_TYPE = match kind {
        BackdropKind::Mica => DWMSBT_MAINWINDOW,
        BackdropKind::Acrylic => DWMSBT_TRANSIENTWINDOW,
    };
    let margins = windows::Win32::UI::Controls::MARGINS {
        cxLeftWidth: -1,
        cxRightWidth: -1,
        cyTopHeight: -1,
        cyBottomHeight: -1,
    };

    unsafe {
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            (&raw const dark_val).cast::<c_void>(),
            size_of::<BOOL>() as u32,
        );
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_SYSTEMBACKDROP_TYPE,
            (&raw const backdrop).cast::<c_void>(),
            size_of::<DWM_SYSTEMBACKDROP_TYPE>() as u32,
        );
        let _ = DwmExtendFrameIntoClientArea(hwnd, &margins);
    }
}

unsafe extern "system" fn wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_CREATE => {
            let dpi = unsafe { GetDpiForWindow(hwnd).max(96) as f32 };
            let mut rc = RECT::default();
            let _ = unsafe { GetClientRect(hwnd, &mut rc) };
            let width = (rc.right - rc.left).max(1) as u32;
            let height = (rc.bottom - rc.top).max(1) as u32;
            let scale = dpi / 96.0;
            let layout = LayoutMetrics::compute(width as f32 / scale, height as f32 / scale);
            let gpu = GpuContext::new(hwnd, width, height, dpi).ok();
            let data = Box::new(WindowData {
                state: AppState::new(true),
                gpu,
                layout,
                dpi,
            });
            if let Some(gpu_ref) = data.gpu.as_ref() {
                let _ = Renderer::render(gpu_ref, &data.state, &data.layout);
            }
            unsafe {
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, Box::into_raw(data) as isize);
            }
            LRESULT(0)
        }

        WM_NCCALCSIZE => {
            if wparam.0 != 0 && lparam.0 != 0 {
                // 最大化时将无边框窗口裁剪到当前显示器工作区，避免溢出到副屏或裁掉边缘。
                if unsafe { IsZoomed(hwnd).as_bool() } {
                    let params = unsafe { &mut *(lparam.0 as *mut NCCALCSIZE_PARAMS) };
                    let monitor = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
                    let mut info = MONITORINFO {
                        cbSize: size_of::<MONITORINFO>() as u32,
                        ..Default::default()
                    };
                    if unsafe { GetMonitorInfoW(monitor, &mut info).as_bool() } {
                        params.rgrc[0] = info.rcWork;
                    }
                }
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }

        WM_GETMINMAXINFO => {
            if lparam.0 != 0 {
                let dpi = unsafe { GetDpiForWindow(hwnd).max(96) as f32 };
                let scale = dpi / 96.0;
                let info = unsafe { &mut *(lparam.0 as *mut MINMAXINFO) };
                info.ptMinTrackSize.x = (MIN_WINDOW_WIDTH * scale).round() as i32;
                info.ptMinTrackSize.y = (MIN_WINDOW_HEIGHT * scale).round() as i32;
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }

        WM_NCHITTEST => {
            let x = (lparam.0 & 0xFFFF) as i16 as i32;
            let y = ((lparam.0 >> 16) & 0xFFFF) as i16 as i32;
            let mut pt = POINT { x, y };
            let _ = unsafe { ScreenToClient(hwnd, &mut pt) };
            let mut rc = RECT::default();
            let _ = unsafe { GetClientRect(hwnd, &mut rc) };

            let ptr = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const WindowData };
            if ptr.is_null() {
                return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) };
            }
            let data = unsafe { &*ptr };
            let scale = data.dpi / 96.0;
            let border = (7.0 * scale).round() as i32;

            if !unsafe { IsZoomed(hwnd).as_bool() } {
                let left = pt.x < border;
                let right = pt.x >= rc.right - border;
                let top = pt.y < border;
                let bottom = pt.y >= rc.bottom - border;
                if top && left {
                    return LRESULT(HTTOPLEFT as isize);
                }
                if top && right {
                    return LRESULT(HTTOPRIGHT as isize);
                }
                if bottom && left {
                    return LRESULT(HTBOTTOMLEFT as isize);
                }
                if bottom && right {
                    return LRESULT(HTBOTTOMRIGHT as isize);
                }
                if top {
                    return LRESULT(HTTOP as isize);
                }
                if bottom {
                    return LRESULT(HTBOTTOM as isize);
                }
                if left {
                    return LRESULT(HTLEFT as isize);
                }
                if right {
                    return LRESULT(HTRIGHT as isize);
                }
            }

            let dip_x = pt.x as f32 / scale;
            let dip_y = pt.y as f32 / scale;
            if let Some(target) = data.layout.hit_test(dip_x, dip_y) {
                return match target {
                    // 返回 HTMAXBUTTON 可直接触发 Windows 11 原生 Snap Layouts 贴靠菜单。
                    HitTarget::WindowMaximize => LRESULT(HTMAXBUTTON as isize),
                    _ => LRESULT(HTCLIENT as isize),
                };
            }
            if dip_y < data.layout.caption_height {
                return LRESULT(HTCAPTION as isize);
            }
            LRESULT(HTCLIENT as isize)
        }

        WM_SIZE => {
            let ptr = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut WindowData };
            if !ptr.is_null() {
                let data = unsafe { &mut *ptr };
                let width = (lparam.0 & 0xFFFF) as u32;
                let height = ((lparam.0 >> 16) & 0xFFFF) as u32;
                if width > 0 && height > 0 {
                    let scale = data.dpi / 96.0;
                    data.layout = LayoutMetrics::compute(width as f32 / scale, height as f32 / scale);
                    if let Some(gpu) = data.gpu.as_mut() {
                        let _ = gpu.resize(width, height, data.dpi);
                        let _ = Renderer::render(gpu, &data.state, &data.layout);
                    }
                }
            }
            LRESULT(0)
        }

        WM_DPICHANGED => {
            let new_dpi = (wparam.0 & 0xFFFF) as f32;
            let ptr = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut WindowData };
            if !ptr.is_null() && lparam.0 != 0 {
                let data = unsafe { &mut *ptr };
                data.dpi = new_dpi.max(96.0);
                let suggested = unsafe { &*(lparam.0 as *const RECT) };
                let _ = unsafe {
                    SetWindowPos(
                        hwnd,
                        None,
                        suggested.left,
                        suggested.top,
                        suggested.right - suggested.left,
                        suggested.bottom - suggested.top,
                        SWP_NOZORDER,
                    )
                };
            }
            LRESULT(0)
        }

        WM_SETTINGCHANGE => {
            // TODO(win-m2): 读取注册表 `AppsUseLightTheme` 同步浅色/深色主题与 DWM 材质。
            LRESULT(0)
        }

        WM_KEYDOWN => {
            let ptr = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut WindowData };
            if !ptr.is_null() {
                let data = unsafe { &mut *ptr };
                let ctrl_down = unsafe { GetKeyState(VK_CONTROL.0 as i32) } < 0;
                let mut changed = false;

                if ctrl_down {
                    match wparam.0 as u16 {
                        0x31 => changed = data.state.select_source(UsageSource::All),
                        0x32 => changed = data.state.select_source(UsageSource::Agy),
                        0x33 => changed = data.state.select_source(UsageSource::ChatGpt),
                        0x52 => {
                            // TODO(win-m2): Ctrl+R 触发后台线程刷新
                            let _ = data.state.select_mode(ActivityMode::Daily);
                        }
                        _ => {}
                    }
                } else if wparam.0 as u16 == VK_F5.0 {
                    // TODO(win-m2): F5 触发后台线程刷新
                }

                if changed && let Some(gpu) = data.gpu.as_ref() {
                    let _ = Renderer::render(gpu, &data.state, &data.layout);
                }
            }
            LRESULT(0)
        }

        WM_DESTROY => {
            let ptr = unsafe { SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0) as *mut WindowData };
            if !ptr.is_null() {
                unsafe {
                    drop(Box::from_raw(ptr));
                }
            }
            // 单窗口应用：关闭窗口即退出进程，不做托盘常驻。
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }

        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}
