//! The timing spec (design/design-history.md D10; timing schema version 1) and
//! arrival times drawn from it.
//!
//! Arrivals are Poisson with rate
//!
//! ```text
//! rate(t)    = mean_rate × diurnal(t) × Π layers × Π episodes
//! diurnal(t) = 1 + amplitude × cos(2π (hour_utc(t) − peak_hour_utc) / 24)
//! ```
//!
//! where each layer is a log-scale Ornstein–Uhlenbeck multiplier with standard
//! deviation `ln factor` and correlation time `timescale_s`. Because the caller
//! fixes the transaction count N and the duration, [`arrival_times`] draws
//! exactly N times with density proportional to one simulated rate path (a
//! Poisson process conditioned on its count), so `mean_rate` only matters for
//! reporting the implied scale factor N / (duration × mean_rate).

use serde::Deserialize;

use crate::random::Gen;

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Timing {
    pub timing_schema_version: i64,
    pub mean_rate: f64,
    #[serde(default)]
    pub diurnal: Diurnal,
    #[serde(default)]
    pub layers: Vec<Layer>,
    #[serde(default)]
    pub episodes: Vec<Episode>,
}

#[derive(Clone, Debug, PartialEq, Default, Deserialize)]
pub struct Diurnal {
    pub amplitude: f64,
    pub peak_hour_utc: f64,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Layer {
    pub timescale_s: f64,
    pub factor: f64,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Episode {
    pub multiplier: f64,
    pub duration_s: f64,
    pub per_year: f64,
}

impl Timing {
    /// A plain Poisson process at one transaction per second.
    #[cfg(test)]
    pub fn poisson() -> Timing {
        Timing {
            timing_schema_version: 1,
            mean_rate: 1.0,
            diurnal: Diurnal::default(),
            layers: vec![],
            episodes: vec![],
        }
    }

    pub fn validate(self) -> Result<Timing, String> {
        if self.timing_schema_version != 1 {
            return Err(format!(
                "unsupported timing_schema_version {} (expected 1)",
                self.timing_schema_version
            ));
        }
        if self.mean_rate <= 0.0 || self.mean_rate.is_nan() {
            return Err("mean_rate must be positive".into());
        }
        let Diurnal {
            amplitude: a,
            peak_hour_utc: p,
        } = self.diurnal;
        if !(0.0..1.0).contains(&a) {
            return Err("diurnal.amplitude must be in [0, 1)".into());
        }
        if !(0.0..24.0).contains(&p) {
            return Err("diurnal.peak_hour_utc must be in [0, 24)".into());
        }
        for l in &self.layers {
            if l.timescale_s <= 0.0 || l.timescale_s.is_nan() {
                return Err("layer timescale_s must be positive".into());
            }
            if l.factor < 1.0 || l.factor.is_nan() {
                return Err("layer factor must be at least 1".into());
            }
        }
        for e in &self.episodes {
            if !(e.multiplier > 0.0 && e.duration_s > 0.0 && e.per_year >= 0.0) {
                return Err(
                    "episode multiplier and duration_s must be positive and per_year non-negative"
                        .into(),
                );
            }
        }
        Ok(self)
    }

    pub fn read(path: &std::path::Path) -> Result<Timing, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        let t: Timing =
            serde_yaml::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
        t.validate().map_err(|e| format!("{}: {e}", path.display()))
    }
}

/// Draw exactly `n` sorted arrival times in milliseconds, in `[0, dur_ms)`.
/// `start_hour_utc` is the UTC hour of day at time 0 (for the diurnal term).
pub fn arrival_times(
    tm: &Timing,
    start_hour_utc: f64,
    dur_ms: i64,
    n: usize,
    g: &mut Gen,
) -> Vec<i64> {
    if n == 0 || dur_ms <= 0 {
        return vec![];
    }
    let cell_ms = (dur_ms / 100).clamp(1, 10_000);
    let n_cells = ((dur_ms + cell_ms - 1) / cell_ms) as usize;
    let starts: Vec<i64> = (0..n_cells as i64).map(|i| i * cell_ms).collect();
    let lens: Vec<i64> = starts.iter().map(|&s| cell_ms.min(dur_ms - s)).collect();
    let log_rates = layer_series(&tm.layers, cell_ms as f64 / 1000.0, n_cells, g);
    let epi_mults = episode_series(&tm.episodes, dur_ms, &starts, g);
    let Diurnal {
        amplitude: amp,
        peak_hour_utc: peak,
    } = tm.diurnal;
    let diurnal = |s: i64, l: i64| {
        let hour = start_hour_utc + (s as f64 + l as f64 / 2.0) / 3.6e6;
        1.0 + amp * (2.0 * std::f64::consts::PI * (hour - peak) / 24.0).cos()
    };
    let mut acc = 0.0;
    let cum: Vec<f64> = (0..n_cells)
        .map(|i| {
            acc += diurnal(starts[i], lens[i]) * log_rates[i].exp() * epi_mults[i] * lens[i] as f64;
            acc
        })
        .collect();
    let total = cum[n_cells - 1];
    let mut xs = uniforms(n, total, g);
    xs.sort_by(|a, b| a.total_cmp(b));
    xs.into_iter()
        .map(|x| {
            let i = cum.partition_point(|&c| c <= x).min(n_cells - 1);
            let prev = if i == 0 { 0.0 } else { cum[i - 1] };
            let w = cum[i] - prev;
            let frac = if w > 0.0 { (x - prev) / w } else { 0.0 };
            let t = starts[i] + (frac * lens[i] as f64).floor() as i64;
            t.max(0).min(dur_ms - 1)
        })
        .collect()
}

fn uniforms(n: usize, scale: f64, g: &mut Gen) -> Vec<f64> {
    (0..n).map(|_| g.uniform01() * scale).collect()
}

/// Sum over layers of stationary log-scale Ornstein–Uhlenbeck series, one
/// value per cell.
fn layer_series(layers: &[Layer], cell_s: f64, n: usize, g: &mut Gen) -> Vec<f64> {
    let mut acc = vec![0.0; n];
    for l in layers {
        let sigma = l.factor.ln();
        let phi = (-cell_s / l.timescale_s).exp();
        let innovation = sigma * (1.0 - phi * phi).sqrt();
        let mut z = sigma * g.normal();
        for (i, a) in acc.iter_mut().enumerate() {
            if i > 0 {
                z = phi * z + innovation * g.normal();
            }
            *a += z;
        }
    }
    acc
}

/// Product over episodes of their multipliers, one value per cell (by cell
/// start). Each episode occurs a Poisson number of times with mean
/// `per_year × duration / year`, starting uniformly so that it overlaps the
/// run.
fn episode_series(eps: &[Episode], dur_ms: i64, starts: &[i64], g: &mut Gen) -> Vec<f64> {
    const YEAR_MS: f64 = 31_557_600_000.0;
    let mut acc = vec![1.0; starts.len()];
    for e in eps {
        let ep_ms = e.duration_s * 1000.0;
        // onsets fall anywhere in [0, dur + ep): an episode overlaps the run
        // if it starts up to its own length before the run does
        let k = g.poisson(e.per_year * (dur_ms as f64 + ep_ms) / YEAR_MS);
        let onsets = uniforms(k, dur_ms as f64 + ep_ms, g);
        for (v, &s) in acc.iter_mut().zip(starts) {
            let inside = onsets.iter().any(|&o| {
                let a = o - ep_ms;
                s as f64 >= a && (s as f64) < a + ep_ms
            });
            if inside {
                *v *= e.multiplier;
            }
        }
    }
    acc
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_fitted_proof_of_concept_spec() {
        let tm = Timing::read(std::path::Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../data/poc/timing.yaml"
        )))
        .unwrap();
        assert_eq!(tm.layers.len(), 4);
    }

    #[test]
    fn draws_exactly_n_sorted_times_inside_the_run() {
        let mut seeds = Gen::new(11);
        for _ in 0..200 {
            let n = (seeds.next_u64() % 2000) as usize;
            let dur_ms = 1000 + (seeds.next_u64() % 7_200_000) as i64;
            let tm = Timing {
                layers: vec![Layer {
                    timescale_s: 3600.0,
                    factor: 1.4,
                }],
                ..Timing::poisson()
            };
            let mut g = Gen::new(seeds.next_u64());
            let ts = arrival_times(&tm, 7.0, dur_ms, n, &mut g);
            assert_eq!(ts.len(), n);
            assert!(ts.windows(2).all(|w| w[0] <= w[1]));
            assert!(ts.iter().all(|&t| t >= 0 && t < dur_ms));
        }
    }
}
