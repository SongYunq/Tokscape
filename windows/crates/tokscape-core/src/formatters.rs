//! 大数、时长、百分比、相对时间与无依赖公历日期格式化工具。

pub struct UsageFormatters;

impl UsageFormatters {
    /// 紧凑中文大数格式（`亿` / `万` / 精确千分位），与 macOS `UsageFormatters.formatCompactTokens` 对齐。
    pub fn format_compact_tokens(value: i64) -> String {
        let negative = value < 0;
        let abs = value.unsigned_abs();
        let prefix = if negative { "-" } else { "" };

        if abs >= 100_000_000 {
            let scaled = ((abs as f64) / 100_000_000.0 * 10.0).round() / 10.0;
            format!("{prefix}{}亿", format_one_decimal(scaled))
        } else if abs >= 10_000 {
            let scaled = ((abs as f64) / 10_000.0 * 10.0).round() / 10.0;
            if scaled >= 10_000.0 {
                let yi = ((abs as f64) / 100_000_000.0 * 10.0).round() / 10.0;
                return format!("{prefix}{}亿", format_one_decimal(yi));
            }
            format!("{prefix}{}万", format_one_decimal(scaled))
        } else {
            format!("{prefix}{}", Self::format_exact_tokens(abs as i64))
        }
    }

    /// 精确千分位格式（不依赖系统 locale）。
    pub fn format_exact_tokens(value: i64) -> String {
        let negative = value < 0;
        let digits = value.unsigned_abs().to_string();
        let bytes = digits.as_bytes();
        let len = bytes.len();
        let mut out = String::with_capacity(len + len / 3 + usize::from(negative));
        if negative {
            out.push('-');
        }
        for (i, &b) in bytes.iter().enumerate() {
            if i > 0 && (len - i).is_multiple_of(3) {
                out.push(',');
            }
            out.push(b as char);
        }
        out
    }

    /// 时长中文格式化（`X 小时 Y 分` / `X 小时` / `X 分` / `X 秒`）。
    pub fn format_duration(seconds: i64) -> String {
        let clamped = seconds.max(0);
        if clamped >= 3600 {
            let total_minutes = ((clamped as f64) / 60.0).round() as i64;
            let hours = total_minutes / 60;
            let minutes = total_minutes % 60;
            if minutes == 0 {
                format!("{hours} 小时")
            } else {
                format!("{hours} 小时 {minutes} 分")
            }
        } else if clamped >= 60 {
            let minutes = ((clamped as f64) / 60.0).round() as i64;
            format!("{minutes} 分")
        } else {
            format!("{clamped} 秒")
        }
    }

    pub fn format_streak(days: i64) -> String {
        format!("{} 天", days.max(0))
    }

    pub fn format_percentage(ratio: f64) -> String {
        let clamped = ratio.clamp(0.0, 1.0);
        let pct = (clamped * 1000.0).round() / 10.0;
        format!("{}%", format_one_decimal(pct))
    }

    pub fn format_relative_time(timestamp_unix: f64, now_unix: f64) -> String {
        let diff = (now_unix - timestamp_unix).max(0.0) as i64;
        if diff < 10 {
            "刚刚".to_string()
        } else if diff < 60 {
            format!("{diff} 秒前")
        } else if diff < 3600 {
            format!("{} 分钟前", diff / 60)
        } else if diff < 86_400 {
            format!("{} 小时前", diff / 3600)
        } else {
            format!("{} 天前", diff / 86_400)
        }
    }

    pub fn friendly_model_name(raw: &str) -> String {
        let trimmed = raw
            .strip_prefix("gemini-4-")
            .or_else(|| raw.strip_prefix("gemini-"))
            .unwrap_or(raw);

        trimmed
            .split('-')
            .filter(|s| !s.is_empty())
            .map(|part| match part.to_ascii_lowercase().as_str() {
                "xhigh" => "XHigh".to_string(),
                "high" => "High".to_string(),
                "medium" => "Medium".to_string(),
                "low" => "Low".to_string(),
                "tiered" => "Tiered".to_string(),
                _ => {
                    let mut chars = part.chars();
                    match chars.next() {
                        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                        None => String::new(),
                    }
                }
            })
            .collect::<Vec<_>>()
            .join(" ")
    }
}

fn format_one_decimal(value: f64) -> String {
    let rounded = (value * 10.0).round() / 10.0;
    if (rounded - rounded.round()).abs() < 0.001 {
        format!("{}", rounded.round() as i64)
    } else {
        format!("{rounded:.1}")
    }
}

/// 基于 Howard Hinnant 算法的无依赖公历日期工具。
pub struct DateKeyHelper;

impl DateKeyHelper {
    /// 获取当前 Unix 秒时间戳。
    pub fn now_unix_seconds() -> f64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0)
    }

    /// 获取本机当前时区相对 UTC 的偏移（秒，东八区为 `+28800`）。
    pub fn local_utc_offset_seconds() -> i64 {
        #[cfg(windows)]
        {
            use windows::Win32::System::Time::{GetTimeZoneInformation, TIME_ZONE_INFORMATION};
            let mut tzi = TIME_ZONE_INFORMATION::default();
            let id = unsafe { GetTimeZoneInformation(&mut tzi) };
            let active_bias = match id {
                1 => tzi.StandardBias,
                2 => tzi.DaylightBias,
                _ => 0,
            };
            -((tzi.Bias + active_bias) as i64) * 60
        }
        #[cfg(unix)]
        {
            let now = Self::now_unix_seconds() as libc::time_t;
            let mut tm = std::mem::MaybeUninit::<libc::tm>::uninit();
            unsafe {
                if libc::localtime_r(&now, tm.as_mut_ptr()).is_null() {
                    return 0;
                }
                tm.assume_init().tm_gmtoff
            }
        }
        #[cfg(not(any(windows, unix)))]
        {
            0
        }
    }

    /// 将 Unix 秒时间戳按指定偏移（秒，东八区为 `+28800`）转为 `YYYY-MM-DD`。
    pub fn date_str_from_unix_seconds(seconds: f64, utc_offset_seconds: i64) -> String {
        let local_days = ((seconds + utc_offset_seconds as f64) / 86_400.0).floor() as i64;
        Self::date_str_from_day_number(local_days)
    }

    /// `YYYY-MM-DD` 转为自 1970-01-01 起的天数。
    pub fn day_number_from_date_str(key: &str) -> Option<i64> {
        let (y, m, d) = Self::parse_ymd(key)?;
        Some(days_from_civil(y, m, d))
    }

    /// 自 1970-01-01 起的天数转为 `YYYY-MM-DD`。
    pub fn date_str_from_day_number(z: i64) -> String {
        let (y, m, d) = civil_from_days(z);
        format!("{y:04}-{m:02}-{d:02}")
    }

    /// 返回给定日期所在 ISO 周（周一为起始）的 `YYYY-MM-DD`。
    pub fn week_start_date(date_str: &str) -> Option<String> {
        let z = Self::day_number_from_date_str(date_str)?;
        let weekday = Self::monday_based_weekday(z);
        Some(Self::date_str_from_day_number(z - weekday as i64))
    }

    /// Monday = 0 .. Sunday = 6
    pub const fn monday_based_weekday(z: i64) -> u8 {
        ((z + 3).rem_euclid(7)) as u8
    }

    /// Sunday = 0 .. Saturday = 6
    pub const fn sunday_based_weekday(z: i64) -> u8 {
        ((z + 4).rem_euclid(7)) as u8
    }

    pub fn chinese_weekday_name(date_str: &str) -> &'static str {
        const NAMES: [&str; 7] = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"];
        match Self::day_number_from_date_str(date_str) {
            Some(z) => NAMES[Self::sunday_based_weekday(z) as usize],
            None => "",
        }
    }

    pub fn month_and_day(date_str: &str) -> Option<(i32, u32, u32)> {
        Self::parse_ymd(date_str)
    }

    pub fn format_display_date(date_str: &str) -> String {
        match Self::parse_ymd(date_str) {
            Some((y, m, d)) => format!("{y}年{m}月{d}日"),
            None => date_str.to_string(),
        }
    }

    pub fn format_short_date(date_str: &str) -> String {
        match Self::parse_ymd(date_str) {
            Some((_, m, d)) => format!("{m}月{d}日"),
            None => date_str.to_string(),
        }
    }

    pub fn format_week_range(start_date: &str) -> String {
        match Self::day_number_from_date_str(start_date) {
            Some(start_day) => {
                let end_date = Self::date_str_from_day_number(start_day + 6);
                format!(
                    "{} - {}",
                    Self::format_short_date(start_date),
                    Self::format_short_date(&end_date)
                )
            }
            None => start_date.to_string(),
        }
    }

    /// 快速解析 RFC3339 时间戳（如 `2026-12-19T17:28:03Z` 或带小数秒 / 时区偏移）。
    pub fn parse_rfc3339_seconds(bytes: &[u8]) -> Option<f64> {
        if bytes.len() < 19 || bytes[4] != b'-' || bytes[7] != b'-' {
            return None;
        }
        if !matches!(bytes[10], b'T' | b't' | b' ') || bytes[13] != b':' || bytes[16] != b':' {
            return None;
        }

        let year = parse_digits(bytes, 0, 4)? as i32;
        let month = parse_digits(bytes, 5, 2)?;
        let day = parse_digits(bytes, 8, 2)?;
        let hour = parse_digits(bytes, 11, 2)? as i64;
        let minute = parse_digits(bytes, 14, 2)? as i64;
        let second = parse_digits(bytes, 17, 2)? as i64;

        let days = days_from_civil(year, month, day);
        let mut total = (days as f64) * 86_400.0 + (hour * 3600 + minute * 60 + second) as f64;
        let mut idx = 19;

        if idx < bytes.len() && bytes[idx] == b'.' {
            idx += 1;
            let mut frac = 0.0;
            let mut scale = 0.1;
            while idx < bytes.len() && bytes[idx].is_ascii_digit() {
                frac += ((bytes[idx] - b'0') as f64) * scale;
                scale *= 0.1;
                idx += 1;
            }
            total += frac;
        }

        if idx < bytes.len() {
            match bytes[idx] {
                b'Z' | b'z' => {}
                sign_byte @ (b'+' | b'-') => {
                    let sign = if sign_byte == b'+' { 1.0 } else { -1.0 };
                    if idx + 5 < bytes.len() && bytes[idx + 3] == b':' {
                        if let (Some(h), Some(m)) =
                            (parse_digits(bytes, idx + 1, 2), parse_digits(bytes, idx + 4, 2))
                        {
                            total -= sign * ((h * 3600 + m * 60) as f64);
                        }
                    } else if idx + 4 < bytes.len()
                        && let (Some(h), Some(m)) =
                            (parse_digits(bytes, idx + 1, 2), parse_digits(bytes, idx + 3, 2))
                    {
                        total -= sign * ((h * 3600 + m * 60) as f64);
                    }
                }
                _ => {}
            }
        }

        Some(total)
    }

    fn parse_ymd(key: &str) -> Option<(i32, u32, u32)> {
        let bytes = key.as_bytes();
        if bytes.len() < 10 || bytes[4] != b'-' || bytes[7] != b'-' {
            return None;
        }
        let y = parse_digits(bytes, 0, 4)? as i32;
        let m = parse_digits(bytes, 5, 2)?;
        let d = parse_digits(bytes, 8, 2)?;
        if !(1..=12).contains(&m) || !(1..=31).contains(&d) {
            return None;
        }
        Some((y, m, d))
    }
}

fn parse_digits(bytes: &[u8], start: usize, count: usize) -> Option<u32> {
    let slice = bytes.get(start..start + count)?;
    let mut value = 0u32;
    for &b in slice {
        if !b.is_ascii_digit() {
            return None;
        }
        value = value * 10 + (b - b'0') as u32;
    }
    Some(value)
}

const fn days_from_civil(year: i32, month: u32, day: u32) -> i64 {
    let y = (year - if month <= 2 { 1 } else { 0 }) as i64;
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = month as i64;
    let d = day as i64;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

const fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let shifted = z + 719_468;
    let era = if shifted >= 0 {
        shifted
    } else {
        shifted - 146_096
    } / 146_097;
    let doe = shifted - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    (year as i32, m as u32, d as u32)
}
