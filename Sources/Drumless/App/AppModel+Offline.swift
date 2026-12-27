import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Songs stored as files: separation, caching, installing a prepared track, WAV export.
extension AppModel {
    // MARK: - offline (local file) path

    func processLocal(url: URL, bpmTag: Int) {
        mode = .processing
        progress = 0
        progressStage = "Opening…"
        sourceDescription = url.lastPathComponent
        currentURL = url
        cancelFlag.store(0)
        let cancel = cancelFlag
        let songTitle = title
        if model == nil { progressStage = "Preparing the drum-separation model (first launch only)…" }
        let reporter = ProgressReporter { [weak self] p, stage in
            Task { @MainActor in
                guard let self = self, self.mode == .processing else { return }
                self.progress = p
                if let s = stage { self.progressStage = s }
            }
        }
        work = Task {
            guard let model = await self.requireModel() else { self.mode = .empty; return }
            if Task.isCancelled { return }
            self.progressStage = "Opening…"
            // your own tempo for the song wins over Music's BPM field
            self.songTempoOverride = self.currentTempoKey.flatMap { self.songTempos.override($0) }
            let tag = self.songTempoOverride ?? (bpmTag > 0 ? Double(bpmTag) : nil)
            let store = self.structures, key = self.currentTempoKey
            let result: Result<PreparedTrack, Error> = await Task.detached(priority: .userInitiated) { () -> Result<PreparedTrack, Error> in
                Result {
                    try AppModel.prepareTrack(url: url, model: model, metadataBPM: tag, title: songTitle, structures: store, structureKey: key,
                                              cancelled: { cancel.load() != 0 }, report: { p, stage in reporter.report(p, stage) })
                }
            }.value
            if cancel.load() != 0 { return }
            switch result {
            case .success(let p): self.install(p)
            case .failure(let e):
                self.mode = .empty
                if (e as? SeparationError) == .cancelled { return }
                self.alertMessage = e.localizedDescription
            }
        }
    }

    /// Decode, separate and analyse a song file (or open its saved drumless version). Any thread.
    nonisolated static func prepareTrack(url: URL, model: CoreMLDrumModel, metadataBPM tag: Double?, title: String,
                                         structures: SongStructureStore? = nil, structureKey: String? = nil,
                                         cancelled: @escaping () -> Bool, report: @escaping (Double, String?) -> Void) throws -> PreparedTrack {
        var p = try prepareStems(url: url, model: model, metadataBPM: tag, title: title, cancelled: cancelled, report: report)
        // the song map: saved, or analysed now from the stems (and saved)
        if let store = structures, let key = structureKey {
            let saved = store.get(key)
            if let s = saved, (s.analysisVersion ?? 1) >= StructureAnalyzer.version {
                p.structure = s
            } else {
                // none yet, or made by an older analysis: map again, keeping your edits
                if cancelled() { throw SeparationError.cancelled }
                report(0.97, "Finding the song's parts…")
                var s = analyzeStructure(track: p.track, analysis: p.analysis, beatsPerBar: p.analysis.beatsPerBar, duration: p.track.drumless.duration)
                if let old = saved { s = s.keepingEdits(of: old) }
                store.set(key, s)
                p.structure = s
            }
        }
        return p
    }

    /// Key of a song's structure and tempos (the same for a file wherever it is opened from).
    nonisolated static func songKey(_ item: LibraryTrack) -> String {
        TempoCache.key(persistentID: item.id, title: item.title, artist: item.artist, duration: item.duration)
    }

    nonisolated static func prepareStems(url: URL, model: CoreMLDrumModel, metadataBPM tag: Double?, title: String,
                                         cancelled: @escaping () -> Bool, report: @escaping (Double, String?) -> Void) throws -> PreparedTrack {
        if let cached = StemCache.load(for: url) {
            report(0.3, "Opening saved drumless track…")
            var drums = cached.drums
            if drums == nil {
                // saved before drums were stored: rebuild them from the original
                let mix = try TrackLoader.decode(url, progress: { report(0.3 + 0.6 * $0, nil) }, isCancelled: cancelled)
                if mix.count == cached.drumless.count { drums = mix.subtracting(cached.drumless) }
            }
            if cancelled() { throw SeparationError.cancelled }
            if let dr = drums {
                let dl = cached.drumless
                return PreparedTrack(track: TrackAudio(drumless: dl, drums: dr), analysis: cached.meta.analysis,
                                     waveDrumless: AudioFileLoader.peaks(dl, columns: 1600),
                                     waveDrums: AudioFileLoader.peaks(dr, columns: 1600), fromCache: true)
            }
        }
        report(0, "Reading audio…")
        let mix = try TrackLoader.decode(url, progress: { report(0.08 * $0, nil) }, isCancelled: cancelled)
        if cancelled() { throw SeparationError.cancelled }
        report(0.08, "Removing drums…")
        let sep = OfflineSeparator(predictor: model)
        let out = try sep.separate(mix, progress: { report(0.08 + 0.86 * $0, nil) }, isCancelled: cancelled)
        report(0.95, "Finding the beat…")
        let analysis = RhythmAnalyzer.analyze(out.features, beatsPerBar: 4, metadataBPM: tag)
        let drums = mix.subtracting(out.drumless)
        StemCache.store(for: url, drumless: out.drumless, drums: drums, analysis: analysis, title: title)
        return PreparedTrack(track: TrackAudio(drumless: out.drumless, drums: drums), analysis: analysis,
                             waveDrumless: AudioFileLoader.peaks(out.drumless, columns: 1600),
                             waveDrums: AudioFileLoader.peaks(drums, columns: 1600), fromCache: false)
    }

    func install(_ p: PreparedTrack) {
        track = p.track
        analysis = p.analysis
        structure = p.structure
        duration = p.track.drumless.duration
        waveDrumless = p.waveDrumless
        waveDrums = p.waveDrums
        position = 0
        loopA = nil; loopB = nil; loopEnabled = false
        var m = metronome
        m.tempoMultiplier = 1; m.manualBPM = nil; m.downbeatShift = 0; m.beatsPerBar = p.analysis.beatsPerBar
        if m.mode == .steady { m.mode = .followSong }
        metronome = m
        engine.load(p.track)
        engine.setRate(speed)
        rebuildSchedule()
        applyGains()
        mode = .offline
        canExport = true
        sourceDescription = (currentURL?.lastPathComponent ?? "") + (p.fromCache ? " · saved" : "")
        if p.analysis.confidence < 0.35 {
            infoMessage = "The beat in this song is hard to follow. Check the click, and use ½×, 2× or Tap if it's off."
        }
        if autoPlay { play() }
        prefetchNext()
    }


    // MARK: - export

    enum ExportKind { case drumless, drums, practiceMix }

    func export(_ kind: ExportKind) {
        guard let t = track else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.wav]
        let base = title.isEmpty ? "Track" : title
        switch kind {
        case .drumless: panel.nameFieldStringValue = "\(base) (drumless).wav"
        case .drums: panel.nameFieldStringValue = "\(base) (drums).wav"
        case .practiceMix: panel.nameFieldStringValue = "\(base) (practice mix).wav"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let sched = schedule
        let mv = Float(musicVolume), dv = Float(drumVolume), cv = Float(clickVolume * clickVolume)
        let sound = metronome.sound
        let clicks = clickEnabled
        Task { [weak self] in
            let failure: String? = await Task.detached(priority: .userInitiated) { () -> String? in
                let data: Data
                switch kind {
                case .drumless:
                    data = WAVWriter.data(left: t.drumless.left, right: t.drumless.right, count: t.count)
                case .drums:
                    data = WAVWriter.data(left: t.drums.left, right: t.drums.right, count: t.count)
                case .practiceMix:
                    let n = t.count
                    let mix = PCMStereo(count: n)
                    for i in 0..<n {
                        mix.left[i] = t.drumless.left[i] * mv + t.drums.left[i] * dv
                        mix.right[i] = t.drumless.right[i] * mv + t.drums.right[i] * dv
                    }
                    if clicks {
                        let bank = (0..<3).map { ClickSynth.samples(sound, level: $0) }
                        for (time, level) in zip(sched.times, sched.levels) {
                            let s = Int(time * Spec.sampleRate)
                            let c = bank[Int(min(level, 2))]
                            for j in 0..<c.count {
                                let k = s + j
                                if k < 0 || k >= n { continue }
                                mix.left[k] += c[j] * cv; mix.right[k] += c[j] * cv
                            }
                        }
                    }
                    data = WAVWriter.data(left: mix.left, right: mix.right, count: n)
                }
                do { try data.write(to: url, options: .atomic) } catch { return error.localizedDescription }
                return nil
            }.value
            if let f = failure { self?.alertMessage = "Export failed: \(f)" }
        }
    }
}
