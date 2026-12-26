"""Synthetic separation benchmark: real drumless music + synthesized drum kit (with real snare samples).
Compares mask-band configs to pick the app's settings. Metric: SDR of drumless estimate."""
import os, sys, numpy as np, subprocess
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import port, pipeline as P

SR = 44100
AUD = "librosa/data/audio/"

def load(path, sr=SR, ch=2):
    raw = subprocess.run(["ffmpeg", "-loglevel", "error", "-i", path, "-ar", str(sr), "-ac", str(ch), "-f", "f32le", "-"],
                         capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, ch).astype(np.float64)

rng = np.random.default_rng(7)

def synth_drums(n, bpm=104.0):
    out = np.zeros((n, 2))
    beat = 60.0 / bpm
    t = np.arange(int(0.6 * SR)) / SR
    # kick: pitch sweep
    f = 45 + 90 * np.exp(-t * 25)
    kick = np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-t * 7) + 0.3 * rng.standard_normal(len(t)) * np.exp(-t * 200)
    # snare: tone + noise
    sn = (0.5 * np.sin(2 * np.pi * 190 * t) * np.exp(-t * 20) + rng.standard_normal(len(t)) * np.exp(-t * 14)) * 0.6
    # hat: highpassed noise
    noise = rng.standard_normal(len(t))
    hat = np.diff(np.diff(noise, prepend=0), prepend=0) * np.exp(-t * 60) * 0.15
    crash_t = np.arange(int(2.5 * SR)) / SR
    cn = rng.standard_normal(len(crash_t))
    crash = np.diff(cn, prepend=0) * np.exp(-crash_t * 1.5) * 0.25
    def add(sig, pos, pan=0.5, g=1.0):
        i = int(pos * SR)
        if i >= n: return
        L = min(len(sig), n - i)
        out[i:i+L, 0] += sig[:L] * g * (1 - pan) * 2 * 0.5
        out[i:i+L, 1] += sig[:L] * g * pan * 2 * 0.5
    k = 0
    tt = 0.5
    while tt < n / SR:
        b = k % 4
        if b in (0, 2): add(kick, tt, 0.5, 1.0)
        if b == 2 and k % 8 == 6: add(kick, tt + beat * 0.5, 0.5, 0.8)
        if b in (1, 3): add(sn, tt, 0.55, 0.9)
        add(hat, tt, 0.35, 1.0); add(hat, tt + beat / 2, 0.35, 0.6)
        if k % 16 == 0: add(crash, tt, 0.7, 1.0)
        tt += beat; k += 1
    return out

def separate(wav, F=1024, ext="zeros", seg_ctx=None, nets=None):
    """Returns drumless, drum mask config. seg_ctx=(left, center, right) frames; None = spleeter non-overlap."""
    n = len(wav)
    S = np.stack([P.stft(wav[:, c]) for c in range(2)], -1)  # [nf, NB, 2]
    nf = S.shape[0]
    mag = np.abs(S[:, :F, :]).astype(np.float32)
    T = 512
    M = np.zeros((nf, F, 2), np.float64)
    def run(seg):  # seg [512, F, 2]
        lg = np.stack([port.unet_logits(seg[None], nets[k])[0] for k in range(4)]).astype(np.float64)
        z = -2 * np.logaddexp(0, -lg); z -= z.max(0, keepdims=True); e = np.exp(z)
        return e[1] / e.sum(0)
    if seg_ctx is None:
        for s in range(0, nf, T):
            seg = np.zeros((T, F, 2), np.float32); L = min(T, nf - s); seg[:L] = mag[s:s+L]
            M[s:s+L] = run(seg)[:L]
    else:
        left, center, right = seg_ctx
        assert left + center + right == T
        for c0 in range(0, nf, center):
            s = c0 - left
            seg = np.zeros((T, F, 2), np.float32)
            a, b = max(s, 0), min(s + T, nf)
            seg[a - s:b - s] = mag[a:b]
            m = run(seg)
            L = min(center, nf - c0)
            M[c0:c0+L] = m[left:left+L]
    full = np.zeros((nf, P.NB, 2))
    full[:, :F] = M
    if ext == "avg":
        hf = M[:, F - 256:F, :].mean(axis=1, keepdims=True)
        full[:, F:] = hf
    elif ext == "last":
        full[:, F:] = M[:, F - 32:F, :].mean(axis=1, keepdims=True)
    drumless = np.stack([P.istft(S[:, :, c] * (1 - full[:, :, c]), n) for c in range(2)], -1)
    return drumless

def sdr(ref, est):
    return 10 * np.log10((ref ** 2).sum() / ((ref - est) ** 2).sum() + 1e-12)

if __name__ == "__main__":
    nets = port.load_nets()
    tracks = {
        "fishin": AUD + "Karissa_Hobbs_-_Lets_Go_Fishin.hq.ogg",
        "waltz": AUD + "147793__setuniman__sweet-waltz-0i-22mi.hq.ogg",
    }
    dur = int(24 * SR)
    for name, path in tracks.items():
        music = load(path)[int(10*SR):int(10*SR)+dur]
        drums = synth_drums(len(music))
        g = np.sqrt((music**2).mean() / (drums**2).mean())
        drums *= g
        mix = music + drums
        print(f"== {name}: input SDR(music vs mix) {sdr(music, mix):.2f} dB")
        for cfg in [dict(F=1024, ext="zeros"), dict(F=1024, ext="avg"), dict(F=1536, ext="zeros"), dict(F=1536, ext="avg"),
                    dict(F=1536, ext="avg", seg_ctx=(64, 384, 64))]:
            est = separate(mix, nets=nets, **cfg)
            hf_res = None
            print(f"  {cfg}: drumless SDR {sdr(music, est):.2f} dB, drums-stem SDR {sdr(drums, mix-est):.2f} dB")
