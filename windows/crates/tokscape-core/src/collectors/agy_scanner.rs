//! Antigravity `transcript.jsonl` 顶层字节级扫描器骨架。
//!
//! 跳过庞大的 `content` / `thinking` 嵌套字符串，避免误算并减少堆分配。

use crate::cache::AgyFileSummary;

/// 相邻事件间隔超过该阈值（10 分钟）视为电脑休眠或等待用户确认，自动断段不计入活跃耗时。
pub const MAX_ACTIVE_GAP_SECONDS: f64 = 600.0;

pub struct AgyTranscriptFastScanner;

impl AgyTranscriptFastScanner {
    /// 按字节切片扫描单个 `transcript.jsonl` 文件内容，返回文件级聚合汇总。
    ///
    /// TODO(win-m1): 完整移植 macOS `AGYTranscriptFastScanner.swift` 的顶层 JSON 状态机。
    pub fn scan_bytes(_data: &[u8], _utc_offset_seconds: i64) -> AgyFileSummary {
        AgyFileSummary::default()
    }
}
