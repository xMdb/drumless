"""Run the official Spleeter 4-stem graph (from model.meta) on a stereo waveform; save tensors."""
import os, sys, numpy as np
os.environ["TF_CPP_MIN_LOG_LEVEL"] = "3"
import tensorflow as tf

CKPT = "dl/model"
src = sys.argv[1] if len(sys.argv) > 1 else "example.f32"
dst = sys.argv[2] if len(sys.argv) > 2 else "official.npz"
wav = np.fromfile(src, dtype=np.float32).reshape(-1, 2)
print("waveform", wav.shape)

tf.compat.v1.disable_eager_execution()
g = tf.Graph()
with g.as_default():
    saver = tf.compat.v1.train.import_meta_graph(CKPT + ".meta")
    sess = tf.compat.v1.Session(graph=g)
    saver.restore(sess, CKPT)
    fetch = {
        "spec": "strided_slice_3:0",
        "sig_vocals": "conv2d_6/Sigmoid:0",
        "sig_drums": "conv2d_13/Sigmoid:0",
        "sig_bass": "conv2d_20/Sigmoid:0",
        "sig_other": "conv2d_27/Sigmoid:0",
        "w_vocals": "strided_slice_13:0",
        "w_drums": "strided_slice_23:0",
        "w_bass": "strided_slice_33:0",
        "w_other": "strided_slice_43:0",
    }
    out = sess.run({k: g.get_tensor_by_name(v) for k, v in fetch.items()}, feed_dict={"waveform:0": wav})
for k, v in out.items():
    print(k, v.shape, float(np.abs(v).mean()))
np.savez(dst, **out)
