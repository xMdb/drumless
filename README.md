# Drumless

A macOS app for drummers. Pick a song from Apple Music or your own files. Drumless removes the drums, finds the tempo and sections, and plays a click locked to the song. Built and tested on my M2 Macbook Air.

> [!NOTE]
> I built Drumless with a lot of help from AI tools like Claude and Qwen 4. They let me move much faster, but I still go through some of the code before I ship it. The project's architecture, the technical decisions, and the trade-offs are things I still spend a lot of time thinking about. AI helps me write code faster, but it doesn't replace my understanding of how the project works.

## Build and run

Needs an Apple Silicon Mac with macOS 14.4 or later, and Xcode or the Command Line Tools (`xcode-select --install`).

```bash
./scripts/build_app.sh            # build, self-test, create build/Drumless.app and open it
./scripts/build_app.sh --install  # same, then copy it to /Applications
```

No downloads or developer account needed. The Rust audio engine ships prebuilt; with Rust installed, the script rebuilds it.

macOS asks for these on first use:

| Permission | Why |
|---|---|
| Media & Apple Music | List your library |
| Automation › Music | Start songs in Music |
| System Audio Recording Only | Hear Music and remove the drums live |

## Use

1. Pick a song in the sidebar, choose "Practice what's playing in Music" (⇧⌘P), or open a file (⌘O).
2. The drums disappear and the click starts.
3. The Original drums slider brings the drums back: None, Ghost or Full.

### Two modes

| | Your files (MP3, AAC, ALAC, WAV, AIFF, FLAC) | Apple Music (DRM) |
|---|---|---|
| How | Separated on your Mac, then cached | Live: Music is muted, captured and played back drumless |
| Start | A few seconds, then instant | About 0.6 s behind Music |
| Extras | Speed 50 to 125 %, loops, WAV export | Music's queue, shuffle and repeat |

Live mode processes audio in memory and never saves it.

### Controls

- Shuffle, Previous, Back, Play, Forward, Next and repeat, like Apple Music.
- Previous restarts the song after 3 s.
- Back and Forward jump 5 s; change it in Settings › Playback.
- Click the time on the right for time left.
- Songs play through the list or folder they came from.
- Practising what Music plays? The buttons drive Music.

### Song map

- Sections, tempo changes and intro and outro show above the waveform.
- Click a section to jump; double-click to loop it (files).
- Skip intro (⌥⌘I) lands one bar before the band.
- The editor lets you type tempos, sections and times.
- Files follow every tempo change. Apple Music follows what it hears.
- The click can wait out the intro and outro (Settings › Playback).

### Callouts

```
voice:  Chorus  ·  three  four
click:  1       2  3      4
```

- A voice names the next section and counts with the click.
- Every word lands on its beat, and none cuts another off.
- The Callouts button by the section lane turns them on and off and shows the next one.
- Siri by default: pick a Siri voice in System Settings › Accessibility › Read & Speak, then press Update words.
- Named English voices (Australia, UK, US) are listed too.
- Use your own recordings: a folder of files named after the words (1.wav, chorus.wav).

### Metronome

- Follow the song locks to one tempo; Steady plays an even grid.
- Beat 1 here and Shift 1 fix the accent. Beat 1 is saved per song.
- Tap tempo (T) reacts on the press.
- ½× and 2× fix half and double time.
- 1 to 12 beats per bar, four subdivisions, 20 sounds or your own samples.
- Click timing nudges ±10 ms.
- Count-in plays one bar first. Apple Music songs need a saved tempo.

### Tempo sources

In order: the tempo heard and saved last play, your own saved tempo, Music's BPM field, then ReccoBeats, Deezer and GetSongBPM (free key, kept in your keychain). Databases are hints, checked against the audio.

### More

- Click and callouts on their own output, such as an in-ear mix.
- MIDI control: Settings › MIDI, press Learn, then a pedal or pad.
- Practice log: Window › Practice Log (⇧⌘Y).
- Folders and network shares: Add Folder… in the Folders tab. "Prepare all songs" works overnight.
- Live quality: Standard or High in Settings › Apple Music.

### Keyboard

Space play · ← → back or forward · ⌘← ⌘→ previous or next song · ⌘↑ ⌘↓ volume · [ ] loop points · ⌘L loop · T tap · M click · D drums · C callouts · ⌘R restart · ⌥⌘I skip intro · ⌥⌘← ⌥⌘→ sections · ⇧⌘Y practice log

## How it works

- Spleeter's 4-stem model, converted to Core ML, predicts a drum mask on the STFT.
- The Core ML port matches the original to within 4·10⁻⁶.
- Tempo comes from onset autocorrelation and dynamic-programming beat tracking.
- Live tempo works like DJ software: one fixed grid, re-analysed every half second.
- A Core Audio process tap captures Music; a Rust engine does the real-time DSP.

## Troubleshooting

- Empty library: allow Media & Apple Music in Privacy & Security.
- Silent live mode: allow System Audio Recording Only, then press Restart.
- "Not allowed to control Music": allow Automation › Music.
- Late click on a new song: save its tempo once; the next play starts on time.
- Half or double BPM: press ½× or 2×.
- Accent on the wrong beat: press Beat 1 here on a downbeat.
- Wrong sections: fix them in the song map editor.
- No callouts: Settings › Click and cues says why.
- Slow network share: see Apple's article HT205926 on SMB signing.
- Reset permissions: `tccutil reset All app.drumless.Drumless`

## Privacy

- Audio never leaves your Mac.
- Tempo lookups send only title, artist and ISRC, over HTTPS.
- Your GetSongBPM key stays in the keychain.
- Data lives in `~/Library/Application Support/Drumless` and `~/Library/Caches/Drumless`.

## Project layout

```
Sources/DrumlessCore/   DSP, tempo, structure, metronome, cues, playback
Sources/Drumless/       The app: views, audio, Music control, live mode
Sources/CoreTests/      Self-tests, run by the build script
RustEngine/             Rust engine and prebuilt libraries
Resources/              Core ML model, icon, Info.plist
Tools/                  Model conversion, stubcheck, livebench
scripts/build_app.sh    One-step build
```

## Credits

- Drum separation: [Deezer Spleeter](https://github.com/deezer/spleeter) (MIT).
- Tempo data: [ReccoBeats](https://reccobeats.com), [Deezer](https://www.deezer.com), [GetSongBPM.com](https://getsongbpm.com).

## License

[MIT](LICENSE), copyright (c) 2026 xMdb. The Spleeter weights are Deezer's, also MIT.
