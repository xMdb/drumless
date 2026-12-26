"""Build the Core ML drum-mask model directly in MIL from the Spleeter 4-stem checkpoint.

Input  : magnitude  fp32 [1, 2, T=512, F=1536]   (stereo channels, time frames, freq bins 0..1535)
Output : drum_mask  fp32 [1, 2, 512, 1536]        ratio mask in [0,1] for the drum stem

The four Spleeter U-Nets (vocals, drums, bass, other) are evaluated and combined into
Spleeter's ratio mask  m_d^2 / sum_i m_i^2  (m_i = sigmoid(logit_i)), computed stably as
softmax_i(2*log(sigmoid(l_i)))[drums]  -- identical up to Spleeter's 1e-10 epsilon.
"""
import os, sys, numpy as np
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
import port

T, F = 512, 1536
OUT = sys.argv[1] if len(sys.argv) > 1 else "DrumSeparator.mlpackage"

nets = port.load_nets()

def conv_w(k):      # TF [kh,kw,cin,cout] -> MIL [cout,cin,kh,kw]
    return np.ascontiguousarray(k.transpose(3, 2, 0, 1)).astype(np.float32)

def deconv_w(k):    # TF [kh,kw,cout,cin] -> MIL [cin,cout,kh,kw]
    return np.ascontiguousarray(k.transpose(3, 2, 0, 1)).astype(np.float32)

def bnorm(x, p, name):
    g, b, m, v = [a.astype(np.float32) for a in p]
    return mb.batch_norm(x=x, mean=m, variance=v, gamma=g, beta=b, epsilon=1e-3, name=name)

# The decoders (bass especially) produce activations > 50,000 on loud masters, which would overflow
# fp16 (max 65,504) on the Neural Engine. The decoder is therefore evaluated on tensors stored at
# 1/S_DEC of their true value. Linear layers are scale-equivariant (weights & biases divided by S),
# ELU and batch-norm are rewritten exactly for the scaled domain, and the final conv undoes the scale.
S_DEC = 16.0

def scaled_elu(y, s, name):
    """Given y' = y/s, returns ELU(y)/s: relu(y') + (exp(s*min(y',0)) - 1)/s (exact to ~1e-7)."""
    pos = mb.relu(x=y, name=name + "_pos")
    # clip keeps s*neg >= -16 so nothing overflows; exp(-16) ~ 1e-7 (ELU saturates at -1 anyway)
    neg = mb.clip(x=y, alpha=np.float32(-16.0 / s), beta=np.float32(0.0), name=name + "_negpart")
    e = mb.exp(x=mb.mul(x=neg, y=np.float32(s), name=name + "_negs"), name=name + "_exp")
    t = mb.mul(x=mb.sub(x=e, y=np.float32(1.0), name=name + "_em1"), y=np.float32(1.0 / s), name=name + "_emd")
    return mb.add(x=pos, y=t, name=name)

def scaled_bn(x, p, name):
    """BN on a tensor stored at 1/S: A*x' + B/S  (A = gamma/sqrt(var+eps), B = beta - mean*A)."""
    g, b, m, v = [a.astype(np.float64) for a in p]
    A = g / np.sqrt(v + 1e-3)
    B = b - m * A
    return mb.add(x=mb.mul(x=x, y=A.reshape(1, -1, 1, 1).astype(np.float32), name=name + "_a"),
                  y=(B / S_DEC).reshape(1, -1, 1, 1).astype(np.float32), name=name)

def unet(x, net, tag):
    convs = []
    h = x
    for i in range(6):
        k, b = net["conv"][i]
        hp = mb.pad(x=h, pad=[0, 0, 0, 0, 1, 2, 1, 2], mode="constant", constant_val=0.0, name=f"{tag}_pad{i}")
        c = mb.conv(x=hp, weight=conv_w(k), bias=b.astype(np.float32), strides=[2, 2], pad_type="valid", name=f"{tag}_conv{i}")
        convs.append(c)
        if i < 5:
            h = mb.elu(x=bnorm(c, net["bn"][i], f"{tag}_bn{i}"), alpha=1.0, name=f"{tag}_elu{i}")
    # ---- decoder, scaled domain (true value = S_DEC * stored value) ----
    h = convs[5]
    in_scale = 1.0   # conv6 output is at true scale; fold the 1/S into the first deconv
    for j in range(6):
        k, b = net["deconv"][j]
        _, C, H, Wd = h.shape
        cout = k.shape[2]
        wk = deconv_w(k) * np.float32(in_scale / S_DEC)
        full = mb.conv_transpose(x=h, weight=wk.astype(np.float32), bias=(b / S_DEC).astype(np.float32),
                                 strides=[2, 2], pad_type="valid", name=f"{tag}_deconv{j}")
        assert full.shape == (1, cout, (H - 1) * 2 + 5, (Wd - 1) * 2 + 5), full.shape
        up = mb.slice_by_index(x=full, begin=[0, 0, 1, 1], end=[1, cout, 1 + 2 * H, 1 + 2 * Wd], name=f"{tag}_crop{j}")
        up = scaled_elu(up, S_DEC, f"{tag}_delu{j}")
        up = scaled_bn(up, net["bn"][6 + j], f"{tag}_dbn{j}")
        if j < 5:
            skip = mb.mul(x=convs[4 - j], y=np.float32(1.0 / S_DEC), name=f"{tag}_skip{j}")
            h = mb.concat(values=[skip, up], axis=1, name=f"{tag}_cat{j}")
        else:
            h = up
        in_scale = S_DEC  # subsequent deconv inputs are stored at 1/S: weights stay as-is (S/S)
    k, b = net["conv"][6]
    hp = mb.pad(x=h, pad=[0, 0, 0, 0, 3, 3, 3, 3], mode="constant", constant_val=0.0, name=f"{tag}_padout")
    logits = mb.conv(x=hp, weight=(conv_w(k) * np.float32(S_DEC)).astype(np.float32), bias=b.astype(np.float32),
                     strides=[1, 1], dilations=[2, 2], pad_type="valid", name=f"{tag}_logits")
    return logits

@mb.program(input_specs=[mb.TensorSpec(shape=(1, 2, T, F), dtype=types.fp32)],
            opset_version=ct.target.macOS14)
def prog(magnitude):
    zs = []
    for k, tag in enumerate(["vocals", "drums", "bass", "other"]):
        l = unet(magnitude, nets[k], tag)
        sp = mb.softplus(x=mb.mul(x=l, y=np.float32(-1.0)), name=f"{tag}_sp")
        zs.append(mb.mul(x=sp, y=np.float32(-2.0), name=f"{tag}_z"))      # 2*log(sigmoid(l))
    z = mb.concat(values=zs, axis=0, name="z_all")                         # [4,2,T,F]
    sm = mb.softmax(x=z, axis=0, name="ratio")
    drum = mb.slice_by_index(x=sm, begin=[1, 0, 0, 0], end=[2, 2, T, F], name="drum_mask")
    return drum

if __name__ == "__main__":
    print(prog)
    model = ct.convert(prog, convert_to="mlprogram", compute_precision=ct.precision.FLOAT16,
                       minimum_deployment_target=ct.target.macOS14,
                       inputs=[ct.TensorType(name="magnitude", shape=(1, 2, T, F), dtype=np.float32)],
                       outputs=[ct.TensorType(name="drum_mask", dtype=np.float32)])
    model.author = "Drumless (weights: Deezer Spleeter 4stems, MIT License)"
    model.short_description = "Spleeter 4-stem U-Nets -> drum ratio mask (16 kHz band)"
    model.input_description["magnitude"] = "STFT magnitude, [1, channels=2, frames=512, bins=1536], n_fft=4096 hop=1024 @44.1kHz"
    model.output_description["drum_mask"] = "Drum ratio mask in [0,1], same shape as input"
    model.save(OUT)
    print("saved", OUT)
