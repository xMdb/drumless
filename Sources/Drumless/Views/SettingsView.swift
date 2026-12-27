import SwiftUI

@MainActor
struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var cacheSize = LocalState<Int64>(StemCache.totalSize())

    var body: some View {
        Form {
            Section("Playback") {
                Toggle("Start playing as soon as the drumless track is ready", isOn: $model.autoPlay)
                Toggle("Count-in before playback", isOn: $model.countIn)
                Toggle("Snap loop points to beats", isOn: $model.snapLoopToBeats)
            }
            Section("Drum separation") {
                Picker("Run the model on", selection: $model.computeUnitsSetting) {
                    Text("Neural Engine + GPU (fastest)").tag(0)
                    Text("GPU + CPU").tag(1)
                    Text("CPU only").tag(2)
                }
                .onChange(of: model.computeUnitsSetting) { _, _ in model.reloadModel() }
                HStack {
                    Text("Model status")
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
                Picker("Listen to", selection: $model.liveCaptureAll) {
                    Text("The Music app only").tag(false)
                    Text("All Mac audio").tag(true)
                }
                Text("Drumless switches to “All Mac audio” by itself if it can't hear the Music app on its own. Other apps' sounds are muted while live mode plays.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Drum removal", selection: $model.liveStrength) {
                    ForEach(LiveStrength.allCases) { s in Text(s.label).tag(s.value) }
                }
            }
            Section("Song tempos") {
                Toggle("Look up song tempos online", isOn: $model.lookUpTempos)
                Text("For songs Drumless hasn't saved yet, it asks free databases for the BPM, so the click locks in a few beats. It sends only the title and artist (to ReccoBeats also the recording's ISRC). The click still follows the audio: it never uses a tempo the song doesn't match.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Deezer (no account needed)", isOn: $model.tempoSources.deezer)
                    .disabled(!model.lookUpTempos)
                Toggle("ReccoBeats (no account needed)", isOn: $model.tempoSources.reccoBeats)
                    .disabled(!model.lookUpTempos)
                Toggle("GetSongBPM (free API key)", isOn: $model.tempoSources.getSongBPM)
                    .disabled(!model.lookUpTempos)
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
                Text("When two databases agree, the click locks harder. You can also set Music's own BPM field (Get Info › BPM), or use “Save as this song's tempo” in the metronome menu: both are used first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Tempos confirmed by listening: \(model.savedTempoCount) · set by you: \(model.songTempoCount)")
                    Spacer()
                    Button("Forget all") { model.forgetSavedTempos() }
                        .disabled(model.savedTempoCount == 0 && model.songTempoCount == 0)
                }
                Text("Once a song's tempo and beat 1 have been confirmed over 30 s, the click starts with its first beat, accented, next time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
                    Text("System audio recording (Live mode)")
                    Spacer()
                    Button("Open Settings") { model.openPrivacySettings("Privacy_ScreenCapture") }
                }
            }
            Section("About") {
                Text("Drumless removes drums with Deezer's Spleeter 4-stem model (MIT License), converted to run on-device with Core ML. Live mode never records or saves Apple Music audio — it is processed in memory and played back immediately.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 760)
        .onAppear { cacheSize.value = StemCache.totalSize() }
    }
}
