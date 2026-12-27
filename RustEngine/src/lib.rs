//! Drumless live engine: the real-time signal path of live mode.
//!
//! Captured audio (any sample rate) -> band-limited resampling to 44.1 kHz -> STFT (4096 / 1024,
//! periodic Hann, 4096 zeros prepended like Spleeter) -> 512-frame magnitude windows for the
//! drum-mask network (run by the host with Core ML) -> per-frame averaging of the masks predicted
//! by overlapping windows -> masking -> inverse STFT overlap-add -> drumless and drums stems.
//! Beat-tracking features (mix band energies, drum band energies, chroma) are produced on the way.
//!
//! The crate is `no_std` + `alloc` so it can be cross-compiled for macOS without the Apple SDK; it
//! only needs `malloc`, `free`, `posix_memalign`, `abort` and a few libm functions at link time.
#![cfg_attr(not(test), no_std)]

extern crate alloc;

pub mod bands;
pub mod engine;
pub mod ffi;
pub mod flac;
pub mod rhythm;
pub mod fft;
pub mod m;
pub mod resampler;
mod rt;

pub use engine::{Config, Engine};

/// Signal constants shared with the Swift side (DrumlessCore `Spec`).
pub mod spec {
    pub const SAMPLE_RATE: f64 = 44_100.0;
    pub const N_FFT: usize = 4096;
    pub const HOP: usize = 1024;
    pub const BINS: usize = N_FFT / 2 + 1;
    pub const MODEL_BINS: usize = 1536;
    pub const MODEL_FRAMES: usize = 512;
    pub const EXTENSION_BINS: usize = 256;
    pub const OLA_SCALE: f32 = 2.0 / 3.0;
    pub const BAND_COUNT: usize = 48;
}
