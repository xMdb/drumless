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
    @Published var library: [LibraryTrack] = [] {
        didSet { librarySearchKeys = library.map { ($0.title + "\u{1}" + $0.artist + "\u{1}" + $0.album).lowercased() }; libraryFilterCache = nil }
    }
    /// Lower-cased title/artist/album per track, made once per library load (not per keystroke).
    private var librarySearchKeys: [String] = []
    private var libraryFilterCache: (query: String, items: [LibraryTrack])?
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
    /// Playhead and beat light live in their own small object: they change 30 times a second,
    /// and only the three views that show them should redraw that often (not the sidebar, the
    /// library list or the settings).
    let clock = PlaybackClock()
    var position: Double {
        get { clock.position }
        set { if clock.position != newValue { clock.position = newValue } }
    }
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
    var currentBeatInBar: Int {
        get { clock.beatInBar }
        set { if clock.beatInBar != newValue { clock.beatInBar = newValue } }
    }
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
    /// Sidebar: 0 Music library, 1 folders.
    @Published var sidebarTab = 0 { didSet { save("sidebarTab", sidebarTab) } }

    let engine = PlaybackEngine()
    private var model: CoreMLDrumModel?
    private var modelLoadTask: Task<CoreMLDrumModel?, Never>?
    private var track: TrackAudio?
    private var currentItem: LibraryTrack?
    private var currentURL: URL?
    private var schedule: ClickSchedule = .empty { didSet { cacheBeats(schedule) } }
    private var liveSchedule: ClickSchedule = .empty { didSet { cacheBeats(liveSchedule) } }
    private var beatTimes: [Double] = []
    private var beatIsDown: [Bool] = [] { didSet { beatsHaveDownbeat = beatIsDown.contains(true) } }
    private var beatsHaveDownbeat = false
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
    /// Your own tempos per song, and cached online answers.
    let songTempos: SongTempoStore
    @Published var tempoSources = TempoSources() {
        didSet { if let d = try? JSONEncoder().encode(tempoSources) { defaults.set(d, forKey: "tempoSources") } }
    }
    /// GetSongBPM API key (kept in the keychain).
    @Published var getSongBPMKey = "" { didSet { if getSongBPMKey != oldValue { TempoAPIKeys.setGetSongBPM(getSongBPMKey) } } }
    /// Where the live tempo hint came from ("Deezer + ReccoBeats", "your tempo for this song"…).
    @Published private(set) var tempoSourceLabel = ""
    /// The current song's own tempo, if you set one.
    @Published private(set) var songTempoOverride: Double?
    @Published private(set) var songTempoCount = 0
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
    private var musicObserver: NSObjectProtocol?
    private var pollCounter = 0
    private var tap = TapTempo()
    private let defaults = UserDefaults.standard

    init() {
        let d = defaults
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        tempoCache = TempoCache(directory: support.appendingPathComponent("Drumless", isDirectory: true))
        songTempos = SongTempoStore(directory: support.appendingPathComponent("Drumless", isDirectory: true))
        savedTempoCount = tempoCache.count
        songTempoCount = songTempos.overrideCount
        if let td = d.data(forKey: "tempoSources"), let ts = try? JSONDecoder().decode(TempoSources.self, from: td) { tempoSources = ts }
        getSongBPMKey = TempoAPIKeys.getSongBPM() ?? ""
        if d.object(forKey: "lookUpTempos") != nil { lookUpTempos = d.bool(forKey: "lookUpTempos") }
        sidebarTab = d.integer(forKey: "sidebarTab") == 1 ? 1 : 0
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
        refreshCustomClickNames()
        musicObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.musicPlayerChanged() }
        }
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
        if let c = libraryFilterCache, c.query == q { return c.items }
        var out: [LibraryTrack] = []
        for (i, key) in librarySearchKeys.enumerated() where i < library.count && key.contains(q) { out.append(library[i]) }
        libraryFilterCache = (q, out)
        return out
    }

    private var nowPlayingPollInFlight = false
    /// Ask Music what it is playing (off the main thread); `then` runs on the main thread.
    func refreshNowPlaying(then: (() -> Void)? = nil) {
        if nowPlayingPollInFlight && then == nil { return }
        nowPlayingPollInFlight = true
        Task { [weak self] in
            let r = await MusicAppBridge.shared.poll()
            guard let self = self else { return }
            self.nowPlayingPollInFlight = false
            switch r {
            case .track(let np): self.nowPlaying = np
            case .stopped, .notRunning: self.nowPlaying = nil
            case .failed: break   // keep what we knew
            }
            then?()
        }
    }

    func refreshArtwork() {
        Task { [weak self] in
            let img = try? await MusicAppBridge.shared.perform { $0.currentArtwork() }
            if let img = img { self?.artwork = img }
        }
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
        refreshNowPlaying { [weak self] in self?.practiceNowPlaying() }
    }

    private func practiceNowPlaying() {
        guard let np = nowPlaying else {
            alertMessage = "Nothing is playing in the Music app. Start a song in Music, then try again."
            return
        }
        stopEverything()
        title = np.title
        artist = np.artist
        artwork = nil
        refreshArtwork()
        if let url = np.fileURL {
            currentItem = LibraryTrack(id: np.persistentID, title: np.title, artist: np.artist, album: np.album, duration: np.duration,
                                       fileURL: url, isProtected: false, isCloudOnly: false, bpm: 0, genre: "")
            work = Task {
                let protected = await AudioFileLoader.isProtected(url)
                if Task.isCancelled { return }
                if protected {
                    self.startLive(persistentID: nil, fromNowPlaying: true, bpmTag: 0)
                } else {
                    MusicAppBridge.shared.send { try $0.pause() }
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
            // your own tempo for the song wins over Music's BPM field
            self.songTempoOverride = self.currentTempoKey.flatMap { self.songTempos.override($0) }
            let tag = self.songTempoOverride ?? (bpmTag > 0 ? Double(bpmTag) : nil)
            let result: Result<PreparedTrack, Error> = await Task.detached(priority: .userInitiated) { () -> Result<PreparedTrack, Error> in
                Result {
                    try AppModel.prepareTrack(url: url, model: model, metadataBPM: tag, title: songTitle,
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
        prefetchNext()
    }

    // MARK: - folders

    /// Folders added to the sidebar (local, external or network shares).
    let folders = FolderLibrary()
    /// The folder song being played (the next ones are prepared ahead).
    private var folderContext: (root: String, file: FolderFile)?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchCancel = AtomicInt64(0)
    @Published private(set) var prefetching: String?

    func playFolderFile(_ f: FolderFile, root: String) {
        guard let url = folders.url(of: f, in: root) else { return }
        librarySelection = nil
        select(LibraryTrack.fileTrack(url: url))
        folderContext = (root, f)   // after select(): stopEverything() clears it
    }

    func isReady(_ f: FolderFile, root: String) -> Bool {
        guard let u = folders.url(of: f, in: root) else { return false }
        return StemCache.isCached(key: StemCache.key(path: u.path, size: f.size, modified: f.modified))
    }

    /// Prepare the next two songs of the folder in the background (low priority), so they open
    /// at once. Stops as soon as you pick something else.
    private func prefetchNext() {
        cancelPrefetch()
        guard let ctx = folderContext, let model = model else { return }
        let urls = folders.next(after: ctx.file, in: ctx.root, count: 2).compactMap { f -> URL? in
            guard let u = folders.url(of: f, in: ctx.root), !isReady(f, root: ctx.root) else { return nil }
            return u
        }
        guard !urls.isEmpty else { return }
        let flag = AtomicInt64(0)
        prefetchCancel = flag
        prefetchTask = Task { [weak self] in
            for u in urls {
                if flag.load() != 0 { break }
                self?.prefetching = u.deletingPathExtension().lastPathComponent
                _ = await Task.detached(priority: .background) {
                    try? AppModel.prepareTrack(url: u, model: model, metadataBPM: nil, title: u.deletingPathExtension().lastPathComponent,
                                               cancelled: { flag.load() != 0 }, report: { _, _ in })
                }.value
            }
            if flag.load() == 0 { self?.prefetching = nil }
        }
    }

    private func cancelPrefetch() {
        prefetchCancel.store(1)
        prefetchTask = nil
        prefetching = nil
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
        songTempoOverride = songTempos.override(key)
        if metronome.downbeatShift != 0 { metronome.downbeatShift = 0 }   // a correction belongs to one song
        let anySource = tempoSources.deezer || tempoSources.reccoBeats || tempoSources.getSongBPM
        guard lookUpTempos, anySource, tempoCache.get(key) == nil, songTempos.override(key) == nil,
              songTempos.online(key) == nil, !title.isEmpty else { return }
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
    private func applyLivePrior(fromSongStart: Bool) {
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
        live?.setTempoPrior(p, confident: confident)
    }

    /// The key the current song's tempo is stored under.
    private var currentTempoKey: String? {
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
    private func saveVerifiedTempo(_ st: LiveStatus) {
        guard let v = st.verified, !st.fromCache, !liveTempoSaved, let song = liveSong, live?.fromSongStart == true else { return }
        tempoCache.set(song.key, v)
        liveTempoSaved = true
        savedTempoCount = tempoCache.count
    }

    func forgetSavedTempos() {
        tempoCache.removeAll()
        songTempos.removeAll()
        savedTempoCount = 0
        songTempoCount = 0
        songTempoOverride = nil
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
    private func finishLiveSong(next: NowPlaying?) {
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
    private func liveSongDidEnd() {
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
            if !liveFinishing { MusicAppBridge.shared.send { try $0.resume() } }   // the song is over in Music while it finishes here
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
            if !liveFinishing { MusicAppBridge.shared.send { try $0.pause() } }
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
            if let pid = livePersistentID { MusicAppBridge.shared.send { try $0.play(persistentID: pid) } } else { MusicAppBridge.shared.send { try $0.restartCurrent() } }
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
            MusicAppBridge.shared.send { try $0.setPosition(target) }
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
            MusicAppBridge.shared.send { try $0.pause() }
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
        tempoSourceLabel = ""
        tempoLookupTask?.cancel()
        tempoLookupTask = nil
        liveFinished = false
        liveFinishing = false
        pendingNextTrack = nil
        tap = TapTempo()
        tapCount = 0
        steadyAnchor = nil
        folderContext = nil
        cancelPrefetch()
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
                if beatsHaveDownbeat {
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

    private var livePollInFlight = false

    /// Ask Music (off the main thread) whether the song is still playing.
    private func checkLiveSongChange() {
        guard live != nil, !liveFinishing, !liveFinished, !livePollInFlight else { return }
        livePollInFlight = true
        let sent = Date()
        Task { [weak self] in
            let r = await MusicAppBridge.shared.poll()
            guard let self = self else { return }
            self.livePollInFlight = false
            self.handleLivePoll(r, sentAt: sent)
        }
    }

    /// Music posts this whenever its player changes (play, pause, stop, next song).
    private func musicPlayerChanged() {
        if mode == .live { checkLiveSongChange() } else { refreshNowPlaying() }
    }

    private func handleLivePoll(_ r: MusicPoll, sentAt: Date) {
        guard mode == .live, live != nil, !liveFinishing, !liveFinished else { return }
        let now = Date()
        let est = lastMusicPosition + (isPlaying ? now.timeIntervalSince(lastMusicPoll) : 0)
        let nearEnd = lastMusicDuration > 0 && est >= lastMusicDuration - 2.5
        let settled = now.timeIntervalSince(liveStarted) > 3
        let np: NowPlaying
        switch r {
        case .failed:
            return   // Music was busy or slow to answer: that says nothing about the song
        case .notRunning, .stopped:
            // Music stopped: the song ended (it plays once), or it was stopped or quit there
            if isPlaying && settled { finishLiveSong(next: nil) }
            return
        case .track(let t):
            np = t
        }
        if let known = livePersistentID, !np.persistentID.isEmpty, np.persistentID != known {
            finishLiveSong(next: np)   // Music moved on: finish this song first
            return
        }
        lastMusicPosition = np.position
        lastMusicPoll = sentAt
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

    private func rebuildSchedule() {
        switch mode {
        case .live:
            live?.updateSettings(metronome)
        default:
            guard let a = analysis, duration > 0 else { schedule = .empty; engine.setSchedule(.empty); return }
            let s = MetronomeBuilder.schedule(a, metronome, duration: duration, steadyAnchor: steadyAnchor)
            schedule = s
            engine.setSchedule(s)
            let off = metronome.offsetMs / 1000
            var beats: [Double] = [], bars: [Double] = []
            for (t, l) in zip(s.times, s.levels) where l <= 1 {
                if l == 0 { bars.append(t - off) } else { beats.append(t - off) }
            }
            if !metronome.accentDownbeat || metronome.beatsPerBar <= 1 {
                // still show bar lines
                let (b, d) = MetronomeBuilder.beats(a, metronome, duration: duration, steadyAnchor: steadyAnchor)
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

    /// Taps so far in the current tap sequence (for the tap pad's feedback).
    @Published private(set) var tapCount = 0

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

    /// The next beat of the click as it stands (for a steady grid that continues from it).
    private var steadyAnchor: MetronomeBuilder.SteadyAnchor?
    private func nextBeatAnchor(using s: MetronomeSettings) -> MetronomeBuilder.SteadyAnchor? {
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

    private func persistDownbeat() {
        guard mode == .offline, var a = analysis, let url = currentURL, metronome.mode == .followSong, metronome.tempoMultiplier == 1 else { return }
        a.downbeatIndex = a.downbeatIndex + metronome.downbeatShift
        a.beatsPerBar = metronome.beatsPerBar
        StemCache.updateAnalysis(for: url, analysis: a)
    }

    // MARK: - custom click samples

    @Published private(set) var customClickNames: [String: String] = [:]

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
/// The fast-changing part of the player state (see `AppModel.clock`).
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var position: Double = 0
    @Published var beatInBar = -1
}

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
