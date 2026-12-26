# Tokscape Windows（Rust 64 位 MSVC）

面向 **Windows 11 64 位 MSVC** 的纯原生单窗口 Tokscape 工程，采用双 crate Cargo Workspace 设计：

- **`crates/tokscape-core`**：跨平台纯核心库（模型、中文格式化与日期工具、Fritsch-Carlson 单调样条与图表预计算、SQLite WAL 增量缓存、Antigravity 顶层字节级并发扫描、ChatGPT `auth.json` + Windows Credential Manager 回退、跨源聚合引擎与并发服务门面）。
- **`crates/tokscape-win`**：Windows 11 原生 Fluent 应用（v1 使用 `windows-rs 0.101`：Win32 无边框窗口 + DWM 原生 Mica + 系统深浅色/透明效果响应 + DirectComposition + Direct2D + DirectWrite `tnum` 等宽数字，不做自定义 HLSL 着色器；v2 预留 `graphics/glass_shader.rs`）。

## 第一版（v1）已实现能力

- **数据层（100% 对齐 macOS 口径）**：
  - Antigravity：扫描 `%USERPROFILE%\.gemini\antigravity*\brain\...\transcript.jsonl`（Windows 共享读写删除打开避免锁冲突），顶层字节跳过嵌套字段，按 `input_tokens + cache_read_tokens + output_tokens` 求和，相邻事件间隔 `> 600s` 自动断段，`rayon` 并发 + SQLite `(mtime_ms, file_size)` 增量缓存与已删会话清理。
  - ChatGPT：优先 `$CODEX_HOME/auth.json` / `%USERPROFILE%\.codex\auth.json`，缺失时从 Windows 凭据管理器读取 `"Codex Auth"` 条目（仅驻留内存，零落盘），走 `ureq` + Schannel + Windows 系统代理请求 `wham/profiles/me`，内置 60 秒自动节流、3 秒手动防抖与离线缓存降级。
  - `Totally` 跨源合并：总量/会话直接相加，按本地日期并集重算峰值、连续天数（锚定今天或昨天）、周汇总与累计曲线。
- **界面与交互（Win11 原生 Fluent，无自定义着色器）**：
  - 无边框 DWM Mica 单窗口（默认 `980×670`，最小 `840×560`，关窗即退出零托盘），支持 Win11 Snap Layouts（最大化按钮 `HTMAXBUTTON`）与 `PerMonitorV2` DPI 自适应。
  - 实时跟随系统 `AppsUseLightTheme`（深/浅色）与 `EnableTransparency`（关闭透明时自动回退纯色底）。
  - 顶部导航（`Totally | Antigravity | ChatGPT` 滑动胶囊 + `缓存` 徽标 + 旋转刷新按钮）、5 栏 KPI 卡片（悬停精确值 Tooltip）、来源详情条（双源占比条 / Antigravity 模型胶囊 / ChatGPT 状态灯）、Token 活动面板（53×7 分位数热力图 + 悬浮 Tooltip / 周渐变柱状图 / Fritsch-Carlson 单调三次样条累计曲线 + 160 点 `easeOutCubic` 过渡）。
  - 快捷键：`Ctrl+1`（Totally）｜`Ctrl+2`（Antigravity）｜`Ctrl+3`（ChatGPT）｜`Ctrl+R` / `F5`（手动刷新）。
  - 按需动画驱动：静止时零定时器、CPU 占用为 `0%`；仅在切换胶囊/曲线变形/刷新旋转期间启用 `8ms` 定时器，结束后立刻 `KillTimer`。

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
            ├── system.rs
            ├── theme.rs
            ├── layout.rs
            ├── app.rs
            ├── window.rs
            └── graphics/
                ├── mod.rs
                ├── context.rs
                ├── text.rs
                ├── charts.rs
                ├── renderer.rs
                └── glass_shader.rs   # v2 预留直通
```

## 常用命令

### 1. 在 macOS 本机开发与验证

```bash
# 运行跨平台核心库全套单元测试（11 项，含 SQLite WAL 增量缓存）
cargo test --manifest-path windows/Cargo.toml -p tokscape-core

# 核心库严格 Clippy 检查
cargo clippy --manifest-path windows/Cargo.toml -p tokscape-core --all-targets -- -D warnings

# 交叉静态检查 64 位 Windows MSVC 目标（无需安装 llvm / cargo-xwin）
cargo check --manifest-path windows/Cargo.toml -p tokscape-win --target x86_64-pc-windows-msvc --no-default-features

# Windows 目标严格 Clippy 检查
cargo clippy --manifest-path windows/Cargo.toml -p tokscape-win --target x86_64-pc-windows-msvc --no-default-features -- -D warnings
```

### 2. 在远程 Windows 11（MSVC）构建与验收

确保已安装 Rust（`stable-x86_64-pc-windows-msvc`）与 Visual Studio Build Tools（C++ 桌面工作负载）：

```powershell
cd windows
cargo build --release -p tokscape-win
# 产物：target\release\tokscape.exe（默认静态内嵌 SQLite，单文件绿色免安装）
.\target\release\tokscape.exe
```

建议实机验收重点：
- 浅色 / 深色模式切换与关闭系统透明效果降级；
- `125% / 150% / 175%` 缩放与最大化到副屏边界裁剪；
- 悬停最大化按钮是否弹出 Windows 11 Snap Layouts 贴靠菜单；
- 切换 `Totally / Antigravity / ChatGPT` 与 `每天 / 每周 / 累计总量` 时的曲线单调过渡与悬停读数；
- 实测本机 Antigravity 日志与 Codex（`auth.json` 或凭据管理器）数据与 macOS 版数值一致。

## 编辑器 `rust-analyzer` 提示

在 macOS 上编辑 `tokscape-win` 时，如果希望 `rust-analyzer` 对 `#[cfg(windows)]` 与 Win32 / DirectX 代码提供补全与跳转，可在本地编辑器设置中配置：

```json
{
  "rust-analyzer.linkedProjects": ["windows/Cargo.toml"],
  "rust-analyzer.cargo.target": "x86_64-pc-windows-msvc",
  "rust-analyzer.cargo.noDefaultFeatures": true
}
```
