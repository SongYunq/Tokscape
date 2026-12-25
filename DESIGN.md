# Tokscape 设计文档

> 一款面向 **macOS 26** 的纯原生液态玻璃（Liquid Glass）单窗口应用，用来将 **Antigravity** 与 **ChatGPT** 的 Token 用量统一汇总并可视化。

---

## 1. 项目简介与设计原则

Tokscape 定位为轻量、克制的个人桌面工具：打开即看最近一年的活跃分布、累计总量和双源占比，关闭窗口立即退出，不做常驻托盘、不引入重型前端或第三方依赖。

**核心原则**
- **纯原生单窗口，零后台常驻**：基于 Swift 6.2 + SwiftUI 构建，打包产物仅约 1.5 MB；关闭最后一个窗口即退出进程。
- **120Hz 丝滑交互**：高频图表（热力图、周柱状图、累计曲线）全部由单 `Canvas` GPU 绘制，配合状态预计算与 `O(1)` 命中测试。
- **克制的 Liquid Glass 质感**：使用 macOS 26 原生液态玻璃 API 突出层级与控件，不把玻璃特效堆到几百个图表元素上。
- **本地优先，零密钥落盘**：SQLite 仅缓存聚合统计结果与文件扫描游标；ChatGPT 登录凭证仅在请求瞬间从本机文件读入内存，不打印、不转存。

---

## 2. 整体架构与代码结构

### 数据流架构

```mermaid
flowchart LR
    A["Antigravity 本地日志 (transcript.jsonl)"] --> C1["AGYCollector + FastScanner"]
    B["ChatGPT 官网接口 (定期对账补差)"] --> C2["ChatGPTCollector"]
    B2["Codex 本地日志 (sessions & archived_sessions)"] --> C3["CodexLocalCollector + FastScanner"]
    C1 --> D["UsageCacheStore (SQLite 唯一账本基本盘)"]
    C3 --> D
    C2 --> D
    D --> E["Aggregator (双源从 0 起步合并)"]
    E --> F["UsageService"]
    F --> G["UsageViewModel (PreparedSourceVisuals 预计算)"]
    G --> H["SwiftUI + Liquid Glass + Canvas UI"]
```

### 目录与职责

| 路径 | 职责 |
| --- | --- |
| `Package.swift` | SwiftPM 工程配置（`swift-tools-version: 6.2`，`platforms: [.macOS(.v26)]`），仅链接系统 `sqlite3` |
| `Sources/TokscapeCore/` | 领域模型、大数/时长/日期格式化、SQLite 缓存、双源采集器、聚合引擎、图表数值辅助（`ChartSeriesHelper`）与服务门面 |
| `Sources/TokscapeApp/` | macOS 窗口入口、菜单快捷键、`UsageViewModel` 与全部 SwiftUI / Canvas 视图 |
| `Tests/TokscapeCoreTests/` | 核心模块单元测试（格式化、字节扫描防误算、休眠间隔切分、接口解码、合并口径、只增不减账本、规范键迁移校验、图表辅助函数） |
| `scripts/build_app.sh` | 编译 Release 产物、生成 `Info.plist`、组装并本地 ad-hoc 签名 `build/Tokscape.app` |

---

## 3. 数据采集、缓存与合并口径

### 3.1 Antigravity（本地增量采集）
- **扫描路径**（按 `<convId>` 去重，排除备份目录）：
  - `~/.gemini/antigravity/brain`
  - `~/.gemini/antigravity-cli/brain`
  - `~/.gemini/antigravity-ide/brain`
  - 目标文件：`<convId>/.system_generated/logs/transcript.jsonl`
- **解析方式**：`Data(contentsOf:options:.mappedIfSafe)` 内存映射 + `AGYTranscriptFastScanner` 顶层 JSON（`depth == 1`）字节级扫描，直接跳过庞大的 `content` / `thinking` 字符串，避免嵌套字段误算与多余堆分配；若某行缺失 `created_at`，自动回退至上一条有效时间戳或文件 `mtime` 归日，避免日桶之和与总量脱节。
- **Token 统计口径**：`cache_read_tokens` 不包含在 `input_tokens` 内，因此单步总量为：
  `input_tokens + cache_read_tokens + output_tokens`
- **最长任务用时口径**：按 `USER_INPUT` 切分轮次；相邻记录间隔 `> 600` 秒（10 分钟）视为电脑休眠或等待确认，自动断段不计入活跃耗时。
- **只增不减本地账本**：`UsageCacheStore` 内的 `agy_file_cache` 表以 `(mtime_ms, file_size)` 判断是否复用旧汇总，并发解析使用 Swift `TaskGroup`（受 CPU 核数约束）。主对话、侧边对话与子代理一经扫入 SQLite 即**永久留存**——后续删除本地目录或文件被截断缩容均不扣减历史总量（仅保留高水位汇总并推进元数据）；当存在已删留存会话时，顶部状态文案会提示账本留存数量。

### 3.2 ChatGPT（本地 SQLite 账本基本盘 + 官网定期对账补差）
- **唯一展示基本盘**：`UsageCacheStore` 新增永久只增不减表 `chatgpt_daily_ledger`（按 UTC 日期 `YYYY-MM-DD` 分别保存 `remote_tokens`、`local_tokens`、`third_party_tokens` 三列单调高水位，每日有效值为 `max(remote_tokens, local_tokens) + third_party_tokens`）和元数据高水位表 `chatgpt_ledger_meta`（保存最长任务耗时、总会话数、最近远端同步时间与截止日期）。**所有展示指标（总量、峰值、周桶、累计曲线、连续天数）全部由本地账本从 `0` 起步直接汇总，不使用 `baseOffset` 偏移兜底**。
- **凭证来源**：优先 `$CODEX_HOME/auth.json`，否则 `~/.codex/auth.json`，仅在内存中读取 `tokens.access_token` 与 `tokens.account_id`。
- **远端接口（对账补差员）**：`GET https://chatgpt.com/backend-api/wham/profiles/me`（超时 15 秒，自动刷新节流 **60 秒**，手动刷新防抖 **3 秒**）。远端仅负责把每日桶通过 `MAX(旧值, 新值)` 写入 `remote_tokens`——哪天官网更全（网页端、Codex Cloud、DOT）就自动补进本地账本；即使未来超过 365 天官网滑窗丢弃旧日期，或离线 / `401/403` / 接口异常，账本历史一天不丢。
- **本地 Codex 日志采集（`CodexLocalCollector` + `CodexTranscriptFastScanner`）**：
  - 递归扫描 `$CODEX_HOME/sessions/**/*.jsonl` 与 `archived_sessions/**/*.jsonl`，通过 SQLite `codex_file_cache` 按 `(mtime_ms, file_size, tz_id)` 增量缓存并采用**只增不减账本模式**；以会话 UUID（或退化文件名）规范键去重，`sessions/` 归档移动到 `archived_sessions/` 零重算，并自动将历史全路径键幂等迁移为规范键。删除本地侧边对话或 Codex 自动清理旧文件均不扣减账本（文件截断同样保留高水位汇总）；
  - **混合解析防漏记 + 提供商分流**：优先按 `token_usage_record`（含唯一 `response_id` 去重，完整覆盖上下文压缩请求与 Fork 新增消耗）累加 `payload.usage`；仅在文件尚无 `token_usage_record` 的早期段落沿用 `event_msg.token_count` 四元组去重 + `last_token_usage.total_tokens` 增量累加。同时读取 `session_meta.payload.model_provider`：`openai` 写入 `local_tokens = MAX(旧值, 新值)` 与官网同源去重；非 `openai` 的第三方 API（如 `akile` 等中转站）写入独立列 `third_party_tokens = MAX(旧值, 新值)` 并严格做加法，避免同日使用网页端 + 第三方 API 时被 `max` 吞掉；旧库升级时通过 `PRAGMA user_version = 3` 保留 `remote_tokens` 与已留存记录、清空旧混合 `local_tokens` 并一次性重扫现存文件拆列（零吞数、零双算）。
- **跨零点本地日期守恒平移**：账本入账严格按 UTC 分列防双算；展示投影阶段遍历 `codex_file_cache` 中所有 `utcDay != localDay` 的条目，用每个 `utcDay` 独立的初始预算将跨零点本地用量（如北京时间 `00:00–07:59`）守恒平移到对应本地日期，次日不会回跳且全历史总和严格守恒。
- **旧缓存平滑升级**：首次升级且 `chatgpt_daily_ledger` 为空时，自动从旧 `provider_snapshot_cache` 的纯 UTC 键 `chatgpt_remote` 一次性种子写入每日账本与元数据（不读取已平移的 `chatgpt` 展示快照），离线升级也能立即呈现完整历史。

### 3.3 Totally 合并口径
在 `Aggregator.merge` 中对 Antigravity 与 ChatGPT 两份本地 SQLite 账本执行同构合并，均从 `0` 起步计算，确保顶部 KPI「累计 Token 数」与累计曲线终点永远严格相等：
- **累计 Token 数 / 总会话数**：双源直接相加。
- **每日活动**：按本地日期 `YYYY-MM-DD` 取并集相加，同时保留每日的 `agyTokens` 与 `chatgptTokens` 拆分。
- **Token 使用峰值**：取合并后每日序列最大值与各单源历史峰值中的最大者。
- **最长任务用时**：取两源最大值。
- **最长 / 当前连续天数**：基于合并后的活跃日重新计算（例如昨天只用了 Antigravity、今天只用了 ChatGPT，仍计为连续 2 天）；当前连续天数允许锚定在今天或昨天，防止凌晨未开始新任务时清零。
- **每周 / 累计序列**：均基于合并后的每日序列重新汇总，保持总量与拆分一致。

---

## 4. 界面设计与视觉规范

### 4.1 窗口与快捷键
- **形态**：`.windowStyle(.hiddenTitleBar)` 单窗口，默认尺寸 `980 × 670`，最小 `840 × 560`。
- **退出行为**：`applicationShouldTerminateAfterLastWindowClosed` 返回 `true`，关闭窗口即退出。
- **快捷键**：`⌘1` 切换 **Totally**｜`⌘2` 切换 **Antigravity**｜`⌘3` 切换 **ChatGPT**｜`⌘R` 手动刷新。

### 4.2 四段式布局

```text
┌─────────────────────────────────────────────────────────────┐
│  Tokscape                        [ Totally | Antigravity | ChatGPT ]  [↻] │
│  更新于 刚刚 / 同步状态                                       │
├─────────────────────────────────────────────────────────────┤
│  累计 Token 数  │  Token 使用峰值  │  最长任务用时  │  最长连续  │  当前连续  │
├─────────────────────────────────────────────────────────────┤
│  来源详情条（Totally 占比条 / Antigravity 模型与缓存 / ChatGPT 状态） │
├─────────────────────────────────────────────────────────────┤
│  Token 活动                             [ 每天 | 每周 | 累计总量 ] │
│                                                             │
│          单 Canvas 可视化区域（热力图 / 柱状图 / 单调曲线）     │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

1. **顶部导航栏（`HeaderBarView`）**：左侧品牌名、`缓存` 徽标与状态副文案；右侧在同一 `GlassEffectContainer` 中放置来源切换胶囊与圆形刷新按钮，选中胶囊通过 `.glassEffectID` + `.glassEffectTransition(.matchedGeometry)` 平滑融合过渡。
2. **5 栏 KPI 玻璃条（`KpiStripView`）**：等宽展示 5 项核心指标，使用 Rounded 等宽数字与 `.contentTransition(.numericText())`，悬停显示精确数值与口径说明。
3. **来源详情条（`BreakdownBarView`）**：随来源切换展示不同维度：
   - **Totally**：ChatGPT vs Antigravity 累计占比条、今日总计、总会话数。
   - **Antigravity**：Input / Cache Read / Output、缓存命中率、会话数以及 Top 3 模型胶囊。
   - **ChatGPT**：今日用量、总会话数、服务端统计截止日期与同步状态灯。
4. **Token 活动面板（`ActivityPanelView`）**：右上角用液态玻璃胶囊切换 3 种视图：
   - **每天（`HeatmapCanvasView`）**：53 周 × 7 天圆点矩阵，底部 `1月–12月` 中文刻度，按非零天数分位数（p25 / p50 / p75 / p90）映射 5 阶配色；悬停弹出液态玻璃 Tooltip，显示日期、星期、精确 Token 与（Totally 模式下）双源拆分。
   - **每周（`WeeklyBarChartView`）**：圆角渐变柱状图与整洁 Y 轴刻度，悬停高亮当前周并在顶部玻璃胶囊更新范围与拆分数值。
   - **累计总量（`CumulativeAreaChartView`）**：按真实日历补齐空白日后绘制平滑累计面积曲线，悬停显示竖向虚线、发光圆点与实时累计读数。

### 4.3 主题配色与光晕

| 来源视图 | 角色 | 浅色主色 | 深色主色 | 热力图 / 图表风格 |
| --- | --- | --- | --- | --- |
| **Totally** | 跨源总览 | `#7C3AED` | `#A78BFA` | 星云紫 / 鸢尾紫 5 阶 |
| **Antigravity** | 本地 Agent | `#1480D9` | `#40B8FA` | 清透蓝青 5 阶 |
| **ChatGPT** | 云端账号 | `#E6631F` | `#FA8540` | 暖焰橙 5 阶 |

- **环境背景（`AmbientBackdrop`）**：采用低对比度底色渐变 + 两组柔和 `RadialGradient` 光晕，为上层液态玻璃提供自然光线折射，同时避免离屏高斯模糊。
- **Liquid Glass 使用边界**：仅作用于顶部导航胶囊、刷新按钮、KPI 横条、详情栏、模式切换胶囊、图表顶部读数胶囊与热力图悬浮 Tooltip；**严禁**给 371 个热力图圆点单独套用 `.glassEffect`。

---

## 5. 120Hz 性能与视觉稳定性决策

1. **增量索引，秒级冷启**：SQLite 开启 `WAL` 模式，以 `actor` + `isolated deinit` 保证 Swift 6 并发安全；冷启动先直读快照缓存出屏，后台再增量解析变化文件。
2. **三源视觉数据预计算**：`UsageViewModel` 在加载或刷新完成时一次性计算好 3 份 `PreparedSourceVisuals`（热力图网格、`weeklyYScale`、`cumulativeDenseDays`、`cumulativeYScale`、`cumulativeNormalizedSamples`）。各图表视图不持有滞后初始化的数据 `@State`，切换标签页第 0 帧即准确，也避免了此前「累计总量 → 每周」因 `yScale` 未同步导致全柱拉满的问题。
3. **单 `Canvas` + `O(1)` 悬停命中**：热力图、周柱状图、累计曲线全部在单个 GPU `Canvas` 中绘制；`.onContinuousHover` 通过坐标除法直接换算索引，且仅在索引真正变化时更新 `@State`。
4. **单调三次样条 + 固定 160 点归一化过渡**：
   - 使用 `ChartSeriesHelper.densifyCumulative` 补齐无活跃日为水平平台，消除跳过空白日造成的时间畸变；
   - 使用固定 160 点归一化数组配合 **Fritsch-Carlson 单调三次 Hermite 样条** 与 `.easeOut(duration: 0.26)` 过渡（用 `.transaction` 拦截外层欠阻尼 spring 超调），数学上保证动画每一帧都严格单调、零下凹、零鼓包。
5. **用 `RadialGradient` 替代 `blur()`**：消除大半径模糊层在主题色切换时的逐帧离屏渲染开销。

---

## 6. 构建、运行与协作工作流

### 本地路径与命令
- **运行环境**：macOS 26.0+、Swift 6.2+（本机 Xcode 27.3 / Apple Swift 6.4.4）
- **运行单元测试**：
  ```bash
  swift test
  ```
- **打包独立应用**：
  ```bash
  ./scripts/build_app.sh
  # 产物位置：./build/Tokscape.app（本地 ad-hoc 签名）
  ```
- **本地缓存位置**：`~/Library/Application Support/Tokscape/cache.sqlite`

### 仓库与分支约定
- **远程仓库**：`https://github.com/SongYunq/Tokscape`（Public，默认分支 `master`）
- **分支映射**：
  - 本地 `dev` → 追踪 `origin/develop`（日常开发与推送均在此分支）
  - 本地 `main` → 追踪 `origin/master`（仅与远程 `master` 保持一致）
- **合并规则**：已配置 `push.default = upstream`、`merge.ff = false`（非快速合并）、`pull.ff = only`（拉取仅快进）。

### 后续可扩展方向
- 抽象通用 Collector 协议，按需接入更多本地 Agent（如 Codex CLI 本地会话明细、Claude Code 等）。
- 增加自定义 `.icns` 应用图标与导出分享卡片能力。
- 视需求补充 WidgetKit 桌面热力图小组件（不改变主应用零常驻原则）。
