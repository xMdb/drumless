import DrumlessCore
import SwiftUI

/// The practice log: total time, the last 30 days, artists and songs.
@MainActor
struct PracticeView: View {
    @EnvironmentObject var model: AppModel

    private func hours(_ s: Double) -> String {
        let m = Int(s / 60)
        return m >= 60 ? String(format: "%d h %02d min", m / 60, m % 60) : "\(m) min"
    }

    var body: some View {
        let _ = model.practiceRevision
        let s = model.practiceLog.summary()
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 28) {
                stat("Total", hours(s.totalSeconds))
                stat("This week", hours(s.weekSeconds))
                stat("Today", hours(s.todaySeconds))
                stat("Days in a row", "\(s.streak)")
                stat("Days practised", "\(s.days)")
            }
            Text("Last 30 days").font(.headline)
            GeometryReader { geo in
                let mx = max(60, s.lastDays.map(\.seconds).max() ?? 60)
                let w = geo.size.width / CGFloat(max(1, s.lastDays.count))
                ZStack(alignment: .bottomLeading) {
                    ForEach(Array(s.lastDays.enumerated()), id: \.offset) { i, d in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(d.seconds > 0 ? Theme.accent : Color(white: 1, opacity: 0.08))
                            .frame(width: max(2, w - 3), height: max(2, CGFloat(d.seconds / mx) * geo.size.height))
                            .offset(x: CGFloat(i) * w)
                            .help("\(d.day): \(hours(d.seconds))")
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
            }
            .frame(height: 110)
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Artists").font(.headline)
                    ForEach(Array(s.artists.prefix(10).enumerated()), id: \.offset) { _, a in
                        HStack { Text(a.name).lineLimit(1); Spacer(); Text(hours(a.seconds)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    if s.artists.isEmpty { Text("Nothing yet. Play a song and its time shows up here.").foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Top songs").font(.headline)
                    ForEach(Array(s.songs.prefix(10).enumerated()), id: \.offset) { _, x in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(x.title.isEmpty ? "Untitled" : x.title).lineLimit(1)
                                if !x.artist.isEmpty { Text(x.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(hours(x.seconds)).foregroundStyle(.secondary).monospacedDigit()
                                if let t = x.topSpeed { Text("up to \(Int((t * 100).rounded())) % speed").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
            Text("Time counts while a song plays in Drumless. The log stays on this Mac.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 520)
        .onAppear { model.flushPractice() }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Menu item that opens the practice log window.
@MainActor
struct PracticeLogMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Practice Log") { openWindow(id: "practice") }.keyboardShortcut("y", modifiers: [.command, .shift])
    }
}
