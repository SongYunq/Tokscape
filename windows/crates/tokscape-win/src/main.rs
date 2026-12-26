#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod app;
#[cfg(windows)]
mod graphics;
mod layout;
#[cfg(windows)]
mod system;
mod theme;
#[cfg(windows)]
mod window;

fn main() {
    #[cfg(windows)]
    {
        if let Err(err) = window::run() {
            eprintln!("Tokscape 启动失败: {err}");
            std::process::exit(1);
        }
    }

    #[cfg(not(windows))]
    {
        eprintln!("tokscape-win 仅支持在 Windows 11 平台运行；在 macOS 请运行 cargo test -p tokscape-core 或 cargo check --target x86_64-pc-windows-msvc --no-default-features。");
    }
}
