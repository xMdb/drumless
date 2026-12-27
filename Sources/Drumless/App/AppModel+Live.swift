import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Live mode (Apple Music): the capture session, its tempo hints and song changes.
extension AppModel {
    // MARK: - live path

    func startLive(persistentID: String?, fromNowPlaying: Bool, bpmTag: Int, startAt: Double = 0) {
        let replay = mode == .live
        if !replay {
            mode = .processing
            progress = 0
            progressStage = "Starting live drum removal…"
        }
        sourceDescription = "Apple Music · Live"
        canExport = false
        liveFallbackTried = false
        fallbackStarted = nil
        liveFinished = false
        liveFinishing = false
        pendingNextTrack = nil
        livePersistentID = persistentID
        if model == nil { progressStage = "Preparing the drum-separation model (first launch only)…" }
        work = Task {
            guard let model = await self.requireModel() else { self.mode = .empty; return }
            if Task.isCancelled { return }
            let bridge = MusicAppBridge.shared
            await bridge.launchIfNeeded()
            if Task.isCancelled { return }
            do {
                try self.engine.start()
                // Tap only the Music app unless that has proven silent on this Mac.
                let source: CaptureSource = (self.liveCaptureAll || ProcessTap.musicProcessObjects().isEmpty) ? .systemExceptSelf : .musicApp
                self.stopLiveSession(pauseMusic: true)
                if let item = self.currentItem, item.id == persistentID {
                    self.prepareLiveTempo(persistentID: item.id, title: item.title, artist: item.artist, duration: item.duration, bpmTag: bpmTag)
                }
                if try self.beginLiveSession(model: model, source: source, fromSongStart: startAt <= 0) {
                    await self.restartReusedSession(fromSongStart: startAt <= 0)
                    if Task.isCancelled { return }
                }
                self.liveSourceLabel = source == .musicApp ? "the Music app" : "all Mac audio"
                try await bridge.perform { b in
                    if let pid = persistentID {
                        try b.play(persistentID: pid)
                    } else if fromNowPlaying {
                        try b.restartCurrent()
                    } else {
                        try b.resume()
                    }
                    if startAt > 0 { try? b.setPosition(startAt) }
                }
                if Task.isCancelled { return }
                self.liveOffset = startAt
                self.liveStarted = Date()
                self.mode = .live
                self.isPlaying = true
                var np: NowPlaying? = nil
                if case .track(let t) = await bridge.poll() { np = t }
                self.duration = np?.duration ?? 0
                self.lastMusicDuration = self.duration
                self.lastMusicPosition = startAt
                self.lastMusicPoll = Date()
                if let np = np {
                    if self.title.isEmpty || fromNowPlaying { self.title = np.title; self.artist = np.artist }
                    self.livePersistentID = np.persistentID
                    if self.liveSong == nil || persistentID == nil || np.persistentID != persistentID {
                        self.prepareLiveTempo(persistentID: np.persistentID, title: np.title, artist: np.artist, duration: np.duration,
                                              bpmTag: bpmTag > 0 ? bpmTag : self.libraryBPM(np.persistentID))
                        self.applyLivePrior(fromSongStart: startAt <= 0)
                    }
                }
                if self.artwork == nil { self.refreshArtwork() }
                self.analysis = nil
                self.waveDrumless = []; self.waveDrums = []
                self.beatMarks = []; self.barMarks = []
            } catch {
                self.stopLiveSession()
                self.mode = .empty
                self.alertMessage = error.localizedDescription
            }
        }
    }

    /// Play the live song again after it finished (optionally from a position).
    func replayLive(from t: Double = 0) {
        startLive(persistentID: livePersistentID, fromNowPlaying: livePersistentID == nil, bpmTag: 0, startAt: t)
    }

    /// Starts a live session, or takes over the parked one when it captures the same source.
    /// Returns true for a reused session: its pipeline restarts once Music has switched songs
    /// (`restartReusedSession`).
    @discardableResult
    func beginLiveSession(model: CoreMLDrumModel, source: CaptureSource, fromSongStart: Bool = true) throws -> Bool {
        let layout = model.liveLayout(quality: liveQuality)
        if let p = parkedLive, p.source == source, p.isCapturing, p.layout == layout, p.model === model {
            parkedLive = nil
            configureLiveSession(p, fromSongStart: fromSongStart)
            p.updateSettings(metronome)
            return true
        }
        parkedLive?.stop()
        parkedLive = nil
        let s = LiveSession(engine: engine, model: model, source: source, layout: layout,
                            inferenceSeconds: model.inferenceSeconds)
        configureLiveSession(s, fromSongStart: fromSongStart)
        do { try s.start(settings: metronome) } catch { live = nil; throw error }
        return false
    }

    private func configureLiveSession(_ s: LiveSession, fromSongStart: Bool) {
        s.onStatus = { [weak self] st in self?.liveStatusUpdated(st) }
        s.onSchedule = { [weak self] sched, bars in
            self?.liveSchedule = sched
            self?.liveBars = bars
            self?.rebuildLiveCues(schedule: sched, bars: bars)
        }
        s.onSongFeatures = { [weak self] f in self?.liveSongFeatures(f) }
        s.onCountIn = { [weak self] ci in self?.liveCountInBeats = ci }
        s.countInWanted = countIn
        s.fromSongStart = fromSongStart
        s.setStrength(liveStrength)
        live = s
        applyLivePrior(fromSongStart: fromSongStart)
        pushStructureToLive()
    }

    /// A reused session: wait until Music has paused and its fade has passed (the tap keeps it
    /// muted), then start a fresh stream, so nothing of the previous song is captured.
    func restartReusedSession(fromSongStart: Bool) async {
        _ = try? await MusicAppBridge.shared.perform { _ in true }
        try? await Task.sleep(nanoseconds: 150_000_000)
        live?.restartPipeline(fromSongStart: fromSongStart)
    }

    // MARK: - live tempo (cache, library tag, online lookup)

    func libraryBPM(_ persistentID: String) -> Int {
        library.first(where: { $0.id == persistentID })?.bpm ?? 0
    }

    /// Get the tempo hints for a song that is about to play live.
    func prepareLiveTempo(persistentID: String?, title: String, artist: String, duration: Double, bpmTag: Int) {
        let key = TempoCache.key(persistentID: persistentID, title: title, artist: artist, duration: duration)
        if liveSong?.key == key { return }
        tempoLookupTask?.cancel()
        tempoLookupTask = nil
        liveSong = (key, title, artist, duration, bpmTag)
        lastSavedTempo = tempoCache.get(key)
        loadStructure(key: key, duration: duration)
        songTempoOverride = songTempos.override(key)
        if metronome.downbeatShift != 0 { metronome.downbeatShift = 0 }   // a correction belongs to one song
        let anySource = tempoSources.deezer || tempoSources.reccoBeats || tempoSources.getSongBPM
        // looked up even when a tempo is saved: the panel always shows what the databases say
        guard lookUpTempos, anySource, songTempos.online(key) == nil, !title.isEmpty else { return }
        let sources = tempoSources
        tempoLookupTask = Task { [weak self] in
            let keyGSB = sources.getSongBPM ? TempoAPIKeys.getSongBPM() : nil
            let r = await TempoLookup.lookup(title: title, artist: artist, duration: duration, sources: sources, getSongBPMKey: keyGSB)
            guard let self = self, !Task.isCancelled else { return }
            self.songTempos.setOnline(key, r)
            if self.liveSong?.key == key, let s = self.live { self.applyLivePrior(fromSongStart: s.fromSongStart) }
        }
    }

    /// Hand the best tempo hint to the live session, best first: the grid saved from an earlier
    /// play (exact, so the click starts with the song and knows beat 1), the tempo you set for this
    /// song, then Music's BPM field and the online databases (combined; two agreeing is "confirmed").
    func applyLivePrior(fromSongStart: Bool) {
        var p: TempoPrior? = nil
        var confident = false
        var label = ""
        if let song = liveSong {
            if let c = tempoCache.get(song.key) {
                p = fromSongStart ? .grid(c) : .bpm(c.bpm)
                confident = true
                label = "saved from an earlier play"
            } else if let o = songTempos.override(song.key) {
                p = .bpm(o)
                confident = true
                label = "your tempo for this song"
            } else {
                var answers: [(source: String, bpm: Double)] = []
                if song.bpmTag > 0 { answers.append(("Music BPM field", Double(song.bpmTag))) }
                if let o = songTempos.online(song.key), let b = o.bpm {
                    for src in o.sources { answers.append((src, b)) }
                }
                if let c = TempoConsensus.combine(answers) {
                    p = .bpm(c.bpm)
                    confident = c.confirmed
                    label = Array(NSOrderedSet(array: c.sources)).compactMap { $0 as? String }.joined(separator: " + ")
                }
            }
        }
        livePrior = p
        tempoSourceLabel = label
        originalTempo = liveSong.flatMap { originalTempoAnswer(key: $0.key, bpmTag: $0.bpmTag) }
        live?.setTempoPrior(p, confident: confident)
    }

    /// The key the current song's tempo is stored under.
    var currentTempoKey: String? {
        if mode == .live { return liveSong?.key }
        guard let item = currentItem else { return nil }
        return TempoCache.key(persistentID: item.id, title: item.title, artist: item.artist, duration: item.duration)
    }

    /// Remember the tempo shown now as this song's tempo (used first from now on).
    func saveSongTempo() {
        guard let key = currentTempoKey, let b = displayBPM, b >= 30, b <= 300 else { return }
        let v = (b * 100).rounded() / 100
        songTempos.setOverride(key, v)
        songTempoOverride = v
        songTempoCount = songTempos.overrideCount
        if mode == .live { applyLivePrior(fromSongStart: live?.fromSongStart ?? true) }
    }

    func forgetSongTempo() {
        guard let key = currentTempoKey else { return }
        songTempos.setOverride(key, nil)
        songTempoOverride = nil
        songTempoCount = songTempos.overrideCount
        if mode == .live { applyLivePrior(fromSongStart: live?.fromSongStart ?? true) }
    }

    /// Save a tempo the live tracker has confirmed over the whole song so far.
    /// Saves the live grid (tempo and beat 1) once it is verified, and again whenever it changes
    /// after that: beat 1 decided later, "Beat 1 here", "Shift 1", or a saved grid corrected.
    func saveVerifiedTempo(_ st: LiveStatus) {
        guard let v = st.verified, let song = liveSong, live?.fromSongStart == true else { return }
        if let s = lastSavedTempo, abs(s.bpm - v.bpm) < 1e-6, abs(s.firstDownbeat - v.firstDownbeat) < 0.005, s.beatsPerBar == v.beatsPerBar { return }
        tempoCache.set(song.key, v)
        lastSavedTempo = v
        savedTempoCount = tempoCache.count
    }

    /// What the databases and Music's BPM field say about the live song, whatever the click uses.
    func originalTempoAnswer(key: String, bpmTag: Int) -> OriginalTempo? {
        var answers: [(source: String, bpm: Double)] = []
        if bpmTag > 0 { answers.append(("Music's BPM field", Double(bpmTag))) }
        if let o = songTempos.online(key), let b = o.bpm { for src in o.sources { answers.append((src, b)) } }
        guard let c = TempoConsensus.combine(answers) else { return nil }
        let names = Array(NSOrderedSet(array: c.sources)).compactMap { $0 as? String }
        return OriginalTempo(bpm: c.bpm, sources: names.joined(separator: " + "))
    }

    /// For a song map with several tempos: the parts the databases' tempo belongs to (within 4 %,
    /// allowing half and double time), or the closest part if none is that near.
    var originalTempoParts: [Int]? {
        guard mode == .offline, let o = originalTempo, let s = structure, s.tempo.count > 1 else { return nil }
        let p = s.parts(nearBPM: o.bpm)
        return p.isEmpty ? nil : p
    }

    /// Go back to the databases' tempo: it becomes this song's own tempo (used first from now on),
    /// a saved grid at another tempo is dropped, and the click switches to it now.
    func useOriginalTempo() {
        guard let o = originalTempo, let key = currentTempoKey else { return }
        if let parts = originalTempoParts {
            // a song with several tempos: the databases' one tempo is the tempo of the parts near
            // it (a database gives one tempo per song); the other parts keep theirs
            editStructure(tempo: true) { s in for i in parts where s.tempo.indices.contains(i) { s.tempo[i].bpm = o.bpm } }
            if let c = tempoCache.get(key), abs(c.bpm / o.bpm - 1) > 0.01 {
                tempoCache.remove(key)
                lastSavedTempo = nil
                savedTempoCount = tempoCache.count
            }
            structureNote = parts.count == 1 ? "Part \(parts[0] + 1) now plays at \(String(format: "%.1f", o.bpm)) BPM" : "\(parts.count) parts now play at \(String(format: "%.1f", o.bpm)) BPM"
            return
        }
        songTempos.setOverride(key, o.bpm)
        songTempoOverride = o.bpm
        songTempoCount = songTempos.overrideCount
        if let c = tempoCache.get(key), abs(c.bpm / o.bpm - 1) > 0.01 {
            tempoCache.remove(key)
            lastSavedTempo = nil
            savedTempoCount = tempoCache.count
        }
        if mode == .live || mode == .offline { setManualBPM(o.bpm) }
        applyLivePrior(fromSongStart: live?.fromSongStart ?? true)
    }

    func forgetSavedTempos() {
        tempoCache.removeAll()
        songTempos.removeAll()
        savedTempoCount = 0
        songTempoCount = 0
        songTempoOverride = nil
        lastSavedTempo = nil
    }

    /// Ends the live session. `pauseMusic`: Music may still be playing, so pause it first and keep
    /// the capture tap (which mutes Music) until the pause has happened. The parked session is
    /// reused if the next song is live too, so the tap isn't rebuilt between songs.
    func stopLiveSession(pauseMusic: Bool = false) {
        guard let s = live else { return }
        live = nil
        if liveStatus.inferenceSeconds > 0 { model?.noteLiveInference(liveStatus.inferenceSeconds) }
        s.detachOutput()
        guard pauseMusic else { s.releaseTap(); return }
        parkedLive?.stop()
        parkedLive = s
        MusicAppBridge.shared.send { try $0.pause() }
        Task { [weak self] in
            _ = try? await MusicAppBridge.shared.perform { _ in true }   // the pause has run
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self = self, self.parkedLive === s else { return }
            self.parkedLive = nil
            s.releaseTap()
        }
    }

    func liveStatusUpdated(_ st: LiveStatus) {
        guard mode == .live else { return }
        if st != liveStatus { liveStatus = st }
        noteLiveLevel(st.inputLevel)
        saveVerifiedTempo(st)
        let p = max(0, liveOffset + st.playedSeconds)
        position = duration > 0 ? min(p, duration) : p
        if st.ended && liveFinishing {
            liveSongDidEnd()
            return
        }
        if liveFinishing { return }
        let elapsed = Date().timeIntervalSince(liveStarted)
        // No audio arriving although Music is playing: capture all Mac audio instead, and start the
        // song over so nothing is missed.
        if elapsed > 6, st.inputLevel < 1e-6, isPlaying, let s = live, s.source == .musicApp, !liveFallbackTried, let model = model {
            liveFallbackTried = true
            // the new capture starts before the old one ends, so Music is never unmuted in between
            let old = live
            live = nil
            old?.detachOutput()
            defer { old?.releaseTap() }
            do {
                try beginLiveSession(model: model, source: .systemExceptSelf, fromSongStart: true)
                liveSourceLabel = "all Mac audio"
                fallbackStarted = Date()
                if let pid = livePersistentID { MusicAppBridge.shared.send { try $0.play(persistentID: pid) } } else { MusicAppBridge.shared.send { try $0.setPosition(0) } }
                liveOffset = 0
                lastMusicPosition = 0
                lastMusicPoll = Date()
                liveStarted = Date()
            } catch {
                alertMessage = error.localizedDescription
            }
        } else if fallbackStarted != nil, st.inputLevel > 1e-5 {
            // all-audio capture works where Music-only capture was silent: remember it for next time
            fallbackStarted = nil
            if !liveCaptureAll { liveCaptureAll = true }
        } else if elapsed > 10, st.inputLevel < 1e-6, isPlaying, liveFallbackTried, infoMessage == nil {
            infoMessage = "No audio is reaching Drumless. Allow it under System Settings › Privacy & Security › Screen & System Audio Recording (System Audio Recording Only), then press Restart."
        }
    }

    /// Music finished the song (or moved on): play what is still in flight, then stop.
    func finishLiveSong(next: NowPlaying?) {
        guard let s = live, !liveFinishing else { return }
        liveFinishing = true
        pendingNextTrack = next
        if let n = next {
            MusicAppBridge.shared.send { try $0.pause() }   // don't capture the next song while this one finishes
            // the new song started n.position seconds ago: end this one just before it
            s.finishStream(atCapturedSeconds: s.capturedSeconds - n.position - 0.15)
        } else {
            s.finishStream()
        }
    }

    /// Everything of the song has been played.
    func liveSongDidEnd() {
        liveFinishing = false
        if let next = pendingNextTrack {
            // carry on with the song Music moved to, from its start
            pendingNextTrack = nil
            livePersistentID = next.persistentID
            title = next.title
            artist = next.artist
            duration = next.duration
            refreshArtwork()
            lastMusicDuration = next.duration
            lastMusicPosition = 0
            lastMusicPoll = Date()
            MusicAppBridge.shared.send { try $0.restartCurrent() }
            liveOffset = 0
            prepareLiveTempo(persistentID: next.persistentID, title: next.title, artist: next.artist, duration: next.duration,
                             bpmTag: libraryBPM(next.persistentID))
            applyLivePrior(fromSongStart: true)
            live?.restartPipeline(fromSongStart: true)
            live?.setPaused(false)
            liveStarted = Date()
            isPlaying = true
        } else {
            // done: release the capture (Music is no longer muted) and wait for Play / Restart
            stopLiveSession()
            liveFinished = true
            isPlaying = false
            position = duration
        }
    }
}

extension AppModel {
    /// What the live delay will be on this Mac at the chosen quality.
    var liveLayoutText: String {
        guard let m = model else { return "The delay is measured once the model has loaded." }
        let l = m.liveLayout(quality: liveQuality)
        let slack = l.center <= 8 ? 0.5 * l.stepSeconds : 0
        let delay = l.latencySeconds + Double(4 * Spec.hop) / Spec.sampleRate + 1.5 * m.inferenceSeconds + 0.03 + slack
        return String(format: "On this Mac the music plays about %.1f s behind Music. The model takes %.0f ms per window, and a new window starts every %.2f s. A change applies from the next song.",
                      delay, m.inferenceSeconds * 1000, l.stepSeconds)
    }
}
