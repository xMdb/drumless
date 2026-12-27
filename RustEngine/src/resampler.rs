//! Streaming band-limited resampler (Blackman-windowed sinc, 512-phase table with linear
//! interpolation between phases) — the same filter as DrumlessCore's `StreamingResampler`.
use alloc::vec;
use alloc::vec::Vec;
use crate::m;

pub struct Resampler {
    step: f64,
    taps: usize,
    phases: usize,
    table: Vec<f32>,
    hist: [Vec<f32>; 2],
    pos: f64,
    pub passthrough: bool,
}

impl Resampler {
    pub fn new(input_rate: f64, output_rate: f64) -> Self {
        let zc = 24usize;
        let phases = 512usize;
        let passthrough = (input_rate - output_rate).abs() < 1e-6;
        let cutoff = (output_rate / input_rate).min(1.0) * 0.95;
        let width = 2 * zc;
        let mut table = vec![0f32; (phases + 1) * width];
        for p in 0..=phases {
            let frac = p as f64 / phases as f64;
            let mut row = vec![0f64; width];
            let mut sum = 0.0;
            for j in 0..width {
                let x = (j as f64 - zc as f64 + 1.0) - frac;
                let arg = core::f64::consts::PI * cutoff * x;
                let sinc = if x.abs() < 1e-12 { 1.0 } else { m::sin(arg) / arg };
                let u = (x + zc as f64) / (2 * zc) as f64;
                let w = if u <= 0.0 || u >= 1.0 { 0.0 } else {
                    0.42 - 0.5 * m::cos(2.0 * core::f64::consts::PI * u) + 0.08 * m::cos(4.0 * core::f64::consts::PI * u)
                };
                row[j] = cutoff * sinc * w;
                sum += row[j];
            }
            for j in 0..width { table[p * width + j] = (row[j] / sum) as f32; }
        }
        Resampler {
            step: input_rate / output_rate,
            taps: zc,
            phases,
            table,
            hist: [vec![0.0; zc], vec![0.0; zc]],
            pos: (zc - 1) as f64,
            passthrough,
        }
    }

    /// Resample `l`/`r` and append the output to `out_l`/`out_r`.
    pub fn process(&mut self, l: &[f32], r: &[f32], out_l: &mut Vec<f32>, out_r: &mut Vec<f32>) {
        if self.passthrough {
            out_l.extend_from_slice(l);
            out_r.extend_from_slice(r);
            return;
        }
        self.hist[0].extend_from_slice(l);
        self.hist[1].extend_from_slice(r);
        let width = 2 * self.taps;
        let avail = self.hist[0].len();
        loop {
            let ip = m::floor(self.pos) as usize;
            if ip + self.taps >= avail { break; }
            let frac = self.pos - ip as f64;
            let pf = frac * self.phases as f64;
            let p0 = (pf as usize).min(self.phases - 1);
            let a = (pf - p0 as f64) as f32;
            let t0 = &self.table[p0 * width..p0 * width + width];
            let t1 = &self.table[(p0 + 1) * width..(p0 + 1) * width + width];
            let first = ip + 1 - self.taps;
            for c in 0..2 {
                let h = &self.hist[c][first..first + width];
                let (mut s0, mut s1) = (0.0f32, 0.0f32);
                for j in 0..width { s0 += h[j] * t0[j]; s1 += h[j] * t1[j]; }
                let v = s0 + (s1 - s0) * a;
                if c == 0 { out_l.push(v) } else { out_r.push(v) }
            }
            self.pos += self.step;
        }
        let keep_from = (m::floor(self.pos) as usize + 1).saturating_sub(self.taps);
        if keep_from > 0 {
            for c in 0..2 { self.hist[c].drain(..keep_from); }
            self.pos -= keep_from as f64;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sine_survives_and_alias_is_removed() {
        let mut rs = Resampler::new(48_000.0, 44_100.0);
        let n = 96_000;
        let x: Vec<f32> = (0..n).map(|i| (2.0 * core::f64::consts::PI * 1000.0 * i as f64 / 48_000.0).sin() as f32).collect();
        let hf: Vec<f32> = (0..n).map(|i| (2.0 * core::f64::consts::PI * 23_000.0 * i as f64 / 48_000.0).sin() as f32).collect();
        let (mut ol, mut or_) = (Vec::new(), Vec::new());
        let mut p = 0;
        while p < n { let e = (p + 997).min(n); rs.process(&x[p..e], &hf[p..e], &mut ol, &mut or_); p = e; }
        let expect = (n as f64 / (48_000.0 / 44_100.0)) as usize;
        assert!((ol.len() as i64 - expect as i64).abs() < 40, "len {} vs {}", ol.len(), expect);
        let mid = &ol[4000..ol.len() - 4000];
        let rms = (mid.iter().map(|v| (v * v) as f64).sum::<f64>() / mid.len() as f64).sqrt();
        assert!((rms - 0.7071).abs() < 0.01, "1 kHz rms {}", rms);
        let hmid = &or_[4000..or_.len() - 4000];
        let hrms = (hmid.iter().map(|v| (v * v) as f64).sum::<f64>() / hmid.len() as f64).sqrt();
        assert!(hrms < 0.01, "23 kHz leaked {}", hrms);
    }
}
