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
| `lookahead_exp.py`, `layout_exp.py` | Measure the live layouts (window step, look-ahead, predictions averaged): drumless SNR against many full-context windows, and the latency of each. Needs `example.f32`, Spleeter's `audio_example.mp3` decoded to interleaved stereo float32 at 44.1 kHz |
| `offline_exp.py` | Checks whether averaging more window positions improves files (it changes the result by less than -40 dB) |
| `wiener_exp.py` | Checks Wiener post-filtering and mask sharpening on a mix with a known answer (needs `norbert` and the live bench corpus in `CORPUS`) |

## Development tools in Swift

| Folder | Purpose |
|---|---|
| `stubcheck/` | Type-checks the whole macOS app on Linux against small stand-ins for the Apple frameworks. Run `./check.sh`. |
| `livebench/` | Replays real songs through the live engine and the live tracker in simulated real time and reports what a listener would hear. Run `CORPUS=<folder> ./run.sh`. |

Both need the Linux build of the Rust library in `RustEngine/lib/linux-x86_64` (`cargo build --release` in `RustEngine`, then copy `target/release/libdrumless_engine.a` there). See the README in each folder.
