"""Quality of live layouts (window step C, look-ahead L, predictions averaged A) on the real
example clip: drumless SNR against an 'ideal' mask (average of many full-context window
positions) and the latency each layout costs. Windows every 4 frames give every layout with C % 4 == 0."""
import numpy as np, time, sys
from lookahead_exp import masks, win, mag, nf
step = 4
lo_f, hi_f = 200, 330
ends = list(range(lo_f, min(nf + 200, hi_f + 300), step))
preds = {}
t0 = time.time()
for e in ends:
    m = masks(win(e - 511))
    for L in range(1, 300):
        f = e - L
        if lo_f <= f < hi_f:
            preds.setdefault(f, {})[L] = m[511 - L]
print("windows: %d in %.0f s" % (len(ends), time.time() - t0), flush=True)
def ideal(f):
    ps = preds[f]
    return np.mean([m for L, m in ps.items() if 16 <= L <= 280], axis=0)
def layout_snr(C, L, A):
    num = den = 0.0
    for f in range(lo_f, hi_f):
        # the window that first covers frame f with >= L frames of future audio
        # windows end at multiples of C (phase 0); frame f gets lookaheads L0, L0+C, ...
        e0 = ((f + L + C - 1) // C) * C
        Ls = [e0 + k * C - f for k in range(A)]
        if any(l not in preds[f] for l in Ls): continue
        est = np.mean([preds[f][l] for l in Ls], axis=0)
        ref = ideal(f)
        X2 = mag[f].astype(np.float64) ** 2
        num += (X2 * (est - ref) ** 2).sum(); den += (X2 * (1 - ref) ** 2).sum()
    return 10 * np.log10(den / num) if num > 0 else float("nan")
hop = 1024 / 44100
for C, L, A in [(16, 8, 2), (8, 8, 2), (4, 8, 2), (8, 4, 2), (8, 8, 1), (8, 8, 3), (8, 8, 4), (8, 16, 2), (8, 16, 4), (4, 8, 4), (4, 12, 4), (4, 16, 4), (16, 8, 1), (32, 8, 1)]:
    lat = (L + A * C + 4) * hop
    print("C=%2d L=%2d A=%d  latency %.2f s  windows/s %.1f  drumless SNR vs ideal %.1f dB" % (C, L, A, lat, 1 / (C * hop), layout_snr(C, L, A)), flush=True)
