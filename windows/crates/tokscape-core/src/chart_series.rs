//! 图表坐标轴刻度、日历补齐、固定 160 点归一化与 53×7 热力图网格预计算。

use std::collections::HashMap;

use crate::formatters::DateKeyHelper;
use crate::models::{DailyBucket, ProviderSnapshot};

pub const CURVE_SAMPLE_COUNT: usize = 160;
pub const HEATMAP_COLUMNS: usize = 53;
pub const HEATMAP_ROWS: usize = 7;

#[derive(Debug, Clone, PartialEq)]
pub struct NiceYAxisScale {
    pub max_value: f64,
    pub ticks: Vec<i64>,
}

/// Fritsch-Carlson 单调三次 Hermite 样条的一段三次贝塞尔曲线。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SplineSegment {
    pub p0: (f32, f32),
    pub c1: (f32, f32),
    pub c2: (f32, f32),
    pub p1: (f32, f32),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HeatmapCellData {
    pub col: usize,
    pub row: usize,
    pub date: String,
    pub tokens: i64,
    pub agy_tokens: i64,
    pub chatgpt_tokens: i64,
    /// `0` 为无活动，`1..=5` 为分位数色阶。
    pub level: u8,
    pub is_future: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MonthLabelData {
    pub col: usize,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct HeatmapGridModel {
    pub cells: Vec<HeatmapCellData>,
    pub month_labels: Vec<MonthLabelData>,
}

impl HeatmapGridModel {
    /// 构建 53 周 × 7 天热力图模型（最后一周结束于当前周六）。
    pub fn build(daily_buckets: &[DailyBucket], today_key: &str) -> Self {
        let Some(today_day) = DateKeyHelper::day_number_from_date_str(today_key) else {
            return Self::default();
        };

        let mut map: HashMap<&str, &DailyBucket> = HashMap::with_capacity(daily_buckets.len());
        let mut non_zero: Vec<i64> = Vec::with_capacity(daily_buckets.len());
        for bucket in daily_buckets {
            map.insert(bucket.date.as_str(), bucket);
            if bucket.tokens > 0 {
                non_zero.push(bucket.tokens);
            }
        }
        non_zero.sort_unstable();
        let thresholds = compute_thresholds(&non_zero);

        let today_weekday = DateKeyHelper::sunday_based_weekday(today_day) as i64;
        let end_of_current_week = today_day + (6 - today_weekday);
        let start_day = end_of_current_week - (HEATMAP_COLUMNS * HEATMAP_ROWS - 1) as i64;

        let mut cells = Vec::with_capacity(HEATMAP_COLUMNS * HEATMAP_ROWS);
        let mut month_labels = Vec::with_capacity(13);
        let mut last_month_key = i32::MIN;

        for col in 0..HEATMAP_COLUMNS {
            for row in 0..HEATMAP_ROWS {
                let day_num = start_day + (col * HEATMAP_ROWS + row) as i64;
                let date_key = DateKeyHelper::date_str_from_day_number(day_num);
                let is_future = day_num > today_day;
                let bucket = map.get(date_key.as_str()).copied();
                let tokens = if is_future {
                    0
                } else {
                    bucket.map(|b| b.tokens).unwrap_or(0)
                };
                let level = if is_future {
                    0
                } else {
                    color_level(tokens, thresholds)
                };

                if row == 0
                    && let Some((y, m, d)) = DateKeyHelper::month_and_day(&date_key)
                {
                    let unique_month = y * 12 + m as i32;
                    if unique_month != last_month_key {
                        if !(col == 0 && d > 20) {
                            month_labels.push(MonthLabelData {
                                col,
                                text: format!("{m}月"),
                            });
                        }
                        last_month_key = unique_month;
                    }
                }

                cells.push(HeatmapCellData {
                    col,
                    row,
                    date: date_key,
                    tokens,
                    agy_tokens: if is_future {
                        0
                    } else {
                        bucket.map(|b| b.agy_tokens).unwrap_or(0)
                    },
                    chatgpt_tokens: if is_future {
                        0
                    } else {
                        bucket.map(|b| b.chatgpt_tokens).unwrap_or(0)
                    },
                    level,
                    is_future,
                });
            }
        }

        Self {
            cells,
            month_labels,
        }
    }
}

/// 切换来源或图表模式时直接读取预计算结果，避免第 0 帧比例失真。
#[derive(Debug, Clone, PartialEq)]
pub struct PreparedSourceVisuals {
    pub heatmap_grid: HeatmapGridModel,
    pub weekly_y_scale: NiceYAxisScale,
    pub cumulative_dense_days: Vec<DailyBucket>,
    pub cumulative_y_scale: NiceYAxisScale,
    pub cumulative_normalized_samples: Vec<f64>,
}

impl PreparedSourceVisuals {
    pub fn empty() -> Self {
        Self {
            heatmap_grid: HeatmapGridModel::default(),
            weekly_y_scale: ChartSeriesHelper::nice_y_axis(0, 4),
            cumulative_dense_days: Vec::new(),
            cumulative_y_scale: ChartSeriesHelper::nice_y_axis(0, 4),
            cumulative_normalized_samples: vec![0.0; CURVE_SAMPLE_COUNT],
        }
    }

    pub fn build(snapshot: &ProviderSnapshot, today_key: &str) -> Self {
        let heatmap_grid = HeatmapGridModel::build(&snapshot.daily_buckets, today_key);
        let weekly_max = snapshot
            .weekly_buckets
            .iter()
            .map(|b| b.tokens)
            .max()
            .unwrap_or(0);
        let weekly_y_scale = ChartSeriesHelper::nice_y_axis(weekly_max, 4);

        let cumulative_dense_days =
            ChartSeriesHelper::densify_cumulative(&snapshot.cumulative_buckets);
        let cumulative_max = cumulative_dense_days.last().map(|b| b.tokens).unwrap_or(0);
        let cumulative_y_scale = ChartSeriesHelper::nice_y_axis(cumulative_max, 4);
        let cumulative_normalized_samples = ChartSeriesHelper::sample_normalized(
            &cumulative_dense_days,
            cumulative_y_scale.max_value,
            CURVE_SAMPLE_COUNT,
        );

        Self {
            heatmap_grid,
            weekly_y_scale,
            cumulative_dense_days,
            cumulative_y_scale,
            cumulative_normalized_samples,
        }
    }
}

pub struct ChartSeriesHelper;

impl ChartSeriesHelper {
    /// 生成整洁的 Y 轴刻度（`[1, 2, 2.5, 5, 10] * 10^k`）。
    pub fn nice_y_axis(raw_max: i64, target_intervals: usize) -> NiceYAxisScale {
        if raw_max <= 0 {
            return NiceYAxisScale {
                max_value: 1.0,
                ticks: vec![0],
            };
        }

        let target = raw_max as f64;
        let intervals = target_intervals.max(2) as f64;
        let rough_step = target / intervals;
        let exponent = rough_step.log10().floor();
        let magnitude = 10_f64.powf(exponent);
        let fraction = rough_step / magnitude;

        let nice_multipliers = [1.0, 2.0, 2.5, 5.0, 10.0];
        let nice_fraction = nice_multipliers
            .into_iter()
            .find(|&m| fraction <= m + 1e-9)
            .unwrap_or(10.0);
        let step = ((nice_fraction * magnitude).round() as i64).max(1);

        let mut top = step;
        while top < raw_max {
            if i64::MAX - step < top {
                top = raw_max;
                break;
            }
            top += step;
        }

        let mut ticks = Vec::new();
        let mut value = 0i64;
        while value <= top {
            ticks.push(value);
            if i64::MAX - step < value {
                break;
            }
            value += step;
        }
        if ticks.last().copied() != Some(top) {
            ticks.push(top);
        }

        NiceYAxisScale {
            max_value: top as f64,
            ticks,
        }
    }

    /// 将稀疏累计日桶按真实日历补齐为单调非递减序列（空白日保持水平平台）。
    pub fn densify_cumulative(buckets: &[DailyBucket]) -> Vec<DailyBucket> {
        if buckets.is_empty() {
            return Vec::new();
        }
        let mut sorted = buckets.to_vec();
        sorted.sort_by(|a, b| a.date.cmp(&b.date));

        if sorted.len() <= 1 {
            return clamp_monotonic(&sorted);
        }

        let (Some(first_day), Some(last_day)) = (
            DateKeyHelper::day_number_from_date_str(&sorted[0].date),
            DateKeyHelper::day_number_from_date_str(&sorted[sorted.len() - 1].date),
        ) else {
            return clamp_monotonic(&sorted);
        };

        if last_day < first_day || last_day - first_day > 3_650 {
            return clamp_monotonic(&sorted);
        }

        let mut lookup: HashMap<i64, &DailyBucket> = HashMap::with_capacity(sorted.len());
        for bucket in &sorted {
            if let Some(day) = DateKeyHelper::day_number_from_date_str(&bucket.date) {
                lookup.insert(day, bucket);
            }
        }

        let mut dense = Vec::with_capacity((last_day - first_day) as usize + 1);
        let mut last_total = 0i64;
        let mut last_agy = 0i64;
        let mut last_gpt = 0i64;

        for day in first_day..=last_day {
            if let Some(exact) = lookup.get(&day) {
                last_total = last_total.max(exact.tokens);
                last_agy = last_agy.max(exact.agy_tokens);
                last_gpt = last_gpt.max(exact.chatgpt_tokens);
                dense.push(DailyBucket::new(
                    exact.date.clone(),
                    last_total,
                    last_agy,
                    last_gpt,
                ));
            } else {
                dense.push(DailyBucket::new(
                    DateKeyHelper::date_str_from_day_number(day),
                    last_total,
                    last_agy,
                    last_gpt,
                ));
            }
        }
        dense
    }

    /// 线性重采样为固定长度的 `[0, 1]` 单调归一化序列，用于跨源平滑变形动画。
    pub fn sample_normalized(dense: &[DailyBucket], max_value: f64, count: usize) -> Vec<f64> {
        if count == 0 {
            return Vec::new();
        }
        if dense.is_empty() || max_value <= 0.0 {
            return vec![0.0; count];
        }
        if dense.len() == 1 || count == 1 {
            let v = dense
                .last()
                .map(|b| (b.tokens as f64 / max_value).clamp(0.0, 1.0))
                .unwrap_or(0.0);
            return vec![v; count];
        }

        let last_index = (dense.len() - 1) as f64;
        let denom = (count - 1) as f64;
        let mut result = Vec::with_capacity(count);
        let mut prev = 0.0f64;

        for i in 0..count {
            let pos = (i as f64) / denom * last_index;
            let lower = pos.floor() as usize;
            let upper = (lower + 1).min(dense.len() - 1);
            let frac = pos - lower as f64;
            let y0 = dense[lower].tokens as f64;
            let y1 = dense[upper].tokens as f64;
            let interpolated = (y0 + (y1 - y0) * frac) / max_value;
            let clamped = interpolated.max(prev).clamp(0.0, 1.0);
            result.push(clamped);
            prev = clamped;
        }
        result
    }

    /// 在两份等长归一化曲线之间做单调安全线性插值（`t` 钳位至 `[0, 1]`）。
    pub fn lerp_samples(from: &[f64], to: &[f64], t: f64) -> Vec<f64> {
        let clamped_t = t.clamp(0.0, 1.0);
        let len = to.len();
        let mut out = Vec::with_capacity(len);
        for (i, &target) in to.iter().enumerate() {
            let start = from.get(i).copied().unwrap_or(0.0);
            out.push((start + (target - start) * clamped_t).clamp(0.0, 1.0));
        }
        out
    }

    /// 生成均匀分布的坐标轴刻度索引（首尾锚定）。
    pub fn evenly_spaced_indices(count: usize, max_ticks: usize) -> Vec<usize> {
        if count == 0 {
            return Vec::new();
        }
        if count <= max_ticks || max_ticks < 2 {
            return (0..count).collect();
        }
        let mut indices = Vec::with_capacity(max_ticks);
        for i in 0..max_ticks {
            let idx = ((i as f64) / ((max_ticks - 1) as f64) * ((count - 1) as f64)).round() as usize;
            if indices.last().copied() != Some(idx) {
                indices.push(idx);
            }
        }
        indices
    }

    /// Fritsch-Carlson 单调三次 Hermite 样条插值，数学上保证不出现过冲或下凹。
    pub fn monotone_cubic_segments(points: &[(f32, f32)]) -> Vec<SplineSegment> {
        let n = points.len();
        if n < 2 {
            return Vec::new();
        }
        if n == 2 {
            let p0 = points[0];
            let p1 = points[1];
            return vec![SplineSegment {
                p0,
                c1: p0,
                c2: p1,
                p1,
            }];
        }

        let mut dx = vec![0.0f32; n - 1];
        let mut m = vec![0.0f32; n - 1];
        for i in 0..(n - 1) {
            let h = points[i + 1].0 - points[i].0;
            dx[i] = h;
            m[i] = if h > 0.0 {
                (points[i + 1].1 - points[i].1) / h
            } else {
                0.0
            };
        }

        let mut tangents = vec![0.0f32; n];
        tangents[0] = m[0];
        tangents[n - 1] = m[n - 2];
        for i in 1..(n - 1) {
            if m[i - 1] == 0.0 || m[i] == 0.0 || (m[i - 1] > 0.0) != (m[i] > 0.0) {
                tangents[i] = 0.0;
            } else {
                tangents[i] = (m[i - 1] + m[i]) * 0.5;
            }
        }

        // Fritsch-Carlson 切线钳位，严格保证每段内单调
        for i in 0..(n - 1) {
            if m[i] == 0.0 {
                tangents[i] = 0.0;
                tangents[i + 1] = 0.0;
            } else {
                let a = tangents[i] / m[i];
                let b = tangents[i + 1] / m[i];
                let mag_sq = a * a + b * b;
                if mag_sq > 9.0 {
                    let tau = 3.0 / mag_sq.sqrt();
                    tangents[i] = tau * a * m[i];
                    tangents[i + 1] = tau * b * m[i];
                }
            }
        }

        let mut segments = Vec::with_capacity(n - 1);
        for i in 0..(n - 1) {
            let p0 = points[i];
            let p1 = points[i + 1];
            let h = dx[i] / 3.0;
            segments.push(SplineSegment {
                p0,
                c1: (p0.0 + h, p0.1 + tangents[i] * h),
                c2: (p1.0 - h, p1.1 - tangents[i + 1] * h),
                p1,
            });
        }
        segments
    }
}

fn clamp_monotonic(sorted: &[DailyBucket]) -> Vec<DailyBucket> {
    let mut last_total = 0i64;
    let mut last_agy = 0i64;
    let mut last_gpt = 0i64;
    sorted
        .iter()
        .map(|bucket| {
            last_total = last_total.max(bucket.tokens);
            last_agy = last_agy.max(bucket.agy_tokens);
            last_gpt = last_gpt.max(bucket.chatgpt_tokens);
            DailyBucket::new(bucket.date.clone(), last_total, last_agy, last_gpt)
        })
        .collect()
}

fn compute_thresholds(sorted_non_zero: &[i64]) -> (i64, i64, i64, i64) {
    if sorted_non_zero.is_empty() {
        return (1, 2, 3, 4);
    }
    let last = sorted_non_zero.len() - 1;
    let quantile = |q: f64| -> i64 {
        let idx = ((last as f64) * q).floor().clamp(0.0, last as f64) as usize;
        sorted_non_zero[idx]
    };
    (quantile(0.25), quantile(0.50), quantile(0.75), quantile(0.90))
}

fn color_level(tokens: i64, thresholds: (i64, i64, i64, i64)) -> u8 {
    if tokens <= 0 {
        0
    } else if tokens <= thresholds.0 {
        1
    } else if tokens <= thresholds.1 {
        2
    } else if tokens <= thresholds.2 {
        3
    } else if tokens <= thresholds.3 {
        4
    } else {
        5
    }
}
