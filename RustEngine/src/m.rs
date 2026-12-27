//! The few libm functions the engine needs (core has no transcendental functions).
mod c {
    extern "C" {
        pub fn sin(x: f64) -> f64;
        pub fn cos(x: f64) -> f64;
        pub fn log2(x: f64) -> f64;
        pub fn pow(x: f64, y: f64) -> f64;
        pub fn round(x: f64) -> f64;
        pub fn floor(x: f64) -> f64;
        pub fn exp(x: f64) -> f64;
        pub fn log(x: f64) -> f64;
        pub fn sqrt(x: f64) -> f64;
        pub fn sqrtf(x: f32) -> f32;
        pub fn log1pf(x: f32) -> f32;
        pub fn powf(x: f32, y: f32) -> f32;
    }
}
#[inline] pub fn sin(x: f64) -> f64 { unsafe { c::sin(x) } }
#[inline] pub fn cos(x: f64) -> f64 { unsafe { c::cos(x) } }
#[inline] pub fn log2(x: f64) -> f64 { unsafe { c::log2(x) } }
#[inline] pub fn pow(x: f64, y: f64) -> f64 { unsafe { c::pow(x, y) } }
/// Rounds half away from zero (like Swift's `.toNearestOrAwayFromZero`).
#[inline] pub fn round(x: f64) -> f64 { unsafe { c::round(x) } }
#[inline] pub fn floor(x: f64) -> f64 { unsafe { c::floor(x) } }
#[inline] pub fn exp(x: f64) -> f64 { unsafe { c::exp(x) } }
#[inline] pub fn log(x: f64) -> f64 { unsafe { c::log(x) } }
#[inline] pub fn sqrt(x: f64) -> f64 { unsafe { c::sqrt(x) } }
#[inline] pub fn sqrtf(x: f32) -> f32 { unsafe { c::sqrtf(x) } }
#[inline] pub fn log1pf(x: f32) -> f32 { unsafe { c::log1pf(x) } }
#[inline] pub fn powf(x: f32, y: f32) -> f32 { unsafe { c::powf(x, y) } }
