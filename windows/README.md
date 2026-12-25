# Tokscape Windows（Rust 64 位 MSVC）

面向 **Windows 11 64 位 MSVC** 的纯原生单窗口 Tokscape 工程骨架，采用双 crate Cargo Workspace 设计：

- **`crates/tokscape-core`**：跨平台纯核心库（模型、中文格式化与日期工具、图表预计算辅助、SQLite WAL 缓存、Antigravity / ChatGPT 采集器、跨源聚合引擎与服务门面）。可在 macOS 本机直接运行单元测试。
- **`crates/tokscape-win`**：Windows 原生桌面应用（`windows-rs` 0.101：Win32 + DWM Mica/Acrylic + DirectComposition + Direct2D + DirectWrite + Direct3D 11 底座，v2 预留 `glass_shader` HLSL 液态玻璃通道）。

## 目录结构

```text
windows/
├── Cargo.toml
├── README.md
└── crates/
    ├── tokscape-core/
    │   ├── Cargo.toml
    │   └── src/
    │       ├── lib.rs
    │       ├── models.rs
    │       ├── formatters.rs
    │       ├── chart_series.rs
    │       ├── cache.rs
    │       ├── aggregator.rs
    │       ├── service.rs
    │       └── collectors/
    │           ├── mod.rs
    │           ├── agy_scanner.rs
    │           ├── agy.rs
    │           └── chatgpt.rs
    └── tokscape-win/
        ├── Cargo.toml
        ├── build.rs
        ├── resources/
        │   └── tokscape.exe.manifest
        └── src/
            ├── main.rs
            ├── theme.rs
            ├── layout.rs
            ├── app.rs
            ├── window.rs
            └── graphics/
                ├── mod.rs
                ├── context.rs
                ├── renderer.rs
                └── glass_shader.rs
```

## 常用命令

### 1. 在 macOS 本机开发与验证

运行跨平台核心库单元测试（默认启用 `bundled-sqlite` 静态编译 SQLite）：

```bash
cargo test --manifest-path windows/Cargo.toml -p tokscape-core
```

静态检查（`clippy`）：

```bash
cargo clippy --manifest-path windows/Cargo.toml -p tokscape-core --all-targets -- -D warnings
```

交叉静态检查 64 位 Windows MSVC 界面与 `windows-rs` API 调用（macOS 无需安装 `llvm` / `cargo-xwin`，通过 `--no-default-features` 跳过 `sqlite3.c` 的 `cl.exe` 编译）：

```bash
cargo check --manifest-path windows/Cargo.toml -p tokscape-win --target x86_64-pc-windows-msvc --no-default-features
```

### 2. 在远程 Windows 11（MSVC）构建运行

确保已安装 Rust（`stable-x86_64-pc-windows-msvc`）与 Visual Studio Build Tools（C++ 桌面工作负载）：

```powershell
cd windows
cargo build --release -p tokscape-win
# 产物：target\release\tokscape.exe（默认静态内嵌 SQLite，单文件免安装）
```

## 编辑器 `rust-analyzer` 提示

在 macOS 上编辑 `tokscape-win` 时，如果希望 `rust-analyzer` 为 `#[cfg(windows)]` 与 Win32 / DirectX 代码提供完整补全与跳转，可在本地编辑器设置中指定目标平台（不要提交个人 IDE 目录）：

```json
{
  "rust-analyzer.linkedProjects": ["windows/Cargo.toml"],
  "rust-analyzer.cargo.target": "x86_64-pc-windows-msvc",
  "rust-analyzer.cargo.noDefaultFeatures": true
}
```
