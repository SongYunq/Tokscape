//! Antigravity `transcript.jsonl` 顶层字节级扫描器。
//!
//! 1:1 移植自 macOS `AGYTranscriptFastScanner.swift`：
//! 跳过庞大的 `content` / `thinking` 嵌套字符串，避免嵌套字段误算并减少堆分配。

use std::io::Read;
use std::path::Path;

use crate::cache::AgyFileSummary;
use crate::collectors::AgyCollector;
use crate::formatters::DateKeyHelper;

/// 相邻事件间隔超过该阈值（10 分钟）视为电脑休眠或等待用户确认，自动断段不计入活跃耗时。
pub const MAX_ACTIVE_GAP_SECONDS: f64 = 600.0;

pub struct AgyTranscriptFastScanner;

impl AgyTranscriptFastScanner {
    /// 通过共享读模式打开文件并完成扫描，避免锁住正在写入的 Antigravity 进程。
    pub fn scan_file(path: &Path, utc_offset_seconds: i64) -> Option<AgyFileSummary> {
        let mut file = AgyCollector::open_shared_read(path).ok()?;
        let capacity = file.metadata().ok().map(|m| m.len() as usize).unwrap_or(0);
        let mut buf = Vec::with_capacity(capacity);
        file.read_to_end(&mut buf).ok()?;
        Some(Self::scan_bytes(&buf, utc_offset_seconds))
    }

    /// 按字节切片扫描单个 `transcript.jsonl` 文件内容，返回文件级聚合汇总。
    pub fn scan_bytes(data: &[u8], utc_offset_seconds: i64) -> AgyFileSummary {
        let mut summary = AgyFileSummary::default();

        let mut has_segment = false;
        let mut prev_ts = 0.0f64;
        let mut seg_active = 0.0f64;
        let mut max_turn_sec = 0.0f64;

        let mut last_day_index = i64::MIN;
        let mut last_day_key = String::new();

        for raw_line in data.split(|&b| b == b'\n') {
            let line = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            if line.len() <= 2 {
                continue;
            }
            let fields = parse_top_level_line(line);

            if fields.is_user_input {
                if has_segment && seg_active > max_turn_sec {
                    max_turn_sec = seg_active;
                }
                if let Some(ts) = fields.timestamp {
                    has_segment = true;
                    prev_ts = ts;
                    seg_active = 0.0;
                } else {
                    has_segment = false;
                    seg_active = 0.0;
                }
            } else if let Some(ts) = fields.timestamp {
                if !has_segment {
                    has_segment = true;
                    prev_ts = ts;
                    seg_active = 0.0;
                } else {
                    let gap = ts - prev_ts;
                    if gap >= 0.0 {
                        if gap <= MAX_ACTIVE_GAP_SECONDS {
                            seg_active += gap;
                            if seg_active > max_turn_sec {
                                max_turn_sec = seg_active;
                            }
                        } else {
                            if seg_active > max_turn_sec {
                                max_turn_sec = seg_active;
                            }
                            seg_active = 0.0;
                        }
                        prev_ts = ts;
                    }
                }
            }

            let step_total = fields.input_tokens + fields.cache_read_tokens + fields.output_tokens;
            if step_total > 0 {
                summary.input_tokens += fields.input_tokens;
                summary.cache_read_tokens += fields.cache_read_tokens;
                summary.output_tokens += fields.output_tokens;

                if let Some(ts) = fields.timestamp {
                    let local_day = ((ts + utc_offset_seconds as f64) / 86_400.0).floor() as i64;
                    if local_day != last_day_index {
                        last_day_key = DateKeyHelper::date_str_from_day_number(local_day);
                        last_day_index = local_day;
                    }
                    *summary.daily_tokens.entry(last_day_key.clone()).or_insert(0) += step_total;
                }

                if let Some((start, end)) = fields.model_range
                    && end > start
                    && let Ok(model_name) = std::str::from_utf8(&line[start..end])
                {
                    let acc = summary.models.entry(model_name.to_string()).or_default();
                    acc.tokens += step_total;
                    acc.input_tokens += fields.input_tokens;
                    acc.cache_read_tokens += fields.cache_read_tokens;
                    acc.output_tokens += fields.output_tokens;
                    acc.steps += 1;
                }
            }
        }

        if has_segment && seg_active > max_turn_sec {
            max_turn_sec = seg_active;
        }
        summary.longest_turn_sec = max_turn_sec.round() as i64;
        summary
    }
}

#[derive(Default)]
struct TopLevelFields {
    is_user_input: bool,
    timestamp: Option<f64>,
    model_range: Option<(usize, usize)>,
    input_tokens: i64,
    cache_read_tokens: i64,
    output_tokens: i64,
}

#[derive(Clone, Copy)]
enum FieldKey {
    None,
    Type,
    CreatedAt,
    Model,
    InputTokens,
    CacheReadTokens,
    OutputTokens,
}

fn parse_top_level_line(bytes: &[u8]) -> TopLevelFields {
    let mut fields = TopLevelFields::default();
    let count = bytes.len();
    let mut i = 0;

    // 跳过 UTF-8 BOM（若存在）与前导空白
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        i = 3;
    }
    while i < count && is_ws(bytes[i]) {
        i += 1;
    }
    if i >= count || bytes[i] != b'{' {
        return fields;
    }
    i += 1;

    while i < count {
        while i < count && (is_ws(bytes[i]) || bytes[i] == b',') {
            i += 1;
        }
        if i >= count || bytes[i] == b'}' {
            break;
        }
        if bytes[i] != b'"' {
            return fields;
        }

        let key_start = i + 1;
        let Some(key_end) = skip_string_content(bytes, key_start) else {
            return fields;
        };
        let key_kind = match_key(&bytes[key_start..key_end]);
        i = key_end + 1;

        while i < count && is_ws(bytes[i]) {
            i += 1;
        }
        if i >= count || bytes[i] != b':' {
            return fields;
        }
        i += 1;
        while i < count && is_ws(bytes[i]) {
            i += 1;
        }
        if i >= count {
            return fields;
        }

        let val_byte = bytes[i];
        match key_kind {
            FieldKey::Type => {
                if val_byte == b'"' {
                    let s = i + 1;
                    let Some(e) = skip_string_content(bytes, s) else {
                        return fields;
                    };
                    if &bytes[s..e] == b"USER_INPUT" {
                        fields.is_user_input = true;
                    }
                    i = e + 1;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::CreatedAt => {
                if val_byte == b'"' {
                    let s = i + 1;
                    let Some(e) = skip_string_content(bytes, s) else {
                        return fields;
                    };
                    fields.timestamp = DateKeyHelper::parse_rfc3339_seconds(&bytes[s..e]);
                    i = e + 1;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::Model => {
                if val_byte == b'"' {
                    let s = i + 1;
                    let Some(e) = skip_string_content(bytes, s) else {
                        return fields;
                    };
                    fields.model_range = Some((s, e));
                    i = e + 1;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::InputTokens => {
                if let Some((val, next)) = parse_non_negative_i64(bytes, i) {
                    fields.input_tokens = val;
                    i = next;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::CacheReadTokens => {
                if let Some((val, next)) = parse_non_negative_i64(bytes, i) {
                    fields.cache_read_tokens = val;
                    i = next;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::OutputTokens => {
                if let Some((val, next)) = parse_non_negative_i64(bytes, i) {
                    fields.output_tokens = val;
                    i = next;
                } else if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
            FieldKey::None => {
                if let Some(next) = skip_json_value(bytes, i) {
                    i = next;
                } else {
                    return fields;
                }
            }
        }
    }

    fields
}

#[inline]
const fn is_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n')
}

#[inline]
fn skip_string_content(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => i += 2,
            b'"' => return Some(i),
            _ => i += 1,
        }
    }
    None
}

#[inline]
fn skip_json_value(bytes: &[u8], start: usize) -> Option<usize> {
    let b = *bytes.get(start)?;
    if b == b'"' {
        let end = skip_string_content(bytes, start + 1)?;
        return Some(end + 1);
    }
    if b == b'{' || b == b'[' {
        let mut depth = 1usize;
        let mut i = start + 1;
        while i < bytes.len() {
            match bytes[i] {
                b'"' => {
                    let end = skip_string_content(bytes, i + 1)?;
                    i = end + 1;
                }
                b'{' | b'[' => {
                    depth += 1;
                    i += 1;
                }
                b'}' | b']' => {
                    depth -= 1;
                    if depth == 0 {
                        return Some(i + 1);
                    }
                    i += 1;
                }
                _ => i += 1,
            }
        }
        return None;
    }

    let mut i = start;
    while i < bytes.len() {
        let c = bytes[i];
        if matches!(c, b',' | b'}' | b']') || is_ws(c) {
            break;
        }
        i += 1;
    }
    Some(i)
}

#[inline]
fn parse_non_negative_i64(bytes: &[u8], start: usize) -> Option<(i64, usize)> {
    let first = *bytes.get(start)?;
    if !first.is_ascii_digit() {
        return None;
    }
    let mut i = start;
    let mut val = 0i64;
    while i < bytes.len() {
        let c = bytes[i];
        if c.is_ascii_digit() {
            let digit = (c - b'0') as i64;
            val = val.checked_mul(10)?.checked_add(digit)?;
            i += 1;
        } else if matches!(c, b'.' | b'e' | b'E') {
            return None;
        } else {
            break;
        }
    }
    Some((val, i))
}

#[inline]
fn match_key(key: &[u8]) -> FieldKey {
    match key {
        b"type" => FieldKey::Type,
        b"model" => FieldKey::Model,
        b"created_at" => FieldKey::CreatedAt,
        b"input_tokens" => FieldKey::InputTokens,
        b"output_tokens" => FieldKey::OutputTokens,
        b"cache_read_tokens" => FieldKey::CacheReadTokens,
        _ => FieldKey::None,
    }
}
