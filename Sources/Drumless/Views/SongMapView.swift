import DrumlessCore
import SwiftUI

extension SongSection.Kind {
    var color: Color {
        switch self {
        case .intro, .outro, .interlude: return Color(white: 0.55)
        case .verse: return Theme.music
        case .preChorus: return Color(red: 0.3, green: 0.75, blue: 0.7)
        case .chorus: return Theme.accent
        case .bridge: return Color(red: 0.7, green: 0.5, blue: 1.0)
        case .solo: return Color(red: 1.0, green: 0.45, blue: 0.6)
        case .instrumental: return Color(red: 0.45, green: 0.55, blue: 1.0)
        case .breakdown: return Color(red: 0.75, green: 0.6, blue: 0.45)
        case .part: return Color(red: 0.45, green: 0.85, blue: 0.5)
        }
    }
}

/// "1:23.4" (or "83.4") to seconds.
func parseTime(_ s: String) -> Double? {
    let t = s.trimmingCharacters(in: .whitespaces)
    let parts = t.split(separator: ":")
    if parts.count == 2, let m = Double(parts[0]), let x = Double(parts[1]), m >= 0, x >= 0, x < 60 { return m * 60 + x }
    if parts.count == 1, let x = Double(parts[0]), x >= 0 { return x }
    return nil
}

func formatTimeTenths(_ t: Double) -> String {
    let x = max(0, t)
    return String(format: "%d:%04.1f", Int(x) / 60, x.truncatingRemainder(dividingBy: 60))
}

/// The song's sections as coloured bands, the intro and outro shaded, tempo changes flagged.
/// Click a section to jump there; double-click to loop it (songs stored as files).
@MainActor
struct SectionLane: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let d = max(model.duration, 1)
            if let s = model.structure, !s.sections.isEmpty {
                let labels = s.displayLabels()
                ZStack(alignment: .topLeading) {
                    ForEach(Array(s.sections.enumerated()), id: \.offset) { i, sec in
                        let x0 = CGFloat(model.transportTime(sec.start) / d) * w
                        let end = i + 1 < s.sections.count ? s.sections[i + 1].start : s.duration
                        let x1 = CGFloat(min(model.transportTime(end), d) / d) * w
                        let bw = max(2, x1 - x0 - 1)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(sec.kind.color.opacity(model.currentSectionIndex == i ? 0.85 : 0.45))
                            .frame(width: bw, height: h)
                            .overlay(alignment: .leading) {
                                if bw > 34 {
                                    Text(labels[i]).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                                        .foregroundStyle(.black.opacity(0.8)).padding(.leading, 4)
                                }
                            }
                            .offset(x: x0)
                            .onTapGesture(count: 2) { model.loopSection(i) }
                            .onTapGesture { model.jump(toSection: i) }
                            .help("\(labels[i]) at \(formatTimeTenths(sec.start)). Click to jump there\(model.mode == .offline ? ", double-click to loop it" : "").")
                    }
                    ForEach(Array(s.tempo.dropFirst().enumerated()), id: \.offset) { _, seg in
                        let x = CGFloat(model.transportTime(seg.start) / d) * w
                        Image(systemName: "flag.fill").font(.system(size: 9)).foregroundStyle(.white)
                            .offset(x: x - 1, y: -1)
                            .help("Tempo changes to \(seg.bpm.map { String(format: "%.1f BPM", $0) } ?? "free time") at \(formatTimeTenths(seg.start))")
                    }
                }
            } else {
                Text(model.mode == .live ? "Sections appear after the song has played once." : "No sections found.")
                    .font(.caption).foregroundStyle(.secondary).frame(width: w, height: h)
            }
        }
    }
}

/// Live songs: the loudness outline (saved from an earlier play or collected now), the intro and
/// outro shaded, the playhead. Click to jump (Music jumps too).
@MainActor
struct LiveOverview: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let outline = (model.structure?.outline.isEmpty == false) ? model.structure!.outline : model.liveOutline
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    guard !outline.isEmpty else { return }
                    let n = outline.count
                    var p = Path()
                    for i in 0..<n {
                        let x = CGFloat(i) / CGFloat(n) * size.width
                        let v = CGFloat(outline[i]) * size.height * 0.9
                        p.addRect(CGRect(x: x, y: (size.height - v) / 2, width: max(1, size.width / CGFloat(n)), height: max(1, v)))
                    }
                    ctx.fill(p, with: .color(Theme.music.opacity(0.75)))
                }
                IntroOutroShade(width: w, height: h)
                Playhead(clock: model.clock, duration: model.duration, width: w, height: h)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                guard w > 0, model.duration > 0 else { return }
                model.seek(to: Double(min(max(0, v.location.x), w) / w) * model.duration)
            })
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.panelStroke))
    }
}

/// Intro and outro darkened on an overview.
@MainActor
struct IntroOutroShade: View {
    @EnvironmentObject var model: AppModel
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        let d = max(model.duration, 1)
        ZStack(alignment: .topLeading) {
            if let i = model.structure?.introEnd ?? model.liveHeldIntroEnd {
                Rectangle().fill(Color.black.opacity(0.35)).frame(width: max(0, CGFloat(model.transportTime(i) / d) * width), height: height)
            }
            if let o = model.structure?.outroStart {
                let x = CGFloat(model.transportTime(o) / d) * width
                Rectangle().fill(Color.black.opacity(0.35)).frame(width: max(0, width - x), height: height).offset(x: x)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Under the overview: skip buttons, the sections, the tempos, and the editor.
@MainActor
struct SongMapBar: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var editing = LocalState(false)

    /// "Part 2 of 2: 99.0 BPM from 1:59.7", while the click follows the map.
    private func partText(_ s: SongStructure) -> String? {
        guard let i = model.tempoPart, s.tempo.indices.contains(i) else { return nil }
        let seg = s.tempo[i]
        let bpm = seg.bpm.map { String(format: "%.1f BPM", $0) } ?? "free time"
        return "Part \(i + 1) of \(s.tempo.count): \(bpm) from \(formatTimeTenths(seg.start))"
    }

    static func segmentText(_ seg: TempoSegment) -> String {
        let bpm = seg.bpm.map { String(format: "%.1f BPM", $0) } ?? "free time"
        return "\(formatTimeTenths(seg.start))   \(bpm)" + (seg.bpm != nil && seg.beatsPerBar != 4 ? ", \(seg.beatsPerBar) beats per bar" : "")
    }

    private var tempoText: String {
        if let s = model.structure, !s.tempo.isEmpty {
            return s.tempo.map { "\(formatTimeTenths($0.start)) \($0.bpm.map { String(format: "%.1f", $0) } ?? "free")" }.joined(separator: " · ")
        }
        return ""
    }

    var body: some View {
        HStack(spacing: 8) {
            if model.structure?.introEnd != nil {
                Button { model.skipIntro() } label: { Label("Skip intro", systemImage: "forward.end") }
                    .help("Jump to one bar before the intro ends, so the click counts you in")
            }
            Button { model.previousSection() } label: { Image(systemName: "backward.end") }.help("Previous section").accessibilityLabel("Previous section")
                .disabled(model.structure?.sections.isEmpty ?? true)
            Button { model.nextSection() } label: { Image(systemName: "forward.end") }.help("Next section").accessibilityLabel("Next section")
                .disabled(model.structure?.sections.isEmpty ?? true)
            if let s = model.structure, s.tempo.count > 1 {
                // every tempo change with its time; choosing one plays from there
                Menu {
                    ForEach(Array(s.tempo.enumerated()), id: \.offset) { i, seg in
                        Button(Self.segmentText(seg) + (model.tempoPart == i ? "   (playing)" : "")) { model.jump(toSongTime: seg.start) }
                    }
                } label: {
                    Text(partText(s) ?? tempoText).font(.caption.monospacedDigit()).lineLimit(1).truncationMode(.tail)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .help("\(s.tempo.count) tempos. Choose one to play from there.")
            } else {
                Text(tempoText).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .help(tempoText)
            }
            Spacer(minLength: 4)
            if let note = model.structureNote { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Menu {
                Button("Intro ends here") { model.setIntroEndHere() }
                Button("Outro starts here") { model.setOutroStartHere() }
                if model.structure?.introEnd != nil { Button("No intro") { model.clearIntro() } }
                if model.structure?.outroStart != nil { Button("No outro") { model.clearOutro() } }
                Divider()
                Button("Edit song map…") { editing.value = true }
                Button("Export tempo map as MIDI…") { model.exportMIDI() }.disabled(model.structure == nil)
            } label: { Label("Song map", systemImage: "map") }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
        }
        .controlSize(.small)
        .sheet(isPresented: $editing.value) { SongMapEditor().environmentObject(model) }
    }
}

/// The editor's working copy: a class with @Published fields used through @StateObject, because
/// SwiftUI's State wrapper is a macro the Command Line Tools can't expand (see LocalState).
final class SongMapDraft: ObservableObject {
    @Published var draft = SongStructure(duration: 1)
    @Published var loaded = false
    @Published var introText = ""
    @Published var outroText = ""
    @Published var tempoChanged = false
    @Published var sectionsChanged = false
    @Published var endsChanged = false
    /// Bumped when rows are added, removed or reordered, so the rows are rebuilt.
    @Published var rows = 0
}

/// The text a row is editing.
final class RowText: ObservableObject {
    @Published var start = ""
    @Published var bpm = ""
}

/// Edit the tempo map, sections, intro and outro by hand. Changes apply when you press Save.
@MainActor
struct SongMapEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var st = SongMapDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Song map").font(.title3.weight(.semibold))
            Text("Times are minutes:seconds. Playhead: \(formatTimeTenths(model.songTime(model.position)))")
                .font(.caption).foregroundStyle(.secondary)
            GroupBox("Intro and outro") {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("Intro ends")
                        TextField("none", text: $st.introText).frame(width: 80).onChange(of: st.introText) { _, _ in st.endsChanged = true }
                        Button("Playhead") { st.introText = formatTimeTenths(model.songTime(model.position)) }
                        Button("None") { st.introText = "" }
                    }
                    GridRow {
                        Text("Outro starts")
                        TextField("none", text: $st.outroText).frame(width: 80).onChange(of: st.outroText) { _, _ in st.endsChanged = true }
                        Button("Playhead") { st.outroText = formatTimeTenths(model.songTime(model.position)) }
                        Button("None") { st.outroText = "" }
                    }
                }
                .padding(4)
            }
            GroupBox("Tempo") {
                VStack(alignment: .leading, spacing: 6) {
                    // rebuilt after a row is added or removed, so each row reads its own times again
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(st.draft.tempo.enumerated()), id: \.offset) { i, _ in
                            TempoRow(seg: element($st.draft.tempo, i, TempoSegment(start: 0, bpm: 120)), first: i == 0, changed: $st.tempoChanged) {
                                if i < st.draft.tempo.count { st.draft.tempo.remove(at: i); st.tempoChanged = true; st.rows += 1 }
                            }
                        }
                    }
                    .id(st.rows)
                    Button("Add a tempo change at the playhead") {
                        let t = model.songTime(model.position)
                        let bpm = st.draft.segment(at: t)?.bpm ?? model.displayBPM ?? 120
                        st.draft.tempo.append(TempoSegment(start: t, bpm: bpm, beatsPerBar: model.metronome.beatsPerBar, barLine: t))
                        st.draft.tempo.sort { $0.start < $1.start }
                        st.tempoChanged = true
                        st.rows += 1
                    }
                }
                .padding(4)
            }
            GroupBox("Sections") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(st.draft.sections.enumerated()), id: \.offset) { i, _ in
                            SectionRow(sec: element($st.draft.sections, i, SongSection(start: 0, kind: .verse)), changed: $st.sectionsChanged) {
                                if i < st.draft.sections.count { st.draft.sections.remove(at: i); st.sectionsChanged = true; st.rows += 1 }
                            }
                        }
                    }
                    .id(st.rows)
                }
                .frame(maxHeight: 220)
                Button("Add a section at the playhead") {
                    st.draft.sections.append(SongSection(start: model.songTime(model.position), kind: .verse))
                    st.draft.sections.sort { $0.start < $1.start }
                    st.sectionsChanged = true
                    st.rows += 1
                }
                .padding(4)
            }
            HStack {
                Button("Back to detected") { model.revertStructure(); dismiss() }
                    .help(model.mode == .live ? "Forget your changes. Drumless maps the song again the next time it plays to the end." : "Forget your changes and map the song again")
                Button("Export MIDI…") { apply(); model.exportMIDI() }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { apply(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            guard !st.loaded else { return }
            st.loaded = true
            st.draft = model.structure ?? SongStructure(duration: max(model.duration, 1),
                                                        tempo: [TempoSegment(start: 0, bpm: model.displayBPM, beatsPerBar: model.metronome.beatsPerBar, barLine: 0)])
            st.introText = st.draft.introEnd.map(formatTimeTenths) ?? ""
            st.outroText = st.draft.outroStart.map(formatTimeTenths) ?? ""
            st.endsChanged = false
        }
    }

    /// A binding to element i that stays safe while rows are removed.
    private func element<T>(_ array: Binding<[T]>, _ i: Int, _ fallback: T) -> Binding<T> {
        Binding(get: { i < array.wrappedValue.count ? array.wrappedValue[i] : fallback },
                set: { if i < array.wrappedValue.count { array.wrappedValue[i] = $0 } })
    }

    private func apply() {
        let d = st.draft
        let intro = parseTime(st.introText), outro = parseTime(st.outroText)
        let t = st.tempoChanged, s = st.sectionsChanged, e = st.endsChanged
        guard t || s || e else { return }
        model.editStructure(tempo: t, sections: s, introOutro: e) { x in
            if t { x.tempo = d.tempo }
            if s { x.sections = d.sections }
            if e { x.introEnd = intro; x.outroStart = outro }
        }
    }
}

@MainActor
private struct TempoRow: View {
    @Binding var seg: TempoSegment
    let first: Bool
    @Binding var changed: Bool
    let remove: () -> Void
    @StateObject private var text = RowText()
    var body: some View {
        HStack(spacing: 8) {
            TextField("0:00.0", text: $text.start).frame(width: 70).disabled(first).accessibilityLabel("Start time")
                .onChange(of: text.start) { _, v in if let t = parseTime(v), abs(t - seg.start) > 0.01 { seg.start = t; seg.barLine = t; changed = true } }
            TextField("BPM", text: $text.bpm).frame(width: 60).accessibilityLabel("Tempo in BPM")
                .onChange(of: text.bpm) { _, v in if let b = Double(v), b >= 30, b <= 300, b != seg.bpm { seg.bpm = b; changed = true } }
            Text("BPM")
            Picker("", selection: Binding(get: { seg.beatsPerBar }, set: { seg.beatsPerBar = $0; changed = true })) {
                ForEach(1...12, id: \.self) { Text("\($0)/4").tag($0) }
            }
            .frame(width: 80).labelsHidden()
            Toggle("Free time", isOn: Binding(get: { seg.bpm == nil }, set: { seg.bpm = $0 ? nil : (Double(text.bpm) ?? 120); changed = true }))
                .toggleStyle(.checkbox)
            Spacer()
            if !first { Button(action: remove) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove this tempo change") }
        }
        .onAppear {
            text.start = formatTimeTenths(seg.start)
            text.bpm = seg.bpm.map { String(format: "%.2f", $0) } ?? ""
        }
    }
}

@MainActor
private struct SectionRow: View {
    @Binding var sec: SongSection
    @Binding var changed: Bool
    let remove: () -> Void
    @StateObject private var text = RowText()
    var body: some View {
        HStack(spacing: 8) {
            TextField("0:00.0", text: $text.start).frame(width: 70).accessibilityLabel("Start time")
                .onChange(of: text.start) { _, v in if let t = parseTime(v), abs(t - sec.start) > 0.01 { sec.start = t; changed = true } }
            Picker("", selection: Binding(get: { sec.kind }, set: { sec.kind = $0; changed = true })) {
                ForEach(SongSection.Kind.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .frame(width: 130).labelsHidden()
            TextField("Name (optional)", text: Binding(get: { sec.label }, set: { sec.label = $0; changed = true })).frame(width: 150)
            Spacer()
            Button(action: remove) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).accessibilityLabel("Remove this section")
        }
        .onAppear { text.start = formatTimeTenths(sec.start) }
    }
}
