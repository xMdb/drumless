// Drumless live engine (Rust, see RustEngine/src). C interface used by the Swift app.
//
// Usage from one worker thread:
//   int ready = dl_engine_push(e, left, right, n);            // captured audio, any sample rate
//   while (ready) {                                           // a 512-frame model window is waiting
//       run_model(dl_engine_window_input(e), dl_engine_window_mask(e));   // [2][512][1536] floats
//       ready = dl_engine_window_done(e);
//   }
//   n = dl_engine_pull_audio(e, dlL, dlR, drL, drR, max);    // drumless + drums, 44.1 kHz
//   dl_engine_pull_mix_bands / dl_engine_pull_separated       // beat-tracking features
// End of a song: dl_engine_set_end(e, end), then dl_engine_push_silence until emitted >= end.
#ifndef DRUMLESS_ENGINE_H
#define DRUMLESS_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DLEngine DLEngine;

/// center: frames between model windows; lookahead: minimum future frames per prediction;
/// average: predictions averaged per frame. Low latency: 16, 8, 2.
DLEngine *dl_engine_new(double input_rate, int32_t center, int32_t lookahead, int32_t average);
void dl_engine_free(DLEngine *e);

int32_t dl_engine_push(DLEngine *e, const float *left, const float *right, int32_t count);
int32_t dl_engine_push_silence(DLEngine *e, int32_t count);
int32_t dl_engine_window_pending(const DLEngine *e);
const float *dl_engine_window_input(const DLEngine *e);
float *dl_engine_window_mask(DLEngine *e);
int32_t dl_engine_window_floats(void);
int32_t dl_engine_window_done(DLEngine *e);

int32_t dl_engine_pull_audio(DLEngine *e, float *dl_l, float *dl_r, float *dr_l, float *dr_r, int32_t max);
int32_t dl_engine_available_audio(const DLEngine *e);
int32_t dl_engine_pull_mix_bands(DLEngine *e, int64_t *first_frame, float *bands, int32_t max_frames);
int32_t dl_engine_pull_separated(DLEngine *e, int64_t *first_frame, float *drum_bands, float *chroma, int32_t max_frames);

void dl_engine_set_end(DLEngine *e, int64_t end_sample);
void dl_engine_set_strength(const DLEngine *e, float strength);

int64_t dl_engine_emitted(const DLEngine *e);
int64_t dl_engine_stream_samples(const DLEngine *e);
int64_t dl_engine_first_audible(const DLEngine *e);
int64_t dl_engine_frames(const DLEngine *e);
int32_t dl_engine_latency_frames(const DLEngine *e);
int32_t dl_engine_center(const DLEngine *e);
uint64_t dl_engine_mask_count_errors(const DLEngine *e);
const char *dl_engine_version(void);


/* ---- FLAC decoding (from memory; several ranges may be decoded at the same time) ---- */
typedef struct {
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t bits;
    uint32_t max_block;
    uint64_t total_samples;
    uint64_t first_frame;
} DlFlacInfo;

/* 0 ok; -1 not FLAC; -2 bad metadata / unsupported; -3 bad arguments */
int32_t dl_flac_info(const uint8_t *data, size_t len, DlFlacInfo *out);
/* byte offsets of up to `count` frame starts splitting the file into parts; returns how many */
size_t dl_flac_frame_starts(const uint8_t *data, size_t len, size_t count, uint64_t *out, size_t cap);
/* decode frames in bytes [start, stop) into left/right (each `total` samples); samples written or < 0 */
int64_t dl_flac_decode_range(const uint8_t *data, size_t len, uint64_t start, uint64_t stop,
                             float *left, float *right, size_t total);

/* ---- rhythm analysis kernels ---- */
void dl_onset_flux(const float *bands, size_t frames, size_t count, size_t lo, size_t hi, double *out);
void dl_onset_normalize(const double *flux, size_t n, size_t w, double *out);
void dl_autocorrelation(const double *x, size_t n, size_t count, double *out);
size_t dl_beat_track(const double *env, size_t n, double period, double tightness, int64_t *beats, size_t cap, double *local);

#ifdef __cplusplus
}
#endif

#endif
