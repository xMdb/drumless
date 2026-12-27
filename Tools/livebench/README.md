# Live click bench

Replays songs through the real Rust live engine and `LiveBeatTracker` in simulated real time, with drum masks precomputed by the Spleeter network, and records each click the listener would hear. It reports per song: when the click starts, when the tempo becomes final, the BPM against a reference, intervals that aren't one beat, bars with the wrong number of beats, re-locks, the share of clicks within 60 ms of the reference beats, and where accents fall.

## Corpus

`CORPUS` is a folder with, per song `<name>`:

- `<name>.f32`: the song, interleaved stereo float32 at 44.1 kHz;
- `<name>.mask`: the network's drum mask for every STFT frame, `[frames][2 channels][1536 bins]` as bytes (value / 255);
- `<name>.mad.json`: reference beats `{"bpm": …, "beats": […], "downbeats": […], "meter": …}` (from madmom).

The corpus used during development (14 songs, 434 MB) isn't in the repository.

## Switches

| Variable | Effect |
|---|---|
| `SONGS=a,b` | Only these songs |
| `CONCAT=a:100,b:40` | The first 100 s of song a, then the first 40 s of song b, as one song with a tempo change, scored per part |
| `LAYOUT=standard / high / old` | The live layout: the app's Standard (4, 8, 2), High (4, 16, 4), or the 16-frame layout used before December 2026 |
| `REFPRIOR=1`, `PRIOR=<bpm>` | Give the tracker a known BPM, like a database answer |
| `HOLD=1`, `INTRO=<s>` | Hold the click through the intro (first play, or with a known intro end) |
| `OFFLINE=1 STRUCTURE=1` | Print the song structure the offline analysis finds on the live features |
| `OFFSETS=1` | Click offset from the reference beats, per 5 s |
| `DRUMLEVELS=1` | Mix and separated drum levels per second |
| `DUMP=<name>` | Every heard click of one song |
| `TAPTEST=1` | Tap-tempo simulation |
| `DUMPFEAT=<dir>`, `TEMPOCHECK=<dir>` | Write the live features, then compare the tempo estimator on them |
| `DL_LIVE_DEBUG=1` | The tracker prints each analysis (tempo estimate, lock state) and every tempo change; add `DL_PROBE_DEBUG=1` for every probe estimate |
| `DL_STEP_DEBUG=1` | Every check for a small tempo step |
