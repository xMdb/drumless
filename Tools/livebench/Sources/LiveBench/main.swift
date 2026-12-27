import DrumlessCore
import Foundation

// Live-click bench: replays real songs through the real live engine (Rust) + live tracker, with
// drum masks precomputed by the real Spleeter network, in simulated real time, and records what
// the listener would hear (click times and accents, as the audio renderer would pick them up).

let corpus = ProcessInfo.processInfo.environment["CORPUS"] ?? FileManager.default.currentDirectoryPath + "/corpus"

final class MaskLookupPredictor: DrumMaskPredictor {
    let mask: [UInt8]   // [frames][2][1536]
    let frames: Int
    let layout: LiveEngine.Layout
    var window = 0
    init(mask: [UInt8], layout: LiveEngine.Layout) {
        self.mask = mask
        self.frames = mask.count / (2 * 1536)
        self.layout = layout
    }
    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask out: UnsafeMutablePointer<Float>) throws {
        let T = Spec.modelFrames, MB = Spec.modelBins
        let e = (window + 1) * layout.center + layout.lookahead
        window += 1
        mask.withUnsafeBufferPointer { m in
            for c in 0..<2 {
                for t in 0..<T {
                    let f = e - T + t
                    let o = out + (c * T + t) * MB
                    if f < 0 || f >= frames { o.update(repeating: 0, count: MB); continue }
                    let src = m.baseAddress! + (f * 2 + c) * MB
                    for k in 0..<MB { o[k] = Float(src[k]) * (1.0 / 255) }
                }
            }
        }
    }
}

struct Heard { var t: Double; var level: UInt8 }

struct RunResult {
    var name: String
    var heard: [Heard] = []
    var bpmShown: [Double] = []
    var firstClick: Double? = nil      // song time of the first heard click
    var firstAudio: Double = 0         // capture time when drumless audio started playing
    var finalAt: Double? = nil
    var relocks = 0
    var analysisSeconds: [Double] = []  // wall time of each tracker update that analysed
    var lockSource = ""
}

func loadF32(_ path: String) -> ([Float], [Float]) {
    let d = FileManager.default.contents(atPath: path)!
    let n = d.count / 8
    var l = [Float](repeating: 0, count: n), r = l
    d.withUnsafeBytes { raw in
        let p = raw.bindMemory(to: Float.self)
        for i in 0..<n { l[i] = p[2 * i]; r[i] = p[2 * i + 1] }
    }
    return (l, r)
}

struct Options {
    var prior: TempoPrior? = nil
    var settings = MetronomeSettings()
    var safety = 0.2
    var seconds: Double? = nil
}

/// Songs joined end to end (CONCAT mode), by name: audio, masks.
var preloaded: [String: ([Float], [Float], [UInt8])] = [:]

func run(_ name: String, _ o: Options) -> RunResult {
    let (l, r): ([Float], [Float])
    let maskData: [UInt8]
    if let p = preloaded[name] { (l, r, maskData) = p } else {
        (l, r) = loadF32("\(corpus)/\(name).f32")
        maskData = [UInt8](FileManager.default.contents(atPath: "\(corpus)/\(name).mask")!)
    }
    // the app's Standard layout unless LAYOUT says otherwise (high, old)
    let layout: LiveEngine.Layout = {
        switch ProcessInfo.processInfo.environment["LAYOUT"] ?? "standard" {
        case "high": return .highQuality
        case "old": return .lowLatency
        default: return .fastest
        }
    }()
    let pred = MaskLookupPredictor(mask: maskData, layout: layout)
    let eng = LiveEngine(predictor: pred, inputRate: Spec.sampleRate, layout: layout)
    let tracker = LiveBeatTracker()
    tracker.fromSongStart = true
    tracker.setPrior(o.prior)
    if ProcessInfo.processInfo.environment["HOLD"] != nil {
        let ie = ProcessInfo.processInfo.environment["INTRO"].flatMap(Double.init)
        tracker.setStructure(tempo: nil, introEnd: ie, outroStart: nil, hold: true)
    }
    var allMix: [Float] = [], allDrum: [Float] = [], allChroma: [Float] = []
    eng.onMixBands = { f, b in tracker.addMixBands(frame: f, b); allMix.append(contentsOf: UnsafeBufferPointer(start: b, count: 48)) }
    eng.onSeparatedFrame = { f, d, c in
        tracker.addSeparated(frame: f, drumBands: d, chroma: c)
        allDrum.append(contentsOf: UnsafeBufferPointer(start: d, count: 48)); allChroma.append(contentsOf: UnsafeBufferPointer(start: c, count: 12))
    }
    var emitted = 0
    let emit: LiveEngine.Emit = { _, _, _, _, k in emitted += k }
    var res = RunResult(name: name)
    let n = o.seconds.map { min(l.count, Int($0 * Spec.sampleRate)) } ?? l.count
    var pos = 0
    var t0: Double? = nil            // capture time of the first audio
    var schedule = ClickSchedule.empty
    var cursor = 0
    var played = 0.0                 // playback position (stream seconds)
    var lastFrames = 0
    var lastRev = -1
    let sr = Spec.sampleRate
    while pos < n {
        let k = min(2048, n - pos)
        l.withUnsafeBufferPointer { lb in r.withUnsafeBufferPointer { rb in
            try! eng.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: k, emit: emit)
        } }
        pos += k
        let wall = Double(pos) / sr
        if t0 == nil && emitted > 0 { t0 = wall; res.firstAudio = wall }
        if tracker.songStart == nil, let s = eng.firstAudibleSample { tracker.setSongStart(Double(s) / sr) }
        // renderer: plays from t0 + safety at real speed
        let newPlayed = t0.map { max(0, min(Double(emitted) / sr, wall - $0 - o.safety)) } ?? 0
        tracker.playbackSeconds = newPlayed
        if tracker.frames - lastFrames >= Int(Spec.frameRate / 4) {
            lastFrames = tracker.frames
            let c0 = DispatchTime.now().uptimeNanoseconds
            tracker.update(follow: o.settings.mode == .followSong)
            res.analysisSeconds.append(Double(DispatchTime.now().uptimeNanoseconds - c0) / 1e9)
        }
        if tracker.revision != lastRev {
            lastRev = tracker.revision
            schedule = tracker.schedule(o.settings)
            cursor = schedule.firstIndex(atOrAfter: played)
            if let b = tracker.bpm { res.bpmShown.append(b) }
        }
        // play clicks in [played, newPlayed)
        while cursor < schedule.count && schedule.times[cursor] < newPlayed {
            if schedule.times[cursor] >= played {
                res.heard.append(Heard(t: schedule.times[cursor], level: schedule.levels[cursor]))
                if res.firstClick == nil { res.firstClick = schedule.times[cursor] }
            }
            cursor += 1
        }
        played = newPlayed
        if res.finalAt == nil && tracker.isFinal { res.finalAt = wall }
    }
    res.relocks = tracker.lock.relocks
    if ProcessInfo.processInfo.environment["HOLD"] != nil {
        print(String(format: "ENTRY %@ songStart %.1f drums from %@", name as NSString, tracker.songStart ?? -1, (tracker.introHeldUntil.map { String(format: "%.1f", $0) } ?? "never") as NSString))
    }
    if let dir = ProcessInfo.processInfo.environment["DUMPFEAT"] {
        let F = min(allMix.count, allDrum.count) / 48
        let m = Data(bytes: allMix, count: F * 48 * 4), d = Data(bytes: allDrum, count: F * 48 * 4)
        try! m.write(to: URL(fileURLWithPath: "\(dir)/\(name).mix")); try! d.write(to: URL(fileURLWithPath: "\(dir)/\(name).drum"))
        try! Data(bytes: allChroma, count: F * 12 * 4).write(to: URL(fileURLWithPath: "\(dir)/\(name).chroma"))
    }
    if ProcessInfo.processInfo.environment["DRUMLEVELS"] != nil {
        let F = min(allMix.count, allDrum.count) / 48
        var line = "LEVELS \(name):"
        var f = 0
        while f + 43 < F && f < 43 * 40 {
            var m: Float = 0, d: Float = 0
            for i in f..<(f + 43) { for j in 0..<48 { m += allMix[i * 48 + j]; d += allDrum[i * 48 + j] } }
            line += String(format: " %.1f/%.1f", m / (43 * 48), d / (43 * 48))
            f += 43
        }
        print(line)
    }
    if ProcessInfo.processInfo.environment["OFFLINE"] != nil {
        let F = min(allMix.count, allDrum.count) / 48
        var feat = RhythmFeatures(frames: F)
        feat.mixBands = Array(allMix.prefix(F * 48)); feat.drumBands = Array(allDrum.prefix(F * 48)); feat.chroma = Array(allChroma.prefix(F * 12))
        let a = RhythmAnalyzer.analyze(feat)
        // offline result as "heard" clicks
        res.heard = a.beats.enumerated().map { Heard(t: $0.element, level: (($0.offset - a.downbeatIndex) % 4 + 4) % 4 == 0 ? 0 : 1) }
        res.firstClick = a.beats.first
        res.bpmShown = [a.bpm]
        if ProcessInfo.processInfo.environment["STRUCTURE"] != nil {
            let dur = BeatTracker.frameToSeconds(Double(F))
            let st = StructureAnalyzer.analyze(feat, analysis: a, beatsPerBar: 4, duration: dur)
            func ft(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }
            let tempo = st.tempo.map { "\(ft($0.start)) \($0.bpm.map { String(format: "%.1f", $0) } ?? "free")" }.joined(separator: " | ")
            let secs = zip(st.sections, st.displayLabels()).map { "\(ft($0.0.start)) \($0.1)" }.joined(separator: ", ")
            print("STRUCT \(name) (\(ft(dur))): tempo [\(tempo)] intro \(st.introEnd.map(ft) ?? "-") outro \(st.outroStart.map(ft) ?? "-")\n    \(secs)")
        }
    }
    return res
}

// MARK: - metrics

struct Ref: Decodable { var bpm: Double; var beats: [Double]; var downbeats: [Double]; var meter: Int }

func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

/// Bars as heard: lengths (in clicks) between accents, after the first accent.
func barLengths(_ h: [Heard]) -> [Int] {
    let beats = h.filter { $0.level <= 1 }
    var out: [Int] = [], count = -1
    for b in beats {
        if b.level == 0 { if count > 0 { out.append(count) }; count = 1 } else if count > 0 { count += 1 }
    }
    return out
}

func report(_ r: RunResult, ref: Ref?, beatsPerBar: Int) -> (line: String, bad: Bool) {
    let beats = r.heard.filter { $0.level <= 1 }.map(\.t)
    let iv = zip(beats.dropFirst(), beats).map { $0 - $1 }
    let med = median(iv)
    let odd = iv.filter { abs($0 / med - 1) > 0.12 }.count
    let bars = barLengths(r.heard)
    let wrongBars = bars.filter { $0 != beatsPerBar }.count
    var phase = "-", tempoOK = true, dbTxt = "-"
    let bpm = med > 0 ? 60 / med : 0
    var bpmTxt = String(format: "%6.2f", bpm)
    if let ref = ref, bpm > 0 {
        let ratio = bpm / ref.bpm
        let level = [0.5, 1, 2].min { abs(ratio / $0 - 1) < abs(ratio / $1 - 1) }!
        tempoOK = abs(ratio / level - 1) < 0.02
        var rb = ref.beats
        if level == 2 { rb = zip(rb, rb.dropFirst()).flatMap { [$0, 0.5 * ($0 + $1)] } }
        var offs: [Double] = []
        for t in beats where t > 8 {
            var lo = 0, hi = rb.count
            while lo < hi { let m = (lo + hi) / 2; if rb[m] < t { lo = m + 1 } else { hi = m } }
            let c = [lo - 1, lo].filter { $0 >= 0 && $0 < rb.count }.map { t - rb[$0] }
            if let o = c.min(by: { abs($0) < abs($1) }) { offs.append(o) }
        }
        if ProcessInfo.processInfo.environment["OFFSETS"] != nil {
            // median click offset from the reference beats, per 5 s of song
            var line = "OFFSETS \(r.name):"
            var t0 = 8.0
            let bt = beats.filter { $0 > 8 }
            while t0 < (bt.last ?? 0) {
                let sel = zip(bt, offs).filter { $0.0 >= t0 && $0.0 < t0 + 5 }.map { $0.1 }
                if !sel.isEmpty { line += String(format: " %.0f:%+.0f", t0, 1000 * median(sel)) }
                t0 += 5
            }
            print(line)
        }
        let within = offs.filter { abs($0) < 0.06 }.count
        phase = String(format: "on-beat %3.0f%% (med %+4.0f ms)", 100 * Double(within) / Double(max(1, offs.count)), 1000 * median(offs))
        bpmTxt += String(format: " (ref %6.2f %@)", ref.bpm, (tempoOK ? (level == 1 ? "  " : (level == 2 ? "2x" : "½x")) : "✗✗") as NSString)
        // accents on madmom downbeats (same tempo level and meter only)
        let acc = r.heard.filter { $0.level == 0 && $0.t > 8 }.map(\.t)
        if level == 1 && ref.meter == beatsPerBar && !acc.isEmpty && !ref.downbeats.isEmpty {
            let hit = acc.filter { t in ref.downbeats.contains { abs($0 - t) < 0.08 } }.count
            // which beat of madmom's bar do our accents fall on?
            var pos = [0, 0, 0, 0, 0]
            for t in acc {
                guard let j = ref.downbeats.lastIndex(where: { $0 <= t + 0.08 }) else { continue }
                let k = Int(((t - ref.downbeats[j]) / (60 / ref.bpm)).rounded())
                pos[min(4, max(0, k))] += 1
            }
            dbTxt = String(format: "%3.0f%% %@", 100 * Double(hit) / Double(acc.count), pos.map(String.init).joined(separator: "/") as NSString)
        }
    }
    let shown = Set(r.bpmShown.map { ($0 * 10).rounded() / 10 }).count
    let an = r.analysisSeconds.sorted()
    let p95 = an.isEmpty ? 0 : an[Int(Double(an.count - 1) * 0.95)]
    let line = String(format: "%-17@ click@%5.1fs final@%4@ bpm %@ | odd-int %2d/%3d | bars≠%d %2d/%3d | relock %d | %@ | dnbt %@ | bpm values %2d | upd p95 %.1f ms",
                      r.name as NSString, r.firstClick ?? -1, (r.finalAt.map { String(format: "%.0f", $0) } ?? "-") as NSString,
                      bpmTxt as NSString, odd, iv.count, beatsPerBar, wrongBars, bars.count, r.relocks, phase as NSString, dbTxt as NSString, shown,
                      p95 * 1000)
    return (line, wrongBars > 0 || odd > 2 || r.relocks > 0 || !tempoOK)
}

// MARK: - main

/// CONCAT="a:100,b:40": the first 100 s of song a, then the first 40 s of song b, played as one
/// song with a tempo change, scored per part against the reference beats.
if let spec = ProcessInfo.processInfo.environment["CONCAT"] {
    var l: [Float] = [], r: [Float] = [], m: [UInt8] = []
    var parts: [(name: String, start: Double, end: Double, ref: Ref)] = []
    for item in spec.split(separator: ",") {
        let kv = item.split(separator: ":"); let nm = String(kv[0]); let secs = Double(kv[1])!
        let (a, b) = loadF32("\(corpus)/\(nm).f32")
        let mk = [UInt8](FileManager.default.contents(atPath: "\(corpus)/\(nm).mask")!)
        let frames = min(Int(secs * Spec.sampleRate) / Spec.hop, mk.count / (2 * 1536), a.count / Spec.hop)
        let start = Double(l.count) / Spec.sampleRate
        l += a.prefix(frames * Spec.hop); r += b.prefix(frames * Spec.hop); m += mk.prefix(frames * 2 * 1536)
        let ref = try! JSONDecoder().decode(Ref.self, from: FileManager.default.contents(atPath: "\(corpus)/\(nm).mad.json")!)
        parts.append((nm, start, Double(l.count) / Spec.sampleRate, ref))
    }
    preloaded["concat"] = (l, r, m)
    var o = Options()
    if ProcessInfo.processInfo.environment["REFPRIOR"] != nil { o.prior = .bpm(parts[0].ref.bpm) }
    let res = run("concat", o)
    print("CONCAT \(spec): relocks \(res.relocks), first click \(res.firstClick.map { String(format: "%.1f s", $0) } ?? "none")")
    for p in parts {
        let truth = p.ref.beats.map { $0 + p.start }.filter { $0 < p.end }
        let heard = res.heard.map(\.t).filter { $0 >= p.start + 10 && $0 < p.end - 1 }
        var ok = 0
        for t in heard where (truth.map { abs($0 - t) }.min() ?? 1) < 0.06 { ok += 1 }
        let iv = zip(heard.dropFirst(), heard).map { $0 - $1 }
        let bpm = iv.isEmpty ? 0 : 60 / median(iv)
        print(String(format: "  %@ (%.0f-%.0f s, ref %.2f BPM): click %.2f BPM, %.0f%% of clicks within 60 ms of a beat (from 10 s into the part)",
                     p.name as NSString, p.start, p.end, p.ref.bpm, bpm, 100 * Double(ok) / Double(max(1, heard.count))))
    }
    exit(0)
}

let args = CommandLine.arguments
let names: [String] = {
    let all = (try! FileManager.default.contentsOfDirectory(atPath: corpus)).filter { $0.hasSuffix(".mask") }.map { String($0.dropLast(5)) }.sorted()
    let only = ProcessInfo.processInfo.environment["SONGS"].map { $0.split(separator: ",").map(String.init) }
    return only ?? all
}()
var opts = Options()
if let p = ProcessInfo.processInfo.environment["PRIOR"] { opts.prior = .bpm(Double(p)!) }
let usePriorFromRef = ProcessInfo.processInfo.environment["REFPRIOR"] != nil
var bad = 0
for name in names {
    let refData = FileManager.default.contents(atPath: "\(corpus)/\(name).mad.json")
    let ref = refData.flatMap { try? JSONDecoder().decode(Ref.self, from: $0) }
    var o = opts
    if usePriorFromRef, let ref = ref { o.prior = .bpm(ref.bpm) }
    let r = run(name, o)
    let (line, isBad) = report(r, ref: ref, beatsPerBar: o.settings.beatsPerBar)
    if isBad { bad += 1 }
    print((isBad ? "✗ " : "  ") + line)
    if ProcessInfo.processInfo.environment["DUMP"] == name {
        var s = ""
        for h in r.heard where h.level <= 1 { s += h.level == 0 ? String(format: "\n%7.2f  1", h.t) : " ·" }
        print(s)
    }
}
print("songs with problems: \(bad)/\(names.count)")

// tempo-only check: metrical estimator on dumped features (compare with the Python prototype)
if let tc = ProcessInfo.processInfo.environment["TEMPOCHECK"], !tc.isEmpty {
    let dir = ProcessInfo.processInfo.environment["TEMPOCHECK"]!   // a folder written by DUMPFEAT
    let fnames = Set((try! FileManager.default.contentsOfDirectory(atPath: dir)).map { String($0.split(separator: ".")[0]) }).sorted()
    for name in fnames where name != "drese_tempo" {
        func load(_ k: String) -> [Float] { let d = FileManager.default.contents(atPath: "\(dir)/\(name).\(k)")!; return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        let m = load("mix"), d = load("drum")
        let F = min(m.count, d.count) / 48
        var line = name.padding(toLength: 18, withPad: " ", startingAt: 0)
        for secs in [7.0, 12, 30, 1e9] {
            let G = min(F, Int(secs * Spec.frameRate))
            let me = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: Array(m.prefix(G * 48)), frames: G))
            let de = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: Array(d.prefix(G * 48)), frames: G))
            let env = zip(me, de).map { $0 + $1 }
            line += String(format: " %6.2f", BeatTracker.estimateTempoMetrical(env).bpm)
        }
        print(line)
    }
}
if ProcessInfo.processInfo.environment["TAPTEST"] != nil {
    let tracker = LiveBeatTracker()
    let lock = tracker.lock
    var beats: [Double] = []
    var t = 0.31
    while t < 60 { beats.append(t); t += 0.5 }
    var heard: [(Double, UInt8)] = []
    var s = MetronomeSettings()
    var played = 0.0
    for step in 1...240 {
        let head = Double(step) * 0.25
        tracker.playbackSeconds = max(0, head - 1.1)
        lock.update(beats: beats.filter { $0 < head - 0.4 }, head: head, freezeBefore: tracker.playbackSeconds + 0.6, follow: true)
        if head > 30 { s.mode = .steady; s.manualBPM = 126 }
        if head > 40 { s.manualBPM = 118 }
        let new = tracker.schedule(s)
        if step % 8 == 0 { print(String(format: "head %.1f state %@ grid %d frozen %d sched %d last %.2f", head, "\(lock.state)", lock.grid.count, lock.frozenCount, new.count, new.times.last ?? -1)) }
        for (i, ct) in new.times.enumerated() where ct >= played && ct < tracker.playbackSeconds { heard.append((ct, new.levels[i])) }
        played = tracker.playbackSeconds
    }
    print(heard.prefix(5).map { String(format: "%.2f", $0.0) }, heard.suffix(5).map { String(format: "%.2f", $0.0) })
}
