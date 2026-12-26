import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    enum LibraryState: Equatable { case idle, loading, loaded, failed(String) }
    enum Mode: Equatable { case empty, processing, offline, live }
    enum ModelState: Equatable { case loading, ready, failed(String) }

    // MARK: library
    @Published var library: [LibraryTrack] = []
    @Published var libraryState: LibraryState = .idle
    @Published var search = ""
    @Published var librarySelection: LibraryTrack.ID?
    @Published var nowPlaying: NowPlaying?

    // MARK: current song
    @Published var mode: Mode = .empty
    @Published var title = ""
    @Published var artist = ""
    @Published var artwork: NSImage?
    @Published var sourceDescription = ""
    @Published var duration: Double = 0
    @Published var position: Double = 0
    @Published var isPlaying = false
    @Published var progress: Double = 0
    @Published var progressStage = ""
    @Published var alertMessage: String? { didSet { if (alertMessage != nil) != showAlert { showAlert = alertMessage != nil } } }
    @Published var showAlert = false { didSet { if !showAlert && alertMessage != nil { alertMessage = nil } } }
    @Published var infoMessage: String?
    @Published var waveDrumless: [Float] = []
    @Published var waveDrums: [Float] = []
    @Published var analysis: BeatAnalysis?
    @Published var beatMarks: [Double] = []
    @Published var barMarks: [Double] = []
    @Published var liveStatus = LiveStatus()
    @Published var modelState: ModelState = .loading
    @Published var canExport = false
    @Published var currentBeatInBar = -1
    /// Live mode: the song has been played to its end (press Play / Restart to hear it again).
    @Published var liveFinished = false
    /// Live mode listens to all Mac audio instead of just the Music app (remembered once the
    /// Music-only capture turns out to be silent on this Mac).
    @Published var liveCaptureAll = false { didSet { save("liveCaptureAll", liveCaptureAll) } }
    @Published var liveSourceLabel = ""

    // MARK: mix / practice (persisted)
    @Published var drumVolume: Double = 0 { didSet { applyGains(); save("drumVolume", drumVolume) } }
    @Published var musicVolume: Double = 1 { didSet { applyGains(); save("musicVolume", musicVolume) } }
    @Published var clickVolume: Double = 0.8 { didSet { applyGains(); save("clickVolume", clickVolume) } }
    @Published var clickEnabled = true { didSet { applyGains(); save("clickEnabled", clickEnabled) } }
    @Published var speed: Double = 1 { didSet { if mode != .live { engine.setRate(speed) } } }
    @Published var countIn = true { didSet { save("countIn", countIn) } }
    @Published var autoPlay = true { didSet { save("autoPlay", autoPlay) } }
    @Published var snapLoopToBeats = true { didSet { save("snapLoop", snapLoopToBeats) } }
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published var loopEnabled = false { didSet { applyLoop() } }
    @Published var metronome = MetronomeSettings() { didSet { metronomeChanged(old: oldValue) } }
    @Published var computeUnitsSetting = 0 { didSet { save("computeUnits", computeUnitsSetting) } }   // 0 all, 1 cpu+gpu, 2 cpu
    /// Look song tempos up online (Deezer) so the click can start right away on a first play.
    @Published var lookUpTempos = true { didSet { save("lookUpTempos", lookUpTempos) } }
    /// Live drum removal strength: drumless gain = (1 − drum mask)^strength.
    @Published var liveStrength: Double = 1.5 { didSet { live?.setStrength(liveStrength); save("liveStrength", liveStrength) } }
    @Published var savedTempoCount = 0

    let engine = PlaybackEngine()
    private var model: CoreMLDrumModel?
    private var modelLoadTask: Task<CoreMLDrumModel?, Never>?
    private var track: TrackAudio?
    private var currentItem: LibraryTrack?
    private var currentURL: URL?
    private var schedule: ClickSchedule = .empty { didSet { cacheBeats(schedule) } }
    private var liveSchedule: ClickSchedule = .empty { didSet { cacheBeats(liveSchedule) } }
    private var beatTimes: [Double] = []
    private var beatIsDown: [Bool] = []
    private var live: LiveSession?
    private var liveOffset: Double = 0
    private var liveStarted = Date()
    private var liveFallbackTried = false
    private var fallbackStarted: Date?
    private var livePersistentID: String?
    /// Tempos confirmed in earlier plays, keyed by song.
    let tempoCache: TempoCache
    /// The song the live tempo belongs to.
    private var liveSong: (key: String, title: String, artist: String, duration: Double, bpmTag: Int)?
    private var liveTempoSaved = false
    private var livePrior: TempoPrior?
    private var tempoLookupTask: Task<Void, Never>?
    /// Online lookups already done this run (0: not found).
    private var onlineTempos: [String: Double] = [:]
    /// The Music app finished the song; the last seconds are still being separated and played.
    private var liveFinishing = false
    /// Music moved on to this song while the previous one was finishing.
    private var pendingNextTrack: NowPlaying?
    private var lastMusicPosition: Double = 0
    private var lastMusicDuration: Double = 0
    private var lastMusicPoll = Date.distantPast
    private var work: Task<Void, Never>?
    private let cancelFlag = AtomicInt64(0)
    private var timer: Timer?
    private var pollCounter = 0
    private var tap = TapTempo()
    private let defaults = UserDefaults.standard

    init() {
        let d = defaults
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        tempoCache = TempoCache(directory: support.appendingPathComponent("Drumless", isDirectory: true))
        savedTempoCount = tempoCache.count
        if d.object(forKey: "lookUpTempos") != nil { lookUpTempos = d.bool(forKey: "lookUpTempos") }
        if d.object(forKey: "liveStrength") != nil { liveStrength = min(3, max(0.5, d.double(forKey: "liveStrength"))) }
        if d.object(forKey: "drumVolume") != nil { drumVolume = d.double(forKey: "drumVolume") }
        if d.object(forKey: "musicVolume") != nil { musicVolume = d.double(forKey: "musicVolume") }
        if d.object(forKey: "clickVolume") != nil { clickVolume = d.double(forKey: "clickVolume") }
        if d.object(forKey: "clickEnabled") != nil { clickEnabled = d.bool(forKey: "clickEnabled") }
        if d.object(forKey: "countIn") != nil { countIn = d.bool(forKey: "countIn") }
        if d.object(forKey: "autoPlay") != nil { autoPlay = d.bool(forKey: "autoPlay") }
        if d.object(forKey: "snapLoop") != nil { snapLoopToBeats = d.bool(forKey: "snapLoop") }
        computeUnitsSetting = d.integer(forKey: "computeUnits")
        if d.object(forKey: "liveCaptureAll") != nil { liveCaptureAll = d.bool(forKey: "liveCaptureAll") }
        if let data = d.data(forKey: "metronome"), let m = try? JSONDecoder().decode(MetronomeSettings.self, from: data) {
            var m2 = m
            m2.tempoMultiplier = 1; m2.manualBPM = nil; m2.mode = m.mode == .steady ? .followSong : m.mode; m2.downbeatShift = 0
            metronome = m2
        }
        engine.setClickSound(metronome.sound)
        applyGains()
        do { try engine.start() } catch { alertMessage = "Audio output couldn't start: \(error.localizedDescription)" }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)   // keep updating while sliders are dragged
        timer = t
        modelLoadTask = Task { await self.loadModel() }
        Task { await self.loadLibrary() }
    }

    private func save(_ key: String, _ v: Any) { defaults.set(v, forKey: key) }

    // MARK: - model

    private func loadModel() async -> CoreMLDrumModel? {
        if let m = model { return m }
        modelState = .loading
        let units: MLComputeUnits = computeUnitsSetting == 1 ? .cpuAndGPU : (computeUnitsSetting == 2 ? .cpuOnly : .all)
        do {
            let m = try await CoreMLDrumModel.load(computeUnits: units)
            model = m
            modelState = .ready
            return m
        } catch {
            if units == .all, let m = try? await CoreMLDrumModel.load(computeUnits: .cpuAndGPU) {
                model = m
                modelState = .ready
                return m
            }
            modelState = .failed(error.localizedDescription)
            return nil
        }
    }

    private func requireModel() async -> CoreMLDrumModel? {
        if let m = model { return m }
        if let t = modelLoadTask, let m = await t.value { return m }
        let m = await loadModel()
        if m == nil { alertMessage = "The separation model couldn't be loaded. \(modelStateText)" }
        return m
    }

    var modelStateText: String {
        switch modelState {
        case .loading: return "Preparing the separation model…"
        case .ready: return "Ready"
        case .failed(let e): return e
        }
    }

    // MARK: - library

    func loadLibrary() async {
        libraryState = .loading
        do {
            let items = try await MusicLibraryLoader.load()
            library = items.sorted { ($0.artist, $0.album, $0.title) < ($1.artist, $1.album, $1.title) }
            libraryState = .loaded
        } catch {
            libraryState = .failed(error.localizedDescription)
        }
        refreshNowPlaying()
    }

    var filteredLibrary: [LibraryTrack] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return library }
        return library.filter { $0.title.lowercased().contains(q) || $0.artist.lowercased().contains(q) || $0.album.lowercased().contains(q) }
    }

    func refreshNowPlaying() {
        nowPlaying = try? MusicAppBridge.shared.nowPlaying()
    }

    // MARK: - choosing songs

    func select(_ item: LibraryTrack) {
        stopEverything()
        currentItem = item
        title = item.title
        artist = item.artist.isEmpty ? item.album : item.artist
        artwork = nil
        loadArtwork(item)
        if let url = item.fileURL, !item.isProtected {
            work = Task {
                let protected = await AudioFileLoader.isProtected(url)
                if Task.isCancelled { return }
                if protected {
                    if item.id.hasPrefix("file:") {
                        self.alertMessage = "This file is copy-protected (DRM), so Drumless can't read it directly. Play it in the Music app and choose “Practice what's playing in Music”."
                    } else {
                        self.startLive(persistentID: item.id, fromNowPlaying: false, bpmTag: item.bpm)
                    }
                } else {
                    self.processLocal(url: url, bpmTag: item.bpm)
                }
            }
        } else if item.id.hasPrefix("file:") {
            alertMessage = "This file is copy-protected (DRM), so Drumless can't read it directly. Play it in the Music app and choose “Practice what's playing in Music”."
        } else {
            startLive(persistentID: item.id, fromNowPlaying: false, bpmTag: item.bpm)
        }
    }

    /// Stop and clear the library selection (so the same song can be picked again).
    func stopAndDeselect() {
        stopEverything()
        librarySelection = nil
    }

    func openFile(_ url: URL) {
        let item = LibraryTrack.fileTrack(url: url)
        select(item)
    }

    func useNowPlaying() {
        refreshNowPlaying()
        guard let np = nowPlaying else {
            alertMessage = "Nothing is playing in the Music app. Start a song in Music, then try again."
            return
        }
        stopEverything()
        title = np.title
        artist = np.artist
        artwork = MusicAppBridge.shared.currentArtwork()
        if let url = np.fileURL {
            currentItem = LibraryTrack(id: np.persistentID, title: np.title, artist: np.artist, album: np.album, duration: np.duration,
                                       fileURL: url, isProtected: false, isCloudOnly: false, bpm: 0, genre: "")
            work = Task {
                let protected = await AudioFileLoader.isProtected(url)
                if Task.isCancelled { return }
                if protected {
                    self.startLive(persistentID: nil, fromNowPlaying: true, bpmTag: 0)
                } else {
                    try? MusicAppBridge.shared.pause()
                    self.processLocal(url: url, bpmTag: 0)
                }
            }
        } else {
            startLive(persistentID: nil, fromNowPlaying: true, bpmTag: 0)
        }
    }

    private func loadArtwork(_ item: LibraryTrack) {
        Task { [weak self] in
            let img = await Task.detached(priority: .utility) { MusicLibraryLoader.artwork(for: item) }.value
            guard let self = self, self.currentItem?.id == item.id else { return }
            self.artwork = img
        }
    }

    // MARK: - offline (local file) path

    private func processLocal(url: URL, bpmTag: Int) {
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
            let tag = bpmTag > 0 ? Double(bpmTag) : nil
            let result: Result<PreparedTrack, Error> = await Task.detached(priority: .userInitiated) { () -> Result<PreparedTrack, Error> in
                do {
                    let cancelled = { cancel.load() != 0 }
                    if let cached = StemCache.load(for: url) {
                        reporter.report(0.3, "Opening saved drumless track…")
                        let mix = try AudioFileLoader.load(url) { reporter.report(0.3 + 0.6 * $0, nil) }
                        if cancelled() { throw SeparationError.cancelled }
                        let drumless = cached.drumless.count == mix.count ? cached.drumless : nil
                        if let dl = drumless {
                            let drums = mix.subtracting(dl)
                            return .success(PreparedTrack(track: TrackAudio(drumless: dl, drums: drums), analysis: cached.meta.analysis,
                                                     waveDrumless: AudioFileLoader.peaks(dl, columns: 1600),
                                                     waveDrums: AudioFileLoader.peaks(drums, columns: 1600), fromCache: true))
                        }
                    }
                    reporter.report(0, "Decoding audio…")
                    let mix = try AudioFileLoader.load(url) { reporter.report(0.06 * $0, nil) }
                    if cancelled() { throw SeparationError.cancelled }
                    reporter.report(0.06, "Removing drums…")
                    let sep = OfflineSeparator(predictor: model)
                    let out = try sep.separate(mix, progress: { reporter.report(0.06 + 0.88 * $0, nil) }, isCancelled: cancelled)
                    reporter.report(0.95, "Finding the beat…")
                    let analysis = RhythmAnalyzer.analyze(out.features, beatsPerBar: 4, metadataBPM: tag)
                    let drums = mix.subtracting(out.drumless)
                    StemCache.store(for: url, drumless: out.drumless, analysis: analysis, title: songTitle)
                    return .success(PreparedTrack(track: TrackAudio(drumless: out.drumless, drums: drums), analysis: analysis,
                                             waveDrumless: AudioFileLoader.peaks(out.drumless, columns: 1600),
                                             waveDrums: AudioFileLoader.peaks(drums, columns: 1600), fromCache: false))
                } catch {
                    return .failure(error)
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

    private func install(_ p: PreparedTrack) {
        track = p.track
        analysis = p.analysis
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
            infoMessage = "The beat in this song is hard to follow — check the metronome and use ½× / 2× or Tap if needed."
        }
        if autoPlay { play() }
    }

    // MARK: - live path

    private func startLive(persistentID: String?, fromNowPlaying: Bool, bpmTag: Int, startAt: Double = 0) {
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
                self.stopLiveSession()
                if let item = self.currentItem, item.id == persistentID {
                    self.prepareLiveTempo(persistentID: item.id, title: item.title, artist: item.artist, duration: item.duration, bpmTag: bpmTag)
                }
                try self.beginLiveSession(model: model, source: source, fromSongStart: startAt <= 0)
                self.liveSourceLabel = source == .musicApp ? "the Music app" : "all Mac audio"
                if let pid = persistentID {
                    try bridge.play(persistentID: pid)
                } else if fromNowPlaying {
                    try bridge.restartCurrent()
                } else {
                    try bridge.resume()
                }
                if startAt > 0 { try? bridge.setPosition(startAt) }
                self.liveOffset = startAt
                self.liveStarted = Date()
                self.mode = .live
                self.isPlaying = true
                let np = try? bridge.nowPlaying()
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
                if self.artwork == nil { self.artwork = bridge.currentArtwork() }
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
    private func replayLive(from t: Double = 0) {
        startLive(persistentID: livePersistentID, fromNowPlaying: livePersistentID == nil, bpmTag: 0, startAt: t)
    }

    private func beginLiveSession(model: CoreMLDrumModel, source: CaptureSource, fromSongStart: Bool = true) throws {
        let s = LiveSession(engine: engine, model: model, source: source, layout: model.liveLayout,
                            inferenceSeconds: model.inferenceSeconds)
        s.onStatus = { [weak self] st in self?.liveStatusUpdated(st) }
        s.onSchedule = { [weak self] sched in self?.liveSchedule = sched }
        s.fromSongStart = fromSongStart
        s.setStrength(liveStrength)
        live = s
        applyLivePrior(fromSongStart: fromSongStart)
        do { try s.start(settings: metronome) } catch { live = nil; throw error }
    }

    // MARK: - live tempo (cache, library tag, online lookup)

    private func libraryBPM(_ persistentID: String) -> Int {
        library.first(where: { $0.id == persistentID })?.bpm ?? 0
    }

    /// Get the tempo hints for a song that is about to play live.
    private func prepareLiveTempo(persistentID: String?, title: String, artist: String, duration: Double, bpmTag: Int) {
        let key = TempoCache.key(persistentID: persistentID, title: title, artist: artist, duration: duration)
        if liveSong?.key == key { return }
        tempoLookupTask?.cancel()
        tempoLookupTask = nil
        liveSong = (key, title, artist, duration, bpmTag)
        liveTempoSaved = false
        guard lookUpTempos, tempoCache.get(key) == nil, onlineTempos[key] == nil, !title.isEmpty else { return }
        tempoLookupTask = Task { [weak self] in
            let b = await TempoLookup.bpm(title: title, artist: artist, duration: duration)
            guard let self = self, !Task.isCancelled else { return }
            self.onlineTempos[key] = b ?? 0
            if b != nil, self.liveSong?.key == key, let s = self.live { self.applyLivePrior(fromSongStart: s.fromSongStart) }
        }
    }

    /// Hand the best tempo hint to the live session: a saved grid (exact, so the click starts with
    /// the song), else the library's BPM tag, else the online BPM.
    private func applyLivePrior(fromSongStart: Bool) {
        var p: TempoPrior? = nil
        if let song = liveSong {
            if let c = tempoCache.get(song.key) {
                p = fromSongStart ? .grid(c) : .bpm(c.bpm)
            } else if song.bpmTag > 0 {
                p = .bpm(Double(song.bpmTag))
            } else if let b = onlineTempos[song.key], b > 0 {
                p = .bpm(b)
            }
        }
        livePrior = p
        live?.setTempoPrior(p)
    }

    /// Save a tempo the live tracker has confirmed over the whole song so far.
    private func saveVerifiedTempo(_ st: LiveStatus) {
        guard let v = st.verified, !st.fromCache, !liveTempoSaved, let song = liveSong, live?.fromSongStart == true else { return }
        tempoCache.set(song.key, v)
        liveTempoSaved = true
        savedTempoCount = tempoCache.count
    }

    func forgetSavedTempos() {
        tempoCache.removeAll()
        onlineTempos.removeAll()
        savedTempoCount = 0
        liveTempoSaved = false
    }

    private func stopLiveSession() {
        live?.stop()
        live = nil
    }

    private func liveStatusUpdated(_ st: LiveStatus) {
        guard mode == .live else { return }
        if st != liveStatus { liveStatus = st }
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
            stopLiveSession()
            do {
                try beginLiveSession(model: model, source: .systemExceptSelf, fromSongStart: true)
                liveSourceLabel = "all Mac audio"
                fallbackStarted = Date()
                if let pid = livePersistentID { try? MusicAppBridge.shared.play(persistentID: pid) } else { try? MusicAppBridge.shared.setPosition(0) }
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
    private func finishLiveSong(next: NowPlaying?) {
        guard let s = live, !liveFinishing else { return }
        liveFinishing = true
        pendingNextTrack = next
        if let n = next {
            try? MusicAppBridge.shared.pause()   // don't capture the next song while this one finishes
            // the new song started n.position seconds ago: end this one just before it
            s.finishStream(atCapturedSeconds: s.capturedSeconds - n.position - 0.15)
        } else {
            s.finishStream()
        }
    }

    /// Everything of the song has been played.
    private func liveSongDidEnd() {
        liveFinishing = false
        if let next = pendingNextTrack {
            // carry on with the song Music moved to, from its start
            pendingNextTrack = nil
            livePersistentID = next.persistentID
            title = next.title
            artist = next.artist
            duration = next.duration
            artwork = MusicAppBridge.shared.currentArtwork()
            lastMusicDuration = next.duration
            lastMusicPosition = 0
            lastMusicPoll = Date()
            try? MusicAppBridge.shared.restartCurrent()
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

    // MARK: - transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        switch mode {
        case .offline:
            guard track != nil else { return }
            if position >= duration - 0.05 { position = 0 }
            let start = position
            if countIn, metronome.beatsPerBar > 0, clickEnabled {
                let beats = schedule.beatTimes
                let N = max(1, metronome.beatsPerBar)
                if let tb = beats.first(where: { $0 >= start - 0.001 }) {
                    let period = MetronomeBuilder.period(near: tb, in: schedule)
                    let p0 = tb - Double(N) * period
                    let ci = MetronomeBuilder.countIn(endingAt: tb, period: period, beatsPerBar: N)
                    engine.play(from: Int(start * Spec.sampleRate), countIn: ci, countInSeconds: max(0, start - p0))
                } else {
                    engine.play(from: Int(start * Spec.sampleRate), countIn: nil, countInSeconds: 0)
                }
            } else {
                engine.play(from: Int(start * Spec.sampleRate), countIn: nil, countInSeconds: 0)
            }
            isPlaying = true
        case .live:
            if liveFinished { replayLive(); return }
            if !liveFinishing { try? MusicAppBridge.shared.resume() }   // the song is over in Music while it finishes here
            live?.setPaused(false)
            isPlaying = true
        default: break
        }
    }

    func pause() {
        switch mode {
        case .offline:
            engine.pause()
            position = Double(engine.positionFrames) / Spec.sampleRate
        case .live:
            if liveFinished { break }
            if !liveFinishing { try? MusicAppBridge.shared.pause() }
            live?.setPaused(true)
        default: break
        }
        isPlaying = false
    }

    func restart() {
        switch mode {
        case .offline:
            seek(to: loopEnabled ? (loopA ?? 0) : 0)
            if !isPlaying { play() }
        case .live:
            if liveFinished || live == nil { replayLive(); return }
            if let pid = livePersistentID { try? MusicAppBridge.shared.play(persistentID: pid) } else { try? MusicAppBridge.shared.restartCurrent() }
            liveOffset = 0
            liveFinishing = false
            pendingNextTrack = nil
            lastMusicPosition = 0
            lastMusicPoll = Date()
            applyLivePrior(fromSongStart: true)    // picks up a tempo saved during the last play
            live?.restartPipeline(fromSongStart: true)
            live?.setPaused(false)
            liveStarted = Date()
            isPlaying = true
        default: break
        }
    }

    func seek(to t: Double) {
        let target = min(max(0, t), max(0, duration))
        switch mode {
        case .offline:
            position = target
            if isPlaying {
                engine.play(from: Int(target * Spec.sampleRate), countIn: nil, countInSeconds: 0)
            } else {
                engine.seek(to: Int(target * Spec.sampleRate))
            }
        case .live:
            if liveFinished || live == nil { replayLive(from: target); return }
            if liveFinishing { return }   // the song is over in Music; let it finish
            try? MusicAppBridge.shared.setPosition(target)
            liveOffset = target
            lastMusicPosition = target
            lastMusicPoll = Date()
            applyLivePrior(fromSongStart: target < 0.05)
            live?.restartPipeline(fromSongStart: target < 0.05)
            liveStarted = Date()
        default: break
        }
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    func stopEverything() {
        cancelFlag.store(1)
        work?.cancel()
        work = nil
        if mode == .live || live != nil {
            stopLiveSession()
            try? MusicAppBridge.shared.pause()
        }
        engine.pause()
        engine.load(nil)
        schedule = .empty
        liveSchedule = .empty
        engine.setSchedule(.empty)
        track = nil
        analysis = nil
        isPlaying = false
        position = 0
        duration = 0
        mode = .empty
        waveDrumless = []; waveDrums = []
        beatMarks = []; barMarks = []
        canExport = false
        infoMessage = nil
        liveStatus = LiveStatus()
        liveSong = nil
        livePrior = nil
        tempoLookupTask?.cancel()
        tempoLookupTask = nil
        liveFinished = false
        liveFinishing = false
        pendingNextTrack = nil
        tap = TapTempo()
    }

    private func cacheBeats(_ s: ClickSchedule) {
        var t: [Double] = [], d: [Bool] = []
        for (time, level) in zip(s.times, s.levels) where level <= 1 { t.append(time); d.append(level == 0) }
        beatTimes = t
        beatIsDown = d
    }

    private func updateBeatLight() {
        let t = mode == .live ? Double(engine.livePositionFrames) / Spec.sampleRate : position
        var value = -1
        if isPlaying, !beatTimes.isEmpty, t >= beatTimes[0] - 0.02 {
            var lo = 0, hi = beatTimes.count
            while lo < hi { let m = (lo + hi) / 2; if beatTimes[m] <= t + 0.015 { lo = m + 1 } else { hi = m } }
            let i = lo - 1
            if i >= 0 && t - beatTimes[i] < 2.5 {
                let N = max(1, metronome.beatsPerBar)
                if beatIsDown.contains(true) {
                    var k = i
                    while k >= 0 && !beatIsDown[k] && i - k < N { k -= 1 }
                    value = k >= 0 && beatIsDown[k] ? (i - k) % N : i % N
                } else {
                    value = i % N
                }
            }
        }
        if value != currentBeatInBar { currentBeatInBar = value }
    }

    private func tick() {
        defer { updateBeatLight() }
        switch mode {
        case .offline:
            if isPlaying {
                position = Double(engine.positionFrames) / Spec.sampleRate
                if engine.shared.ended.load() != 0 && !loopEnabled {
                    engine.pause()
                    isPlaying = false
                    position = duration
                    engine.shared.ended.store(0)
                }
            }
        case .live:
            pollCounter += 1
            // poll Music once a second, five times a second near the end of the song
            let est = lastMusicPosition + (isPlaying ? Date().timeIntervalSince(lastMusicPoll) : 0)
            let nearEnd = lastMusicDuration > 0 && est >= lastMusicDuration - 4
            if pollCounter % (nearEnd ? 6 : 30) == 0 { checkLiveSongChange() }
        default:
            pollCounter += 1
            if pollCounter % 90 == 0 { refreshNowPlaying() }
        }
    }

    private func checkLiveSongChange() {
        guard live != nil, !liveFinishing, !liveFinished else { return }
        let now = Date()
        let est = lastMusicPosition + (isPlaying ? now.timeIntervalSince(lastMusicPoll) : 0)
        let nearEnd = lastMusicDuration > 0 && est >= lastMusicDuration - 2.5
        let settled = now.timeIntervalSince(liveStarted) > 3
        guard let np = try? MusicAppBridge.shared.nowPlaying() else {
            // Music stopped: the song ended (it plays once), or it was stopped there
            if isPlaying && settled && MusicAppBridge.shared.isRunning { finishLiveSong(next: nil) }
            return
        }
        if let known = livePersistentID, !np.persistentID.isEmpty, np.persistentID != known {
            finishLiveSong(next: np)   // Music moved on: finish this song first
            return
        }
        lastMusicPosition = np.position
        lastMusicPoll = now
        if np.duration > 0 { lastMusicDuration = np.duration; duration = np.duration }
        if np.state == "paused" || np.state == "stopped" {
            guard isPlaying && settled else { return }
            if np.state == "stopped" || nearEnd || (np.duration > 0 && np.position >= np.duration - 1.5) {
                finishLiveSong(next: nil)
            } else {
                // paused from the Music app itself
                live?.setPaused(true)
                isPlaying = false
            }
        } else if np.state == "playing" && !isPlaying {
            live?.setPaused(false)
            isPlaying = true
        }
    }

    // MARK: - mix

    private func applyGains() {
        engine.setGains(music: musicVolume, drums: drumVolume, click: clickVolume * clickVolume, clickOn: clickEnabled)
    }

    // MARK: - metronome

    private func metronomeChanged(old: MetronomeSettings) {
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

    private func rebuildSchedule() {
        switch mode {
        case .live:
            live?.updateSettings(metronome)
        default:
            guard let a = analysis, duration > 0 else { schedule = .empty; engine.setSchedule(.empty); return }
            let s = MetronomeBuilder.schedule(a, metronome, duration: duration)
            schedule = s
            engine.setSchedule(s)
            let off = metronome.offsetMs / 1000
            var beats: [Double] = [], bars: [Double] = []
            for (t, l) in zip(s.times, s.levels) where l <= 1 {
                if l == 0 { bars.append(t - off) } else { beats.append(t - off) }
            }
            if !metronome.accentDownbeat || metronome.beatsPerBar <= 1 {
                // still show bar lines
                let (b, d) = MetronomeBuilder.beats(a, metronome, duration: duration)
                let N = max(1, metronome.beatsPerBar)
                bars = b.enumerated().filter { (($0.offset - d) % N + N) % N == 0 }.map { $0.element }
            }
            beatMarks = beats
            barMarks = bars
        }
    }

    var displayBPM: Double? {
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

    func tapTempo() {
        let t = ProcessInfo.processInfo.systemUptime
        if let bpm = tap.tap(at: t) {
            var m = metronome
            m.mode = .steady
            m.manualBPM = (bpm * 10).rounded() / 10
            m.tempoMultiplier = 1
            metronome = m
        }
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

    private func persistDownbeat() {
        guard mode == .offline, var a = analysis, let url = currentURL, metronome.mode == .followSong, metronome.tempoMultiplier == 1 else { return }
        a.downbeatIndex = a.downbeatIndex + metronome.downbeatShift
        a.beatsPerBar = metronome.beatsPerBar
        StemCache.updateAnalysis(for: url, analysis: a)
    }

    func nudge(ms: Double) { metronome.offsetMs = max(-250, min(250, metronome.offsetMs + ms)) }

    // MARK: - loop

    private func snapped(_ t: Double) -> Double {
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

    private func applyLoop() {
        if loopEnabled, let a = loopA, let b = loopB, b > a, mode == .offline {
            engine.setLoop(start: Int(a * Spec.sampleRate), end: Int(b * Spec.sampleRate))
            if isPlaying && (position < a || position > b) { seek(to: a) }
        } else {
            engine.setLoop(start: nil, end: nil)
        }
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

    // MARK: - settings helpers

    func reloadModel() {
        model = nil
        modelLoadTask = Task { await self.loadModel() }
    }

    func openPrivacySettings(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }
}

/// A separated song ready to play (built off the main thread).
struct PreparedTrack: @unchecked Sendable {
    let track: TrackAudio
    let analysis: BeatAnalysis
    let waveDrumless: [Float]
    let waveDrums: [Float]
    let fromCache: Bool
}

/// Thread-safe, throttled progress forwarding.
final class ProgressReporter: @unchecked Sendable {
    private let sink: (Double, String?) -> Void
    private var last = -1.0
    private let lock = NSLock()
    init(_ sink: @escaping (Double, String?) -> Void) { self.sink = sink }
    func report(_ p: Double, _ stage: String?) {
        lock.lock()
        let send = stage != nil || p - last >= 0.005 || p >= 1
        if send { last = p }
        lock.unlock()
        if send { sink(p, stage) }
    }
}
