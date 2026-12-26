"""Check the saved Core ML program (fp16-simulated) against the verified fp32 port, incl. loud-master headroom."""
import os, numpy as np
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import port, pipeline as P, mil_interp as MI

F, T = 1536, 512
prog = MI.load_program("DrumSeparator.mlpackage")
nets = port.load_nets()
wav = np.fromfile("example.f32", dtype=np.float32).reshape(-1, 2).astype(np.float64)

def ref_mask(seg):  # seg [T,F,2] float32
    lg = np.stack([port.unet_logits(seg[None], nets[k])[0] for k in range(4)]).astype(np.float64)
    sig = 1 / (1 + np.exp(-lg)); x = seg.astype(np.float64)
    s2 = (sig * x[None]) ** 2
    return (s2[1] + 1e-10 / 4) / (s2.sum(0) + 1e-10)

for label, gain, clip in [("as-is", 1.0, None), ("peak-normalized", None, None), ("hot master (+9 dB, clipped)", 2.8, 1.0)]:
    w = wav.copy()
    if gain is None: w /= np.abs(w).max()
    else: w *= gain
    if clip: w = np.tanh(w / clip) * clip
    S = np.stack([P.stft(w[:, c]) for c in range(2)], -1)
    seg = np.zeros((T, F, 2), np.float32); L = min(T, S.shape[0]); seg[:L] = np.abs(S[:L, :F, :])
    track = {}
    out = MI.run(prog, {"magnitude": np.ascontiguousarray(seg.transpose(2, 0, 1)[None])}, fp16=True, track=track)
    m_cm = out["drum_mask"][0].transpose(1, 2, 0).astype(np.float64)
    m_ref = ref_mask(seg)
    sel = seg > 1e-2
    big = max(track.values()); where = max(track, key=track.get)
    print(f"{label}: input max {seg.max():.1f}; max |mask diff| {np.abs(m_cm - m_ref)[sel].max():.4f}, "
          f"mean {np.abs(m_cm - m_ref)[sel].mean():.5f}; NaN {np.isnan(m_cm).any()}; largest fp16 activation {big:.0f} at {where}")
