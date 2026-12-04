//! Deterministic pseudo-random numbers: SplitMix64, as in Haskell's
//! `splitmix` package (the generator the Haskell version used), so the same
//! seed gives the same stream. Everything random threads a [`Gen`]
//! explicitly (AGENTS.md: the sampler and temporal model are pure and
//! seedable).

const GOLDEN_GAMMA: u64 = 0x9e37_79b9_7f4a_7c15;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Gen {
    seed: u64,
    gamma: u64,
}

fn shift_xor(n: u32, w: u64) -> u64 {
    w ^ (w >> n)
}

fn shift_xor_multiply(n: u32, k: u64, w: u64) -> u64 {
    shift_xor(n, w).wrapping_mul(k)
}

fn mix64(z: u64) -> u64 {
    let z = shift_xor_multiply(33, 0xff51_afd7_ed55_8ccd, z);
    let z = shift_xor_multiply(33, 0xc4ce_b9fe_1a85_ec53, z);
    shift_xor(33, z)
}

fn mix64_variant13(z: u64) -> u64 {
    let z = shift_xor_multiply(30, 0xbf58_476d_1ce4_e5b9, z);
    let z = shift_xor_multiply(27, 0x94d0_49bb_1331_11eb, z);
    shift_xor(31, z)
}

fn mix_gamma(z: u64) -> u64 {
    let z = mix64_variant13(z) | 1;
    if (z ^ (z >> 1)).count_ones() >= 24 {
        z
    } else {
        z ^ 0xaaaa_aaaa_aaaa_aaaa
    }
}

impl Gen {
    pub fn new(seed: u64) -> Gen {
        Gen {
            seed: mix64(seed),
            gamma: mix_gamma(seed.wrapping_add(GOLDEN_GAMMA)),
        }
    }

    /// Two independent generators.
    pub fn split(self) -> (Gen, Gen) {
        let s1 = self.seed.wrapping_add(self.gamma);
        let s2 = s1.wrapping_add(self.gamma);
        (
            Gen {
                seed: s2,
                gamma: self.gamma,
            },
            Gen {
                seed: mix64(s1),
                gamma: mix_gamma(s2),
            },
        )
    }

    pub fn next_u64(&mut self) -> u64 {
        self.seed = self.seed.wrapping_add(self.gamma);
        mix64(self.seed)
    }

    /// Uniform in [0, 1).
    pub fn uniform01(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 * (1.0 / (1u64 << 53) as f64)
    }

    /// Standard normal variate (Box–Muller, two uniforms per draw).
    pub fn normal(&mut self) -> f64 {
        let u1 = self.uniform01();
        let u2 = self.uniform01();
        let r = (-(2.0 * (1.0 - u1).ln())).sqrt(); // 1 - u1 is in (0, 1]
        r * (2.0 * std::f64::consts::PI * u2).cos()
    }

    /// Poisson variate: Knuth's method for means up to 30, a rounded normal
    /// approximation above.
    pub fn poisson(&mut self, lambda: f64) -> usize {
        if lambda <= 0.0 {
            return 0;
        }
        if lambda > 30.0 {
            let z = self.normal();
            return (lambda + lambda.sqrt() * z).round_ties_even().max(0.0) as usize;
        }
        let limit = (-lambda).exp();
        let mut k = 0;
        let mut p = 1.0;
        loop {
            p *= self.uniform01();
            if p <= limit {
                return k;
            }
            k += 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uniforms_are_in_range_and_split_streams_differ() {
        let (mut a, mut b) = Gen::new(1).split();
        let xs: Vec<f64> = (0..1000).map(|_| a.uniform01()).collect();
        assert!(xs.iter().all(|&x| (0.0..1.0).contains(&x)));
        let mean = xs.iter().sum::<f64>() / 1000.0;
        assert!((mean - 0.5).abs() < 0.05);
        assert_ne!(xs[0], b.uniform01());
    }

    #[test]
    fn poisson_mean() {
        let mut g = Gen::new(9);
        for lambda in [0.5, 5.0, 100.0] {
            let n = 20_000;
            let mean = (0..n).map(|_| g.poisson(lambda) as f64).sum::<f64>() / n as f64;
            assert!((mean / lambda - 1.0).abs() < 0.05, "{lambda}: {mean}");
        }
    }
}
