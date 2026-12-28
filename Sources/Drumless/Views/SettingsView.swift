import DrumlessCore
import SwiftUI

@MainActor
struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            PlaybackSettings().tabItem { Label("Playback", systemImage: "play.circle") }
            ClickSettings().tabItem { Label("Click and cues", systemImage: "metronome") }
            TempoSettings().tabItem { Label("Tempos", systemImage: "speedometer") }
            MIDISettings(midi: model.midi).tabItem { Label("MIDI", systemImage: "pianokeys") }
            AboutSettings().tabItem { Label("Privacy", systemImage: "lock") }
        }
        .frame(width: 600, height: 640)
    }
}

/// Why the cues can't speak, or what they do.
@MainActor
private struct CueProblemCaption: View {
    @ObservedObject var voice: CueVoice
    var body: some View {
        Caption(voice.problem ?? "Like an Ableton guide track: in the bar before the chorus you hear \"Chorus\" on beat 1, then \"three, four\" with the click. Every word is fitted to the tempo and heard on its beat, on its own channel, so no word cuts off another or a click. Cues play wherever the click plays. Songs need a song map (sections) for section names.")
    }
}

private struct Caption: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary) }
}

@MainActor
private struct PlaybackSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var cacheSize = LocalState<Int64>(StemCache.totalSize())

    var body: some View {
        Form {
            Section("Playback") {
                Toggle("Play as soon as the drumless track is ready", isOn: $model.autoPlay)
                Toggle("Count in before playback", isOn: $model.countIn)
                Toggle("Snap loop points to beats", isOn: $model.snapLoopToBeats)
                Stepper(value: $model.skipBackSeconds, in: 1...60) {
                    Text("Back button jumps \(model.skipBackSeconds) s")
                }
                Stepper(value: $model.skipForwardSeconds, in: 1...60) {
                    Text("Forward button jumps \(model.skipForwardSeconds) s")
                }
                Caption("The ← and → keys jump as far. With Shift they jump 1 s.")
            }
            Section("Intro and outro") {
                Toggle("Pause the click and tempo locking during the intro and outro", isOn: $model.holdIntroOutro)
                Caption("The click comes in one bar before the band, and the tempo lock doesn't change during the outro. For files this works on the first play. For Apple Music, the first play waits for the drums, and Drumless saves where the intro and outro are for the next play. You can also type them yourself in the song map menu.")
            }
            Section("Drum separation") {
                Picker("Run the model on", selection: $model.computeUnitsSetting) {
                    Text("Neural Engine and GPU (fastest)").tag(0)
                    Text("GPU and CPU").tag(1)
                    Text("CPU only").tag(2)
                }
                .onChange(of: model.computeUnitsSetting) { _, _ in model.reloadModel() }
                HStack {
                    Text("Model")
                    Spacer()
                    Text(model.modelStateText).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Saved drumless tracks: \(ByteCountFormatter.string(fromByteCount: cacheSize.value, countStyle: .file))")
                    Spacer()
                    Button("Clear") { StemCache.clear(); cacheSize.value = StemCache.totalSize() }
                }
            }
            Section("Apple Music (live mode)") {
                Picker("Quality", selection: $model.liveQuality) {
                    Text("Standard (lowest delay)").tag(LiveEngine.Quality.standard)
                    Text("High (closer to the file result)").tag(LiveEngine.Quality.high)
                }
                Caption(model.liveLayoutText)
                Picker("Listen to", selection: $model.liveCaptureAll) {
                    Text("The Music app only").tag(false)
                    Text("All Mac audio").tag(true)
                }
                Caption("If Drumless can't hear the Music app on its own, it switches to all Mac audio and mutes other apps while live mode plays.")
                Picker("Drum removal", selection: $model.liveStrength) {
                    ForEach(LiveStrength.allCases) { s in Text(s.label).tag(s.value) }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { cacheSize.value = StemCache.totalSize() }
    }
}

@MainActor
private struct ClickSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var devices = LocalState<[AudioOutputDevice]>([])

    var body: some View {
        Form {
            Section("Where the click plays") {
                Picker("Click and cues", selection: Binding(get: { model.clickOutputTarget }, set: { model.setClickOutput($0) })) {
                    Text("With the music").tag(ClickOutput.Target?.none)
                    ForEach(devices.value) { d in
                        ForEach(Array(stride(from: 0, to: d.channels - 1, by: 2)), id: \.self) { c in
                            Text("\(d.name), channels \(c + 1) and \(c + 2)").tag(ClickOutput.Target?.some(ClickOutput.Target(deviceUID: d.uid, firstChannel: c)))
                        }
                    }
                }
                Caption("Send the click to its own output, such as channels 3 and 4 of an audio interface for your in-ear mix, while the music plays on the main output. The two stay in time.")
                Button("Refresh devices") { devices.value = AudioOutputDevice.all() }
            }
            Section("Spoken cues") {
                Toggle("Speak counts and section names", isOn: $model.cues.enabled)
                Group {
                    Toggle("Count the count-in", isOn: $model.cues.countIn)
                    Toggle("Name each section in the bar before it", isOn: $model.cues.sections)
                    Toggle("Count the end of that bar after the name", isOn: $model.cues.countAfterName)
                    Picker("Say the name", selection: $model.cues.leadBars) {
                        Text("1 bar before").tag(1)
                        Text("2 bars before").tag(2)
                    }
                    Toggle("Say \"tempo change\" before a tempo change", isOn: $model.cues.tempoChanges)
                    Picker("Voice", selection: $model.cues.voiceID) {
                        ForEach(CueVoice.options()) { v in Text(v.name).tag(v.id) }
                    }
                    if model.cues.voiceID == nil {
                        Caption("Drumless speaks with your system voice. To hear a Siri voice, choose it under System Settings › Accessibility › Read & Speak › System voice (any Siri voice works, including the Apple Intelligence ones), then press Update words. Apple doesn't let apps pick a Siri voice by name.")
                    } else if CueVoice.isBasic(model.cues.voiceID) {
                        Caption("This is a basic voice. For a natural one, download a Premium or Enhanced voice under System Settings › Accessibility › Read & Speak › System voice › Manage Voices, then pick it here.")
                    }
                    HStack {
                        Button("Update words") { model.updateCueWords() }
                            .help("Speak the words again, for example after choosing another system voice")
                        Button("Use your own recordings…") { model.importCueRecordings() }
                        if model.cueRecordingCount > 0 {
                            Button("Remove recordings") { model.clearCueRecordings() }
                            Text("\(model.cueRecordingCount) words recorded").foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("Cue volume")
                        Slider(value: $model.cueVolume, in: 0...1)
                    }
                }
                .disabled(!model.cues.enabled)
                CueProblemCaption(voice: model.cueVoice)
            }
        }
        .formStyle(.grouped)
        .onAppear { devices.value = AudioOutputDevice.all() }
    }
}

@MainActor
private struct TempoSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("Online tempo databases") {
                Toggle("Look up song tempos online", isOn: $model.lookUpTempos)
                Caption("For a song without a saved tempo, Drumless asks free databases for its BPM, so the click locks within a few beats. It sends the title and artist, and to ReccoBeats the recording's ISRC code. The click still follows the audio and ignores a tempo the song doesn't match.")
                Toggle("Deezer (no account needed)", isOn: $model.tempoSources.deezer).disabled(!model.lookUpTempos)
                Toggle("ReccoBeats (no account needed)", isOn: $model.tempoSources.reccoBeats).disabled(!model.lookUpTempos)
                Toggle("GetSongBPM (free API key)", isOn: $model.tempoSources.getSongBPM).disabled(!model.lookUpTempos)
                if model.tempoSources.getSongBPM {
                    SecureField("GetSongBPM API key", text: $model.getSongBPMKey)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 4) {
                        Text("Get a free key at")
                        Link("getsongbpm.com/api", destination: URL(string: "https://getsongbpm.com/api")!)
                        Text("· Tempo data by GetSongBPM.com. The key is stored in your keychain.")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Caption("When two databases agree, the click locks faster. Music's own BPM field (Get Info › BPM) and \"Save as this song's tempo\" in the metronome menu come first.")
            }
            Section("Saved tempos and song maps") {
                HStack {
                    Text("Confirmed by listening: \(model.savedTempoCount) · set by you: \(model.songTempoCount) · song maps: \(model.structures.count)")
                    Spacer()
                    Button("Forget all") { model.forgetSavedTempos(); model.structures.removeAll() }
                        .disabled(model.savedTempoCount == 0 && model.songTempoCount == 0 && model.structures.count == 0)
                }
                Caption("Once Drumless confirms a song's tempo and beat 1, the next play starts the click on beat 1, accented. Drumless saves beat 1 again whenever you move it.")
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
private struct MIDISettings: View {
    @ObservedObject var midi: MIDIInput

    var body: some View {
        Form {
            Section("MIDI control") {
                Toggle("Control Drumless with MIDI", isOn: $midi.enabled)
                Caption(midi.sources.isEmpty ? "No MIDI devices connected." : "Listening to: " + midi.sources.joined(separator: ", "))
                if let m = midi.lastMessage { Caption("Last message: \(m)") }
            }
            Section("Actions") {
                ForEach(MIDIAction.allCases) { a in
                    HStack {
                        Text(a.name)
                        Spacer()
                        Text(midi.learning == a ? "Press a pedal, pad or key…" : (midi.bindings[a]?.label ?? "not set"))
                            .foregroundStyle(.secondary).font(.callout)
                        Button(midi.learning == a ? "Cancel" : "Learn") { midi.learn(midi.learning == a ? nil : a) }
                        if midi.bindings[a] != nil { Button("Clear") { midi.clear(a) } }
                    }
                    .disabled(!midi.enabled)
                }
                Caption("Press Learn, then the pedal, pad or key you want. A controller (like a sustain pedal) triggers once per press.")
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
private struct AboutSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("Permissions") {
                HStack {
                    Text("Music library access")
                    Spacer()
                    Button("Open Settings") { model.openPrivacySettings("Privacy_Media") }
                }
                HStack {
                    Text("Control of the Music app (Automation)")
                    Spacer()
                    Button("Open Settings") { model.openPrivacySettings("Privacy_Automation") }
                }
                HStack {
                    Text("System audio recording (live mode)")
                    Spacer()
                    Button("Open Settings") { model.openPrivacySettings("Privacy_ScreenCapture") }
                }
            }
            Section("About") {
                Caption("Drumless removes drums with Deezer's Spleeter 4-stem model (MIT License), converted to run on your Mac with Core ML. Live mode processes Apple Music audio in memory and plays it back at once. It never records or saves it. Song maps of Apple Music songs store a loudness outline and timings, not audio.")
            }
        }
        .formStyle(.grouped)
    }
}
