//! Timing summaries. Every reported number is measured; nothing is estimated.

use std::time::Duration;

#[derive(Clone, Copy, Debug)]
pub struct Summary {
    pub median_us: f64,
    pub p95_us: f64,
    pub max_us: f64,
}

pub fn summarize(samples: &[Duration]) -> Summary {
    assert!(!samples.is_empty(), "no samples");
    let mut values: Vec<f64> = samples.iter().map(|d| d.as_secs_f64() * 1e6).collect();
    values.sort_by(|a, b| a.total_cmp(b));
    let n = values.len();
    let median = if n % 2 == 1 {
        values[n / 2]
    } else {
        (values[n / 2 - 1] + values[n / 2]) / 2.0
    };
    let p95_index = ((n as f64 * 0.95).ceil() as usize)
        .saturating_sub(1)
        .min(n - 1);
    Summary {
        median_us: median,
        p95_us: values[p95_index],
        max_us: values[n - 1],
    }
}

/// Milliseconds with three decimals below 1 ms and two above, so sub-millisecond
/// core work stays visible.
pub fn ms(us: f64) -> String {
    let value = us / 1000.0;
    if value < 1.0 {
        format!("{value:.3}")
    } else if value < 100.0 {
        format!("{value:.2}")
    } else {
        format!("{value:.1}")
    }
}

/// `median [p95]` in milliseconds.
pub fn cell(summary: &Summary) -> String {
    format!("{} [{}]", ms(summary.median_us), ms(summary.p95_us))
}

/// `median [p95]` in microseconds.
pub fn us_cell(summary: &Summary) -> String {
    format!("{:.2} [{:.2}]", summary.median_us, summary.p95_us)
}
