import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Mix levels, metronome settings, tap tempo, beat 1, custom click samples and loops.
extension AppModel {
    // MARK: - mix

    func applyGains() {
        engine.setGains(music: musicVolume, drums: drumVolume, click: clickVolume * clickVolume, clickOn: clickEnabled,
                        cues: cueVolume * cueVolume, cuesOn: cues.enabled)
    }

    // MARK: - metronome

    func metronomeChanged(old: MetronomeSettings) {
        // a new steady tempo (tapped, typed or switched to) carries on from the next beat of the
        // click being heard, keeping its place in the bar
        if metronome.mode != .steady {
            steadyAnchor = nil
        } else if mode == .offline, old.mode != .steady || old.manualBPM != metronome.manualBPM || old.tempoMultiplier != metronome.tempoMultiplier {
            steadyAnchor = nextBeatAnchor(using: old)
        }
        if old.mode != metronome.mode {
            var m = metronome
            if m.mode == .steady && m.manualBPM == nil, let bpm = displayBPM {
                m.manualBPM = (bpm * 10).rounded() / 10
                m.tempoMultiplier = 1
            } else if m.mode == .followSong {
                m.manualBPM = nil
            }
            if m != metronome { metronome = m; return }   // re-enters with the completed settings
        }
        if old.sound != metronome.sound { engine.setClickSound(metronome.sound) }
        if let data = try? JSONEncoder().encode(metronome) { defaults.set(data, forKey: "metronome") }
        rebuildSchedule()
    }

    /// Shifts bar positions by the "Shift 1" correction, the way the click applies it.
    static func shifted(_ g: BeatGrid, by shift: Int) -> BeatGrid {
        guard shift != 0 else { return g }
        var out = g
        for i in out.barPositions.indices where out.barPositions[i] >= 0 {
            let N = max(1, out.meters[i])
            out.barPositions[i] = ((out.barPositions[i] - shift) % N + N) % N
        }
        return out
    }

    func rebuildSchedule() {
        switch mode {
        case .live:
            live?.updateSettings(metronome)
        default:
            guard let a = analysis, duration > 0 else { schedule = .empty; engine.setSchedule(.empty); return }
            // the beats the click plays, with their place in the bar: a song map with tempo
            // changes drives them directly; otherwise the analysis does
            let grid: BeatGrid       // the click's beats, beat 1 where the click accents it
            let s: ClickSchedule
            if metronome.mode == .followSong, let st = structure, st.hasTempoChanges || st.editedTempo {
                let g = TempoMapGrid.beats(st.tempo, to: duration, multiplier: metronome.tempoMultiplier)
                s = MetronomeBuilder.schedule(grid: g, metronome, hold: holdRanges)
                grid = Self.shifted(g, by: metronome.downbeatShift)
            } else {
                let (b, d) = MetronomeBuilder.beats(a, metronome, duration: duration, steadyAnchor: steadyAnchor)
                grid = TempoMapGrid.grid(beats: b, downbeat: d, beatsPerBar: metronome.beatsPerBar)
                let hold = metronome.mode == .followSong ? holdRanges : []
                var unshifted = metronome
                unshifted.downbeatShift = 0      // the grid already has the shift
                s = hold.isEmpty ? MetronomeBuilder.schedule(a, metronome, duration: duration, steadyAnchor: steadyAnchor)
                    : MetronomeBuilder.schedule(grid: grid, unshifted, hold: hold)
            }
            schedule = s
            engine.setSchedule(s)
            // beat and bar marks for the overview (without the click offset). Bar lines are where
            // the click accents beat 1; with no accent, the grid's bar lines.
            let off = metronome.offsetMs / 1000
            var beats: [Double] = [], bars: [Double] = []
            let accented = metronome.accentDownbeat && metronome.beatsPerBar > 1
            for (t, l) in zip(s.times, s.levels) where l <= 1 {
                if l == 0 && accented { bars.append(t - off) } else { beats.append(t - off) }
            }
            if !accented {
                bars = zip(grid.times, grid.barPositions).filter { $0.1 == 0 }.map { $0.0 }
            }
            beatMarks = beats
            barMarks = bars
            refreshCues()
        }
    }

    var displayBPM: Double? {
        // a song with several tempos shows the tempo of the part playing
        if tempoPart != nil { return tempoPartBPM }
        if mode == .live { return liveStatus.bpm.map { metronome.mode == .steady ? (metronome.manualBPM ?? $0) : $0 } }
        guard let a = analysis else { return nil }
        return MetronomeBuilder.displayBPM(a, metronome)
    }

    func halfTime() {
        var m = metronome
        m.tempoMultiplier = m.tempoMultiplier > 1 ? 1 : 0.5
        m.manualBPM = nil
        m.mode = .followSong
        metronome = m
    }

    func doubleTime() {
        var m = metronome
        m.tempoMultiplier = m.tempoMultiplier < 1 ? 1 : 2
        m.manualBPM = nil
        m.mode = .followSong
        metronome = m
    }


    /// `timestamp`: the input event's time (seconds since boot, like `NSEvent.timestamp`), so a
    /// busy main thread can't delay a tap. Taps register on the press, not the release.
    func tapTempo(at timestamp: TimeInterval? = nil) {
        let t = timestamp ?? NSApp.currentEvent?.timestamp ?? ProcessInfo.processInfo.systemUptime
        let bpm = tap.tap(at: t)
        if tapCount != tap.count { tapCount = tap.count }
        guard let b = bpm else { return }
        let rounded = (b * 10).rounded() / 10
        // the same tempo again: nothing to rebuild (keeps every tap cheap)
        if metronome.mode == .steady, metronome.tempoMultiplier == 1, let cur = metronome.manualBPM, abs(cur - rounded) < 0.05 { return }
        var m = metronome
        m.mode = .steady
        m.manualBPM = rounded
        m.tempoMultiplier = 1
        metronome = m
    }

    func nextBeatAnchor(using s: MetronomeSettings) -> MetronomeBuilder.SteadyAnchor? {
        guard let a = analysis, duration > 0 else { return nil }
        let (b, d) = MetronomeBuilder.beats(a, s, duration: duration, steadyAnchor: s.mode == .steady ? steadyAnchor : nil)
        let now = isPlaying ? Double(engine.positionFrames) / Spec.sampleRate : position
        return MetronomeBuilder.anchor(after: now + 0.03, beats: b, downbeat: d, beatsPerBar: s.beatsPerBar, shift: s.downbeatShift)
    }

    func setManualBPM(_ bpm: Double?) {
        var m = metronome
        if let b = bpm, b >= 30, b <= 300 { m.mode = .steady; m.manualBPM = b; m.tempoMultiplier = 1 } else { m.mode = .followSong; m.manualBPM = nil }
        metronome = m
    }

    func resetTempo() {
        var m = metronome
        m.mode = .followSong; m.manualBPM = nil; m.tempoMultiplier = 1; m.offsetMs = 0
        metronome = m
    }

    /// Make the beat under the playhead (or the next one) beat "1".
    func setDownbeatHere() {
        if mode == .live {
            // the live tracker numbers its own beats: make the one being heard "1"
            if metronome.downbeatShift != 0 { metronome.downbeatShift = 0 }
            live?.setDownbeatHere()
            return
        }
        guard mode == .offline, let a = analysis else {
            metronome.downbeatShift = (metronome.downbeatShift + 1) % max(1, metronome.beatsPerBar)
            return
        }
        let (b, d) = MetronomeBuilder.beats(a, metronome, duration: duration)
        guard !b.isEmpty else { return }
        var idx = 0
        var best = Double.infinity
        for (i, t) in b.enumerated() where abs(t - position) < best { best = abs(t - position); idx = i }
        let N = max(1, metronome.beatsPerBar)
        let currentPos = ((idx - d) % N + N) % N
        metronome.downbeatShift = (((metronome.downbeatShift + currentPos) % N) + N) % N
        persistDownbeat()
    }

    func shiftDownbeat() {
        metronome.downbeatShift = (metronome.downbeatShift + 1) % max(1, metronome.beatsPerBar)
        persistDownbeat()
    }

    func persistDownbeat() {
        guard mode == .offline, var a = analysis, let url = currentURL, metronome.mode == .followSong, metronome.tempoMultiplier == 1 else { return }
        a.downbeatIndex = a.downbeatIndex + metronome.downbeatShift
        a.beatsPerBar = metronome.beatsPerBar
        StemCache.updateAnalysis(for: url, analysis: a)
    }

    // MARK: - custom click samples


    func refreshCustomClickNames() {
        var d: [String: String] = [:]
        for r in CustomClicks.Role.allCases { if let n = CustomClicks.name(r) { d[r.rawValue] = n } }
        customClickNames = d
    }

    func chooseCustomClick(_ role: CustomClicks.Role) {
        guard let url = CustomClicks.choose(role) else { return }
        Task { [weak self] in
            let err: String? = await Task.detached(priority: .userInitiated) { () -> String? in
                do { try CustomClicks.importSample(from: url, as: role); return nil } catch { return error.localizedDescription }
            }.value
            guard let self = self else { return }
            if let e = err { self.alertMessage = "Couldn't use that sound: \(e)"; return }
            self.refreshCustomClickNames()
            if self.metronome.sound != .custom { self.metronome.sound = .custom } else { self.engine.setClickSound(.custom, force: true) }
        }
    }

    func clearCustomClicks() {
        CustomClicks.clear()
        refreshCustomClickNames()
        if metronome.sound == .custom { engine.setClickSound(.custom, force: true) }
    }

    func nudge(ms: Double) { metronome.offsetMs = max(-250, min(250, metronome.offsetMs + ms)) }

    // MARK: - loop

    func snapped(_ t: Double) -> Double {
        guard snapLoopToBeats, !schedule.times.isEmpty else { return t }
        let beats = schedule.beatTimes
        let i = beats.firstIndex { $0 >= t } ?? beats.count - 1
        let cands = [beats[max(0, i - 1)], beats[min(i, beats.count - 1)]]
        return cands.min { abs($0 - t) < abs($1 - t) } ?? t
    }

    func setLoopA() {
        loopA = snapped(position)
        if let b = loopB, b <= (loopA ?? 0) { loopB = nil }
        applyLoop()
    }

    func setLoopB() {
        let b = snapped(position)
        if let a = loopA, b > a { loopB = b; loopEnabled = true } else if loopA == nil, b > 0 { loopA = 0; loopB = b; loopEnabled = true }
        applyLoop()
    }

    func clearLoop() { loopA = nil; loopB = nil; loopEnabled = false; applyLoop() }

    /// A stretch dragged on the overview becomes the loop (files only), snapped to beats when
    /// that is on. Playback moves into the loop if it is outside.
    func setLoop(from t0: Double, to t1: Double) {
        guard mode == .offline else { return }
        let a = snapped(max(0, min(t0, t1))), b = snapped(min(duration, max(t0, t1)))
        guard b - a > 0.2 else { return }
        loopA = a; loopB = b; loopEnabled = true
        applyLoop()
        if position < a || position >= b { seek(to: a) }
    }

    /// Loop the bar(s) under the playhead.
    func loopBars(_ bars: Int) {
        guard !barMarks.isEmpty else { return }
        let i = barMarks.lastIndex { $0 <= position + 0.02 } ?? 0
        let a = barMarks[i]
        let j = min(barMarks.count - 1, i + bars)
        let b = j > i ? barMarks[j] : min(duration, a + Double(bars) * 4 * (60 / max(1, displayBPM ?? 120)))
        loopA = a; loopB = b; loopEnabled = true
        applyLoop()
        if !isPlaying { seek(to: a) }
    }

    func applyLoop() {
        if loopEnabled, let a = loopA, let b = loopB, b > a, mode == .offline {
            engine.setLoop(start: Int(a * Spec.sampleRate), end: Int(b * Spec.sampleRate))
            if isPlaying && (position < a || position > b) { seek(to: a) }
        } else {
            engine.setLoop(start: nil, end: nil)
        }
        if cues.enabled && mode == .offline { refreshCues() }   // the cue before the loop's end names its start
    }
}

extension AppModel {
    // MARK: - spoken cues

    func cuesChanged(old: CueSettings) {
        if let d = try? JSONEncoder().encode(cues) { save("cues", d) }
        applyGains()
        if cues.voiceID != old.voiceID || (cues.enabled && !cueVoice.isReady) { cueVoice.prepare(voiceID: cues.voiceID) { [weak self] bank in self?.cueBankReady(bank) } }
        refreshCues()
    }

    /// New cue samples (another voice, your recordings, or fitted to a new tempo): place the
    /// cues again with their timings.
    func cueBankReady(_ bank: SampleBank) {
        engine.setCueBank(bank)
        refreshCues()
    }

    /// Words you recorded yourself, from a folder of audio files named after the words.
    func importCueRecordings() {
        let p = NSOpenPanel()
        p.title = "Use your own recordings"
        p.message = "Pick a folder of audio files named after the words: 1 to 12 (or one to twelve), intro, verse, pre-chorus, chorus, bridge, solo, instrumental, breakdown, interlude, outro, ending, next part, tempo change."
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        guard p.runModal() == .OK, let url = p.url else { return }
        let r = CueRecordings.importFolder(url)
        cueRecordingCount = CueRecordings.recordedWords().count
        if r.matched.isEmpty {
            alertMessage = "No recordings were added. Name each file after its word, such as 1.wav, chorus.wav or tempo change.wav."
        } else if !r.unmatched.isEmpty || !r.failed.isEmpty {
            var parts: [String] = ["Added \(r.matched.count) recorded words."]
            if !r.unmatched.isEmpty { parts.append("These names match no word: \(r.unmatched.prefix(6).joined(separator: ", ")).") }
            if !r.failed.isEmpty { parts.append("These files couldn't be read: \(r.failed.prefix(6).joined(separator: ", ")).") }
            alertMessage = parts.joined(separator: " ")
        }
        cueVoice.reloadRecordings(voiceID: cues.voiceID)
    }

    /// Speaks the words again with the chosen voice (after changing the system voice).
    func updateCueWords() {
        cueVoice.prepare(voiceID: cues.voiceID, again: true) { [weak self] bank in self?.cueBankReady(bank) }
    }

    func clearCueRecordings() {
        CueRecordings.clear()
        cueRecordingCount = 0
        cueVoice.reloadRecordings(voiceID: cues.voiceID)
    }
}
