//! Win32 无边框窗口、DWM 原生 Mica 材质、全套交互与后台线程增量刷新消息循环。

use std::ffi::c_void;
use std::mem::size_of;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use tokscape_core::{
    ActivityMode, DateKeyHelper, UsageDashboardState, UsageService, UsageSource,
};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{
    DWM_SYSTEMBACKDROP_TYPE, DWMSBT_MAINWINDOW, DWMSBT_NONE, DWMSBT_TRANSIENTWINDOW,
    DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE, DwmExtendFrameIntoClientArea,
    DwmSetWindowAttribute,
};
use windows::Win32::Graphics::Gdi::{
    GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow, ScreenToClient,
    ValidateRect,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{MARGINS, WM_MOUSELEAVE};
use windows::Win32::UI::HiDpi::{
    AdjustWindowRectExForDpi, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, GetDpiForWindow,
    SetProcessDpiAwarenessContext,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, TME_LEAVE, TME_NONCLIENT, TRACKMOUSEEVENT, TrackMouseEvent, VK_CONTROL, VK_F5,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CW_USEDEFAULT, CreateWindowExW, DefWindowProcW, DispatchMessageW, GWLP_USERDATA, GetClientRect,
    GetMessageW, GetWindowLongPtrW, HTBOTTOM, HTBOTTOMLEFT, HTBOTTOMRIGHT, HTCAPTION, HTCLIENT,
    HTLEFT, HTMAXBUTTON, HTRIGHT, HTTOP, HTTOPLEFT, HTTOPRIGHT, IDC_ARROW, IDC_HAND, IsZoomed,
    KillTimer, LoadCursorW, MINMAXINFO, MSG, NCCALCSIZE_PARAMS, PostMessageW, PostQuitMessage,
    RegisterClassExW, SC_MAXIMIZE, SC_MINIMIZE, SC_RESTORE, SW_SHOW, SWP_FRAMECHANGED, SWP_NOMOVE,
    SWP_NOSIZE, SWP_NOZORDER, SendMessageW, SetCursor, SetTimer, SetWindowLongPtrW, SetWindowPos,
    ShowWindow, TranslateMessage, WM_APP, WM_CREATE, WM_DESTROY, WM_DPICHANGED, WM_GETMINMAXINFO,
    WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE, WM_NCCALCSIZE, WM_NCHITTEST,
    WM_NCLBUTTONDOWN, WM_NCMOUSELEAVE, WM_NCMOUSEMOVE, WM_PAINT, WM_SETTINGCHANGE, WM_SIZE,
    WM_SYSCOMMAND, WM_TIMER, WNDCLASSEXW, WS_EX_NOREDIRECTIONBITMAP, WS_OVERLAPPEDWINDOW,
};
use windows::core::{BOOL, PCWSTR, Result, w};

use crate::app::AppState;
use crate::graphics::{GpuContext, Renderer};
use crate::layout::{
    ChartPlotLayout, DEFAULT_WINDOW_HEIGHT, DEFAULT_WINDOW_WIDTH, HeatmapLayout, HitTarget,
    LayoutMetrics, MIN_WINDOW_HEIGHT, MIN_WINDOW_WIDTH,
};
use crate::system::SystemAppearance;

const WM_APP_CACHED_LOADED: u32 = WM_APP + 1;
const WM_APP_REFRESH_DONE: u32 = WM_APP + 2;
const WM_MOUSELEAVE_NC: u32 = WM_NCMOUSELEAVE;
const TIMER_ID_ANIM: usize = 1;
const ANIM_INTERVAL_MS: u32 = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum BackdropKind {
    Mica,
    Acrylic,
    None,
}

type SharedInbox = Arc<Mutex<Option<(UsageDashboardState, String)>>>;

struct WindowData {
    hwnd: HWND,
    state: AppState,
    gpu: Option<GpuContext>,
    layout: LayoutMetrics,
    dpi: f32,
    anim_timer_active: bool,
    tracking_mouse: bool,
    tracking_nc_mouse: bool,
    pressed_target: Option<HitTarget>,
    cached_inbox: SharedInbox,
    refresh_inbox: SharedInbox,
}

impl WindowData {
    fn render_now(&mut self) {
        let Some(gpu) = self.gpu.as_ref() else {
            return;
        };
        if let Err(err) = Renderer::render(gpu, &self.state, &self.layout)
            && GpuContext::is_device_lost(&err)
        {
            let width = gpu.width;
            let height = gpu.height;
            self.gpu = GpuContext::recreate(self.hwnd, width, height, self.dpi).ok();
            if let Some(new_gpu) = self.gpu.as_ref() {
                let _ = Renderer::render(new_gpu, &self.state, &self.layout);
            }
        }
    }

    fn sync_anim_timer(&mut self) {
        let need = self.state.needs_animation();
        if need && !self.anim_timer_active {
            unsafe {
                SetTimer(Some(self.hwnd), TIMER_ID_ANIM, ANIM_INTERVAL_MS, None);
            }
            self.anim_timer_active = true;
        } else if !need && self.anim_timer_active {
            unsafe {
                let _ = KillTimer(Some(self.hwnd), TIMER_ID_ANIM);
            }
            self.anim_timer_active = false;
        }
    }

    fn spawn_startup_load(&mut self) {
        let hwnd_raw = self.hwnd.0 as isize;
        let cached_inbox = Arc::clone(&self.cached_inbox);
        let refresh_inbox = Arc::clone(&self.refresh_inbox);
        let _ = self.state.begin_refresh(false, Instant::now());
        self.sync_anim_timer();

        std::thread::spawn(move || {
            let now = DateKeyHelper::now_unix_seconds();
            let offset = DateKeyHelper::local_utc_offset_seconds();
            let today = DateKeyHelper::date_str_from_unix_seconds(now, offset);

            let Ok(mut service) = UsageService::open_default() else {
                let empty = UsageDashboardState::empty();
                if let Ok(mut slot) = refresh_inbox.lock() {
                    *slot = Some((empty, today));
                }
                unsafe {
                    let _ = PostMessageW(
                        Some(HWND(hwnd_raw as *mut c_void)),
                        WM_APP_REFRESH_DONE,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
                return;
            };

            // 1. 先直读快照缓存秒开出图
            if let Some(cached) = service.load_cached_dashboard(now) {
                if let Ok(mut slot) = cached_inbox.lock() {
                    *slot = Some((cached, today.clone()));
                }
                unsafe {
                    let _ = PostMessageW(
                        Some(HWND(hwnd_raw as *mut c_void)),
                        WM_APP_CACHED_LOADED,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
            }

            // 2. 后台并发增量扫描 Antigravity + 拉取 ChatGPT（60 秒自动节流）
            let refreshed = service.refresh(false, DateKeyHelper::now_unix_seconds());
            let refreshed_today = DateKeyHelper::date_str_from_unix_seconds(
                refreshed.updated_at_unix,
                service.utc_offset_seconds,
            );
            if let Ok(mut slot) = refresh_inbox.lock() {
                *slot = Some((refreshed, refreshed_today));
            }
            unsafe {
                let _ = PostMessageW(
                    Some(HWND(hwnd_raw as *mut c_void)),
                    WM_APP_REFRESH_DONE,
                    WPARAM(0),
                    LPARAM(0),
                );
            }
        });
    }

    fn trigger_manual_refresh(&mut self) {
        if !self.state.begin_refresh(true, Instant::now()) {
            return;
        }
        self.sync_anim_timer();
        self.render_now();

        let hwnd_raw = self.hwnd.0 as isize;
        let refresh_inbox = Arc::clone(&self.refresh_inbox);
        std::thread::spawn(move || {
            let now = DateKeyHelper::now_unix_seconds();
            let offset = DateKeyHelper::local_utc_offset_seconds();
            let result = match UsageService::open_default() {
                Ok(mut service) => {
                    let state = service.refresh(true, now);
                    let today =
                        DateKeyHelper::date_str_from_unix_seconds(state.updated_at_unix, offset);
                    (state, today)
                }
                Err(_) => (
                    UsageDashboardState::empty(),
                    DateKeyHelper::date_str_from_unix_seconds(now, offset),
                ),
            };

            if let Ok(mut slot) = refresh_inbox.lock() {
                *slot = Some(result);
            }
            unsafe {
                let _ = PostMessageW(
                    Some(HWND(hwnd_raw as *mut c_void)),
                    WM_APP_REFRESH_DONE,
                    WPARAM(0),
                    LPARAM(0),
                );
            }
        });
    }

    fn handle_click_target(&mut self, target: HitTarget) {
        let now = Instant::now();
        match target {
            HitTarget::WindowMinimize => unsafe {
                let _ = SendMessageW(self.hwnd, WM_SYSCOMMAND, Some(WPARAM(SC_MINIMIZE as usize)), Some(LPARAM(0)));
            },
            HitTarget::WindowMaximize => unsafe {
                let cmd = if IsZoomed(self.hwnd).as_bool() {
                    SC_RESTORE
                } else {
                    SC_MAXIMIZE
                };
                let _ = SendMessageW(self.hwnd, WM_SYSCOMMAND, Some(WPARAM(cmd as usize)), Some(LPARAM(0)));
            },
            HitTarget::WindowClose => unsafe {
                let _ = PostMessageW(Some(self.hwnd), windows::Win32::UI::WindowsAndMessaging::WM_CLOSE, WPARAM(0), LPARAM(0));
            },
            HitTarget::SelectSource(src) => {
                if self.state.select_source(src, now) {
                    self.sync_anim_timer();
                    self.render_now();
                }
            }
            HitTarget::SelectMode(mode) => {
                if self.state.select_mode(mode, now) {
                    self.sync_anim_timer();
                    self.render_now();
                }
            }
            HitTarget::Refresh => {
                self.trigger_manual_refresh();
            }
            HitTarget::KpiCell(_) => {}
        }
    }

    fn hit_test_chart(&self, dip_x: f32, dip_y: f32) -> Option<usize> {
        let area = self.layout.chart_area;
        if !area.contains(dip_x, dip_y) {
            return None;
        }
        match self.state.selected_mode {
            ActivityMode::Daily => HeatmapLayout::compute(area).hit_test(dip_x, dip_y),
            ActivityMode::Weekly => ChartPlotLayout::compute(area)
                .hit_test_weekly_bar(dip_x, dip_y, self.state.current_snapshot().weekly_buckets.len()),
            ActivityMode::Cumulative => {
                let len = self
                    .state
                    .current_visuals()
                    .map(|v| v.cumulative_dense_days.len())
                    .unwrap_or(0);
                ChartPlotLayout::compute(area).hit_test_cumulative_day(dip_x, dip_y, len)
            }
        }
    }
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
            hCursor: LoadCursorW(None, IDC_ARROW)?,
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

        let appearance = SystemAppearance::query();
        apply_dwm_backdrop(
            hwnd,
            appearance.is_dark,
            if appearance.transparency_enabled {
                BackdropKind::Mica
            } else {
                BackdropKind::None
            },
        );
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
        BackdropKind::None => DWMSBT_NONE,
    };
    let margins = MARGINS {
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
            let appearance = SystemAppearance::query();
            let dpi = unsafe { GetDpiForWindow(hwnd).max(96) as f32 };
            let mut rc = RECT::default();
            let _ = unsafe { GetClientRect(hwnd, &mut rc) };
            let width = (rc.right - rc.left).max(1) as u32;
            let height = (rc.bottom - rc.top).max(1) as u32;
            let scale = dpi / 96.0;
            let layout = LayoutMetrics::compute(width as f32 / scale, height as f32 / scale);
            let today = DateKeyHelper::date_str_from_unix_seconds(
                DateKeyHelper::now_unix_seconds(),
                DateKeyHelper::local_utc_offset_seconds(),
            );
            let gpu = GpuContext::new(hwnd, width, height, dpi).ok();
            let mut data = Box::new(WindowData {
                hwnd,
                state: AppState::new(appearance.is_dark, appearance.transparency_enabled, today),
                gpu,
                layout,
                dpi,
                anim_timer_active: false,
                tracking_mouse: false,
                tracking_nc_mouse: false,
                pressed_target: None,
                cached_inbox: Arc::new(Mutex::new(None)),
                refresh_inbox: Arc::new(Mutex::new(None)),
            });
            data.render_now();
            data.spawn_startup_load();
            unsafe {
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, Box::into_raw(data) as isize);
            }
            LRESULT(0)
        }

        WM_PAINT => {
            unsafe {
                let _ = ValidateRect(Some(hwnd), None);
            }
            if let Some(data) = get_window_data(hwnd) {
                data.render_now();
            }
            LRESULT(0)
        }

        WM_NCCALCSIZE => {
            if wparam.0 != 0 && lparam.0 != 0 {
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

            let Some(data) = get_window_data(hwnd) else {
                return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) };
            };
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
                    HitTarget::WindowMaximize => LRESULT(HTMAXBUTTON as isize),
                    _ => LRESULT(HTCLIENT as isize),
                };
            }
            if dip_y < data.layout.caption_height {
                return LRESULT(HTCAPTION as isize);
            }
            LRESULT(HTCLIENT as isize)
        }

        WM_NCMOUSEMOVE => {
            if let Some(data) = get_window_data(hwnd) {
                if !data.tracking_nc_mouse {
                    let mut tme = TRACKMOUSEEVENT {
                        cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                        dwFlags: TME_LEAVE | TME_NONCLIENT,
                        hwndTrack: hwnd,
                        dwHoverTime: 0,
                    };
                    let _ = unsafe { TrackMouseEvent(&mut tme) };
                    data.tracking_nc_mouse = true;
                }
                let next = if wparam.0 as u32 == HTMAXBUTTON {
                    Some(HitTarget::WindowMaximize)
                } else {
                    None
                };
                if next != data.state.hovered_target {
                    data.state.hovered_target = next;
                    data.state.hovered_chart_index = None;
                    data.render_now();
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }

        WM_MOUSELEAVE_NC => {
            if let Some(data) = get_window_data(hwnd) {
                data.tracking_nc_mouse = false;
                if data.state.hovered_target == Some(HitTarget::WindowMaximize) {
                    data.state.hovered_target = None;
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_NCLBUTTONDOWN => {
            if wparam.0 as u32 == HTMAXBUTTON
                && let Some(data) = get_window_data(hwnd)
            {
                data.handle_click_target(HitTarget::WindowMaximize);
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }

        WM_MOUSEMOVE => {
            if let Some(data) = get_window_data(hwnd) {
                if !data.tracking_mouse {
                    let mut tme = TRACKMOUSEEVENT {
                        cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                        dwFlags: TME_LEAVE,
                        hwndTrack: hwnd,
                        dwHoverTime: 0,
                    };
                    let _ = unsafe { TrackMouseEvent(&mut tme) };
                    data.tracking_mouse = true;
                }
                let px = (lparam.0 & 0xFFFF) as i16 as f32;
                let py = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                let scale = data.dpi / 96.0;
                let dip_x = px / scale;
                let dip_y = py / scale;

                let next_target = data.layout.hit_test(dip_x, dip_y);
                let next_chart = data.hit_test_chart(dip_x, dip_y);

                let cursor_id = match next_target {
                    Some(
                        HitTarget::SelectSource(_)
                        | HitTarget::SelectMode(_)
                        | HitTarget::Refresh,
                    ) => IDC_HAND,
                    _ => IDC_ARROW,
                };
                if let Ok(cursor) = unsafe { LoadCursorW(None, cursor_id) } {
                    unsafe { SetCursor(Some(cursor)) };
                }

                // 仅在命中目标或图表索引真正变化时重绘，保障 120Hz 满帧与低 CPU
                if next_target != data.state.hovered_target
                    || next_chart != data.state.hovered_chart_index
                {
                    data.state.hovered_target = next_target;
                    data.state.hovered_chart_index = next_chart;
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_MOUSELEAVE => {
            if let Some(data) = get_window_data(hwnd) {
                data.tracking_mouse = false;
                if data.state.hovered_target.is_some()
                    || data.state.hovered_chart_index.is_some()
                {
                    data.state.hovered_target = None;
                    data.state.hovered_chart_index = None;
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_LBUTTONDOWN => {
            if let Some(data) = get_window_data(hwnd) {
                let px = (lparam.0 & 0xFFFF) as i16 as f32;
                let py = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                let scale = data.dpi / 96.0;
                data.pressed_target = data.layout.hit_test(px / scale, py / scale);
            }
            LRESULT(0)
        }

        WM_LBUTTONUP => {
            if let Some(data) = get_window_data(hwnd) {
                let px = (lparam.0 & 0xFFFF) as i16 as f32;
                let py = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                let scale = data.dpi / 96.0;
                let released = data.layout.hit_test(px / scale, py / scale);
                let pressed = data.pressed_target.take();
                if let (Some(p), Some(r)) = (pressed, released)
                    && p == r
                {
                    data.handle_click_target(r);
                }
            }
            LRESULT(0)
        }

        WM_SIZE => {
            if let Some(data) = get_window_data(hwnd) {
                let width = (lparam.0 & 0xFFFF) as u32;
                let height = ((lparam.0 >> 16) & 0xFFFF) as u32;
                data.state.is_maximized = unsafe { IsZoomed(hwnd).as_bool() };
                if width > 0 && height > 0 {
                    let scale = data.dpi / 96.0;
                    data.layout = LayoutMetrics::compute(width as f32 / scale, height as f32 / scale);
                    if let Some(gpu) = data.gpu.as_mut() {
                        let _ = gpu.resize(width, height, data.dpi);
                    }
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_DPICHANGED => {
            let new_dpi = (wparam.0 & 0xFFFF) as f32;
            if let Some(data) = get_window_data(hwnd)
                && lparam.0 != 0
            {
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
            if let Some(data) = get_window_data(hwnd) {
                let appearance = SystemAppearance::query();
                if appearance.is_dark != data.state.is_dark
                    || appearance.transparency_enabled != data.state.transparency_enabled
                {
                    data.state.is_dark = appearance.is_dark;
                    data.state.transparency_enabled = appearance.transparency_enabled;
                    apply_dwm_backdrop(
                        hwnd,
                        appearance.is_dark,
                        if appearance.transparency_enabled {
                            BackdropKind::Mica
                        } else {
                            BackdropKind::None
                        },
                    );
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_KEYDOWN => {
            if let Some(data) = get_window_data(hwnd) {
                let ctrl_down = unsafe { GetKeyState(VK_CONTROL.0 as i32) } < 0;
                let now = Instant::now();
                let mut changed = false;

                if ctrl_down {
                    match wparam.0 as u16 {
                        0x31 => changed = data.state.select_source(UsageSource::All, now),
                        0x32 => changed = data.state.select_source(UsageSource::Agy, now),
                        0x33 => changed = data.state.select_source(UsageSource::ChatGpt, now),
                        0x52 => data.trigger_manual_refresh(),
                        _ => {}
                    }
                } else if wparam.0 as u16 == VK_F5.0 {
                    data.trigger_manual_refresh();
                }

                if changed {
                    data.sync_anim_timer();
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_TIMER => {
            if wparam.0 == TIMER_ID_ANIM
                && let Some(data) = get_window_data(hwnd)
            {
                let dirty = data.state.advance_animations(Instant::now());
                data.sync_anim_timer();
                if dirty {
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_APP_CACHED_LOADED => {
            if let Some(data) = get_window_data(hwnd) {
                let pending = data.cached_inbox.lock().ok().and_then(|mut s| s.take());
                if let Some((snap, today)) = pending {
                    data.state
                        .apply_dashboard(snap, today, false, Instant::now());
                    data.sync_anim_timer();
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_APP_REFRESH_DONE => {
            if let Some(data) = get_window_data(hwnd) {
                let pending = data.refresh_inbox.lock().ok().and_then(|mut s| s.take());
                if let Some((snap, today)) = pending {
                    data.state
                        .apply_dashboard(snap, today, true, Instant::now());
                    data.sync_anim_timer();
                    data.render_now();
                }
            }
            LRESULT(0)
        }

        WM_DESTROY => {
            let ptr = unsafe { SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0) as *mut WindowData };
            if !ptr.is_null() {
                let data = unsafe { Box::from_raw(ptr) };
                if data.anim_timer_active {
                    unsafe {
                        let _ = KillTimer(Some(hwnd), TIMER_ID_ANIM);
                    }
                }
            }
            // 单窗口应用：关闭窗口即退出进程，不做托盘常驻。
            unsafe { PostQuitMessage(0) };
            LRESULT(0)
        }

        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

fn get_window_data<'a>(hwnd: HWND) -> Option<&'a mut WindowData> {
    let ptr = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut WindowData };
    if ptr.is_null() {
        None
    } else {
        Some(unsafe { &mut *ptr })
    }
}
