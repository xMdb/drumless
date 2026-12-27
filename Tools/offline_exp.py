"""Offline separation: one 12 s window per frame (at least 64 frames of context each side, what
the app does now) against the average of 2 or 4 windows at different offsets."""
import numpy as np, time
from lookahead_exp import masks, win, mag, nf
lo_f, hi_f = 260, 300
step = 32
ends = list(range(lo_f + 64, hi_f + 448, step))
preds = {}
t0 = time.time()
for e in ends:
    m = masks(win(e - 511))
    for L in range(0, 512):
        f = e - L
        if lo_f <= f < hi_f:
            preds.setdefault(f, {})[L] = m[511 - L]
print("windows %d in %.0f s" % (len(ends), time.time() - t0), flush=True)
def ideal(f):
    return np.mean([m for L, m in preds[f].items() if 64 <= L <= 448], axis=0)
def snr(select):
    num = den = 0.0
    for f in range(lo_f, hi_f):
        Ls = sorted(L for L in preds[f] if 64 <= L <= 448)
        sel = select(Ls)
        if not sel: continue
        est = np.mean([preds[f][L] for L in sel], axis=0)
        ref = ideal(f)
        X2 = mag[f].astype(np.float64) ** 2
        num += (X2 * (est - ref) ** 2).sum(); den += (X2 * (1 - ref) ** 2).sum()
    return 10 * np.log10(den / num)
def pick(k):
    def s(Ls):
        if len(Ls) < k: return None
        idx = np.linspace(0, len(Ls) - 1, k).round().astype(int)
        return [Ls[i] for i in idx]
    return s
for k in [1, 2, 4]:
    print("%d window(s) per frame: drumless SNR vs the many-window average %.1f dB" % (k, snr(pick(k))), flush=True)
