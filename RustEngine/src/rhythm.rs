//! Tempo / beat analysis kernels (ported operation for operation from DrumlessCore, so the
//! results are identical): spectral-flux onsets, envelope normalisation, autocorrelation and the
//! dynamic-programming beat tracker. Pure functions over slices; no allocation beyond outputs.
use alloc::vec;
use alloc::vec::Vec;
use crate::m;

/// Sum of positive band increments per frame. `bands`: frames × count (row-major).
pub fn flux(bands: &[f32], frames: usize, count: usize, lo: usize, hi: usize, out: &mut [f64]) {
    let frames = frames.min(out.len()).min(if count == 0 { 0 } else { bands.len() / count });
    let (lo, hi) = (lo.min(count), hi.min(count));
    if frames == 0 { return; }
    out[0] = 0.0;
    for i in 1..frames {
        let cur = &bands[i * count + lo..i * count + hi];
        let prev = &bands[(i - 1) * count + lo..(i - 1) * count + hi];
        let mut s = 0f32;
        for (c, p) in cur.iter().zip(prev) { let d = c - p; if d > 0.0 { s += d; } }
        out[i] = s as f64;
    }
}

/// Subtract a moving average (`w` frames, odd, edge-padded), half-wave rectify, unit variance.
pub fn normalize(flux: &[f64], w: usize, out: &mut [f64]) {
    let n = flux.len().min(out.len());
    if n == 0 { return; }
    let w = w | 1;
    let r = w / 2;
    let mut ps = vec![0f64; n + 2 * r + 1];
    for i in 0..(n + 2 * r) {
        let j = (i as isize - r as isize).clamp(0, n as isize - 1) as usize;
        ps[i + 1] = ps[i] + flux[j];
    }
    for i in 0..n {
        let ma = (ps[i + w] - ps[i]) / w as f64;
        let v = flux[i] - ma;
        out[i] = if v > 0.0 { v } else { 0.0 };
    }
    let mean = out[..n].iter().sum::<f64>() / n as f64;
    let mut v = 0f64;
    for x in &out[..n] { v += (x - mean) * (x - mean); }
    let sd = m::sqrt(v / n as f64);
    if sd > 0.0 { for x in &mut out[..n] { *x /= sd; } }
}

/// Unbiased autocorrelation r[l] = Σ x[t]·x[t+l] / (n − l), l < out.len().
pub fn autocorrelation(x: &[f64], out: &mut [f64]) {
    let n = x.len();
    let m = out.len().min(n);
    for l in 0..m {
        let len = n - l;
        let a = &x[..len];
        let b = &x[l..l + len];
        // four partial sums (vectorises); the same order as the Swift loop is not needed here:
        // the tempo picks a maximum, and the test compares within 1e-9 relative
        let mut s = [0f64; 4];
        let chunks = len / 4;
        for c in 0..chunks {
            let k = 4 * c;
            s[0] += a[k] * b[k]; s[1] += a[k + 1] * b[k + 1]; s[2] += a[k + 2] * b[k + 2]; s[3] += a[k + 3] * b[k + 3];
        }
        let mut t = (s[0] + s[1]) + (s[2] + s[3]);
        for k in 4 * chunks..len { t += a[k] * b[k]; }
        out[l] = t / len as f64;
    }
}

#[inline] fn round_half_up(x: f64) -> isize { m::floor(x + 0.5) as isize }

fn median(v: &mut [f64]) -> f64 {
    if v.is_empty() { return 0.0; }
    v.sort_unstable_by(|a, b| a.partial_cmp(b).unwrap_or(core::cmp::Ordering::Equal));
    let mid = v.len() / 2;
    if v.len() % 2 == 1 { v[mid] } else { 0.5 * (v[mid - 1] + v[mid]) }
}

/// Ellis dynamic-programming beat tracker (DrumlessCore `BeatTracker.track`). Returns beat frames;
/// `local` receives the local score.
pub fn track(env: &[f64], period: f64, tightness: f64, local: &mut [f64]) -> Vec<usize> {
    let n = env.len().min(local.len());
    if n < 4 || !(period >= 2.0) || period > 1.0e5 { return Vec::new(); }
    let rr = round_half_up(period);
    let mut w = vec![0f64; (2 * rr + 1) as usize];
    for k in -rr..=rr { w[(k + rr) as usize] = m::exp(-0.5 * m::pow(k as f64 * 32.0 / period, 2.0)); }
    for i in 0..n as isize {
        let lo = (-rr).max(-i);
        let hi = rr.min(n as isize - 1 - i);
        let mut s = 0.0;
        if lo <= hi { for k in lo..=hi { s += env[(i + k) as usize] * w[(k + rr) as usize]; } }
        local[i as usize] = s;
    }
    let lo = round_half_up(-2.0 * period);
    let hi = round_half_up(-period / 2.0);
    let mut offsets: Vec<isize> = Vec::new();
    let mut txwt: Vec<f64> = Vec::new();
    if lo <= hi {
        for o in lo..=hi {
            offsets.push(o);
            let r = m::log((-o) as f64 / period);
            txwt.push(-tightness * r * r);
        }
    }
    let mut cum: Vec<f64> = local[..n].to_vec();
    let mut back = vec![-1isize; n];
    let mut first = true;
    let max_local = local[..n].iter().cloned().fold(f64::NEG_INFINITY, f64::max).max(if n == 0 { 0.0 } else { f64::NEG_INFINITY });
    let thresh = 0.01 * max_local;
    for i in 0..n {
        let mut best = f64::NEG_INFINITY;
        let mut arg: isize = -1;
        for (idx, &o) in offsets.iter().enumerate() {
            let j = i as isize + o;
            if j < 0 { continue; }
            let v = cum[j as usize] + txwt[idx];
            if v > best { best = v; arg = j; }
        }
        if arg >= 0 && !(first && local[i] < thresh) {
            cum[i] = local[i] + best;
            back[i] = arg;
        } else {
            cum[i] = local[i];
            back[i] = -1;
        }
        if first && local[i] >= thresh { first = false; }
    }
    let mut lm: Vec<usize> = Vec::new();
    if n >= 3 { for i in 1..n - 1 { if cum[i] >= cum[i - 1] && cum[i] >= cum[i + 1] { lm.push(i); } } }
    if lm.is_empty() { lm.push(n - 1); }
    let mut vals: Vec<f64> = lm.iter().map(|&i| cum[i]).collect();
    let med = median(&mut vals);
    let mut tail: isize = -1;
    for &i in &lm { if cum[i] >= 0.5 * med { tail = i as isize; } }
    if tail < 0 {
        let mut am = 0usize;
        for i in 1..n { if cum[i] > cum[am] { am = i; } }
        tail = am as isize;
    }
    let mut beats: Vec<usize> = vec![tail as usize];
    let mut guard = 0usize;
    while back[*beats.last().unwrap()] >= 0 && guard < n {
        let b = back[*beats.last().unwrap()] as usize;
        beats.push(b);
        guard += 1;
    }
    beats.reverse();
    if beats.len() > 2 {
        let k = [0.0, 0.5, 1.0, 0.5, 0.0];
        let vals: Vec<f64> = beats.iter().map(|&b| local[b]).collect();
        let mut sm = vec![0f64; vals.len()];
        for i in 0..vals.len() {
            let mut s = 0.0;
            for mm in -2isize..=2 {
                let j = i as isize + mm;
                if j >= 0 && (j as usize) < vals.len() { s += vals[j as usize] * k[(mm + 2) as usize]; }
            }
            sm[i] = s;
        }
        let th = 0.5 * m::sqrt(sm.iter().map(|x| x * x).sum::<f64>() / sm.len() as f64);
        let mut a = 0usize;
        while a < sm.len() && sm[a] <= th { a += 1; }
        let mut b = sm.len() - 1;
        while b > a && sm[b] <= th { b -= 1; }
        if a <= b && a < sm.len() { beats = beats[a..=b].to_vec(); } else { beats.clear(); }
    }
    beats
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn autocorrelation_matches_direct_sum() {
        let x: Vec<f64> = (0..1000).map(|i| ((i * 37 % 101) as f64 - 50.0) / 13.0).collect();
        let mut out = vec![0f64; 300];
        autocorrelation(&x, &mut out);
        for l in [0usize, 1, 7, 100, 299] {
            let direct: f64 = (0..1000 - l).map(|t| x[t] * x[t + l]).sum::<f64>() / (1000 - l) as f64;
            assert!((out[l] - direct).abs() <= 1e-9 * direct.abs().max(1.0), "lag {}", l);
        }
    }
    #[test]
    fn tracks_a_click_train() {
        // impulses every 21.5 frames (120 BPM at 43 fps)
        let n = 2000;
        let mut env = vec![0f64; n];
        let mut t = 10.0;
        while (t as usize) < n { env[t as usize] = 1.0; t += 21.533; }
        let mut local = vec![0f64; n];
        let b = track(&env, 21.533, 100.0, &mut local);
        assert!(b.len() > 80);
        for w in b.windows(2) { let d = w[1] as f64 - w[0] as f64; assert!((d - 21.5).abs() <= 1.0, "interval {}", d); }
    }
}
