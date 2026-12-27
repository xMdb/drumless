//! C ABI used by the Swift app (see include/drumless_engine.h).
use alloc::boxed::Box;
use core::slice;

use crate::engine::{Config, Engine};
use crate::spec::{BAND_COUNT, MODEL_BINS, MODEL_FRAMES};

pub struct DLEngine(Engine);

const WINDOW_FLOATS: usize = 2 * MODEL_FRAMES * MODEL_BINS;

#[no_mangle]
pub extern "C" fn dl_engine_new(input_rate: f64, center: i32, lookahead: i32, average: i32) -> *mut DLEngine {
    let cfg = Config {
        input_rate,
        center: center.max(1) as usize,
        lookahead: lookahead.max(0) as usize,
        average: average.max(1) as usize,
    };
    Box::into_raw(Box::new(DLEngine(Engine::new(cfg))))
}

/// # Safety
/// `e` must come from `dl_engine_new` and not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_free(e: *mut DLEngine) {
    if !e.is_null() { drop(Box::from_raw(e)); }
}

unsafe fn eng<'a>(e: *mut DLEngine) -> Option<&'a mut Engine> { e.as_mut().map(|x| &mut x.0) }
unsafe fn eng_ref<'a>(e: *const DLEngine) -> Option<&'a Engine> { e.as_ref().map(|x| &x.0) }

/// # Safety
/// `left`/`right` must point to `count` floats.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_push(e: *mut DLEngine, left: *const f32, right: *const f32, count: i32) -> i32 {
    let Some(e) = eng(e) else { return 0 };
    if left.is_null() || right.is_null() || count <= 0 { return e.window_pending() as i32; }
    let n = count as usize;
    e.push(slice::from_raw_parts(left, n), slice::from_raw_parts(right, n)) as i32
}

#[no_mangle]
pub unsafe extern "C" fn dl_engine_push_silence(e: *mut DLEngine, count: i32) -> i32 {
    let Some(e) = eng(e) else { return 0 };
    e.push_silence(count.max(0) as usize) as i32
}

#[no_mangle]
pub unsafe extern "C" fn dl_engine_window_pending(e: *const DLEngine) -> i32 {
    eng_ref(e).map(|e| e.window_pending() as i32).unwrap_or(0)
}

/// Magnitudes of the pending window, [2][512][1536] floats (valid until `dl_engine_window_done`).
#[no_mangle]
pub unsafe extern "C" fn dl_engine_window_input(e: *const DLEngine) -> *const f32 {
    eng_ref(e).map(|e| e.window_input().as_ptr()).unwrap_or(core::ptr::null())
}

/// Where the host writes the drum mask for the pending window, [2][512][1536] floats.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_window_mask(e: *mut DLEngine) -> *mut f32 {
    eng(e).map(|e| e.window_mask().as_mut_ptr()).unwrap_or(core::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn dl_engine_window_floats() -> i32 { WINDOW_FLOATS as i32 }

#[no_mangle]
pub unsafe extern "C" fn dl_engine_window_done(e: *mut DLEngine) -> i32 {
    eng(e).map(|e| e.window_done() as i32).unwrap_or(0)
}

/// Copies up to `max` samples of drumless (dl) and drums (dr) audio. Returns the count.
/// # Safety
/// All four pointers must hold `max` floats.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_pull_audio(e: *mut DLEngine, dl_l: *mut f32, dl_r: *mut f32, dr_l: *mut f32, dr_r: *mut f32, max: i32) -> i32 {
    let Some(e) = eng(e) else { return 0 };
    if max <= 0 || dl_l.is_null() || dl_r.is_null() || dr_l.is_null() || dr_r.is_null() { return 0; }
    let n = max as usize;
    e.pull_audio(slice::from_raw_parts_mut(dl_l, n), slice::from_raw_parts_mut(dl_r, n),
                 slice::from_raw_parts_mut(dr_l, n), slice::from_raw_parts_mut(dr_r, n)) as i32
}

#[no_mangle]
pub unsafe extern "C" fn dl_engine_available_audio(e: *const DLEngine) -> i32 {
    eng_ref(e).map(|e| e.available_audio().min(i32::MAX as usize) as i32).unwrap_or(0)
}

/// Mix band energies (48 per frame) of produced frames. Returns frames copied; `first_frame`
/// receives the index of the first one.
/// # Safety
/// `bands` must hold `max_frames * 48` floats.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_pull_mix_bands(e: *mut DLEngine, first_frame: *mut i64, bands: *mut f32, max_frames: i32) -> i32 {
    let Some(e) = eng(e) else { return 0 };
    if bands.is_null() || max_frames <= 0 { return 0; }
    let (first, n) = e.pull_mix_bands(slice::from_raw_parts_mut(bands, max_frames as usize * BAND_COUNT));
    if !first_frame.is_null() { *first_frame = first; }
    n as i32
}

/// Drum band energies (48 per frame) and drumless chroma (12 per frame) of synthesised frames.
/// # Safety
/// `drum_bands` must hold `max_frames * 48` floats and `chroma` `max_frames * 12`.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_pull_separated(e: *mut DLEngine, first_frame: *mut i64, drum_bands: *mut f32, chroma: *mut f32, max_frames: i32) -> i32 {
    let Some(e) = eng(e) else { return 0 };
    if drum_bands.is_null() || chroma.is_null() || max_frames <= 0 { return 0; }
    let m = max_frames as usize;
    let (first, n) = e.pull_separated(slice::from_raw_parts_mut(drum_bands, m * BAND_COUNT), slice::from_raw_parts_mut(chroma, m * 12));
    if !first_frame.is_null() { *first_frame = first; }
    n as i32
}

#[no_mangle]
pub unsafe extern "C" fn dl_engine_set_end(e: *mut DLEngine, end_sample: i64) {
    if let Some(e) = eng(e) { e.set_end(end_sample) }
}

/// Thread-safe: may be called from any thread while the engine runs.
#[no_mangle]
pub unsafe extern "C" fn dl_engine_set_strength(e: *const DLEngine, strength: f32) {
    if let Some(e) = eng_ref(e) { e.set_strength(strength) }
}

#[no_mangle]
pub unsafe extern "C" fn dl_engine_emitted(e: *const DLEngine) -> i64 { eng_ref(e).map(|e| e.emitted()).unwrap_or(0) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_stream_samples(e: *const DLEngine) -> i64 { eng_ref(e).map(|e| e.stream_samples()).unwrap_or(0) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_first_audible(e: *const DLEngine) -> i64 { eng_ref(e).map(|e| e.first_audible()).unwrap_or(-1) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_frames(e: *const DLEngine) -> i64 { eng_ref(e).map(|e| e.frames()).unwrap_or(0) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_latency_frames(e: *const DLEngine) -> i32 { eng_ref(e).map(|e| e.config().latency_frames() as i32).unwrap_or(0) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_center(e: *const DLEngine) -> i32 { eng_ref(e).map(|e| e.config().center as i32).unwrap_or(0) }
#[no_mangle]
pub unsafe extern "C" fn dl_engine_mask_count_errors(e: *const DLEngine) -> u64 { eng_ref(e).map(|e| e.mask_count_errors).unwrap_or(0) }

#[no_mangle]
pub extern "C" fn dl_engine_version() -> *const u8 { b"drumless-engine 1.0.0\0".as_ptr() }

// MARK: - FLAC

/// Stream properties of a FLAC file in memory.
#[repr(C)]
pub struct DlFlacInfo {
    pub sample_rate: u32,
    pub channels: u32,
    pub bits: u32,
    pub max_block: u32,
    pub total_samples: u64,
    pub first_frame: u64,
}

fn flac_bytes<'a>(data: *const u8, len: usize) -> Option<&'a [u8]> {
    if data.is_null() || len == 0 || len > isize::MAX as usize { return None; }
    Some(unsafe { core::slice::from_raw_parts(data, len) })
}

/// 0 on success; -1 not FLAC, -2 bad metadata / unsupported, -3 bad arguments.
#[no_mangle]
pub extern "C" fn dl_flac_info(data: *const u8, len: usize, out: *mut DlFlacInfo) -> i32 {
    let Some(d) = flac_bytes(data, len) else { return -3 };
    if out.is_null() { return -3; }
    match crate::flac::parse_stream_info(d) {
        Ok(si) => {
            unsafe {
                *out = DlFlacInfo { sample_rate: si.sample_rate, channels: si.channels, bits: si.bits, max_block: si.max_block,
                                    total_samples: si.total_samples, first_frame: si.first_frame as u64 };
            }
            0
        }
        Err(crate::flac::FlacError::NotFlac) => -1,
        Err(_) => -2,
    }
}

/// Byte offsets of up to `count` frame starts that split the file into parts for parallel
/// decoding. Returns how many were written to `out` (capacity `cap`).
#[no_mangle]
pub extern "C" fn dl_flac_frame_starts(data: *const u8, len: usize, count: usize, out: *mut u64, cap: usize) -> usize {
    let Some(d) = flac_bytes(data, len) else { return 0 };
    if out.is_null() || cap == 0 { return 0; }
    let Ok(si) = crate::flac::parse_stream_info(d) else { return 0 };
    let s = crate::flac::frame_starts(d, &si, count.clamp(1, 256));
    let n = s.len().min(cap);
    for (i, &v) in s.iter().take(n).enumerate() { unsafe { *out.add(i) = v as u64; } }
    n
}

/// Decode the frames in bytes [start, stop) into `left`/`right` (each `total` samples long, the
/// file's total sample count), at their absolute positions. Returns samples written, or < 0.
/// Several calls on disjoint ranges may run at the same time.
#[no_mangle]
pub extern "C" fn dl_flac_decode_range(data: *const u8, len: usize, start: u64, stop: u64,
                                       left: *mut f32, right: *mut f32, total: usize) -> i64 {
    let Some(d) = flac_bytes(data, len) else { return -3 };
    if left.is_null() || right.is_null() || total == 0 || total > (1usize << 34) { return -3; }
    let Ok(si) = crate::flac::parse_stream_info(d) else { return -2 };
    if si.total_samples as usize != total { return -3; }
    let l = unsafe { core::slice::from_raw_parts_mut(left, total) };
    let r = unsafe { core::slice::from_raw_parts_mut(right, total) };
    match crate::flac::decode_range(d, &si, (start as usize).max(si.first_frame), stop as usize, l, r) {
        Ok(n) => n as i64,
        Err(_) => -4,
    }
}

// MARK: - rhythm analysis kernels

/// Spectral flux of bands [lo, hi) of a frames × count matrix into `out` (frames values).
#[no_mangle]
pub extern "C" fn dl_onset_flux(bands: *const f32, frames: usize, count: usize, lo: usize, hi: usize, out: *mut f64) {
    if bands.is_null() || out.is_null() || frames == 0 || count == 0 || frames > (1 << 28) / count.max(1) { return; }
    let b = unsafe { core::slice::from_raw_parts(bands, frames * count) };
    let o = unsafe { core::slice::from_raw_parts_mut(out, frames) };
    crate::rhythm::flux(b, frames, count, lo, hi, o);
}

/// Moving-average high-pass (window `w` frames), half-wave rectification, unit variance.
#[no_mangle]
pub extern "C" fn dl_onset_normalize(flux: *const f64, n: usize, w: usize, out: *mut f64) {
    if flux.is_null() || out.is_null() || n == 0 || n > 1 << 28 { return; }
    let f = unsafe { core::slice::from_raw_parts(flux, n) };
    let o = unsafe { core::slice::from_raw_parts_mut(out, n) };
    crate::rhythm::normalize(f, w.max(1), o);
}

/// Unbiased autocorrelation of `x` (n values), lags 0 ..< count.
#[no_mangle]
pub extern "C" fn dl_autocorrelation(x: *const f64, n: usize, count: usize, out: *mut f64) {
    if x.is_null() || out.is_null() || n == 0 || n > 1 << 28 { return; }
    let xs = unsafe { core::slice::from_raw_parts(x, n) };
    let o = unsafe { core::slice::from_raw_parts_mut(out, count.min(n)) };
    crate::rhythm::autocorrelation(xs, o);
}

/// Dynamic-programming beat tracking. Writes up to `cap` beat frames to `beats`, the local score
/// (n values) to `local`; returns the number of beats (may exceed `cap`: call again with more room).
#[no_mangle]
pub extern "C" fn dl_beat_track(env: *const f64, n: usize, period: f64, tightness: f64,
                                beats: *mut i64, cap: usize, local: *mut f64) -> usize {
    if env.is_null() || local.is_null() || n == 0 || n > 1 << 28 { return 0; }
    let e = unsafe { core::slice::from_raw_parts(env, n) };
    let l = unsafe { core::slice::from_raw_parts_mut(local, n) };
    let b = crate::rhythm::track(e, period, tightness, l);
    if !beats.is_null() { for (i, &v) in b.iter().take(cap).enumerate() { unsafe { *beats.add(i) = v as i64; } } }
    b.len()
}
