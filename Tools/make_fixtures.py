"""Generate reference fixtures for the Swift CoreTests:
  - input audio, the network masks per window (so Swift can replay the model),
  - expected drumless output, rhythm features, and beat analysis (bit-for-bit spec of the Swift code)."""
import os, sys, json, numpy as np, subprocess
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import pipeline as P, beats as B, port

OUT = sys.argv[1] if len(sys.argv) > 1 else "fixtures"
SRC = sys.argv[2] if len(sys.argv) > 2 else "librosa/data/audio/Kevin_MacLeod_-_Vibe_Ace.hq.ogg"
DUR = float(sys.argv[3]) if len(sys.argv) > 3 else 30.0
os.makedirs(OUT, exist_ok=True)
SR, F, T, MB, NB = 44100, 1536, 512, 1536, 2049
L, C = 64, 384

raw = subprocess.run(["ffmpeg", "-loglevel", "error", "-i", SRC, "-t", str(DUR), "-ar", "44100", "-ac", "2", "-f", "f32le", "-"],
                     capture_output=True, check=True).stdout
wav = np.frombuffer(raw, np.float32).reshape(-1, 2).copy()
n = len(wav)
wav.astype(np.float32).tofile(f"{OUT}/input.f32")
w64 = wav.astype(np.float64)
S = np.stack([P.stft(w64[:, c]) for c in range(2)], -1)   # [nf, NB, 2]
nf = S.shape[0]
assert nf == -(-(n + 4096) // 1024)
mag = np.abs(S[:, :MB, :]).astype(np.float32)

nets = port.load_nets()
masks = np.zeros((nf, MB, 2), np.float32)
win_masks = []
for c0 in range(0, nf, C):
    s = c0 - L
    seg = np.zeros((T, MB, 2), np.float32)
    a, b = max(s, 0), min(s + T, nf)
    seg[a - s:b - s] = mag[a:b]
    lg = np.stack([port.unet_logits(seg[None], nets[k])[0] for k in range(4)]).astype(np.float64)
    z = -2 * np.logaddexp(0, -lg); z -= z.max(0, keepdims=True); e = np.exp(z)
    m = (e[1] / e.sum(0)).astype(np.float32)            # [T, MB, 2]
    win_masks.append(np.ascontiguousarray(m.transpose(2, 0, 1)))   # [2, T, MB] as the Core ML model emits
    ln = min(C, nf - c0)
    masks[c0:c0 + ln] = m[L:L + ln]
np.stack(win_masks).astype(np.float32).tofile(f"{OUT}/window_masks.f32")

full = np.zeros((nf, NB, 2), np.float64)
full[:, :MB] = masks
full[:, MB:] = masks[:, MB - 256:MB].mean(1, keepdims=True)
G = S * (1 - full)
drumless = np.stack([P.istft(G[:, :, c], n) for c in range(2)], -1).astype(np.float32)
drumless.tofile(f"{OUT}/drumless.f32")

# rhythm features (mono = mean of channel spectra)
Xm = S.mean(-1); Gm = G.mean(-1); Dm = Xm - Gm
def bands(power):
    out = np.zeros((power.shape[0], len(B.EDGES)))
    for j, (a, b) in enumerate(B.EDGES): out[:, j] = power[:, a:b].mean(1)
    return np.log1p(out * 0.1)
mixb = bands(np.abs(Xm) ** 2).astype(np.float32)
drb = bands(np.abs(Dm) ** 2).astype(np.float32)
binhz = SR / 4096
chroma = np.zeros((nf, 12))
gmag = np.abs(Gm)
for k in range(1, NB):
    f = k * binhz
    if f < 60 or f > 5000: continue
    midi = 69 + 12 * np.log2(f / 440.0)
    pc = int(np.floor(midi + 0.5)) % 12
    chroma[:, pc] += gmag[:, k]
s = chroma.sum(1, keepdims=True); chroma = np.where(s > 1e-9, chroma / np.maximum(s, 1e-30), chroma)
mixb.tofile(f"{OUT}/mix_bands.f32"); drb.tofile(f"{OUT}/drum_bands.f32"); chroma.astype(np.float32).tofile(f"{OUT}/chroma.f32")

# ---- beat analysis, exact Swift spec ----
def flux_norm(b):
    d = np.diff(b.astype(np.float64), axis=0, prepend=b[:1].astype(np.float64))
    flux = np.maximum(d, 0).sum(1); flux[0] = 0
    w = int(np.floor(0.5 * SR / 1024 + 0.5)) | 1; r = w // 2
    pad = np.pad(flux, r, mode="edge"); ps = np.concatenate([[0], np.cumsum(pad)])
    ma = (ps[w:w + len(flux)] - ps[:len(flux)]) / w
    env = np.maximum(flux - ma, 0); sd = env.std()
    return env / sd if sd > 0 else env
env = flux_norm(mixb) + flux_norm(drb)

def tempo_spec(env):
    n = len(env)
    g = np.exp(-0.5 * (np.arange(-5, 6) / 1.5) ** 2); g /= g.sum()
    xs = np.convolve(env, g, mode="same"); xs = xs - xs.mean()
    lag_of = lambda bpm: 60.0 * SR / 1024 / bpm
    max_lag = int(np.ceil(lag_of(50))) + 2; min_lag = int(np.floor(lag_of(220)))
    upper = min(max_lag, n - 1); acl = min(n, 2 * upper + 2)
    ac = np.array([np.dot(xs[:n - l], xs[l:]) / (n - l) for l in range(acl)])
    sc = []; lags = list(range(min_lag, upper))
    for l in lags:
        l2 = min(2 * l, n - 2)
        s = ac[min(l, acl - 1)] + 0.5 * ac[min(l2, acl - 1)]
        bpm = 60.0 * SR / 1024 / l
        prior = np.exp(-0.5 * ((np.log2(bpm) - np.log2(120)) / 1.0) ** 2)
        sc.append(max(s, 0) * prior)
    sc = np.array(sc); k = int(np.argmax(sc)); off = 0.0
    if 0 < k < len(sc) - 1:
        a, b, c = sc[k - 1], sc[k], sc[k + 1]; den = a - 2 * b + c
        if den != 0: off = float(np.clip(0.5 * (a - c) / den, -0.5, 0.5))
    lag = lags[k] + off
    return 60.0 * SR / 1024 / lag, lag

def track_spec(env, period, tightness=100.0):
    n = len(env); R = int(np.floor(period + 0.5))
    kk = np.arange(-R, R + 1); w = np.exp(-0.5 * (kk * 32.0 / period) ** 2)
    local = np.zeros(n)
    for i in range(n):
        lo, hi = max(-R, -i), min(R, n - 1 - i)
        local[i] = np.dot(env[i + lo:i + hi + 1], w[lo + R:hi + R + 1])
    lo = int(np.floor(-2 * period + 0.5)); hi = int(np.floor(-period / 2 + 0.5))
    offs = np.arange(lo, hi + 1); tx = -tightness * np.log(-offs / period) ** 2
    cum = local.copy(); back = -np.ones(n, int); first = True; th = 0.01 * local.max()
    for i in range(n):
        best = -np.inf; arg = -1
        for o, t in zip(offs, tx):
            j = i + o
            if j < 0: continue
            v = cum[j] + t
            if v > best: best, arg = v, j
        if arg >= 0 and not (first and local[i] < th):
            cum[i] = local[i] + best; back[i] = arg
        else:
            cum[i] = local[i]; back[i] = -1
        if first and local[i] >= th: first = False
    lm = [i for i in range(1, n - 1) if cum[i] >= cum[i - 1] and cum[i] >= cum[i + 1]] or [n - 1]
    med = float(np.median(cum[lm]))
    cand = [i for i in lm if cum[i] >= 0.5 * med]
    tail = cand[-1] if cand else int(np.argmax(cum))
    beats = [tail]
    while back[beats[-1]] >= 0: beats.append(back[beats[-1]])
    beats = beats[::-1]
    if len(beats) > 2:
        v = local[beats]; kern = [0, 0.5, 1, 0.5, 0]
        sm = np.array([sum(v[i + m] * kern[m + 2] for m in range(-2, 3) if 0 <= i + m < len(v)) for i in range(len(v))])
        t = 0.5 * np.sqrt(np.mean(sm ** 2)); a = 0
        while a < len(sm) and sm[a] <= t: a += 1
        b = len(sm) - 1
        while b > a and sm[b] <= t: b -= 1
        beats = beats[a:b + 1]
    return beats

bpm, lag = tempo_spec(env)
bts = track_spec(env, lag)
ref = B.refine_beat_times(env, np.array(bts))
times = (ref * 1024 - 2048) / SR + 0.010
t0, Pd = B.robust_grid(times)
json.dump({"samples": n, "frames": nf, "acf_bpm": bpm, "lag": lag, "beat_frames": [int(b) for b in bts],
           "beat_times": [float(t) for t in times], "grid_bpm": 60 / Pd, "grid_origin": t0,
           "windows": len(win_masks)}, open(f"{OUT}/expected.json", "w"), indent=1)
print(f"fixtures: {n} samples, {nf} frames, {len(win_masks)} windows, tempo {bpm:.2f} (grid {60/Pd:.2f}), {len(bts)} beats")
