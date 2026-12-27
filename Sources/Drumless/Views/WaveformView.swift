import SwiftUI

/// Song overview: drumless waveform (blue), removed drums (orange), beat / bar grid, loop and playhead.
/// Click to jump there. For files, drag across a stretch to loop it.
@MainActor
struct WaveformView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var hover = LocalState<CGFloat?>(nil)
    /// The stretch being dragged (x from, x to), while it is wider than a click.
    @StateObject private var drag = LocalState<ClosedRange<CGFloat>?>(nil)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                WaveCanvas(drumless: model.waveDrumless, drums: model.waveDrums, drumLevel: model.drumVolume)
                    .equatable()
                GridCanvas(beats: model.beatMarks, bars: model.barMarks, duration: model.duration,
                           loopA: model.loopA, loopB: model.loopB, loopOn: model.loopEnabled)
                IntroOutroShade(width: w, height: h)
                if let r = drag.value {
                    Rectangle().fill(Theme.accent.opacity(0.25)).frame(width: r.upperBound - r.lowerBound, height: h).offset(x: r.lowerBound)
                }
                Playhead(clock: model.clock, duration: model.duration, width: w, height: h)
                if let hx = hover.value, model.duration > 0 {
                    Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: h).offset(x: hx)
                    Text(formatTime(Double(hx / max(w, 1)) * model.duration))
                        .font(.caption2.monospacedDigit())
                        .padding(3)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.6)))
                        .offset(x: min(max(0, hx + 4), w - 40), y: 4)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let x = min(max(0, v.location.x), w), x0 = min(max(0, v.startLocation.x), w)
                        hover.value = x
                        if model.mode == .offline, abs(x - x0) > 6 { drag.value = min(x, x0)...max(x, x0) } else { drag.value = nil }
                    }
                    .onEnded { v in
                        hover.value = nil
                        let r = drag.value
                        drag.value = nil
                        guard w > 0, model.duration > 0 else { return }
                        if let r {
                            model.setLoop(from: Double(r.lowerBound / w) * model.duration, to: Double(r.upperBound / w) * model.duration)
                        } else {
                            model.seek(to: Double(min(max(0, v.location.x), w) / w) * model.duration)
                        }
                    }
            )
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): hover.value = p.x
                case .ended: hover.value = nil
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.panelStroke))
    }
}

/// The playhead line: the only part of the waveform that moves while playing.
@MainActor
struct Playhead: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        let x = duration > 0 ? CGFloat(min(max(clock.position / duration, 0), 1)) * width : 0
        Rectangle().fill(Color.white).frame(width: 2, height: height).offset(x: x - 1)
    }
}

/// Static waveform layer (redrawn only when the data or drum level changes).
@MainActor
struct WaveCanvas: View, Equatable {
    let drumless: [Float]
    let drums: [Float]
    let drumLevel: Double

    nonisolated static func == (a: WaveCanvas, b: WaveCanvas) -> Bool {
        a.drumless.count == b.drumless.count && a.drums.count == b.drums.count && abs(a.drumLevel - b.drumLevel) < 0.02
            && a.drumless.first == b.drumless.first && a.drumless.last == b.drumless.last
    }

    var body: some View {
        Canvas { ctx, size in
            let n = drumless.count
            guard n > 0 else { return }
            let mid = size.height / 2
            let colW = size.width / CGFloat(n)
            let peak = max(0.05, CGFloat(drumless.max() ?? 1), CGFloat(drums.max() ?? 0))
            var musicPath = Path()
            var drumPath = Path()
            for i in 0..<n {
                let x = CGFloat(i) * colW
                let a = CGFloat(drumless[i]) / peak * (size.height * 0.46)
                musicPath.addRect(CGRect(x: x, y: mid - a, width: max(1, colW * 0.8), height: max(1, 2 * a)))
                if i < drums.count {
                    let d = CGFloat(drums[i]) / peak * (size.height * 0.46)
                    drumPath.addRect(CGRect(x: x, y: mid - d, width: max(1, colW * 0.8), height: max(1, 2 * d)))
                }
            }
            ctx.fill(drumPath, with: .color(Theme.accent.opacity(0.18 + 0.5 * drumLevel)))
            ctx.fill(musicPath, with: .color(Theme.music.opacity(0.85)))
        }
    }
}

@MainActor
struct GridCanvas: View {
    let beats: [Double]
    let bars: [Double]
    let duration: Double
    let loopA: Double?
    let loopB: Double?
    let loopOn: Bool

    var body: some View {
        Canvas { ctx, size in
            guard duration > 0 else { return }
            let sx = size.width / CGFloat(duration)
            if let a = loopA {
                let b = loopB ?? a
                let r = CGRect(x: CGFloat(a) * sx, y: 0, width: max(2, CGFloat(b - a) * sx), height: size.height)
                ctx.fill(Path(r), with: .color((loopOn ? Color.green : Color.gray).opacity(0.18)))
                ctx.fill(Path(CGRect(x: CGFloat(a) * sx - 1, y: 0, width: 2, height: size.height)), with: .color(.green.opacity(0.8)))
                if loopB != nil {
                    ctx.fill(Path(CGRect(x: CGFloat(b) * sx - 1, y: 0, width: 2, height: size.height)), with: .color(.green.opacity(0.8)))
                }
            }
            // draw individual beats only when they are far enough apart to be readable
            let beatSpacing = beats.count > 1 ? CGFloat(duration) / CGFloat(beats.count + bars.count) * sx : 0
            if beatSpacing > 4 {
                var p = Path()
                for t in beats { let x = CGFloat(t) * sx; p.addRect(CGRect(x: x, y: size.height * 0.82, width: 1, height: size.height * 0.18)) }
                ctx.fill(p, with: .color(Theme.beat))
            }
            var bp = Path()
            for t in bars { let x = CGFloat(t) * sx; bp.addRect(CGRect(x: x, y: 0, width: 1, height: size.height)) }
            ctx.fill(bp, with: .color(Theme.bar.opacity(beatSpacing > 4 ? 0.55 : 0.3)))
        }
        .allowsHitTesting(false)
    }
}

/// Live mode display: scrolling beat lights + level.
@MainActor
struct LiveStripView: View {
    @EnvironmentObject var model: AppModel
    private var statusText: String {
        if model.liveFinished { return "Song finished" }
        let st = model.liveStatus
        if st.locked, let b = model.displayBPM {
            if st.fromCache { return String(format: "Click locked at %.1f BPM (saved from an earlier play)", b) }
            if st.final { return String(format: "Click locked at %.1f BPM", b) }
            return String(format: "Click on at ≈%.0f BPM · locking in…", b)
        }
        if st.playedSeconds < 0.3 { return "Listening to Music… drumless audio starts in about a second" }
        return "Finding the beat… the click starts in a moment"
    }
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.35))
            VStack(spacing: 10) {
                BeatLights()
                Text(statusText).font(.callout).foregroundStyle(.secondary)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.panelStroke))
    }
}

/// One light per beat of the bar, lit on the current beat (driven by the click schedule's beat grid).
@MainActor
struct BeatLights: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        BeatLightRow(clock: model.clock, beatsPerBar: model.metronome.beatsPerBar)
    }
}

@MainActor
private struct BeatLightRow: View {
    @ObservedObject var clock: PlaybackClock
    let beatsPerBar: Int
    var body: some View {
        let n = max(1, min(12, beatsPerBar))
        let current = clock.beatInBar
        HStack(spacing: 14) {
            ForEach(0..<n, id: \.self) { i in
                Circle()
                    .fill(i == current ? (i == 0 ? Theme.accent : Color.white) : Color(white: 1, opacity: 0.12))
                    .frame(width: i == 0 ? 26 : 20, height: i == 0 ? 26 : 20)
                    .animation(.easeOut(duration: 0.08), value: current)
            }
        }
    }
}
