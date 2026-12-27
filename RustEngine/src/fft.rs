//! Real FFT of even length n via a complex radix-2 FFT of length n/2.
//! Conventions match DrumlessCore's `RealFFT`:
//!   forward  X[k] = Σ x[t]·e^{-2πikt/n}, k = 0…n/2
//!   inverse  x[t] = (1/n) Σ X[k]·e^{+2πikt/n}  (Hermitian; im[0], im[n/2] ignored)
use alloc::vec;
use alloc::vec::Vec;
use crate::m;

pub struct RealFft {
    n: usize,
    h: usize,
    // complex FFT (length h) twiddles e^{-2πi k/h}, k < h/2
    tw_re: Vec<f32>,
    tw_im: Vec<f32>,
    // packing rotation e^{-2πi k/n}, k <= h
    rot_re: Vec<f32>,
    rot_im: Vec<f32>,
    bitrev: Vec<u32>,
    zr: Vec<f32>,
    zi: Vec<f32>,
}

impl RealFft {
    pub fn new(n: usize) -> Self {
        assert!(n >= 4 && n.is_power_of_two());
        let h = n / 2;
        let mut tw_re = vec![0f32; h / 2];
        let mut tw_im = vec![0f32; h / 2];
        for k in 0..h / 2 {
            let a = -2.0 * core::f64::consts::PI * k as f64 / h as f64;
            tw_re[k] = m::cos(a) as f32;
            tw_im[k] = m::sin(a) as f32;
        }
        let mut rot_re = vec![0f32; h + 1];
        let mut rot_im = vec![0f32; h + 1];
        for k in 0..=h {
            let a = -2.0 * core::f64::consts::PI * k as f64 / n as f64;
            rot_re[k] = m::cos(a) as f32;
            rot_im[k] = m::sin(a) as f32;
        }
        let bits = h.trailing_zeros();
        let mut bitrev = vec![0u32; h];
        for i in 0..h { bitrev[i] = (i as u32).reverse_bits() >> (32 - bits); }
        RealFft { n, h, tw_re, tw_im, rot_re, rot_im, bitrev, zr: vec![0.0; h], zi: vec![0.0; h] }
    }

    pub fn len(&self) -> usize { self.n }

    /// In-place complex FFT of (zr, zi), length h; `inverse` uses conjugate twiddles (no scaling).
    fn complex(&mut self, inverse: bool) {
        let h = self.h;
        let (zr, zi) = (&mut self.zr, &mut self.zi);
        for i in 0..h {
            let j = self.bitrev[i] as usize;
            if j > i { zr.swap(i, j); zi.swap(i, j); }
        }
        let sign = if inverse { -1.0f32 } else { 1.0f32 };
        let mut len = 2;
        while len <= h {
            let half = len / 2;
            let step = h / len;
            let mut start = 0;
            while start < h {
                let mut k = 0;
                for j in 0..half {
                    let wr = self.tw_re[k];
                    let wi = self.tw_im[k] * sign;
                    let a = start + j;
                    let b = a + half;
                    let xr = zr[b] * wr - zi[b] * wi;
                    let xi = zr[b] * wi + zi[b] * wr;
                    zr[b] = zr[a] - xr;
                    zi[b] = zi[a] - xi;
                    zr[a] += xr;
                    zi[a] += xi;
                    k += step;
                }
                start += len;
            }
            len <<= 1;
        }
    }

    /// x: n samples -> re, im: n/2+1 bins.
    pub fn forward(&mut self, x: &[f32], re: &mut [f32], im: &mut [f32]) {
        let h = self.h;
        for i in 0..h { self.zr[i] = x[2 * i]; self.zi[i] = x[2 * i + 1]; }
        self.complex(false);
        let (z0r, z0i) = (self.zr[0], self.zi[0]);
        re[0] = z0r + z0i; im[0] = 0.0;
        re[h] = z0r - z0i; im[h] = 0.0;
        for k in 1..h {
            let (ar, ai) = (self.zr[k], self.zi[k]);
            let (br, bi) = (self.zr[h - k], -self.zi[h - k]);   // conj(Z[h-k])
            let er = 0.5 * (ar + br);
            let ei = 0.5 * (ai + bi);
            // O = (A - B) / (2i) = -i (A - B) / 2
            let or_ = 0.5 * (ai - bi);
            let oi = -0.5 * (ar - br);
            let (wr, wi) = (self.rot_re[k], self.rot_im[k]);
            re[k] = er + wr * or_ - wi * oi;
            im[k] = ei + wr * oi + wi * or_;
        }
    }

    /// re, im: n/2+1 bins -> x: n samples (scaled by 1/n).
    pub fn inverse(&mut self, re: &[f32], im: &[f32], x: &mut [f32]) {
        let h = self.h;
        for k in 0..h {
            let (ar, ai) = (re[k], if k == 0 { 0.0 } else { im[k] });
            let j = h - k;
            let (br, bi) = (re[j], if j == h { 0.0 } else { -im[j] });   // conj(X[h-k])
            let er = 0.5 * (ar + br);
            let ei = 0.5 * (ai + bi);
            let dr = 0.5 * (ar - br);
            let di = 0.5 * (ai - bi);
            // O = D * conj(W^k)
            let (wr, wi) = (self.rot_re[k], -self.rot_im[k]);
            let or_ = dr * wr - di * wi;
            let oi = dr * wi + di * wr;
            // Z = E + i O
            self.zr[k] = er - oi;
            self.zi[k] = ei + or_;
        }
        self.complex(true);
        let s = 1.0 / h as f32;
        for i in 0..h { x[2 * i] = self.zr[i] * s; x[2 * i + 1] = self.zi[i] * s; }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn matches_dft_and_round_trips() {
        for &n in &[16usize, 64, 4096] {
            let mut f = RealFft::new(n);
            let x: Vec<f32> = (0..n).map(|i| ((i * 7919 % 1013) as f32 / 1013.0 - 0.5) + (i as f32 * 0.01).sin()).collect();
            let mut re = vec![0.0; n / 2 + 1];
            let mut im = vec![0.0; n / 2 + 1];
            f.forward(&x, &mut re, &mut im);
            let mut maxe = 0.0f64;
            for &k in &[0, 1, 3, n / 4, n / 2 - 1, n / 2] {
                let (mut sr, mut si) = (0.0f64, 0.0f64);
                for t in 0..n {
                    let a = -2.0 * core::f64::consts::PI * (k * t) as f64 / n as f64;
                    sr += x[t] as f64 * a.cos();
                    si += x[t] as f64 * a.sin();
                }
                maxe = maxe.max((sr - re[k] as f64).abs()).max((si - im[k] as f64).abs());
            }
            assert!(maxe < 2e-3 * (n as f64).sqrt(), "n={} dft err {}", n, maxe);
            let mut y = vec![0.0; n];
            f.inverse(&re, &im, &mut y);
            let e = x.iter().zip(&y).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
            assert!(e < 1e-5, "n={} round trip {}", n, e);
        }
    }
}
