import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Play, pause, seek, stop, the UI tick and Music polling.
extension AppModel {
    // MARK: - transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        switch mode {
        case .offline:
            guard track != nil else { return }
            if position >= duration - 0.05 { position = 0 }
            let start = position
            let held = holdRanges.contains { $0.contains(songTime(start)) && $0.lowerBound <= 0.01 }
            if countIn, metronome.beatsPerBar > 0, clickEnabled, !held {
                let beats = schedule.beatTimes
                let N = max(1, metronome.beatsPerBar)
                if let tb = beats.first(where: { $0 >= start - 0.001 }) {
                    let period = MetronomeBuilder.period(near: tb, in: schedule)
                    // the count-in starts a little early, so the first word can start before its beat
                    let p0 = tb - Double(N) * period - CueFitting.maxLead
                    let ci = MetronomeBuilder.countIn(endingAt: tb, period: period, beatsPerBar: N)
                    engine.play(from: Int(start * Spec.sampleRate), countIn: ci,
                                countInCues: CueBuilder.countIn(ci, settings: cues, timing: cueVoice.timing),
                                countInSeconds: max(0, start - p0))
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
        flushPractice()
        cancelFlag.store(1)
        work?.cancel()
        work = nil
        if mode == .live || live != nil {
            stopLiveSession(pauseMusic: true)
        }
        engine.pause()
        engine.load(nil)
        schedule = .empty
        liveSchedule = .empty
        engine.setSchedule(.empty)
        track = nil
        analysis = nil
        structure = nil
        liveOutline = []
        liveBars = []
        liveSongStart = nil
        liveCountInClicks = .empty
        structureNote = nil
        engine.setCues(.empty)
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

    func cacheBeats(_ s: ClickSchedule) {
        var t: [Double] = [], d: [Bool] = []
        for (time, level) in zip(s.times, s.levels) where level <= 1 { t.append(time); d.append(level == 0) }
        beatTimes = t
        beatIsDown = d
    }

    func updateBeatLight() {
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

    func tick() {
        defer { updateBeatLight(); notePractice(); updateTempoPart() }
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


    /// Ask Music (off the main thread) whether the song is still playing.
    func checkLiveSongChange() {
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
    func musicPlayerChanged() {
        if mode == .live { checkLiveSongChange() } else { refreshNowPlaying() }
    }

    func handleLivePoll(_ r: MusicPoll, sentAt: Date) {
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
}
