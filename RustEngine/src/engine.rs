//! The streaming separator.
//!
//! Model windows are 512 frames long and end at frames e_m = m·C + L (m = 1, 2, …), so a new window
//! is ready every C frames. Frame f is predicted by every window that covers it with at least L
//! frames of future context; the first A such predictions are averaged (A = `average`), then the
//! frame is masked and resynthesised. Frame f is therefore final once window
//! ceil((f+1)/C)·C + L + (A-1)·C has been processed, and output sample n is final once all four
//! frames overlapping it are final.
//!
//! With C = 128, L = 64, A = 1 this reproduces DrumlessCore's `StreamingSeparator` exactly; the low
//! latency default is C = 16, L = 8, A = 2 (about 0.85 s on average, 1.0 s worst case).

use alloc::collections::VecDeque;
use alloc::vec;
use alloc::vec::Vec;
use core::sync::atomic::{AtomicU32, Ordering};

use crate::bands::Bands;
use crate::fft::RealFft;
use crate::m;
use crate::resampler::Resampler;
use crate::spec::*;

const T: usize = MODEL_FRAMES;
const MB: usize = MODEL_BINS;
const NB: usize = BINS;
/// Captured samples quieter than this (≈ -56 dBFS) don't count as the start of the song.
const AUDIBLE: f32 = 0.0015;

#[derive(Clone, Copy, Debug)]
pub struct Config {
    /// Sample rate of the audio passed to `push` (resampled to 44.1 kHz inside).
    pub input_rate: f64,
    /// Frames between model windows (C).
    pub center: usize,
    /// Minimum future context, in frames, for a prediction to be used (L).
    pub lookahead: usize,
    /// Predictions averaged per frame (A ≥ 1).
    pub average: usize,
}

impl Config {
    pub fn low_latency(input_rate: f64) -> Self { Config { input_rate, center: 16, lookahead: 8, average: 2 } }
    /// Worst-case delay between a sample arriving and its drumless version being emitted, in
    /// frames (excluding inference time).
    pub fn latency_frames(&self) -> usize { self.lookahead + self.average * self.center + 4 }
    fn sanitized(mut self) -> Self {
        self.center = self.center.clamp(1, 256);
        self.average = self.average.clamp(1, 4);
        self.lookahead = self.lookahead.min(T - 1);
        while self.lookahead + self.average * self.center > T - 8 && self.average > 1 { self.average -= 1; }
        while self.lookahead + self.average * self.center > T - 8 && self.center > 1 { self.center /= 2; }
        if !(self.input_rate > 1000.0) { self.input_rate = SAMPLE_RATE; }
        self
    }
}

pub struct Engine {
    cfg: Config,
    res: Resampler,
    fft: RealFft,
    window: Vec<f32>,
    bands: Bands,
    // resampled input not yet turned into frames
    pend: [Vec<f32>; 2],
    pend_off: usize,
    hist: [Vec<f32>; 2],
    // mix samples kept until emitted (drums = mix − drumless); store[c][i] is sample store_base + i
    store: [Vec<f32>; 2],
    store_base: i64,
    frames: i64,
    next_end: i64,
    synth: i64,
    spec_ring: usize,
    mag_ring: usize,
    spec_re: Vec<f32>,
    spec_im: Vec<f32>,
    mags: Vec<f32>,
    acc: Vec<f32>,
    acc_n: Vec<u16>,
    win_in: Vec<f32>,
    win_mask: Vec<f32>,
    pending_window: bool,
    // overlap-add accumulator: ola[c][i] is sample ola_base + i
    ola: [Vec<f32>; 2],
    ola_base: i64,
    emitted: i64,
    out: [VecDeque<f32>; 4],
    mix_feat: VecDeque<f32>,
    mix_feat_first: i64,
    sep_feat: VecDeque<f32>,
    sep_feat_first: i64,
    // scratch
    frame_buf: Vec<f32>,
    gre: [Vec<f32>; 2],
    gim: [Vec<f32>; 2],
    power: Vec<f32>,
    mono: Vec<f32>,
    band_out: Vec<f32>,
    chroma_out: Vec<f32>,
    res_l: Vec<f32>,
    res_r: Vec<f32>,
    end_sample: i64,
    first_audible: i64,
    stream_samples: i64,
    strength: AtomicU32,
    /// Frames synthesised with a different number of predictions than configured (must stay 0).
    pub mask_count_errors: u64,
}

pub const SEP_FEATURES: usize = BAND_COUNT + 12;

impl Engine {
    pub fn new(cfg: Config) -> Self {
        let cfg = cfg.sanitized();
        let spec_ring = (cfg.lookahead + (cfg.average + 1) * cfg.center + 16).next_power_of_two();
        let mag_ring = T + cfg.center + 16;
        let window: Vec<f32> = (0..N_FFT)
            .map(|i| (0.5 - 0.5 * m::cos(2.0 * core::f64::consts::PI * i as f64 / N_FFT as f64)) as f32)
            .collect();
        Engine {
            cfg,
            res: Resampler::new(cfg.input_rate, SAMPLE_RATE),
            fft: RealFft::new(N_FFT),
            window,
            bands: Bands::new(),
            pend: [Vec::with_capacity(1 << 17), Vec::with_capacity(1 << 17)],
            pend_off: 0,
            hist: [vec![0.0; N_FFT], vec![0.0; N_FFT]],
            store: [Vec::with_capacity(1 << 18), Vec::with_capacity(1 << 18)],
            store_base: 0,
            frames: 0,
            next_end: (cfg.center + cfg.lookahead) as i64,
            synth: 0,
            spec_ring,
            mag_ring,
            spec_re: vec![0.0; spec_ring * 2 * NB],
            spec_im: vec![0.0; spec_ring * 2 * NB],
            mags: vec![0.0; mag_ring * 2 * MB],
            acc: vec![0.0; spec_ring * 2 * MB],
            acc_n: vec![0; spec_ring],
            win_in: vec![0.0; 2 * T * MB],
            win_mask: vec![0.0; 2 * T * MB],
            pending_window: false,
            ola: [Vec::with_capacity(1 << 17), Vec::with_capacity(1 << 17)],
            ola_base: 0,
            emitted: 0,
            out: [VecDeque::with_capacity(1 << 17), VecDeque::with_capacity(1 << 17),
                  VecDeque::with_capacity(1 << 17), VecDeque::with_capacity(1 << 17)],
            mix_feat: VecDeque::with_capacity(BAND_COUNT * 512),
            mix_feat_first: 0,
            sep_feat: VecDeque::with_capacity(SEP_FEATURES * 512),
            sep_feat_first: 0,
            frame_buf: vec![0.0; N_FFT],
            gre: [vec![0.0; NB], vec![0.0; NB]],
            gim: [vec![0.0; NB], vec![0.0; NB]],
            power: vec![0.0; NB],
            mono: vec![0.0; NB],
            band_out: vec![0.0; BAND_COUNT],
            chroma_out: vec![0.0; 12],
            res_l: Vec::with_capacity(1 << 15),
            res_r: Vec::with_capacity(1 << 15),
            end_sample: -1,
            first_audible: -1,
            stream_samples: 0,
            strength: AtomicU32::new(1.0f32.to_bits()),
            mask_count_errors: 0,
        }
    }

    pub fn config(&self) -> Config { self.cfg }
    pub fn emitted(&self) -> i64 { self.emitted }
    pub fn frames(&self) -> i64 { self.frames }
    pub fn stream_samples(&self) -> i64 { self.stream_samples }
    pub fn first_audible(&self) -> i64 { self.first_audible }
    pub fn window_pending(&self) -> bool { self.pending_window }
    pub fn window_input(&self) -> &[f32] { &self.win_in }
    pub fn window_mask(&mut self) -> &mut [f32] { &mut self.win_mask }
    pub fn available_audio(&self) -> usize { self.out[0].len() }
    /// Drumless gain = (1 − mask)^strength (1 = the model's own mask; > 1 removes more).
    pub fn set_strength(&self, s: f32) {
        let s = if s.is_finite() { s.clamp(0.25, 4.0) } else { 1.0 };
        self.strength.store(s.to_bits(), Ordering::Relaxed);
    }
    /// Nothing at or after `end_sample` is emitted (the song ended there).
    pub fn set_end(&mut self, end_sample: i64) { self.end_sample = end_sample.max(0); }

    /// Feed captured audio. Returns true if a model window is waiting for its mask.
    pub fn push(&mut self, l: &[f32], r: &[f32]) -> bool {
        let n = l.len().min(r.len());
        self.res_l.clear();
        self.res_r.clear();
        let (rl, rr) = (&mut self.res_l, &mut self.res_r);
        self.res.process(&l[..n], &r[..n], rl, rr);
        let m = self.res_l.len();
        if self.first_audible < 0 {
            for i in 0..m {
                if self.res_l[i].abs() > AUDIBLE || self.res_r[i].abs() > AUDIBLE {
                    self.first_audible = self.stream_samples + i as i64;
                    break;
                }
            }
        }
        self.pend[0].extend_from_slice(&self.res_l);
        self.pend[1].extend_from_slice(&self.res_r);
        self.store[0].extend_from_slice(&self.res_l);
        self.store[1].extend_from_slice(&self.res_r);
        self.stream_samples += m as i64;
        if self.pending_window { return true; }
        self.run()
    }

    /// Feed silence at the stream rate (used to flush the end of a song).
    pub fn push_silence(&mut self, n: usize) -> bool {
        for c in 0..2 {
            let len = self.pend[c].len();
            self.pend[c].resize(len + n, 0.0);
            let sl = self.store[c].len();
            self.store[c].resize(sl + n, 0.0);
        }
        self.stream_samples += n as i64;
        if self.pending_window { return true; }
        self.run()
    }

    /// Call after writing the mask for the pending window. Returns true if another window is ready.
    pub fn window_done(&mut self) -> bool {
        if !self.pending_window { return self.run(); }
        let e = self.next_end;
        let lmin = self.cfg.lookahead as i64;
        for t in 0..T {
            let f = e - T as i64 + t as i64;
            if f < 0 || f < self.synth || e - 1 - f < lmin { continue; }
            let slot = f as usize % self.spec_ring;
            for c in 0..2 {
                let a = &mut self.acc[(slot * 2 + c) * MB..(slot * 2 + c + 1) * MB];
                let mrow = &self.win_mask[(c * T + t) * MB..(c * T + t + 1) * MB];
                for k in 0..MB { a[k] += mrow[k]; }
            }
            self.acc_n[slot] += 1;
        }
        let f_final = e - 1 - lmin - (self.cfg.average as i64 - 1) * self.cfg.center as i64;
        while self.synth <= f_final {
            let f = self.synth;
            self.synthesize(f);
            self.synth += 1;
        }
        self.emit();
        self.next_end += self.cfg.center as i64;
        self.pending_window = false;
        self.run()
    }

    pub fn pull_audio(&mut self, dl_l: &mut [f32], dl_r: &mut [f32], dr_l: &mut [f32], dr_r: &mut [f32]) -> usize {
        let n = self.out[0].len().min(dl_l.len()).min(dl_r.len()).min(dr_l.len()).min(dr_r.len());
        for i in 0..n {
            dl_l[i] = self.out[0].pop_front().unwrap_or(0.0);
            dl_r[i] = self.out[1].pop_front().unwrap_or(0.0);
            dr_l[i] = self.out[2].pop_front().unwrap_or(0.0);
            dr_r[i] = self.out[3].pop_front().unwrap_or(0.0);
        }
        n
    }

    /// Mix band energies of produced frames: returns (first frame index, frames copied).
    pub fn pull_mix_bands(&mut self, out: &mut [f32]) -> (i64, usize) {
        let first = self.mix_feat_first;
        let n = (self.mix_feat.len() / BAND_COUNT).min(out.len() / BAND_COUNT);
        for i in 0..n * BAND_COUNT { out[i] = self.mix_feat.pop_front().unwrap_or(0.0); }
        self.mix_feat_first += n as i64;
        (first, n)
    }

    /// Drum band energies + drumless chroma of synthesised frames.
    pub fn pull_separated(&mut self, drum: &mut [f32], chroma: &mut [f32]) -> (i64, usize) {
        let first = self.sep_feat_first;
        let n = (self.sep_feat.len() / SEP_FEATURES).min(drum.len() / BAND_COUNT).min(chroma.len() / 12);
        for i in 0..n {
            for j in 0..BAND_COUNT { drum[i * BAND_COUNT + j] = self.sep_feat.pop_front().unwrap_or(0.0); }
            for j in 0..12 { chroma[i * 12 + j] = self.sep_feat.pop_front().unwrap_or(0.0); }
        }
        self.sep_feat_first += n as i64;
        (first, n)
    }

    // ------------------------------------------------------------------ internals

    /// Turn pending input into frames until the next model window is complete.
    fn run(&mut self) -> bool {
        if self.frames == 0 { self.produce_frame(); }   // frame 0 = the prepended zeros
        loop {
            if self.frames >= self.next_end {
                self.assemble_window();
                self.pending_window = true;
                break;
            }
            let avail = self.pend[0].len() - self.pend_off;
            if avail < HOP { break; }
            let off = self.pend_off;
            for c in 0..2 {
                self.hist[c].copy_within(HOP.., 0);
                let (h, p) = (&mut self.hist[c], &self.pend[c]);
                h[N_FFT - HOP..].copy_from_slice(&p[off..off + HOP]);
            }
            self.pend_off += HOP;
            self.produce_frame();
        }
        if self.pend_off >= 1 << 16 {
            for c in 0..2 { self.pend[c].drain(..self.pend_off); }
            self.pend_off = 0;
        }
        self.pending_window
    }

    fn produce_frame(&mut self) {
        let f = self.frames as usize;
        let slot = f % self.spec_ring;
        let mslot = f % self.mag_ring;
        for c in 0..2 {
            for t in 0..N_FFT { self.frame_buf[t] = self.hist[c][t] * self.window[t]; }
            let base = (slot * 2 + c) * NB;
            self.fft.forward(&self.frame_buf, &mut self.spec_re[base..base + NB], &mut self.spec_im[base..base + NB]);
            let mbase = (mslot * 2 + c) * MB;
            for k in 0..MB {
                let (re, im) = (self.spec_re[base + k], self.spec_im[base + k]);
                self.mags[mbase + k] = m::sqrtf(re * re + im * im);
            }
        }
        let (b0, b1) = (slot * 2 * NB, (slot * 2 + 1) * NB);
        for k in 0..NB {
            let r = 0.5 * (self.spec_re[b0 + k] + self.spec_re[b1 + k]);
            let q = 0.5 * (self.spec_im[b0 + k] + self.spec_im[b1 + k]);
            self.power[k] = r * r + q * q;
        }
        self.bands.bands(&self.power, &mut self.band_out);
        self.mix_feat.extend(self.band_out.iter().copied());
        self.frames += 1;
    }

    fn assemble_window(&mut self) {
        let e = self.next_end;
        for c in 0..2 {
            for t in 0..T {
                let f = e - T as i64 + t as i64;
                let row = &mut self.win_in[(c * T + t) * MB..(c * T + t + 1) * MB];
                if f >= 0 {
                    let mbase = ((f as usize % self.mag_ring) * 2 + c) * MB;
                    row.copy_from_slice(&self.mags[mbase..mbase + MB]);
                } else {
                    row.fill(0.0);
                }
            }
        }
    }

    fn synthesize(&mut self, f: i64) {
        let slot = f as usize % self.spec_ring;
        let count = self.acc_n[slot] as usize;
        if count != self.cfg.average { self.mask_count_errors += 1; }
        let inv = 1.0 / count.max(1) as f32;
        let p = f32::from_bits(self.strength.load(Ordering::Relaxed));
        let need = f * HOP as i64 - self.ola_base;
        for c in 0..2 {
            if (self.ola[c].len() as i64) < need { self.ola[c].resize(need.max(0) as usize, 0.0); }
        }
        for c in 0..2 {
            let a = &mut self.acc[(slot * 2 + c) * MB..(slot * 2 + c + 1) * MB];
            let mut hf = 0.0f32;
            for k in 0..MB { a[k] *= inv; }
            for k in MB - EXTENSION_BINS..MB { hf += a[k]; }
            hf /= EXTENSION_BINS as f32;
            let base = (slot * 2 + c) * NB;
            let (re, im) = (&self.spec_re[base..base + NB], &self.spec_im[base..base + NB]);
            let (gre, gim) = (&mut self.gre[c], &mut self.gim[c]);
            if p == 1.0 {
                for k in 0..NB {
                    let g = 1.0 - if k < MB { a[k] } else { hf };
                    gre[k] = re[k] * g;
                    gim[k] = im[k] * g;
                }
            } else {
                for k in 0..NB {
                    let keep = (1.0 - if k < MB { a[k] } else { hf }).clamp(0.0, 1.0);
                    let g = m::powf(keep, p);
                    gre[k] = re[k] * g;
                    gim[k] = im[k] * g;
                }
            }
            a.fill(0.0);
            self.fft.inverse(&self.gre[c], &self.gim[c], &mut self.frame_buf);
            let start = f * HOP as i64 - N_FFT as i64 - self.ola_base;
            let t0 = if start < 0 { (-start) as usize } else { 0 };
            let o = &mut self.ola[c];
            for t in t0..N_FFT {
                o[(start + t as i64) as usize] += self.frame_buf[t] * self.window[t] * OLA_SCALE;
            }
        }
        self.acc_n[slot] = 0;
        // features: drum bands from (mix − drumless), chroma from the drumless magnitude (mono)
        let (b0, b1) = (slot * 2 * NB, (slot * 2 + 1) * NB);
        for k in 0..NB {
            let mr = 0.5 * (self.spec_re[b0 + k] + self.spec_re[b1 + k]);
            let mi = 0.5 * (self.spec_im[b0 + k] + self.spec_im[b1 + k]);
            let gr = 0.5 * (self.gre[0][k] + self.gre[1][k]);
            let gi = 0.5 * (self.gim[0][k] + self.gim[1][k]);
            let (dr, di) = (mr - gr, mi - gi);
            self.power[k] = dr * dr + di * di;
            self.mono[k] = m::sqrtf(gr * gr + gi * gi);
        }
        self.bands.bands(&self.power, &mut self.band_out);
        self.bands.chroma(&self.mono, &mut self.chroma_out);
        self.sep_feat.extend(self.band_out.iter().copied());
        self.sep_feat.extend(self.chroma_out.iter().copied());
    }

    fn emit(&mut self) {
        let final_end = ((self.synth - 4).max(0)) * HOP as i64;
        let mut end = final_end;
        if self.end_sample >= 0 { end = end.min(self.end_sample); }
        if end > self.emitted {
            for i in self.emitted..end {
                let oi = (i - self.ola_base) as usize;
                let si = (i - self.store_base) as usize;
                for c in 0..2 {
                    let dl = self.ola[c].get(oi).copied().unwrap_or(0.0);
                    let mix = self.store[c].get(si).copied().unwrap_or(0.0);
                    self.out[c].push_back(dl);
                    self.out[2 + c].push_back(mix - dl);
                }
            }
            self.emitted = end;
        }
        // release what can no longer be needed (keep everything from `emitted` on)
        let drop_ola = (self.emitted - self.ola_base).clamp(0, self.ola[0].len() as i64) as usize;
        if drop_ola >= 1 << 14 {
            for c in 0..2 { self.ola[c].drain(..drop_ola); }
            self.ola_base += drop_ola as i64;
        }
        let drop_store = (self.emitted - self.store_base).clamp(0, self.store[0].len() as i64) as usize;
        if drop_store >= 1 << 15 {
            for c in 0..2 { self.store[c].drain(..drop_store); }
            self.store_base += drop_store as i64;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::vec::Vec;

    fn signal(n: usize, seed: u32) -> (Vec<f32>, Vec<f32>) {
        let mut s = seed;
        let mut rnd = || { s = s.wrapping_mul(1664525).wrapping_add(1013904223); (s >> 8) as f32 / (1u32 << 24) as f32 - 0.5 };
        let l: Vec<f32> = (0..n).map(|i| (i as f32 * 0.031).sin() * 0.4 + 0.2 * rnd()).collect();
        let r: Vec<f32> = (0..n).map(|i| (i as f32 * 0.017).sin() * 0.3).collect();
        (l, r)
    }

    /// Drive the engine like the app does with a mask function of the magnitudes.
    fn run_engine(cfg: Config, l: &[f32], r: &[f32], mask: &dyn Fn(f32) -> f32, chunk: usize)
        -> (Vec<f32>, Vec<f32>, Vec<f32>, u64, usize) {
        let mut e = Engine::new(cfg);
        let n = l.len();
        let (mut ol, mut or_, mut odr) = (Vec::new(), Vec::new(), Vec::new());
        let mut buf = vec![vec![0f32; 1 << 16]; 4];
        let mut max_lag = 0usize;
        let mut pos = 0;
        let mut drain = |e: &mut Engine, ol: &mut Vec<f32>, or_: &mut Vec<f32>, odr: &mut Vec<f32>| {
            let (a, rest) = buf.split_at_mut(1);
            let (b, rest) = rest.split_at_mut(1);
            let (c, d) = rest.split_at_mut(1);
            loop {
                let k = e.pull_audio(&mut a[0], &mut b[0], &mut c[0], &mut d[0]);
                if k == 0 { break; }
                ol.extend_from_slice(&a[0][..k]); or_.extend_from_slice(&b[0][..k]); odr.extend_from_slice(&c[0][..k]);
            }
        };
        let feed = |e: &mut Engine, ready: bool| {
            let mut ready = ready;
            while ready {
                let inp: Vec<f32> = e.window_input().to_vec();
                let mk = e.window_mask();
                for i in 0..mk.len() { mk[i] = mask(inp[i]); }
                ready = e.window_done();
            }
        };
        while pos < n {
            let len = chunk.min(n - pos);
            let ready = e.push(&l[pos..pos + len], &r[pos..pos + len]);
            feed(&mut e, ready);
            pos += len;
            drain(&mut e, &mut ol, &mut or_, &mut odr);
            max_lag = max_lag.max(pos - ol.len());
        }
        e.set_end(n as i64);
        while (e.emitted() as usize) < n {
            let ready = e.push_silence(4096);
            feed(&mut e, ready);
        }
        drain(&mut e, &mut ol, &mut or_, &mut odr);
        (ol, or_, odr, e.mask_count_errors, max_lag)
    }

    #[test]
    fn zero_mask_reconstructs_input_exactly_to_the_end() {
        let n = 44_100 * 6 + 333;
        let (l, r) = signal(n, 1);
        let cfg = Config { input_rate: SAMPLE_RATE, center: 16, lookahead: 8, average: 2 };
        let (ol, or_, odr, errs, lag) = run_engine(cfg, &l, &r, &|_| 0.0, 1000);
        assert_eq!(errs, 0);
        assert_eq!(ol.len(), n);
        let e = (0..n).map(|i| (ol[i] - l[i]).abs().max((or_[i] - r[i]).abs())).fold(0.0, f32::max);
        assert!(e < 2e-5, "reconstruction error {}", e);
        let d = (0..n).map(|i| odr[i].abs()).fold(0.0, f32::max);
        assert!(d < 2e-5, "drums should be silent: {}", d);
        let bound = cfg.latency_frames() * HOP + cfg.center * HOP + 1000;
        assert!(lag <= bound, "lag {} > {}", lag, bound);
    }

    #[test]
    fn full_mask_moves_everything_to_drums() {
        let n = 44_100 * 3;
        let (l, r) = signal(n, 2);
        let cfg = Config::low_latency(SAMPLE_RATE);
        let (ol, _or, odr, errs, _) = run_engine(cfg, &l, &r, &|_| 1.0, 777);
        assert_eq!(errs, 0);
        let a = ol.iter().map(|v| v.abs()).fold(0.0, f32::max);
        let e = (0..n).map(|i| (odr[i] - l[i]).abs()).fold(0.0, f32::max);
        assert!(a < 1e-6 && e < 2e-5, "drumless {} drums err {}", a, e);
    }

    #[test]
    fn pointwise_mask_is_independent_of_window_layout() {
        // a mask that depends only on each bin's magnitude must give the same output for any C/L/A
        let n = 44_100 * 5 + 91;
        let (l, r) = signal(n, 3);
        let f = |m: f32| m / (m + 3.0);
        let (a, _, _, e1, _) = run_engine(Config { input_rate: SAMPLE_RATE, center: 128, lookahead: 64, average: 1 }, &l, &r, &f, 2048);
        let (b, _, _, e2, _) = run_engine(Config::low_latency(SAMPLE_RATE), &l, &r, &f, 513);
        let (c, _, _, e3, _) = run_engine(Config { input_rate: SAMPLE_RATE, center: 32, lookahead: 4, average: 3 }, &l, &r, &f, 4096);
        assert_eq!((e1, e2, e3), (0, 0, 0));
        let d1 = (0..n).map(|i| (a[i] - b[i]).abs()).fold(0.0, f32::max);
        let d2 = (0..n).map(|i| (a[i] - c[i]).abs()).fold(0.0, f32::max);
        assert!(d1 < 1e-5 && d2 < 1e-5, "layouts differ: {} {}", d1, d2);
    }

    #[test]
    fn new_layouts_reconstruct_and_match() {
        // the layouts the app picks on fast Macs: exact reconstruction, the same output as the
        // reference layout for a pointwise mask, and latency within the formula
        let n = 44_100 * 5 + 17;
        let (l, r) = signal(n, 4);
        let f = |m: f32| m / (m + 2.0);
        let (refr, _, _, _, _) = run_engine(Config { input_rate: SAMPLE_RATE, center: 128, lookahead: 64, average: 1 }, &l, &r, &f, 2048);
        for (c, la, av) in [(4usize, 8usize, 2usize), (4, 16, 4), (8, 8, 4), (8, 8, 2)] {
            let cfg = Config { input_rate: SAMPLE_RATE, center: c, lookahead: la, average: av };
            let (z, _, _, ez, lag) = run_engine(cfg, &l, &r, &|_| 0.0, 1000);
            assert_eq!(ez, 0, "{:?}: mask count errors", (c, la, av));
            assert_eq!(z.len(), n);
            let e = (0..n).map(|i| (z[i] - l[i]).abs()).fold(0.0, f32::max);
            assert!(e < 2e-5, "{:?}: reconstruction error {}", (c, la, av), e);
            let bound = cfg.latency_frames() * HOP + cfg.center * HOP + 1000;
            assert!(lag <= bound, "{:?}: lag {} > {}", (c, la, av), lag, bound);
            let (m, _, _, em, _) = run_engine(cfg, &l, &r, &f, 777);
            assert_eq!(em, 0);
            let d = (0..n).map(|i| (m[i] - refr[i]).abs()).fold(0.0, f32::max);
            assert!(d < 1e-5, "{:?}: differs from the reference layout by {}", (c, la, av), d);
        }
    }

    #[test]
    fn latency_matches_the_formula() {
        // feed one hop at a time; record when sample s first becomes available
        let cfg = Config::low_latency(SAMPLE_RATE);
        let mut e = Engine::new(cfg);
        let z = vec![0.1f32; HOP];
        let mut fed = 0usize;
        let mut worst = 0usize;
        let mut got = 0usize;
        let mut sink = vec![0f32; 1 << 16];
        let mut s2 = vec![0f32; 1 << 16];
        let mut s3 = vec![0f32; 1 << 16];
        let mut s4 = vec![0f32; 1 << 16];
        for _ in 0..400 {
            let mut ready = e.push(&z, &z);
            fed += HOP;
            while ready { e.window_mask().fill(0.0); ready = e.window_done(); }
            let k = e.pull_audio(&mut sink, &mut s2, &mut s3, &mut s4);
            if k > 0 { worst = worst.max(fed - got); }
            got += k;
        }
        let bound = cfg.latency_frames() * HOP;
        assert!(worst <= bound, "worst latency {} samples > {}", worst, bound);
        assert!(worst as f64 / SAMPLE_RATE < 1.05, "worst latency {:.2} s", worst as f64 / SAMPLE_RATE);
    }

    #[test]
    fn resampled_input_and_first_audible() {
        let n = 48_000 * 3;
        let mut l = vec![0f32; n];
        for i in 24_000..n { l[i] = (i as f32 * 0.05).sin() * 0.3; }
        let r = l.clone();
        let mut e = Engine::new(Config::low_latency(48_000.0));
        let mut pos = 0;
        while pos < n {
            let len = 960.min(n - pos);
            let mut ready = e.push(&l[pos..pos + len], &r[pos..pos + len]);
            while ready { e.window_mask().fill(0.0); ready = e.window_done(); }
            pos += len;
        }
        let fa = e.first_audible();
        assert!((fa - 22_050).abs() < 40, "first audible {}", fa);
        assert!((e.stream_samples() - 132_300).abs() < 40, "stream samples {}", e.stream_samples());
    }
}
