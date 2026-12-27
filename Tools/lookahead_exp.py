"""How much future context (lookahead) does the drum mask need? Measures, on the real example clip, the
drumless-output SNR of a streaming window (frame at L frames from the window's right edge) against the
full-context prediction."""
import numpy as np, time
from port import load_nets, unet_logits
from pipeline import stft
nets = load_nets()
wav = np.fromfile("example.f32", dtype=np.float32).reshape(-1, 2).astype(np.float64)
S = np.stack([stft(wav[:, c]) for c in range(2)], axis=-1)
nf = S.shape[0]
mag = np.abs(S)[:, :1024, :].astype(np.float32)
def masks(window):  # window [512,1024,2] -> drum ratio mask [512,1024,2]
    x = window[None]
    s2 = []
    for k in range(4):
        l = unet_logits(x, nets[k])[0]
        sig = 1 / (1 + np.exp(-l))
        s2.append((sig * window) ** 2)
    tot = sum(s2) + 1e-10
    return (s2[1] + 1e-10 / 4) / tot
def win(s):
    w = np.zeros((512, 1024, 2), np.float32)
    for p in range(512):
        f = s + p
        if 0 <= f < nf: w[p] = mag[f]
    return w
t0 = time.time()
ref = masks(win(0))   # every frame with all the clip's context
print("one window: %.1f s" % (time.time() - t0))
Ls = [2, 4, 8, 16, 24, 32, 48, 64, 96, 128]
num = {L: 0.0 for L in Ls}; den = {L: 0.0 for L in Ls}
for e in range(190, 371, 15):
    m = masks(win(e - 511))
    for L in Ls:
        f = e - L
        if f < 60 or f > 400: continue
        X2 = mag[f].astype(np.float64) ** 2
        dl_ref = 1 - ref[f]; dl = 1 - m[511 - L]
        num[L] += (X2 * (dl - dl_ref) ** 2).sum(); den[L] += (X2 * dl_ref ** 2).sum()
for L in Ls:
    print("lookahead %3d frames (%.2f s): drumless SNR vs full context %.1f dB" % (L, L * 1024 / 44100, 10 * np.log10(den[L] / num[L])))
