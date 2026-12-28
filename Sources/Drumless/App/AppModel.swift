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
    var librarySearchKeys: [String] = []
    var libraryFilterCache: (query: String, items: [LibraryTrack])?
    @Published var libraryState: LibraryState = .idle
    @Published var search = ""
    @Published var librarySelection: LibraryTrack.ID?
    @Published var nowPlaying: NowPlaying?

    // MARK: current song
    @Published var mode: Mode = .empty { didSet { foregroundBusy.store(mode == .processing ? 1 : 0) } }
    /// A song is being separated on screen (a folder preparation waits for it).
    let foregroundBusy = AtomicInt64(0)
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
    @Published var cueVolume: Double = 0.8 { didSet { applyGains(); save("cueVolume", cueVolume) } }
    /// Spoken counts and section cues (see CueSettings).
    @Published var cues = CueSettings() { didSet { cuesChanged(old: oldValue) } }
    @Published var speed: Double = 1 { didSet { if mode != .live { engine.setRate(speed) } } }
    @Published var countIn = true { didSet { save("countIn", countIn); live?.countInWanted = countIn } }
    @Published var autoPlay = true { didSet { save("autoPlay", autoPlay) } }
    /// Seconds the Back and Forward buttons (and the arrow keys) jump.
    @Published var skipBackSeconds = 5 { didSet { save("skipBackSeconds", skipBackSeconds) } }
    @Published var skipForwardSeconds = 5 { didSet { save("skipForwardSeconds", skipForwardSeconds) } }
    /// The time on the right shows what is left of the song ("-1:23") instead of its length.
    @Published var showRemaining = false { didSet { save("showRemaining", showRemaining) } }
    /// Shuffle and repeat for songs picked in Drumless (the library list or a folder).
    @Published var shuffleOn = false { didSet { save("shuffle", shuffleOn) } }
    @Published var repeatMode = PlayQueue.Repeat.off { didSet { save("repeatMode", repeatMode.rawValue) } }
    /// Music's own shuffle and repeat, shown while practising what Music plays.
    @Published var musicShuffle = false
    @Published var musicRepeat = PlayQueue.Repeat.off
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
    var model: CoreMLDrumModel?
    var modelLoadTask: Task<CoreMLDrumModel?, Never>?
    var track: TrackAudio?
    var currentItem: LibraryTrack?
    var currentURL: URL?
    var schedule: ClickSchedule = .empty { didSet { cacheBeats(schedule) } }
    var liveSchedule: ClickSchedule = .empty { didSet { cacheBeats(liveSchedule) } }
    var beatTimes: [Double] = []
    var beatIsDown: [Bool] = [] { didSet { beatsHaveDownbeat = beatIsDown.contains(true) } }
    var beatsHaveDownbeat = false
    var live: LiveSession?
    var liveOffset: Double = 0
    var liveStarted = Date()
    var liveFallbackTried = false
    var fallbackStarted: Date?
    var livePersistentID: String?
    /// Tempos confirmed in earlier plays, keyed by song.
    let tempoCache: TempoCache
    /// The song the live tempo belongs to.
    var liveSong: (key: String, title: String, artist: String, duration: Double, bpmTag: Int)?
    /// The live grid as last saved (so it is saved again only when it changes).
    var lastSavedTempo: CachedTempo?
    /// The databases' and Music's answer for the live song (shown even when another source wins).
    @Published var originalTempo: OriginalTempo?
    var livePrior: TempoPrior?
    var tempoLookupTask: Task<Void, Never>?
    /// Your own tempos per song, and cached online answers.
    let songTempos: SongTempoStore
    @Published var tempoSources = TempoSources() {
        didSet { if let d = try? JSONEncoder().encode(tempoSources) { defaults.set(d, forKey: "tempoSources") } }
    }
    /// GetSongBPM API key (kept in the keychain).
    @Published var getSongBPMKey = "" { didSet { if getSongBPMKey != oldValue { TempoAPIKeys.setGetSongBPM(getSongBPMKey) } } }
    /// Where the live tempo hint came from ("Deezer + ReccoBeats", "your tempo for this song"…).
    @Published var tempoSourceLabel = ""
    /// The current song's own tempo, if you set one.
    @Published var songTempoOverride: Double?
    @Published var songTempoCount = 0
    /// The Music app finished the song; the last seconds are still being separated and played.
    var liveFinishing = false
    /// Music moved on to this song while the previous one was finishing.
    var pendingNextTrack: NowPlaying?
    var lastMusicPosition: Double = 0
    var lastMusicDuration: Double = 0
    var lastMusicPoll = Date.distantPast
    var work: Task<Void, Never>?
    let cancelFlag = AtomicInt64(0)
    var timer: Timer?
    var musicObserver: NSObjectProtocol?
    var pollCounter = 0
    var tap = TapTempo()
    let defaults = UserDefaults.standard

    // state used by the extensions (stored properties must live in the class body)
    /// A live session kept for a moment after its song ended (its tap keeps Music muted until
    /// Music has paused; the next live song reuses it).
    var parkedLive: LiveSession?
    /// Bar lines of the live click (stream time), for the cues.
    var liveBars: [Double] = []
    /// The cues playing now (file: song time; live: stream time), for the next-callout label.
    var cueSchedule: ClickSchedule = .empty
    /// The live count-in's clicks (stream time, with the click offset), when this play has one.
    var liveCountInClicks: ClickSchedule = .empty
    /// Stream time of the live song's first sound, once heard.
    var liveSongStart: Double?
    /// How many cue words you have recorded yourself.
    @Published var cueRecordingCount = CueRecordings.recordedWords().count
    /// Song maps (tempo map, sections, intro and outro) per song.
    let structures = SongStructureStore(directory: AppPaths.support())
    /// The song map of the song playing.
    @Published var structure: SongStructure?
    /// Keep the click quiet through intro and outro, and leave them out of tempo detection.
    @Published var holdIntroOutro = true { didSet { save("holdIntroOutro", holdIntroOutro); structureChanged() } }
    /// The tempo-map part playing now, when the click follows a map with several tempos (files
    /// with tempo changes; Apple Music songs always follow what is heard). Updated by the UI tick
    /// on change only.
    @Published var tempoPart: Int?
    /// Loudness outline of the live song, collected while it plays.
    @Published var liveOutline: [Float] = []
    /// A short note shown when a song map was saved.
    @Published var structureNote: String?
    /// The cue voice's words.
    let cueVoice = CueVoice()
    /// Time spent playing along.
    let practiceLog = PracticeLog(directory: AppPaths.support())
    var practiceSong: (key: String, title: String, artist: String, mode: String)?
    var practicePending: Double = 0
    var practiceLastTick: Double?
    var practiceTopSpeed: Double?
    var practiceSpeedRun: (speed: Double, seconds: Double) = (1, 0)
    /// Bumped when the practice log changes (the practice window redraws).
    @Published var practiceRevision = 0
    /// MIDI control.
    let midi = MIDIInput()
    /// Where the click and cues play (nil: with the music).
    @Published var clickOutputTarget: ClickOutput.Target?
    var quitObserver: NSObjectProtocol?
    /// Preparing a whole folder.
    @Published var batch: FolderBatchStatus?
    var batchQueue: BatchQueue<String>?
    var batchRoot: String?
    var batchActivity: NSObjectProtocol?
    var batchTask: Task<Void, Never>?
    let batchCancel = AtomicInt64(0)
    /// Separation quality for live mode (see LiveEngine.Layout.forModel).
    @Published var liveQuality: LiveEngine.Quality = .standard { didSet { save("liveQuality", liveQuality.rawValue) } }
    var nowPlayingPollInFlight = false
    /// Folders added to the sidebar (local, external or network shares).
    let folders = FolderLibrary()
    /// The folder song being played (the next ones are prepared ahead).
    var folderContext: (root: String, file: FolderFile)?
    /// The songs around the one playing, when it was picked in Drumless (nil: Music's own queue,
    /// or a single file), and what each queue item is.
    var queue: PlayQueue?
    var queueEntries: [String: QueueEntry] = [:]
    /// Counts live jumps (seek, restart): only the newest one restarts the stream.
    var liveJumps = 0
    /// A jump is waiting for Music: the old stream's position no longer counts.
    var liveJumpPending = false
    /// A Next or Previous through Music is in progress (polls don't treat it as a song change).
    var liveSkipping = false
    /// The library row Next or Previous selected (the list doesn't start it a second time).
    var queueSelection: LibraryTrack.ID?
    var prefetchTask: Task<Void, Never>?
    var prefetchCancel = AtomicInt64(0)
    @Published var prefetching: String?
    var livePollInFlight = false
    /// Taps so far in the current tap sequence (for the tap pad's feedback).
    @Published var tapCount = 0
    /// The next beat of the click as it stands (for a steady grid that continues from it).
    var steadyAnchor: MetronomeBuilder.SteadyAnchor?
    @Published var customClickNames: [String: String] = [:]

    init() {
        let d = defaults
        tempoCache = TempoCache(directory: AppPaths.support())
        songTempos = SongTempoStore(directory: AppPaths.support())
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
        if d.object(forKey: "skipBackSeconds") != nil { skipBackSeconds = min(60, max(1, d.integer(forKey: "skipBackSeconds"))) }
        if d.object(forKey: "skipForwardSeconds") != nil { skipForwardSeconds = min(60, max(1, d.integer(forKey: "skipForwardSeconds"))) }
        showRemaining = d.bool(forKey: "showRemaining")
        shuffleOn = d.bool(forKey: "shuffle")
        if let r = d.string(forKey: "repeatMode").flatMap(PlayQueue.Repeat.init(rawValue:)) { repeatMode = r }
        if d.object(forKey: "snapLoop") != nil { snapLoopToBeats = d.bool(forKey: "snapLoop") }
        computeUnitsSetting = d.integer(forKey: "computeUnits")
        if d.object(forKey: "liveCaptureAll") != nil { liveCaptureAll = d.bool(forKey: "liveCaptureAll") }
        if let q = d.string(forKey: "liveQuality").flatMap(LiveEngine.Quality.init(rawValue:)) { liveQuality = q }
        if d.object(forKey: "holdIntroOutro") != nil { holdIntroOutro = d.bool(forKey: "holdIntroOutro") }
        if let cd = d.data(forKey: "cues"), let c = try? JSONDecoder().decode(CueSettings.self, from: cd) { cues = c }
        if d.object(forKey: "cueVolume") != nil { cueVolume = d.double(forKey: "cueVolume") }
        if let data = d.data(forKey: "metronome"), let m = try? JSONDecoder().decode(MetronomeSettings.self, from: data) {
            var m2 = m
            m2.tempoMultiplier = 1; m2.manualBPM = nil; m2.mode = m.mode == .steady ? .followSong : m.mode; m2.downbeatShift = 0
            metronome = m2
        }
        engine.setClickSound(metronome.sound)
        applyGains()
        if cues.enabled { cueVoice.prepare(voiceID: cues.voiceID) { [weak self] bank in self?.cueBankReady(bank) } }
        engine.onClickOutputLost = { [weak self] in MainActor.assumeIsolated { self?.clickOutputLost() } }
        restoreClickOutput()
        quitObserver = NotificationCenter.default.addObserver(forName: .drumlessWillQuit, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPractice() }
        }
        midi.onAction = { [weak self] a, t in self?.perform(a, at: t) }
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

    func save(_ key: String, _ v: Any) { defaults.set(v, forKey: key) }

    // MARK: - model

    func loadModel() async -> CoreMLDrumModel? {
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

    func requireModel() async -> CoreMLDrumModel? {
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

    // MARK: - settings helpers

    func reloadModel() {
        model = nil
        modelLoadTask = Task { await self.loadModel() }
    }

    func openPrivacySettings(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }
}
