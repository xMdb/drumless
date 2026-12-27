"""Does Wiener filtering improve drum removal? A mix with a known answer: drums separated from a
real funk recording + a real piano piece without drums. SDR of the drumless estimate vs the piano."""
import numpy as np, norbert
import os
CORPUS = os.environ.get("CORPUS", "corpus")  # the live bench song folder (see livebench/README.md)
from port import load_nets, unet_logits
from pipeline import stft, istft
nets = load_nets()
sr = 44100
def load(p, start, secs):
    x = np.fromfile(p, dtype=np.float32).reshape(-1, 2).astype(np.float64)
    a = int(start * sr)
    return x[a:a + int(secs * sr)]
def stems(x):
    S = np.stack([stft(x[:, c]) for c in range(2)], axis=-1)       # [T, NB, 2]
    T = S.shape[0]
    assert T >= 512, T
    T = 512
    mag = np.abs(S)[:, :1024, :].astype(np.float32)
    w = np.zeros((512, 1024, 2), np.float32); w[:min(512, T)] = mag[:512]
    est = []
    for k in range(4):
        sig = 1 / (1 + np.exp(-np.clip(unet_logits(w[None], nets[k])[0], -50, 50)))
        est.append(sig * w)
    return S, T, est
secs = 12.4
funk = load(os.path.join(CORPUS, "funk_multitrack.f32"), 20, secs)
piano = load(os.path.join(CORPUS, "pistachio.f32"), 10, secs)
# drums of the funk excerpt: full-context separation of the excerpt itself
S, T, est = stems(funk)
tot = sum(e ** 2 for e in est) + 1e-10
md = np.zeros(S.shape); md[:512, :1024] = ((est[1] ** 2 + 1e-10 / 4) / tot)[:T]
drums = np.stack([istft(S[:, :, c] * md[:, :, c], len(funk)) for c in range(2)], axis=-1)
g = np.sqrt((piano ** 2).mean() / (drums ** 2).mean())
mix = piano + drums * g
S, T, est = stems(mix)
def sdr(ref, x):
    a, b = int(1.5 * sr), int((secs - 1.5) * sr)
    r, e = ref[a:b], x[a:b]
    return 10 * np.log10((r ** 2).sum() / ((r - e) ** 2).sum())
tot = sum(e ** 2 for e in est) + 1e-10
m = np.zeros(S.shape); m[:512, :1024] = ((est[1] ** 2 + 1e-10 / 4) / tot)[:T]
dl = np.stack([istft(S[:, :, c] * (1 - m[:, :, c]), len(mix)) for c in range(2)], axis=-1)
print("ratio mask (what Drumless does):        SDR %.2f dB" % sdr(piano, dl))
for p in [1.0, 1.5, 3.0]:
    mp = m ** p / (m ** p + (1 - m) ** p + 1e-12)
    d2 = np.stack([istft(S[:, :, c] * (1 - mp[:, :, c]), len(mix)) for c in range(2)], axis=-1)
    print("mask sharpened, power %.1f:              SDR %.2f dB" % (p, sdr(piano, d2)))
# 2-source Wiener (drums vs the rest), from the drum ratio mask only
X = S[:512, :1024, :]
mag = np.abs(X)
for it in [1, 2]:
    v = np.stack([np.sqrt(m[:512, :1024]) * mag, np.sqrt(1 - m[:512, :1024]) * mag], axis=-1)
    Y = norbert.wiener(v, X, iterations=it)
    Sy = S.copy(); Sy[:512, :1024] = Y[..., 1]
    Sy[:512, 1024:] = S[:512, 1024:] * (1 - m[:512, 1024:])
    d3 = np.stack([istft(Sy[:, :, c], len(mix)) for c in range(2)], axis=-1)
    print("2-source Wiener, %d iteration(s):        SDR %.2f dB" % (it, sdr(piano, d3)))
# 4-source Wiener (needs all four stem estimates from the model)
v4 = np.stack(est, axis=-1)
for it in [1]:
    Y = norbert.wiener(v4, X, iterations=it)
    Sy = S.copy(); Sy[:512, :1024] = Y[..., 0] + Y[..., 2] + Y[..., 3]
    d4 = np.stack([istft(Sy[:, :, c], len(mix)) for c in range(2)], axis=-1)
    print("4-source Wiener, %d iteration:           SDR %.2f dB" % (it, sdr(piano, d4)))
