"""Numpy reference of the Spleeter signal pipeline (STFT -> masks -> iSTFT), checked against the official graph.
This is the exact algorithm the Swift app implements."""
import numpy as np

N_FFT = 4096
HOP = 1024
NB = N_FFT // 2 + 1

def hann_periodic(n):
    return (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / n)).astype(np.float64)

WIN = hann_periodic(N_FFT)

def num_frames(n_samples):
    """Frames for a signal of n_samples after prepending N_FFT zeros, pad_end=True (tf.signal.frame)."""
    L = n_samples + N_FFT
    return -(-L // HOP)

def stft(x):
    """x: [N] mono float. Returns complex [frames, NB]. Prepends N_FFT zeros like Spleeter."""
    L = len(x) + N_FFT
    nf = -(-L // HOP)
    padded = np.zeros((nf - 1) * HOP + N_FFT)
    padded[N_FFT:N_FFT + len(x)] = x
    idx = np.arange(N_FFT)[None, :] + HOP * np.arange(nf)[:, None]
    frames = padded[idx] * WIN[None, :]
    return np.fft.rfft(frames, axis=1)

def istft(S, n_samples):
    """S: complex [frames, NB]. Overlap-add of irfft*window, times 2/3, cropped [N_FFT : N_FFT+n]."""
    nf = S.shape[0]
    frames = np.fft.irfft(S, n=N_FFT, axis=1) * WIN[None, :]
    out = np.zeros((nf - 1) * HOP + N_FFT)
    for i in range(nf):
        out[i * HOP:i * HOP + N_FFT] += frames[i]
    out *= 2.0 / 3.0
    return out[N_FFT:N_FFT + n_samples]

if __name__ == "__main__":
    off = np.load("official.npz")
    wav = np.fromfile("example.f32", dtype=np.float32).reshape(-1, 2).astype(np.float64)
    n = wav.shape[0]
    S = np.stack([stft(wav[:, c]) for c in range(2)], axis=-1)  # [frames, NB, 2]
    nf = S.shape[0]
    mag = np.abs(S)[:, :1024, :]
    ref = off["spec"].reshape(-1, 1024, 2)[:nf]
    print("frames", nf, "spec max abs diff", np.abs(mag - ref).max(), "rel", np.abs(mag - ref).max() / ref.max())
    # official ratio masks from sigmoids
    sig = {k: off["sig_" + k].reshape(-1, 1024, 2)[:nf].astype(np.float64) for k in ["vocals", "drums", "bass", "other"]}
    x = ref.astype(np.float64)
    EPS = 1e-10
    s2 = {k: (sig[k] * x) ** 2 for k in sig}
    tot = sum(s2.values()) + EPS
    for k in ["drums", "vocals"]:
        m = (s2[k] + EPS / 4) / tot
        full = np.zeros((nf, NB, 2)); full[:, :1024, :] = m
        y = np.stack([istft(S[:, :, c] * full[:, :, c], n) for c in range(2)], axis=-1)
        r = off["w_" + k]
        print(k, "waveform max abs diff", np.abs(y - r).max(), "ref peak", np.abs(r).max(),
              "SNR dB", 10 * np.log10((r ** 2).sum() / ((y - r) ** 2).sum()))
    # perfect reconstruction check
    y = istft(S[:, :, 0], n)
    print("PR error", np.abs(y - wav[:, 0]).max())
