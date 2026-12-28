import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers


/// A separated song ready to play (built off the main thread).
struct PreparedTrack: @unchecked Sendable {
    let track: TrackAudio
    let analysis: BeatAnalysis
    let waveDrumless: [Float]
    let waveDrums: [Float]
    let fromCache: Bool
    var structure: SongStructure? = nil
}

/// Thread-safe, throttled progress forwarding.
/// The fast-changing part of the player state (see `AppModel.clock`).
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var position: Double = 0
    @Published var beatInBar = -1
    /// "Chorus in 2 bars": the next callout, while callouts are on.
    @Published var nextCallout: String?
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

/// A tempo from the databases or Music's BPM field ("Deezer + ReccoBeats", 161.0).
struct OriginalTempo: Equatable {
    let bpm: Double
    let sources: String
    var label: String { "\(sources) (\(String(format: "%.1f", bpm)) BPM)" }
}
