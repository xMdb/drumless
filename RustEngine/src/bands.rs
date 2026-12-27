//! Beat-tracking features, identical to DrumlessCore's `BandAnalyzer`.
use alloc::vec::Vec;
use crate::m;
use crate::spec::{BAND_COUNT, BINS, N_FFT, SAMPLE_RATE};

pub struct Bands {
    pub edges: Vec<(usize, usize)>,
    chroma_bins: Vec<(usize, usize)>,   // (bin, pitch class)
}

impl Bands {
    pub fn new() -> Self {
        let n = BAND_COUNT;
        let (fmin, fmax) = (30.0f64, 16_000.0f64);
        let bin_hz = SAMPLE_RATE / N_FFT as f64;
        let mut bounds = Vec::with_capacity(n + 1);
        for i in 0..=n {
            let f = fmin * m::pow(fmax / fmin, i as f64 / n as f64);
            let b = m::round(f / bin_hz) as i64;
            bounds.push(b.clamp(1, BINS as i64 - 1) as usize);
        }
        let mut edges = Vec::with_capacity(n);
        for i in 0..n {
            let a = bounds[i];
            let b = bounds[i + 1].max(a + 1);
            edges.push((a, b));
        }
        let mut chroma_bins = Vec::new();
        for bin in 1..BINS {
            let f = bin as f64 * bin_hz;
            if f < 60.0 || f > 5_000.0 { continue; }
            let midi = 69.0 + 12.0 * m::log2(f / 440.0);
            let pc = ((m::round(midi) as i64 % 12) + 12) % 12;
            chroma_bins.push((bin, pc as usize));
        }
        Bands { edges, chroma_bins }
    }

    /// power: |X|² of one mono frame (BINS values) -> BAND_COUNT log energies.
    pub fn bands(&self, power: &[f32], out: &mut [f32]) {
        for (j, &(a, b)) in self.edges.iter().enumerate() {
            let mut s = 0.0f32;
            for k in a..b { s += power[k]; }
            out[j] = m::log1pf(s / (b - a) as f32 * 0.1);
        }
    }

    /// magnitude |X| of one mono frame -> 12-bin L1-normalised chroma.
    pub fn chroma(&self, mag: &[f32], out: &mut [f32]) {
        for o in out.iter_mut().take(12) { *o = 0.0; }
        for &(bin, pc) in &self.chroma_bins { out[pc] += mag[bin]; }
        let s: f32 = out[..12].iter().sum();
        if s > 1e-9 { for o in out.iter_mut().take(12) { *o /= s; } }
    }
}
