"""Explicit-op port of Spleeter 4-stem U-Nets; verified against official graph outputs.
Every op here has a 1:1 Core ML MIL equivalent (pad, conv valid, conv_transpose valid, slice, elu, batchnorm)."""
import os, numpy as np
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import tensorflow as tf

CKPT = "dl/model"
reader = tf.train.load_checkpoint(CKPT)
def W(n): return reader.get_tensor(n)
def nm(base, idx): return base if idx == 0 else f"{base}_{idx}"

def load_nets():
    nets = []
    for k in range(4):
        net = {
            "conv": [(W(nm("conv2d", 7*k+i) + "/kernel"), W(nm("conv2d", 7*k+i) + "/bias")) for i in range(7)],
            "deconv": [(W(nm("conv2d_transpose", 6*k+i) + "/kernel"), W(nm("conv2d_transpose", 6*k+i) + "/bias")) for i in range(6)],
            "bn": [tuple(W(nm("batch_normalization", 12*k+i) + "/" + p) for p in ("gamma", "beta", "moving_mean", "moving_variance")) for i in range(12)],
        }
        nets.append(net)
    return nets

EPS_BN = 1e-3

def bn(x, p):
    g, b, m, v = p
    return (x - m) / np.sqrt(v + EPS_BN) * g + b

def unet_logits(x, net):
    """x: [B,T,F,2] (NHWC) -> logits [B,T,F,2]"""
    x = tf.convert_to_tensor(x)
    convs = []
    h = x
    for i in range(6):
        k, b = net["conv"][i]
        hp = tf.pad(h, [[0, 0], [1, 2], [1, 2], [0, 0]])
        c = tf.nn.conv2d(hp, k, strides=2, padding="VALID") + b
        convs.append(c)
        if i < 5:
            h = tf.nn.elu(bn(c, net["bn"][i]))
    # decoder
    h = convs[5]
    for j in range(6):
        k, b = net["deconv"][j]
        B, H, Wd, C = h.shape
        cout = k.shape[2]
        full = tf.nn.conv2d_transpose(h, k, output_shape=[B, (H-1)*2+5, (Wd-1)*2+5, cout], strides=2, padding="VALID") + b
        up = full[:, 1:1+2*H, 1:1+2*Wd, :]
        up = tf.nn.elu(up)
        up = bn(up, net["bn"][6 + j])
        if j < 5:
            h = tf.concat([convs[4 - j], up], axis=-1)
        else:
            h = up
    k, b = net["conv"][6]
    hp = tf.pad(h, [[0, 0], [3, 3], [3, 3], [0, 0]])
    logits = tf.nn.conv2d(hp, k, strides=1, padding="VALID", dilations=2) + b
    return logits.numpy()

if __name__ == "__main__":
    off = np.load("official.npz")
    nets = load_nets()
    spec = off["spec"]
    names = ["vocals", "drums", "bass", "other"]
    logits = []
    for k, n in enumerate(names):
        l = unet_logits(spec, nets[k])
        logits.append(l)
        s = 1 / (1 + np.exp(-l))
        ref = off["sig_" + n]
        print(n, "max |sig diff|", float(np.abs(s - ref).max()), "mean", float(np.abs(s - ref).mean()))
    np.save("port_logits.npy", np.stack(logits))
