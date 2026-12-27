import AppKit
import DrumlessCore
import Foundation
import UniformTypeIdentifiers

/// Song structure (tempo map, sections, intro and outro) for the song playing: loading and saving
/// it, the skip and jump commands, edits, the MIDI export, and the spoken cues built from it.
extension AppModel {
    // MARK: - time

    /// Song time of a transport position. A live song played from its start counts from its
    /// first audible sample (how its structure was saved); everything else uses the position as is.
    func songTime(_ p: Double) -> Double {
        if mode == .live, live?.fromSongStart == true, let s = liveStatus.songStart { return max(0, p - s) }
        return p
    }

    /// Transport position of a song time.
    func transportTime(_ t: Double) -> Double {
        if mode == .live, live?.fromSongStart == true, let s = liveStatus.songStart { return t + s }
        return t
    }

    /// Stretches (song time) the click waits through when "hold through intro and outro" is on.
    var holdRanges: [Range<Double>] {
        guard holdIntroOutro, let s = structure else { return [] }
        var r: [Range<Double>] = []
        if let i = s.introEnd, i > 0 { r.append(0..<i) }
        if let o = s.outroStart { r.append(o..<max(o + 1, s.duration + 60)) }
        return r
    }

    /// First live play with no saved intro: where the held intro ended (song time), once the
    /// drums were heard. Nil when the intro is known, not held, or not over yet.
    var liveHeldIntroEnd: Double? {
        guard mode == .live, holdIntroOutro, structure?.introEnd == nil,
              let h = liveStatus.introHeldUntil, let st = liveStatus.songStart, h > st + 0.5 else { return nil }
        return h - st
    }

    // MARK: - loading and saving

    /// The saved structure of the song about to play (nil: none yet).
    func loadStructure(key: String?, duration: Double) {
        structure = key.flatMap { structures.get($0) }
        liveTempoLog = []
        liveOutline = []
        pushStructureToLive()
    }

    /// Replaces the song's structure, saves it and rebuilds the click and cues.
    func setStructure(_ s: SongStructure?, save: Bool = true) {
        var x = s
        x?.normalize()
        structure = x
        if save, let key = currentTempoKey {
            if let v = x { structures.set(key, v) } else { structures.remove(key) }
        }
        structureChanged()
    }

    func structureChanged() {
        rebuildSchedule()
        pushStructureToLive()
    }

    /// The live tracker gets the saved tempo map (map mode), intro, outro and the hold setting.
    func pushStructureToLive() {
        guard let l = live else { return }
        let s = structure
        l.setStructure(tempo: s?.tempo, introEnd: s?.introEnd, outroStart: s?.outroStart, hold: holdIntroOutro)
    }

    /// A live song has ended: analyse the whole of it (features only, no audio) and save its
    /// structure for the next play. Hand edits are kept.
    func liveSongFeatures(_ f: LiveSongFeatures) {
        guard let key = currentTempoKey, f.features.frames > Int(20 * Spec.frameRate) else { return }
        let old = structures.get(key)
        guard f.complete || old == nil else { return }
        let outline = liveOutline
        let store = structures
        let N = metronome.beatsPerBar
        Task { [weak self] in
            let s: SongStructure = await Task.detached(priority: .utility) {
                let a = RhythmAnalyzer.analyze(f.features, beatsPerBar: N)
                let dur = BeatTracker.frameToSeconds(Double(f.features.frames))
                var st = StructureAnalyzer.analyze(f.features, analysis: a, beatsPerBar: N, duration: dur)
                // stream time to song time (from the first audible sample)
                let d = f.songStart
                st.duration = max(1, dur - d)
                st.tempo = st.tempo.map { var x = $0; x.start = max(0, x.start - d); x.barLine -= d; return x }
                st.sections = st.sections.map { var x = $0; x.start = max(0, x.start - d); return x }
                st.introEnd = st.introEnd.map { $0 - d }
                st.outroStart = st.outroStart.map { $0 - d }
                st.complete = f.complete
                st.outline = outline
                st.normalize()
                return old.map { st.keepingEdits(of: $0) } ?? st
            }.value
            store.set(key, s)
            guard let self = self, self.currentTempoKey == key else { return }
            self.structure = s
            self.structureNote = "Song map saved: \(s.sections.count) sections" + (s.hasTempoChanges ? ", \(s.tempo.count) tempos" : "")
        }
    }

    /// Records the loudness outline of a live song as it plays (for the overview).
    func noteLiveLevel(_ level: Double) {
        guard mode == .live, duration > 0 else { return }
        let buckets = 1600
        if liveOutline.count != buckets { liveOutline = [Float](repeating: 0, count: buckets) }
        let i = min(buckets - 1, max(0, Int(songTime(position) / duration * Double(buckets))))
        let v = Float(min(1, level * 4))
        if v > liveOutline[i] { liveOutline[i] = v }
    }

    /// Tempo changes heard on a first live play, as they happen.
    func noteLiveTempo(_ st: LiveStatus) {
        guard mode == .live, st.locked, let b = st.bpm else { return }
        if let last = liveTempoLog.last, abs(last.bpm / b - 1) < 0.02 { return }
        liveTempoLog.append((songTime(position), b))
    }

    // MARK: - commands

    /// Start one bar before the intro ends, so the click counts you in.
    func skipIntro() {
        guard let s = structure, let i = s.introEnd else { return }
        let bar = s.segment(at: i)?.period.map { $0 * Double(s.segment(at: i)?.beatsPerBar ?? 4) } ?? 2
        seek(to: transportTime(max(0, i - bar)))
        if !isPlaying { play() }
    }

    /// The outro is the end: files stop (or go on to the next song of the folder), live songs end.
    func skipOutro() {
        guard structure?.outroStart != nil else { return }
        if mode == .live {
            let d = duration
            MusicAppBridge.shared.send { try $0.setPosition(max(0, d - 0.3)) }
            return
        }
        if let ctx = folderContext, let next = folders.next(after: ctx.file, in: ctx.root).first {
            playFolderFile(next, root: ctx.root)
        } else {
            pause()
            seek(to: duration)
        }
    }

    func jump(toSection i: Int) {
        guard let s = structure, s.sections.indices.contains(i) else { return }
        jump(toSongTime: s.sections[i].start)
    }

    /// Plays from a song time (a section or tempo change).
    func jump(toSongTime t: Double) {
        seek(to: transportTime(t))
        if !isPlaying { play() }
    }

    /// Loops a section (files only: Apple Music can't loop).
    func loopSection(_ i: Int) {
        guard mode == .offline, let s = structure, s.sections.indices.contains(i) else { return }
        let a = s.sections[i].start
        let b = i + 1 < s.sections.count ? s.sections[i + 1].start : (s.outroStart ?? duration)
        guard b - a > 0.5 else { return }
        loopA = a; loopB = b
        loopEnabled = true
        applyLoop()
        if position < a || position > b { seek(to: a) }
        if !isPlaying { play() }
    }

    var currentSectionIndex: Int? {
        guard let s = structure else { return nil }
        let t = songTime(position)
        return s.sections.lastIndex { $0.start <= t + 0.05 }
    }

    func nextSection() {
        guard let s = structure else { return }
        let t = songTime(position)
        if let i = s.sections.firstIndex(where: { $0.start > t + 0.25 }) { jump(toSection: i) }
    }

    /// Back to the start of this section, or to the one before when it has just begun.
    func previousSection() {
        guard let s = structure, let i = currentSectionIndex else { return }
        let t = songTime(position)
        jump(toSection: t - s.sections[i].start < 2 && i > 0 ? i - 1 : i)
    }

    // MARK: - edits

    /// An edit from the song map editor or the buttons. The parts it touches count as set by
    /// hand, so a new analysis won't replace them.
    func editStructure(tempo: Bool = false, sections: Bool = false, introOutro: Bool = false, _ body: (inout SongStructure) -> Void) {
        var s = structure ?? SongStructure(duration: max(duration, 1))
        if s.duration <= 0 { s.duration = max(duration, 1) }
        body(&s)
        if tempo { s.editedTempo = true }
        if sections { s.editedSections = true }
        if introOutro { s.editedIntroOutro = true }
        s.savedAt = Date()
        setStructure(s)
    }

    func setIntroEndHere() { let t = songTime(position); editStructure(introOutro: true) { $0.introEnd = t } }
    func setOutroStartHere() { let t = songTime(position); editStructure(introOutro: true) { $0.outroStart = t } }
    func clearIntro() { editStructure(introOutro: true) { $0.introEnd = nil } }
    func clearOutro() { editStructure(introOutro: true) { $0.outroStart = nil } }

    /// Drops your edits. Files are analysed again now; a live song is analysed again on its next
    /// complete play.
    func revertStructure() {
        guard let key = currentTempoKey else { return }
        if mode == .offline, let t = track, let a = analysis {
            let N = metronome.beatsPerBar, dur = duration
            Task { [weak self] in
                let s = await Task.detached(priority: .userInitiated) { AppModel.analyzeStructure(track: t, analysis: a, beatsPerBar: N, duration: dur) }.value
                guard let self = self, self.currentTempoKey == key else { return }
                self.setStructure(s)
            }
        } else {
            structures.remove(key)
            structure = nil
            structureChanged()
        }
    }

    /// Structure of a separated song from its stems (no model needed).
    nonisolated static func analyzeStructure(track t: TrackAudio, analysis a: BeatAnalysis, beatsPerBar: Int, duration: Double) -> SongStructure {
        let n = t.count
        let mix = PCMStereo(count: n)
        for i in 0..<n {
            mix.left[i] = t.drumless.left[i] + t.drums.left[i]
            mix.right[i] = t.drumless.right[i] + t.drums.right[i]
        }
        let f = RhythmFeatures.extract(mix: mix, drums: t.drums, drumless: t.drumless)
        return StructureAnalyzer.analyze(f, analysis: a, beatsPerBar: beatsPerBar, duration: duration)
    }

    // MARK: - MIDI export

    /// Saves the tempo map, time signatures, section markers and the click as a MIDI file.
    func exportMIDI() {
        guard let s = structure else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "mid") ?? .data]
        panel.nameFieldStringValue = (title.isEmpty ? "Song" : title) + " tempo map.mid"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let click = mode == .offline ? schedule : nil
        let data = MIDIFileWriter.data(s, click: click, title: title)
        do { try data.write(to: url, options: .atomic) } catch { alertMessage = "Couldn't save the MIDI file: \(error.localizedDescription)" }
    }

    // MARK: - cues

    /// Shifts bar positions by the "Shift 1" correction (the cue grid has to match the click).
    func shifted(_ g: BeatGrid, by shift: Int) -> BeatGrid {
        guard shift != 0 else { return g }
        var out = g
        for i in out.barPositions.indices where out.barPositions[i] >= 0 {
            let N = max(1, out.meters[i])
            out.barPositions[i] = ((out.barPositions[i] - shift) % N + N) % N
        }
        return out
    }

    /// Spoken cues for a song stored as a file (song time).
    func rebuildCues(grid: BeatGrid) {
        guard cues.enabled, let s = structure else { engine.setCues(.empty); return }
        let loop: Range<Double>? = loopEnabled ? (loopA ?? 0)..<(loopB ?? 0) : nil
        let c = CueBuilder.cues(grid: grid, sections: s.sections, tempo: s.tempo, settings: cues, lengths: cueVoice.lengths,
                                hold: holdRanges, loop: loop.flatMap { $0.isEmpty ? nil : $0 })
        engine.setCues(c)
    }

    /// Spoken cues for the live song (stream time): from the click's beats and bar lines and the
    /// saved sections.
    func rebuildLiveCues(schedule sched: ClickSchedule, bars: [Double]) {
        guard cues.enabled, let s = structure, live?.fromSongStart == true, let st = liveStatus.songStart, !bars.isEmpty else {
            engine.setLiveCues(.empty); return
        }
        let off = metronome.offsetMs / 1000
        var g = BeatGrid()
        var bi = 0
        var pos = -1
        let N = max(1, metronome.beatsPerBar)
        for (t, l) in zip(sched.times, sched.levels) where l <= 1 {
            let raw = t - off
            while bi < bars.count && bars[bi] < raw - 0.02 { bi += 1 }
            if bi < bars.count && abs(bars[bi] - raw) < 0.02 { pos = 0 } else if pos >= 0 { pos = (pos + 1) % N }
            g.append(raw, pos, N)
        }
        let toStream = { (x: Double) in x + st }
        let secs = s.sections.map { SongSection(start: toStream($0.start), kind: $0.kind, label: $0.label) }
        let tempo = s.tempo.map { var x = $0; x.start = toStream(x.start); x.barLine = toStream(x.barLine); return x }
        let hold = holdRanges.map { toStream($0.lowerBound)..<toStream($0.upperBound) }
        engine.setLiveCues(CueBuilder.cues(grid: g, sections: secs, tempo: tempo, settings: cues, lengths: cueVoice.lengths, hold: hold))
    }
}
