import AppKit
import DrumlessCore
import Foundation

/// The practice log, MIDI actions and where the click plays.
extension AppModel {
    // MARK: - practice log

    /// Called by the UI tick: counts playing time and writes it every 30 s.
    /// Called by the UI tick. Counts the time that really passed between ticks while a song plays
    /// (at most 0.5 s per tick, so a timer stalled by sleep adds nothing), and for files the
    /// fastest speed held for 10 s.
    func notePractice() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { practiceLastTick = isPlaying ? now : nil }
        guard isPlaying, mode == .offline || mode == .live, let key = currentTempoKey, let last = practiceLastTick else { return }
        let dt = min(max(0, now - last), 0.5)
        if practiceSong?.key != key {
            flushPractice()
            practiceSong = (key, title, artist, mode == .live ? "live" : "file")
            practiceTopSpeed = nil; practiceSpeedRun = (speed, 0)
        }
        practicePending += dt
        if mode == .offline {
            if abs(practiceSpeedRun.speed - speed) > 1e-6 { practiceSpeedRun = (speed, 0) }
            practiceSpeedRun.seconds += dt
            if practiceSpeedRun.seconds >= 10 { practiceTopSpeed = max(practiceTopSpeed ?? 0, speed) }
        }
        if practicePending >= 30 { flushPractice() }
    }

    func flushPractice() {
        guard let s = practiceSong, practicePending > 0.5 else { practicePending = 0; return }
        practiceLog.add(seconds: practicePending, song: s.key, title: s.title, artist: s.artist, mode: s.mode, topSpeed: practiceTopSpeed)
        practicePending = 0
        practiceRevision += 1
    }

    // MARK: - MIDI

    func perform(_ a: MIDIAction, at t: Double) {
        switch a {
        case .playPause: togglePlay()
        case .restart: restart()
        case .previousSong: previousSong()
        case .nextSong: nextSong()
        case .skipBack: skip(-Double(skipBackSeconds))
        case .skipForward: skip(Double(skipForwardSeconds))
        case .tapTempo: tapTempo(at: t)
        case .clickOnOff: clickEnabled.toggle()
        case .drumsOnOff: drumVolume = drumVolume > 0.01 ? 0 : 1
        case .loopOnOff: if loopA != nil && loopB != nil { loopEnabled.toggle() }
        case .skipIntro: skipIntro()
        case .nextSection: nextSection()
        case .previousSection: previousSection()
        case .beatOneHere: setDownbeatHere()
        case .halfTime: halfTime()
        case .doubleTime: doubleTime()
        case .cuesOnOff: cues.enabled.toggle()
        }
    }

    // MARK: - click output

    /// Sends the click and cues to `target` (nil: with the music). Remembered for next time.
    func setClickOutput(_ target: ClickOutput.Target?) {
        do {
            try engine.routeClick(to: target)
            clickOutputTarget = target
            if let t = target, let d = try? JSONEncoder().encode(t) { save("clickOutput", d) } else { defaults.removeObject(forKey: "clickOutput") }
        } catch {
            try? engine.routeClick(to: nil)
            clickOutputTarget = nil
            alertMessage = error.localizedDescription
        }
    }

    /// The click's device was unplugged mid-session: the click moves to the music output. The
    /// saved choice stays, so the next launch uses the device again if it is connected.
    func clickOutputLost() {
        clickOutputTarget = nil
        infoMessage = "The click's output device was disconnected, so the click plays with the music."
    }

    /// At launch: the saved click output, if its device is connected.
    func restoreClickOutput() {
        guard let d = defaults.data(forKey: "clickOutput"), let t = try? JSONDecoder().decode(ClickOutput.Target.self, from: d) else { return }
        do { try engine.routeClick(to: t); clickOutputTarget = t } catch { clickOutputTarget = nil }
    }
}
