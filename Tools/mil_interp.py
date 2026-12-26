"""Tiny interpreter for the *saved* Core ML program (post-optimization), so the exact artifact
shipped in the app can be checked numerically on Linux. Simulates fp16 storage between ops."""
import os, sys, numpy as np
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import tensorflow as tf
import coremltools as ct
from coremltools.converters.mil.frontend.milproto.load import load as milload

def load_program(path):
    m = ct.models.MLModel(path, skip_model_load=True)
    spec = m.get_spec()
    return milload(spec, specification_version=spec.specificationVersion, file_weights_dir=m.weights_dir)

def to_nhwc(x): return np.transpose(x, (0, 2, 3, 1))
def to_nchw(x): return np.transpose(x, (0, 3, 1, 2))

def run(prog, feeds, fp16=True, track=None):
    f = prog.functions["main"]
    env = dict(feeds)
    def val(v):
        if v is None: return None
        if v.name in env: return env[v.name]
        if v.val is not None: return np.array(v.val)
        raise KeyError(v.name)
    for op in f.operations:
        t = op.op_type
        I = {k: (val(v) if not isinstance(v, (list, tuple)) else [val(u) for u in v]) for k, v in op.inputs.items()}
        if t == "const":
            out = np.array(op.outputs[0].val)
        elif t == "cast":
            out = I["x"].astype(np.float16 if str(I["dtype"]) == "fp16" else np.float32)
        elif t == "pad":
            p = I["pad"].reshape(-1, 2)
            out = np.pad(I["x"], p, mode="constant", constant_values=float(I.get("constant_val", 0.0)))
        elif t == "conv":
            x = to_nhwc(I["x"].astype(np.float32)); w = I["weight"].astype(np.float32).transpose(2, 3, 1, 0)
            assert str(I["pad_type"]) == "valid" and int(I["groups"]) == 1
            y = tf.nn.conv2d(x, w, strides=list(I["strides"]), padding="VALID", dilations=list(I["dilations"])).numpy()
            if I.get("bias") is not None: y = y + I["bias"].astype(np.float32)
            out = to_nchw(y)
        elif t == "conv_transpose":
            x = to_nhwc(I["x"].astype(np.float32))
            w = I["weight"].astype(np.float32)        # [cin, cout, kh, kw]
            cin, cout, kh, kw = w.shape
            assert str(I["pad_type"]) == "valid"
            s = list(I["strides"])
            B, H, Wd, _ = x.shape
            y = tf.nn.conv2d_transpose(x, w.transpose(2, 3, 1, 0), output_shape=[B, (H-1)*s[0]+kh, (Wd-1)*s[1]+kw, cout],
                                       strides=s, padding="VALID").numpy()
            if I.get("bias") is not None: y = y + I["bias"].astype(np.float32)
            out = to_nchw(y)
        elif t == "batch_norm":
            x = I["x"].astype(np.float32); sh = (1, -1, 1, 1)
            out = (x - I["mean"].reshape(sh)) / np.sqrt(I["variance"].reshape(sh).astype(np.float32) + float(I["epsilon"])) \
                  * I["gamma"].reshape(sh) + I["beta"].reshape(sh)
        elif t == "elu":
            x = I["x"].astype(np.float32); a = float(I["alpha"])
            out = np.where(x > 0, x, a * (np.exp(np.minimum(x, 0)) - 1))
        elif t == "slice_by_index":
            b, e = I["begin"], I["end"]
            out = I["x"][tuple(slice(int(bb), int(ee)) for bb, ee in zip(b, e))]
        elif t == "concat":
            out = np.concatenate(I["values"], axis=int(I["axis"]))
        elif t == "softplus":
            out = np.logaddexp(0, I["x"].astype(np.float32))
        elif t == "mul":
            out = I["x"].astype(np.float32) * I["y"].astype(np.float32)
        elif t == "add":
            out = I["x"].astype(np.float32) + I["y"].astype(np.float32)
        elif t == "sub":
            out = I["x"].astype(np.float32) - I["y"].astype(np.float32)
        elif t == "minimum":
            out = np.minimum(I["x"].astype(np.float32), I["y"].astype(np.float32))
        elif t == "clip":
            out = np.clip(I["x"].astype(np.float32), float(I["alpha"]), float(I["beta"]))
        elif t == "relu":
            out = np.maximum(I["x"].astype(np.float32), 0)
        elif t == "exp":
            out = np.exp(I["x"].astype(np.float32))
        elif t == "softmax":
            x = I["x"].astype(np.float32); ax = int(I["axis"])
            x = x - x.max(axis=ax, keepdims=True); e = np.exp(x); out = e / e.sum(axis=ax, keepdims=True)
        else:
            raise NotImplementedError(t)
        if t != "const":
            dt = op.outputs[0].dtype
            from coremltools.converters.mil.mil import types
            if fp16 and dt == types.fp16:
                out = out.astype(np.float16)
            if track is not None and out.dtype.kind == "f":
                track[op.name] = float(np.abs(out.astype(np.float32)).max())
        env[op.outputs[0].name] = out
    return {o.name: env[o.name] for o in f.outputs}

if __name__ == "__main__":
    prog = load_program(sys.argv[1] if len(sys.argv) > 1 else "DrumSeparator.mlpackage")
    x = np.abs(np.random.default_rng(0).standard_normal((1, 2, 512, 1536))).astype(np.float32)
    out = run(prog, {"magnitude": x})
    print({k: v.shape for k, v in out.items()})
