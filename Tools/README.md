# Model conversion & reference tools (optional)

These Python scripts produced `Resources/DrumSeparator.mlpackage` and the numerical references the Swift
code was validated against. You don't need them to build or run the app.

Setup (any OS): `pip install tensorflow-cpu coremltools numpy librosa soundfile`, then download
`4stems.tar.gz` from the Spleeter v1.4.0 GitHub release and extract it so `model.meta`/`model.index`/
`model.data-*` are available (paths are set at the top of `port.py` / `official.py`).

| Script | Purpose |
|---|---|
| `official.py` | Runs Deezer's original Spleeter TensorFlow graph (from `model.meta`) |
| `port.py` | Explicit-op re-implementation of the 4 U-Nets, checked against `official.py` (max diff ~4e-6) |
| `pipeline.py` | NumPy STFT → mask → iSTFT reference (139 dB match to the official waveforms) |
| `convert.py` | Builds the Core ML program (MIL) with the fp16-safe scaled decoder; writes the `.mlpackage` |
| `mil_interp.py`, `verify_coreml.py` | Re-loads the saved Core ML program and evaluates it in simulated fp16 vs the fp32 reference |
| `beats.py` | Tempo / beat tracker reference |
| `make_fixtures.py` | Writes the fixtures used by `CoreTests` for bit-exact Swift-vs-Python comparison |
| `synth_eval.py` | Synthetic drum-removal benchmark used to choose the mask band settings |
| `make_icon.py` | Renders the app icon |
