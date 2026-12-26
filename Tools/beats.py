"""Reference tempo / beat / downbeat analysis (ported 1:1 to Swift in BeatTracker.swift).
Inputs are the same STFT frames the separator produces (n_fft 4096, hop 1024 @ 44.1 kHz)."""
import numpy as np

SR = 44100
HOP = 1024
FPS = SR / HOP            # 43.066 frames/s
NB = 2049

def band_edges(n_bands=48, fmin=30.0, fmax=16000.0):
    f = np.geomspace(fmin, fmax, n_bands + 1)
    bins = np.round(f / (SR / 4096)).astype(int)
    bins = np.clip(bins, 1, NB - 1)
    edges = []
    for i in range(n_bands):
        a, b = bins[i], max(bins[i + 1], bins[i] + 1)
        edges.append((a, b))
    return edges

EDGES = band_edges()

def band_energies(mag):
    """mag [frames, NB] (mono magnitude) -> [frames, n_bands] log-compressed band energy."""
    out = np.zeros((mag.shape[0], len(EDGES)))
    p = mag.astype(np.float64) ** 2
    for j, (a, b) in enumerate(EDGES):
        out[:, j] = p[:, a:b].mean(axis=1)
    return np.log1p(out * 1e-1)   # ~ dB-like compression; scale chosen for 4096-pt FFT magnitudes

def onset_envelope(bands):
    """Spectral flux: sum of positive band increments (lag 1), then local-mean removal."""
    d = np.diff(bands, axis=0, prepend=bands[:1])
    flux = np.maximum(d, 0).sum(axis=1)
    # subtract a ~0.5 s moving average (high-pass), keep positive part
    w = int(round(0.5 * FPS)) | 1
    k = np.ones(w) / w
    ma = np.convolve(np.pad(flux, w // 2, mode="edge"), k, mode="valid")
    env = np.maximum(flux - ma, 0)
    s = env.std()
    return env / s if s > 0 else env

def bpm_to_lag(bpm): return 60.0 * FPS / bpm
def lag_to_bpm(lag): return 60.0 * FPS / lag

def tempo_estimate(env, start_bpm=120.0, std_oct=1.0, min_bpm=50.0, max_bpm=220.0):
    """Global tempo from the onset autocorrelation with a log-normal prior (as librosa)."""
    n = len(env)
    # Gaussian smoothing (sigma 1.5 frames) so periodicities that are not integer frame lags
    # are not split across two autocorrelation bins.
    g = np.exp(-0.5 * (np.arange(-5, 6) / 1.5) ** 2); g /= g.sum()
    xs = np.convolve(env, g, mode="same")
    x = xs - xs.mean()
    nfft = 1
    while nfft < 2 * n: nfft *= 2
    X = np.fft.rfft(x, nfft)
    ac = np.fft.irfft(np.abs(X) ** 2, nfft)[:n]
    ac /= (n - np.arange(n))            # unbiased
    max_lag = int(np.ceil(bpm_to_lag(min_bpm))) + 2
    min_lag = int(np.floor(bpm_to_lag(max_bpm)))
    lags = np.arange(min_lag, min(max_lag, n - 1))
    # harmonic enhancement: add half-weight of 2x lag (rewards consistent metrical levels)
    def acv(l):
        l = np.asarray(l, float)
        i = np.floor(l).astype(int); fr = l - i
        i2 = np.minimum(i + 1, n - 1)
        return ac[i] * (1 - fr) + ac[i2] * fr
    score = acv(lags) + 0.5 * acv(np.minimum(2 * lags, n - 2))
    bpms = lag_to_bpm(lags)
    prior = np.exp(-0.5 * ((np.log2(bpms) - np.log2(start_bpm)) / std_oct) ** 2)
    sc = np.maximum(score, 0) * prior
    k = int(np.argmax(sc))
    # parabolic refinement of the lag
    if 0 < k < len(sc) - 1:
        a, b, c = sc[k - 1], sc[k], sc[k + 1]
        den = a - 2 * b + c
        off = 0.5 * (a - c) / den if den != 0 else 0.0
        off = float(np.clip(off, -0.5, 0.5))
    else:
        off = 0.0
    lag = lags[k] + off
    return lag_to_bpm(lag), lag

def track_beats(env, period, tightness=100.0):
    """Ellis 2007 dynamic-programming beat tracker. period in frames. Returns beat frame indices."""
    n = len(env)
    # smooth onset with a gaussian window of width period/32 (librosa does similar local-score)
    win = np.exp(-0.5 * (np.arange(-period, period + 1) * 32.0 / period) ** 2)
    local = np.convolve(env, win, mode="same")
    backlink = -np.ones(n, dtype=int)
    cum = local.copy()
    lo = int(np.round(-2 * period)); hi = int(np.round(-period / 2))
    window = np.arange(lo, hi + 1)          # negative offsets
    txwt = -tightness * (np.log(-window / period)) ** 2
    first = True
    thresh = 0.01 * local.max()
    for i in range(n):
        best = -np.inf; arg = -1
        for w, wt in zip(window, txwt):
            j = i + w
            if j < 0: continue
            v = cum[j] + wt
            if v > best: best, arg = v, j
        if arg >= 0 and not (first and local[i] < thresh):
            cum[i] = local[i] + best
            backlink[i] = arg
        else:
            cum[i] = local[i]
            backlink[i] = -1
        if first and local[i] >= thresh:
            first = False
    # pick last beat: local maxima of cum in the final period that exceed half the median of local maxima
    lm = np.array([i for i in range(1, n - 1) if cum[i] >= cum[i - 1] and cum[i] >= cum[i + 1]] or [n - 1])
    med = np.median(cum[lm])
    cand = [i for i in lm if cum[i] >= 0.5 * med]
    tail = int(cand[-1]) if cand else int(np.argmax(cum))
    beats = [tail]
    while backlink[beats[-1]] >= 0:
        beats.append(backlink[beats[-1]])
    beats = np.array(beats[::-1])
    # trim weak leading/trailing beats (onset below half RMS of beat onsets)
    if len(beats) > 2:
        sm = np.convolve(local[beats], np.hanning(5), mode="same")
        th = 0.5 * np.sqrt(np.mean(sm ** 2))
        a = 0
        while a < len(beats) and sm[a] <= th: a += 1
        b = len(beats) - 1
        while b > a and sm[b] <= th: b -= 1
        beats = beats[a:b + 1]
    return beats, local

def refine_beat_times(env, beats, radius=2):
    """Sub-frame beat time via parabolic interpolation of the smoothed onset peak near each beat."""
    out = []
    n = len(env)
    for b in beats:
        a0, a1 = max(1, b - radius), min(n - 2, b + radius)
        k = a0 + int(np.argmax(env[a0:a1 + 1]))
        y0, y1, y2 = env[k - 1], env[k], env[k + 1]
        den = y0 - 2 * y1 + y2
        off = 0.5 * (y0 - y2) / den if den < 0 else 0.0
        out.append(k + float(np.clip(off, -0.5, 0.5)))
    return np.array(out)

def fit_grid(times):
    """Least-squares straight line t_k = t0 + k*P through beat times (seconds) -> (t0, P)."""
    k = np.arange(len(times))
    A = np.stack([np.ones_like(k), k], 1).astype(float)
    sol, *_ = np.linalg.lstsq(A, times, rcond=None)
    return float(sol[0]), float(sol[1])

def robust_grid(times, iters=3):
    """Fit, drop outliers (> 15% of period), refit. Uses beat indices from rounding to the grid."""
    t0, P = fit_grid(times)
    for _ in range(iters):
        k = np.round((times - t0) / P)
        res = times - (t0 + k * P)
        keep = np.abs(res) < 0.15 * P
        if keep.sum() < 4: break
        A = np.stack([np.ones(keep.sum()), k[keep]], 1)
        sol, *_ = np.linalg.lstsq(A, times[keep], rcond=None)
        t0, P = float(sol[0]), float(sol[1])
    return t0, P

if __name__ == "__main__":
    import sys, subprocess, pipeline as Pp
    import librosa
    AUD = "librosa/data/audio/"
    files = ["Kevin_MacLeod_-_Vibe_Ace.hq.ogg", "admiralbob77_-_Choice_-_Drum-bass.hq.ogg",
             "442789__lena-orsa__happy-music-pistachio-ice-cream-ragtime.hq.ogg", "Karissa_Hobbs_-_Lets_Go_Fishin.hq.ogg",
             "147793__setuniman__sweet-waltz-0i-22mi.hq.ogg", "Kevin_MacLeod_-_P_I_Tchaikovsky_Dance_of_the_Sugar_Plum_Fairy.hq.ogg"]
    for f in files:
        raw = subprocess.run(["ffmpeg", "-loglevel", "error", "-i", AUD + f, "-ar", "44100", "-ac", "2", "-f", "f32le", "-"],
                             capture_output=True, check=True).stdout
        w = np.frombuffer(raw, np.float32).reshape(-1, 2).astype(np.float64)
        mono = w.mean(1)
        S = Pp.stft(mono)
        env = onset_envelope(band_energies(np.abs(S)))
        bpm, lag = tempo_estimate(env)
        beats, local = track_beats(env, lag)
        bt = (refine_beat_times(env, beats) - 2) / FPS + 0.010   # frame i centred at (i*HOP - N_FFT/2)/SR; +10 ms flux lead
        t0, P = robust_grid(bt)
        y = librosa.resample(mono.astype(np.float32), orig_sr=44100, target_sr=22050)
        lt, lb = librosa.beat.beat_track(y=y, sr=22050, units="time")
        lt = float(np.atleast_1d(lt)[0])
        # agreement: fraction of our beats within 70 ms of a librosa beat
        agree = np.mean([np.min(np.abs(lb - t)) < 0.07 for t in bt]) if len(lb) else 0
        print(f"{f[:40]:40s} ours {bpm:6.1f} grid {60/P:6.2f} BPM  beats {len(bt):4d}  librosa {lt:6.1f} ({len(lb)} beats)  agree {agree:.2f}")
