//! FLAC decoder (no_std). Decodes from memory, so a file on a network share is read once with
//! big sequential reads and never seeked. Frames carry their own sample position, so a file can
//! be decoded by several threads at once (`frame_starts` splits it).
//!
//! Every read is bounds-checked and every arithmetic step is checked or wrapping: damaged or
//! hostile input returns an error, it can never panic (the library aborts on panic).

use alloc::vec::Vec;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct StreamInfo {
    pub min_block: u32,
    pub max_block: u32,
    pub sample_rate: u32,
    pub channels: u32,
    pub bits: u32,
    pub total_samples: u64,
    /// Byte offset of the first audio frame.
    pub first_frame: usize,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FlacError {
    NotFlac,
    BadMetadata,
    Unsupported,
    Corrupt,
    Truncated,
}

type R<T> = Result<T, FlacError>;

// MARK: - bit reader

struct Bits<'a> {
    d: &'a [u8],
    pos: usize, // byte position of the next byte to load
    cache: u64,
    n: u32, // valid bits in cache (msb-aligned)
}

impl<'a> Bits<'a> {
    fn new(d: &'a [u8], start: usize) -> Self { Bits { d, pos: start, cache: 0, n: 0 } }

    #[inline(always)]
    fn refill(&mut self) {
        while self.n <= 56 {
            match self.d.get(self.pos) {
                Some(&b) => {
                    self.cache |= (b as u64) << (56 - self.n);
                    self.pos += 1;
                    self.n += 8;
                }
                None => break,
            }
        }
    }

    /// Read `k` ≤ 32 bits.
    #[inline(always)]
    fn read(&mut self, k: u32) -> R<u32> {
        if k == 0 { return Ok(0); }
        if k > 32 { return Err(FlacError::Corrupt); }
        if self.n < k { self.refill(); if self.n < k { return Err(FlacError::Truncated); } }
        let v = (self.cache >> (64 - k)) as u32;
        self.cache = if k == 64 { 0 } else { self.cache << k };
        self.n -= k;
        Ok(v)
    }

    #[inline(always)]
    fn read_signed(&mut self, k: u32) -> R<i32> {
        if k == 0 { return Ok(0); }
        let v = self.read(k)?;
        let shift = 32 - k;
        Ok(((v << shift) as i32) >> shift)
    }

    /// Count zero bits up to the next one bit (and consume the one).
    #[inline(always)]
    fn unary(&mut self) -> R<u32> {
        let mut count = 0u32;
        loop {
            if self.n == 0 { self.refill(); if self.n == 0 { return Err(FlacError::Truncated); } }
            let lz = self.cache.leading_zeros();
            if lz < self.n {
                count = count.checked_add(lz).ok_or(FlacError::Corrupt)?;
                self.cache = self.cache.checked_shl(lz + 1).unwrap_or(0);
                self.n -= lz + 1;
                return Ok(count);
            }
            count = count.checked_add(self.n).ok_or(FlacError::Corrupt)?;
            if count > (1 << 26) { return Err(FlacError::Corrupt); }
            self.cache = 0;
            self.n = 0;
        }
    }

    fn align(&mut self) {
        let r = self.n % 8;
        self.cache <<= r;
        self.n -= r;
    }

    /// Byte offset of the next unread bit (must be byte aligned).
    fn byte_pos(&self) -> usize { self.pos - (self.n / 8) as usize }
}

// MARK: - metadata

pub fn parse_stream_info(d: &[u8]) -> R<StreamInfo> {
    let mut p = 0usize;
    // skip an ID3v2 tag some taggers put in front
    if d.len() >= 10 && &d[0..3] == b"ID3" {
        let sz = ((d[6] as usize & 0x7f) << 21) | ((d[7] as usize & 0x7f) << 14) | ((d[8] as usize & 0x7f) << 7) | (d[9] as usize & 0x7f);
        p = 10 + sz + if d[5] & 0x10 != 0 { 10 } else { 0 };
    }
    if d.get(p..p + 4) != Some(b"fLaC") { return Err(FlacError::NotFlac); }
    p += 4;
    let mut info: Option<StreamInfo> = None;
    loop {
        let h = d.get(p..p + 4).ok_or(FlacError::Truncated)?;
        let last = h[0] & 0x80 != 0;
        let kind = h[0] & 0x7f;
        let len = ((h[1] as usize) << 16) | ((h[2] as usize) << 8) | h[3] as usize;
        p += 4;
        let body = d.get(p..p.checked_add(len).ok_or(FlacError::BadMetadata)?).ok_or(FlacError::Truncated)?;
        if kind == 0 {
            if len < 34 { return Err(FlacError::BadMetadata); }
            let mut b = Bits::new(body, 0);
            let min_block = b.read(16)?;
            let max_block = b.read(16)?;
            let _min_frame = b.read(24)?;
            let _max_frame = b.read(24)?;
            let sample_rate = b.read(20)?;
            let channels = b.read(3)? + 1;
            let bits = b.read(5)? + 1;
            let hi = b.read(4)? as u64;
            let lo = b.read(32)? as u64;
            if sample_rate == 0 || bits < 4 || bits > 32 || max_block > 65535 { return Err(FlacError::BadMetadata); }
            info = Some(StreamInfo { min_block, max_block, sample_rate, channels, bits, total_samples: (hi << 32) | lo, first_frame: 0 });
        }
        p += len;
        if last { break; }
        if kind == 127 { return Err(FlacError::BadMetadata); }
    }
    let mut i = info.ok_or(FlacError::BadMetadata)?;
    i.first_frame = p;
    Ok(i)
}

// MARK: - CRCs

const fn crc8_table() -> [u8; 256] {
    let mut t = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = i as u8;
        let mut k = 0;
        while k < 8 { c = if c & 0x80 != 0 { (c << 1) ^ 0x07 } else { c << 1 }; k += 1; }
        t[i] = c;
        i += 1;
    }
    t
}
const fn crc16_table() -> [u16; 256] {
    let mut t = [0u16; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = (i as u16) << 8;
        let mut k = 0;
        while k < 8 { c = if c & 0x8000 != 0 { (c << 1) ^ 0x8005 } else { c << 1 }; k += 1; }
        t[i] = c;
        i += 1;
    }
    t
}
static CRC8: [u8; 256] = crc8_table();
static CRC16: [u16; 256] = crc16_table();

fn crc8(d: &[u8]) -> u8 { d.iter().fold(0u8, |c, &b| CRC8[(c ^ b) as usize]) }
fn crc16(d: &[u8]) -> u16 { d.iter().fold(0u16, |c, &b| (c << 8) ^ CRC16[(((c >> 8) as u8) ^ b) as usize]) }

// MARK: - frames

#[derive(Clone, Copy, Debug)]
pub struct FrameHeader {
    pub block: u32,
    pub rate: u32,
    pub chan_assign: u32,
    pub channels: u32,
    pub bits: u32,
    /// First sample of the frame (absolute).
    pub first_sample: u64,
    /// Bytes of the header (subframes start here).
    pub len: usize,
}

/// Parse and CRC-check a frame header at `p`.
pub fn frame_header(d: &[u8], p: usize, si: &StreamInfo) -> R<FrameHeader> {
    let h = d.get(p..p + 2).ok_or(FlacError::Truncated)?;
    if h[0] != 0xFF || (h[1] & 0xFE) != 0xF8 { return Err(FlacError::Corrupt); }
    let variable = h[1] & 1 != 0;
    let mut b = Bits::new(d, p + 2);
    let bs_code = b.read(4)?;
    let sr_code = b.read(4)?;
    let chan_assign = b.read(4)?;
    let ss_code = b.read(3)?;
    if b.read(1)? != 0 { return Err(FlacError::Corrupt); }
    // UTF-8-like coded number
    let first = b.read(8)?;
    let (mut num, extra) = match first {
        0x00..=0x7F => (first as u64, 0),
        0xC0..=0xDF => ((first & 0x1F) as u64, 1),
        0xE0..=0xEF => ((first & 0x0F) as u64, 2),
        0xF0..=0xF7 => ((first & 0x07) as u64, 3),
        0xF8..=0xFB => ((first & 0x03) as u64, 4),
        0xFC..=0xFD => ((first & 0x01) as u64, 5),
        0xFE => (0, 6),
        _ => return Err(FlacError::Corrupt),
    };
    for _ in 0..extra {
        let c = b.read(8)?;
        if c & 0xC0 != 0x80 { return Err(FlacError::Corrupt); }
        num = (num << 6) | (c & 0x3F) as u64;
    }
    let block = match bs_code {
        0 => return Err(FlacError::Corrupt),
        1 => 192,
        2..=5 => 576 << (bs_code - 2),
        6 => b.read(8)? + 1,
        7 => b.read(16)? + 1,
        _ => 256 << (bs_code - 8),
    };
    let rate = match sr_code {
        0 => si.sample_rate,
        1 => 88200, 2 => 176400, 3 => 192000, 4 => 8000, 5 => 16000, 6 => 22050, 7 => 24000,
        8 => 32000, 9 => 44100, 10 => 48000, 11 => 96000,
        12 => b.read(8)? * 1000,
        13 => b.read(16)?,
        14 => b.read(16)? * 10,
        _ => return Err(FlacError::Corrupt),
    };
    let bits = match ss_code {
        0 => si.bits, 1 => 8, 2 => 12, 4 => 16, 5 => 20, 6 => 24, 7 => 32,
        _ => return Err(FlacError::Corrupt),
    };
    let channels = match chan_assign { 0..=7 => chan_assign + 1, 8..=10 => 2, _ => return Err(FlacError::Corrupt) };
    let crc_pos = b.byte_pos();
    let crc = *d.get(crc_pos).ok_or(FlacError::Truncated)?;
    if crc8(&d[p..crc_pos]) != crc { return Err(FlacError::Corrupt); }
    // a real frame of this stream (false syncs inside audio data fail these)
    if channels != si.channels || rate != si.sample_rate || bits != si.bits || block > 65535 || (si.max_block > 0 && block > si.max_block) {
        return Err(FlacError::Corrupt);
    }
    let first_sample = if variable { num } else { num.checked_mul(si.max_block.max(1) as u64).ok_or(FlacError::Corrupt)? };
    Ok(FrameHeader { block, rate, chan_assign, channels, bits, first_sample, len: crc_pos + 1 - p })
}

fn residual(b: &mut Bits, block: usize, order: usize, out: &mut [i32]) -> R<()> {
    let method = b.read(2)?;
    if method > 1 { return Err(FlacError::Corrupt); }
    let pbits = if method == 0 { 4 } else { 5 };
    let escape = if method == 0 { 15 } else { 31 };
    let porder = b.read(4)?;
    let parts = 1usize << porder;
    if block % parts != 0 { return Err(FlacError::Corrupt); }
    let per = block / parts;
    if per < order { return Err(FlacError::Corrupt); }
    let mut i = order;
    for part in 0..parts {
        let n = if part == 0 { per - order } else { per };
        let param = b.read(pbits)?;
        let end = i.checked_add(n).ok_or(FlacError::Corrupt)?;
        let dst = out.get_mut(i..end).ok_or(FlacError::Corrupt)?;
        if param == escape {
            let raw = b.read(5)?;
            for v in dst.iter_mut() { *v = b.read_signed(raw)?; }
        } else {
            for v in dst.iter_mut() {
                let q = b.unary()?;
                let r = b.read(param)?;
                let u = (q as u64).checked_shl(param).ok_or(FlacError::Corrupt)? | r as u64;
                if u > u32::MAX as u64 { return Err(FlacError::Corrupt); }
                let u = u as u32;
                *v = ((u >> 1) as i32) ^ -((u & 1) as i32);
            }
        }
        i = end;
    }
    Ok(())
}

fn subframe(b: &mut Bits, block: usize, bits: u32, out: &mut [i32]) -> R<()> {
    if b.read(1)? != 0 { return Err(FlacError::Corrupt); }
    let kind = b.read(6)?;
    let mut wasted = 0u32;
    if b.read(1)? == 1 { wasted = b.unary()? + 1; }
    if wasted >= bits { return Err(FlacError::Corrupt); }
    let bps = bits - wasted;
    let out = out.get_mut(..block).ok_or(FlacError::Corrupt)?;
    match kind {
        0 => {
            let v = b.read_signed(bps)?;
            for x in out.iter_mut() { *x = v; }
        }
        1 => {
            for x in out.iter_mut() { *x = b.read_signed(bps)?; }
        }
        8..=12 => {
            let order = (kind - 8) as usize;
            if order > block { return Err(FlacError::Corrupt); }
            for x in out.iter_mut().take(order) { *x = b.read_signed(bps)?; }
            residual(b, block, order, out)?;
            // fixed predictors, wrapping (FLAC defines them in 32/33-bit integer arithmetic)
            for i in order..block {
                let r = out[i] as i64;
                let p: i64 = match order {
                    0 => 0,
                    1 => out[i - 1] as i64,
                    2 => 2 * out[i - 1] as i64 - out[i - 2] as i64,
                    3 => 3 * out[i - 1] as i64 - 3 * out[i - 2] as i64 + out[i - 3] as i64,
                    _ => 4 * out[i - 1] as i64 - 6 * out[i - 2] as i64 + 4 * out[i - 3] as i64 - out[i - 4] as i64,
                };
                out[i] = (p + r) as i32;
            }
        }
        32..=63 => {
            let order = (kind - 31) as usize;
            if order > block { return Err(FlacError::Corrupt); }
            for x in out.iter_mut().take(order) { *x = b.read_signed(bps)?; }
            let prec = b.read(4)? + 1;
            if prec == 16 { return Err(FlacError::Corrupt); }
            let shift = b.read_signed(5)?;
            if shift < 0 { return Err(FlacError::Unsupported); }
            let mut coef = [0i64; 32];
            for c in coef.iter_mut().take(order) { *c = b.read_signed(prec)? as i64; }
            residual(b, block, order, out)?;
            for i in order..block {
                let mut s: i64 = 0;
                for j in 0..order { s = s.wrapping_add(coef[j].wrapping_mul(out[i - 1 - j] as i64)); }
                out[i] = ((s >> shift) + out[i] as i64) as i32;
            }
        }
        _ => return Err(FlacError::Corrupt),
    }
    if wasted > 0 { for x in out.iter_mut() { *x = x.wrapping_shl(wasted); } }
    Ok(())
}

/// Decode one frame at `p` into `ch0`/`ch1` (scratch, ≥ 65536 each). Returns (header, bytes used).
pub fn decode_frame(d: &[u8], p: usize, si: &StreamInfo, ch0: &mut Vec<i32>, ch1: &mut Vec<i32>, extra: &mut Vec<i32>) -> R<(FrameHeader, usize)> {
    let h = frame_header(d, p, si)?;
    let block = h.block as usize;
    for v in [&mut *ch0, &mut *ch1, &mut *extra] { if v.len() < block { v.resize(block, 0); } }
    let mut b = Bits::new(d, p + h.len);
    for c in 0..h.channels {
        // the side channel carries one extra bit
        let side = match h.chan_assign { 8 => c == 1, 9 => c == 0, 10 => c == 1, _ => false };
        let bits = h.bits + if side { 1 } else { 0 };
        let dst: &mut Vec<i32> = match c { 0 => &mut *ch0, 1 => &mut *ch1, _ => &mut *extra };
        subframe(&mut b, block, bits, dst)?;
    }
    b.align();
    let end = b.byte_pos();
    let crc = d.get(end..end + 2).ok_or(FlacError::Truncated)?;
    if crc16(&d[p..end]) != u16::from_be_bytes([crc[0], crc[1]]) { return Err(FlacError::Corrupt); }
    match h.chan_assign {
        8 => for i in 0..block { ch1[i] = ch0[i].wrapping_sub(ch1[i]); },
        9 => for i in 0..block { ch0[i] = ch0[i].wrapping_add(ch1[i]); },
        10 => for i in 0..block {
            let side = ch1[i] as i64;
            let mid = ((ch0[i] as i64) << 1) | (side & 1);
            ch0[i] = ((mid + side) >> 1) as i32;
            ch1[i] = ((mid - side) >> 1) as i32;
        },
        _ => {}
    }
    Ok((h, end + 2 - p))
}

/// Byte offsets where frames start, near `count` evenly spaced points of the audio data (the
/// first is always the first frame), so `count` threads can decode a part each.
pub fn frame_starts(d: &[u8], si: &StreamInfo, count: usize) -> Vec<usize> {
    let mut out = Vec::new();
    out.push(si.first_frame);
    let body = d.len().saturating_sub(si.first_frame);
    if count <= 1 || body < 1 << 16 { return out; }
    let mut s0: Vec<i32> = Vec::new();
    let mut s1: Vec<i32> = Vec::new();
    let mut s2: Vec<i32> = Vec::new();
    for k in 1..count {
        let mut p = si.first_frame + body / count * k;
        let limit = (p + (1 << 20)).min(d.len().saturating_sub(2));
        while p < limit {
            if d[p] == 0xFF && (d[p + 1] & 0xFE) == 0xF8 {
                // a full decode with both CRCs: no false sync gets through
                if decode_frame(d, p, si, &mut s0, &mut s1, &mut s2).is_ok() {
                    if out.last().map_or(true, |&l| p > l) { out.push(p); }
                    break;
                }
            }
            p += 1;
        }
    }
    out
}

/// Decode frames from byte `start` until byte `stop` (a frame start of the next part, or the end),
/// writing float samples (−1…1) at their absolute positions in `left`/`right` (length = total
/// samples). Mono files fill both. Returns the number of samples written; a damaged frame is
/// skipped by searching for the next valid one (its samples stay silent).
pub fn decode_range(d: &[u8], si: &StreamInfo, start: usize, stop: usize, left: &mut [f32], right: &mut [f32]) -> R<u64> {
    let mut s0: Vec<i32> = Vec::new();
    let mut s1: Vec<i32> = Vec::new();
    let mut s2: Vec<i32> = Vec::new();
    let scale = 1.0f32 / (1u64 << (si.bits - 1)) as f32;
    let total = left.len().min(right.len()) as u64;
    let mut p = start;
    let mut written = 0u64;
    let stop = stop.min(d.len());
    while p + 2 <= stop {
        match decode_frame(d, p, si, &mut s0, &mut s1, &mut s2) {
            Ok((h, used)) => {
                let n = h.block as u64;
                if h.first_sample < total {
                    let a = h.first_sample as usize;
                    let m = (n.min(total - h.first_sample)) as usize;
                    let (l, r) = (&mut left[a..a + m], &mut right[a..a + m]);
                    if si.channels == 1 {
                        for i in 0..m { let v = s0[i] as f32 * scale; l[i] = v; r[i] = v; }
                    } else {
                        for i in 0..m { l[i] = s0[i] as f32 * scale; r[i] = s1[i] as f32 * scale; }
                    }
                    written += m as u64;
                }
                p += used;
            }
            Err(_) => {
                // resynchronise on the next frame that decodes
                p += 1;
                while p + 2 <= stop && !(d[p] == 0xFF && (d[p + 1] & 0xFE) == 0xF8) { p += 1; }
            }
        }
    }
    Ok(written)
}

#[cfg(test)]
mod tests {
    use super::*;
    extern crate std;
    use std::{fs, path::Path};

    /// Decode a whole file in `threads` parts.
    fn decode_all(d: &[u8], threads: usize) -> (StreamInfo, Vec<f32>, Vec<f32>) {
        let si = parse_stream_info(d).unwrap();
        let n = si.total_samples as usize;
        let mut l = alloc::vec![0f32; n];
        let mut r = alloc::vec![0f32; n];
        let starts = frame_starts(d, &si, threads);
        for (i, &s) in starts.iter().enumerate() {
            let stop = starts.get(i + 1).copied().unwrap_or(d.len());
            decode_range(d, &si, s, stop, &mut l, &mut r).unwrap();
        }
        (si, l, r)
    }

    #[test]
    fn matches_reference_decodes() {
        // fixtures written by RustEngine/tests/make_flac.sh: <name>.flac + <name>.s32 (ffmpeg's
        // decode as interleaved int32 in the file's channels, left-justified)
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/flac");
        let Ok(rd) = fs::read_dir(&dir) else { std::eprintln!("no FLAC fixtures, skipped"); return };
        let mut checked = 0;
        for e in rd.flatten() {
            let p = e.path();
            if p.extension().map_or(true, |x| x != "flac") { continue; }
            let d = fs::read(&p).unwrap();
            let refd = fs::read(p.with_extension("s32")).unwrap();
            let refs: Vec<i32> = refd.chunks_exact(4).map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
            for threads in [1usize, 3, 8] {
                let (si, l, r) = decode_all(&d, threads);
                let n = si.total_samples as usize;
                let ch = si.channels as usize;
                assert_eq!(refs.len(), ch * n, "{:?}: sample count", p);
                let full = (1u64 << 31) as f32;
                let mut worst = 0f32;
                for i in 0..n {
                    let (rl, rr) = if ch == 1 { (refs[i], refs[i]) } else { (refs[ch * i], refs[ch * i + 1]) };
                    worst = worst.max((l[i] - rl as f32 / full).abs()).max((r[i] - rr as f32 / full).abs());
                }
                // bit exact up to float rounding (24-bit samples need 24 bits of mantissa)
                assert!(worst < 1e-6, "{:?} with {} threads: max error {}", p, threads, worst);
            }
            checked += 1;
        }
        std::eprintln!("checked {} FLAC files", checked);
    }

    #[test]
    fn hostile_input_never_panics() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/flac");
        let Ok(rd) = fs::read_dir(&dir) else { return };
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut rnd = || { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; seed };
        for e in rd.flatten() {
            let p = e.path();
            if p.extension().map_or(true, |x| x != "flac") { continue; }
            let orig = fs::read(&p).unwrap();
            for round in 0..60 {
                let mut d = orig.clone();
                match round % 3 {
                    0 => { for _ in 0..(1 + rnd() % 64) { let i = (rnd() as usize) % d.len(); d[i] = rnd() as u8; } }
                    1 => { let cut = (rnd() as usize) % d.len(); d.truncate(cut); }
                    _ => { let i = (rnd() as usize) % d.len(); let j = (i + (rnd() as usize % 4096)).min(d.len()); for k in i..j { d[k] = 0xFF; } }
                }
                if let Ok(si) = parse_stream_info(&d) {
                    let n = (si.total_samples as usize).min(1 << 24);
                    let mut l = alloc::vec![0f32; n];
                    let mut r = alloc::vec![0f32; n];
                    let starts = frame_starts(&d, &si, 4);
                    for (i, &s) in starts.iter().enumerate() {
                        let stop = starts.get(i + 1).copied().unwrap_or(d.len());
                        let _ = decode_range(&d, &si, s, stop, &mut l, &mut r);
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod bench {
    extern crate std;
    #[test]
    #[ignore]
    fn decode_speed() {
        let Ok(d) = std::fs::read("/tmp/fishin.flac") else { return };
        let si = super::parse_stream_info(&d).unwrap();
        let n = si.total_samples as usize;
        let mut l = alloc::vec![0f32; n];
        let mut r = alloc::vec![0f32; n];
        let t = std::time::Instant::now();
        for _ in 0..5 { super::decode_range(&d, &si, si.first_frame, d.len(), &mut l, &mut r).unwrap(); }
        let dt = t.elapsed().as_secs_f64() / 5.0;
        std::eprintln!("one thread: {:.1} ms for {:.1} s of audio = {:.0}x real time", dt * 1000.0, n as f64 / si.sample_rate as f64, n as f64 / si.sample_rate as f64 / dt);
        let t = std::time::Instant::now();
        let s = super::frame_starts(&d, &si, 8);
        std::eprintln!("frame_starts(8): {:.2} ms, {} parts", t.elapsed().as_secs_f64() * 1000.0, s.len());
    }
}
