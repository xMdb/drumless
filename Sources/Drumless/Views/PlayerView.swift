import DrumlessCore
import SwiftUI

@MainActor
struct PlayerView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        FillScroll {
            content.padding(18)
        }
    }

    private var content: some View {
        VStack(spacing: 14) {
            HeaderView()
            if let info = model.infoMessage {
                InfoBanner(text: info) { model.infoMessage = nil }
            }
            if model.mode == .live {
                VStack(spacing: 6) {
                    HStack(spacing: 10) { SectionLane().frame(height: 18); CalloutsControl() }
                    LiveOverview().frame(height: 64)
                    LiveStripView().frame(height: 84)
                }
            } else {
                VStack(spacing: 6) {
                    HStack(spacing: 10) { SectionLane().frame(height: 18); CalloutsControl() }
                    WaveformView().frame(height: 140)
                }
            }
            SongMapBar()
            TransportView()
            // the live (or practice) panel takes the room first; the metronome gets the rest
            HStack(alignment: .top, spacing: 12) {
                MixPanel().frame(minWidth: 220, maxWidth: 260)
                MetronomePanel().frame(minWidth: 320, maxWidth: .infinity)
                Group {
                    if model.mode == .live { LivePanel() } else { PracticePanel() }
                }
                .frame(minWidth: 340, maxWidth: 440)
                .layoutPriority(1)
            }
            .frame(maxHeight: .infinity)
        }
    }
}

@MainActor
struct InfoBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.accent)
            Text(text).font(.callout).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(0.12)))
    }
}

@MainActor
struct HeaderView: View {
    @EnvironmentObject var model: AppModel
    private var badgeText: String { model.mode == .live ? "LIVE · drums removed in real time" : "DRUMLESS" }
    var body: some View {
        HStack(spacing: 16) {
            ArtworkView(image: model.artwork, size: 84)
            VStack(alignment: .leading, spacing: 5) {
                Text(model.title).font(.system(size: 24, weight: .bold)).lineLimit(1)
                if !model.artist.isEmpty { Text(model.artist).font(.title3).foregroundStyle(.secondary).lineLimit(1) }
                HStack(spacing: 8) {
                    Badge(text: badgeText, color: model.mode == .live ? Theme.accent : Color.green)
                    Text(model.sourceDescription).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            BigTempoView()
        }
    }
}

@MainActor
struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.2)))
            .foregroundStyle(color)
    }
}

@MainActor
struct BigTempoView: View {
    @EnvironmentObject var model: AppModel
    private var tempoCaption: String {
        if model.metronome.mode == .steady { return "BPM · steady" }
        if let p = model.tempoPartText { return model.tempoPartBPM == nil ? "free time · \(p)" : "BPM · \(p)" }
        if model.mode == .live {
            let st = model.liveStatus
            if st.fromCache { return "BPM · saved for this song" }
            return st.final ? "BPM · locked" : "BPM · settling"
        }
        return "BPM · follows the song"
    }
    private var tempoString: String {
        guard let bpm = model.displayBPM else { return "" }
        if model.mode == .live, !model.liveStatus.final, model.metronome.mode != .steady { return String(format: "≈%.0f", bpm) }
        return String(format: "%.1f", bpm)
    }
    private var emptyCaption: String { model.mode == .live ? "detecting tempo…" : "BPM" }
    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            if model.displayBPM != nil {
                Text(tempoString)
                    .font(.system(size: 44, weight: .heavy, design: .rounded).monospacedDigit())
                    .foregroundStyle(model.clickEnabled ? Theme.accent : .secondary)
                Text(tempoCaption)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("--").font(.system(size: 44, weight: .heavy, design: .rounded)).foregroundStyle(.secondary)
                Text(emptyCaption).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
struct TransportView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 14) {
            PositionLabel(clock: model.clock)
            Button { model.toggleShuffle() } label: { Image(systemName: "shuffle") }
                .buttonStyle(.plain).font(.system(size: 15))
                .foregroundStyle(model.shuffleShown ? Theme.accent : .secondary)
                .help(model.shuffleShown ? "Shuffle is on" : "Shuffle is off")
                .disabled(!model.usesMusicQueue && model.queue == nil)
            Button { model.previousSong() } label: { Image(systemName: "backward.fill") }
                .buttonStyle(.plain).font(.system(size: 18))
                .help("Previous song, or the start of this one after its first seconds (⌘←)")
            Button { model.skipBack() } label: { Image(systemName: Self.skipIcon("gobackward", model.skipBackSeconds)) }
                .buttonStyle(.plain).font(.system(size: 18)).help("Back \(model.skipBackSeconds) s (←)")
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
            .help("Play / Pause (Space)")
            Button { model.skipForward() } label: { Image(systemName: Self.skipIcon("goforward", model.skipForwardSeconds)) }
                .buttonStyle(.plain).font(.system(size: 18)).help("Forward \(model.skipForwardSeconds) s (→)")
            Button { model.nextSong() } label: { Image(systemName: "forward.fill") }
                .buttonStyle(.plain).font(.system(size: 18))
                .help("Next song (⌘→)")
                .disabled(!model.hasNextSong)
            Button { model.cycleRepeat() } label: { Image(systemName: model.repeatShown == .one ? "repeat.1" : "repeat") }
                .buttonStyle(.plain).font(.system(size: 15))
                .foregroundStyle(model.repeatShown == .off ? .secondary : Theme.accent)
                .help(model.repeatShown == .off ? "Repeat is off" : model.repeatShown == .all ? "Repeat all" : "Repeat this song")
                .disabled(!model.usesMusicQueue && model.queue == nil)
            DurationLabel(clock: model.clock, duration: model.duration, remaining: model.showRemaining) { model.showRemaining.toggle() }
            Spacer()
            Toggle(isOn: $model.countIn) { Label("Count-in", systemImage: "4.circle") }
                .toggleStyle(.button)
                .help(model.mode == .live
                      ? "Play one bar of clicks before an Apple Music song starts from the top. It needs the song's saved tempo, so it works from the second play on, and it puts the song about a bar behind Music."
                      : "Play one bar of clicks before the music starts")
            Toggle(isOn: $model.clickEnabled) { Label("Click", systemImage: "metronome") }
                .toggleStyle(.button)
                .help("Metronome on/off (M)")
        }
    }
}

/// Next to the section lane: callouts on or off (lit when on), and the next one coming.
@MainActor
struct CalloutsControl: View {
    @EnvironmentObject var model: AppModel
    private var idle: String {
        guard model.cues.enabled else { return "Callouts off" }
        return model.structure?.sections.isEmpty == false ? "No callouts ahead" : "Needs a song map"
    }
    var body: some View {
        HStack(spacing: 6) {
            Toggle(isOn: $model.cues.enabled) { Label("Callouts", systemImage: "text.bubble") }
                .toggleStyle(.button)
                .controlSize(.small)
                .help("Spoken counts and section names, like a guide track (C). Settings › Click and cues has the voice and the options.")
            NextCalloutLabel(clock: model.clock, idle: idle)
                .frame(width: 150, alignment: .leading)
        }
    }
}

/// "Next: Chorus in 2 bars"; observes only the clock, so the player doesn't redraw with it.
@MainActor
struct NextCalloutLabel: View {
    @ObservedObject var clock: PlaybackClock
    let idle: String
    var body: some View {
        Text(clock.nextCallout.map { "Next: " + $0 } ?? idle)
            .font(.caption.monospacedDigit())
            .foregroundStyle(clock.nextCallout == nil ? Color.secondary : Theme.accent)
            .lineLimit(1)
    }
}

extension TransportView {
    /// SF Symbols has numbered skip arrows for these steps; other steps use the plain arrow.
    static func skipIcon(_ base: String, _ seconds: Int) -> String {
        [5, 10, 15, 30, 45, 60].contains(seconds) ? "\(base).\(seconds)" : base
    }
}

/// The song's length, or what is left of it ("-1:23"); click to switch, like Apple Music.
@MainActor
struct DurationLabel: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    let remaining: Bool
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) {
            Text(remaining ? "-" + formatTime(max(0, duration - clock.position)) : formatTime(duration))
                .font(.system(size: 13).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 46, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help(remaining ? "Time left. Click to show the song's length." : "The song's length. Click to show the time left.")
    }
}

@MainActor
struct MixPanel: View {
    @EnvironmentObject var model: AppModel
    private var drumLabel: String { model.drumVolume < 0.005 ? "removed" : "\(Int(model.drumVolume * 100)) %" }
    var body: some View {
        Panel(title: "Mix", systemImage: "slider.vertical.3") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Original drums")
                    Spacer()
                    Text(drumLabel)
                        .foregroundStyle(model.drumVolume < 0.005 ? Color.green : Theme.accent)
                        .monospacedDigit()
                }
                .font(.callout)
                Slider(value: $model.drumVolume, in: 0...1).tint(Theme.accent)
                HStack(spacing: 6) {
                    Button("None") { model.drumVolume = 0 }
                    Button("Ghost") { model.drumVolume = 0.2 }
                    Button("Full") { model.drumVolume = 1 }
                }
                .controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Band")
                    Spacer()
                    Text("\(Int(model.musicVolume * 100)) %").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                Slider(value: $model.musicVolume, in: 0...1.5).tint(Theme.music)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Click")
                    Spacer()
                    Text("\(Int(model.clickVolume * 100)) %").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                Slider(value: $model.clickVolume, in: 0...1.5).tint(.green)
            }
        }
    }
}

@MainActor
struct MetronomePanel: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var bpmText = LocalState("")

    private var tapDetail: String {
        let n = model.tapCount
        if n == 0 { return "tempo" }
        if n < 3 { return "\(n) of 3…" }
        if model.metronome.mode == .steady, let b = model.metronome.manualBPM { return String(format: "%.1f BPM", b) }
        return "\(n) taps"
    }

    private func submitBPM() {
        model.setManualBPM(Double(bpmText.value.replacingOccurrences(of: ",", with: ".")))
        bpmText.value = ""
    }

    var body: some View {
        Panel(title: "Metronome", systemImage: "metronome") {
            HStack(spacing: 8) {
                TapPad(label: "TAP", detail: tapDetail, onTap: { model.tapTempo(at: $0) })
                    .frame(width: 88, height: 46)
                    .help("Tap the tempo here or with the T key. The click keeps counting from the beat you're on.")
                Button("½×") { model.halfTime() }.help("Half time")
                Button("2×") { model.doubleTime() }.help("Double time")
                TextField("BPM", text: $bpmText.value)
                    .frame(width: 58)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitBPM() }
                    .help("Type a tempo and press Return")
                Button { model.resetTempo() } label: { Image(systemName: "arrow.counterclockwise") }.help("Back to the detected tempo")
                Menu {
                    if model.mode == .offline, (model.structure?.tempo.count ?? 0) > 1 {
                        // one saved tempo would flatten the parts: those are edited in the song map
                        Text("This song has \(model.structure!.tempo.count) tempos. Change a part's tempo in the song map editor.")
                    } else {
                        Button(model.displayBPM.map { String(format: "Save %.1f BPM as this song's tempo", $0) } ?? "Save as this song's tempo") {
                            model.saveSongTempo()
                        }
                        .disabled(model.displayBPM == nil)
                    }
                    if let o = model.songTempoOverride {
                        Button(String(format: "Forget this song's tempo (%.1f BPM)", o)) { model.forgetSongTempo() }
                    }
                } label: { Image(systemName: "bookmark") }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .help("Save a tempo for this song. Drumless uses it first on every play.")
                Spacer()
            }
            Picker("", selection: $model.metronome.mode) {
                Text("Follow the song").tag(MetronomeSettings.Mode.followSong)
                Text("Steady tempo").tag(MetronomeSettings.Mode.steady)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Follow locks the click to the song's tempo and beat, and follows a band that drifts. Steady plays an even grid at the tempo shown.")
            // two rows, so the pickers fit the narrower metronome panel
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Picker("Beats/bar", selection: $model.metronome.beatsPerBar) {
                        ForEach(1...12, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .frame(width: 130)
                    Picker("Clicks", selection: $model.metronome.subdivision) {
                        Text("♩ beats").tag(1)
                        Text("♪ 8ths").tag(2)
                        Text("3 triplets").tag(3)
                        Text("♬ 16ths").tag(4)
                    }
                    .frame(width: 150)
                }
                Picker("Sound", selection: $model.metronome.sound) {
                    ForEach(ClickSound.synthesized) { Text($0.label).tag($0) }
                    Divider()
                    Text(ClickSound.custom.label).tag(ClickSound.custom)
                }
                .frame(width: 200)
            }
            .controlSize(.small)
            if model.metronome.sound == .custom {
                HStack(spacing: 6) {
                    Button(model.customClickNames["accent"].map { "Beat 1: \($0)" } ?? "Choose beat 1 sound…") { model.chooseCustomClick(.accent) }
                        .lineLimit(1).truncationMode(.middle)
                    Button(model.customClickNames["beat"].map { "Beats: \($0)" } ?? "Choose beat sound…") { model.chooseCustomClick(.beat) }
                        .lineLimit(1).truncationMode(.middle)
                    if !model.customClickNames.isEmpty { Button("Clear") { model.clearCustomClicks() } }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .help("Any audio file, such as a one-shot from your DAW or sample library. Drumless uses its first 2 seconds.")
            }
            HStack(spacing: 8) {
                Toggle("Accent beat 1", isOn: $model.metronome.accentDownbeat).toggleStyle(.checkbox)
                Button("Beat 1 here") { model.setDownbeatHere() }.help("Make the beat you're hearing now the first beat of the bar")
                Button("Shift 1") { model.shiftDownbeat() }.help("Move beat 1 to the next beat")
                Spacer()
            }
            .controlSize(.small)
            HStack(spacing: 6) {
                Text("Click timing").font(.callout)
                Button("−10 ms") { model.nudge(ms: -10) }
                Text(String(format: "%+.0f ms", model.metronome.offsetMs)).monospacedDigit().frame(width: 56)
                Button("+10 ms") { model.nudge(ms: 10) }
                Spacer()
            }
            .controlSize(.small)
        }
    }
}

@MainActor
struct PracticePanel: View {
    @EnvironmentObject var model: AppModel
    private var speedLabel: String { "\(Int((model.speed * 100).rounded())) %" }
    private var loopALabel: String { "A " + (model.loopA.map(formatTime) ?? "-") }
    private var loopBLabel: String { "B " + (model.loopB.map(formatTime) ?? "-") }
    var body: some View {
        Panel(title: "Practice", systemImage: "figure.mind.and.body") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Speed")
                    Spacer()
                    Text(speedLabel).monospacedDigit().foregroundStyle(model.speed == 1 ? Color.secondary : Theme.accent)
                    Button { model.speed = 1 } label: { Image(systemName: "arrow.counterclockwise") }.buttonStyle(.plain).disabled(model.speed == 1)
                }
                .font(.callout)
                Slider(value: $model.speed, in: 0.5...1.25, step: 0.05)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Loop").font(.callout)
                    Spacer()
                    Toggle("", isOn: $model.loopEnabled).toggleStyle(.switch).labelsHidden().disabled(model.loopA == nil || model.loopB == nil)
                }
                HStack(spacing: 6) {
                    Button(loopALabel) { model.setLoopA() }.help("Set loop start at the playhead ([)")
                    Button(loopBLabel) { model.setLoopB() }.help("Set loop end at the playhead (])")
                    Button { model.clearLoop() } label: { Image(systemName: "xmark") }.help("Clear loop")
                }
                .controlSize(.small)
                HStack(spacing: 6) {
                    Text("Loop bars:").font(.caption).foregroundStyle(.secondary)
                    ForEach([1, 2, 4, 8], id: \.self) { n in Button("\(n)") { model.loopBars(n) } }
                }
                .controlSize(.small)
                Toggle("Snap loop points to beats", isOn: $model.snapLoopToBeats).toggleStyle(.checkbox).controlSize(.small)
            }
            Menu {
                Button("Drumless track (WAV)…") { model.export(.drumless) }
                Button("Drums only (WAV)…") { model.export(.drums) }
                Button("Practice mix with click (WAV)…") { model.export(.practiceMix) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .disabled(!model.canExport)
            .frame(maxWidth: 160)
        }
    }
}

@MainActor
struct LivePanel: View {
    @EnvironmentObject var model: AppModel
    static func tempoText(_ st: LiveStatus) -> String {
        guard let b = st.bpm, st.locked else { return "listening…" }
        if st.fromCache { return String(format: "%.1f BPM · saved", b) }
        if st.final { return String(format: "%.1f BPM · locked", b) }
        return String(format: "≈%.0f BPM · settling", b)
    }
    private var explanation: String {
        if model.liveFinished { return "Song finished. Press Play or Restart to hear it again." }
        return "Drumless mutes Music and plays the drumless version about a second behind it."
    }
    var body: some View {
        Panel(title: "Live mode", systemImage: "dot.radiowaves.left.and.right") {
            let st = model.liveStatus
            VStack(alignment: .leading, spacing: 6) {
                Text(explanation)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                LevelMeter(level: model.liveFinished ? 0 : st.inputLevel)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    StatRow(label: "Tempo", value: LivePanel.tempoText(st))
                    StatRow(label: "Tempo from", value: model.tempoSourceLabel.isEmpty ? "listening to the song" : model.tempoSourceLabel)
                    if let o = model.originalTempo {
                        GridRow {
                            Text("Original from").foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Text(o.label)
                                if model.songTempoOverride.map({ abs($0 - o.bpm) > 0.05 }) ?? true, model.tempoSourceLabel != o.sources {
                                    Button("Use \(String(format: "%.1f", o.bpm))") { model.useOriginalTempo() }
                                        .controlSize(.mini)
                                        .help("Make the databases' tempo this song's tempo. The click switches to it now and on every play.")
                                }
                            }
                        }
                    }
                    if st.accentsPending {
                        StatRow(label: "Beat 1", value: "finding it… (or press Beat 1 here)")
                    }
                    StatRow(label: "Beats tracked", value: String(st.beats))
                    StatRow(label: "Delay", value: String(format: "%.1f s", max(0, st.streamSeconds - st.playedSeconds)))
                    if st.inferenceSeconds > 0 {
                        StatRow(label: "Model time", value: String(format: "%.0f ms per step", st.inferenceSeconds * 1000))
                    }
                    if st.underruns > 0 {
                        StatRow(label: "Dropouts", value: String(st.underruns))
                    }
                }
                .font(.callout.monospacedDigit())
                if !model.liveSourceLabel.isEmpty {
                    Text("Listening to \(model.liveSourceLabel)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let e = st.error { Text(e).font(.caption).foregroundStyle(.red).lineLimit(3) }
                Picker("Drum removal", selection: $model.liveStrength) {
                    ForEach(LiveStrength.allCases) { s in Text(s.label).tag(s.value) }
                }
                .pickerStyle(.segmented)
                .help("How far Drumless turns the drums down. Stronger removes more drum bleed but can dull instruments that sound like cymbals.")
            }
            Spacer(minLength: 0)
            HStack {
                Button("Restart song") { model.restart() }
                Button("Stop") { model.stopAndDeselect() }
            }
            Text("Songs downloaded as files on your Mac also get speed control, looping and export.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
    }
}

@MainActor
struct StatRow: View {
    let label: String
    let value: String
    var body: some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

@MainActor
struct LevelMeter: View {
    let level: Double
    var body: some View {
        GeometryReader { geo in
            let db = level > 0 ? 20 * log10(level) : -80
            let frac = CGFloat(min(1, max(0, (db + 60) / 60)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color(white: 1, opacity: 0.08))
                Capsule().fill(LinearGradient(colors: [.green, .yellow, Theme.accent], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(2, geo.size.width * frac))
            }
        }
        .frame(height: 6)
        .help("Level of the audio captured from Music")
    }
}

/// Live drum removal strengths (exponent of the drumless gain).
enum LiveStrength: CaseIterable, Identifiable {
    case normal, strong, max
    var id: Self { self }
    var value: Double {
        switch self { case .normal: return 1.0; case .strong: return 1.5; case .max: return 2.4 }
    }
    var label: String {
        switch self { case .normal: return "Normal"; case .strong: return "Strong"; case .max: return "Max" }
    }
}

/// Elapsed time; observes only the playback clock, so the rest of the player doesn't redraw
/// with every tick.
@MainActor
struct PositionLabel: View {
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        Text(formatTime(clock.position)).font(.system(size: 13).monospacedDigit()).foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
    }
}
