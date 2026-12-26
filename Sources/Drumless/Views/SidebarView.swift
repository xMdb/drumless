import SwiftUI

@MainActor
struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            NowPlayingCard()
                .padding(.horizontal, 10)
                .padding(.top, 10)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search your Music library", text: $model.search)
                    .textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 1, opacity: 0.06)))
            .padding(10)
            LibraryList()
            Divider()
            HStack {
                Button {
                    OpenPanel.chooseAudioFile { model.openFile($0) }
                } label: { Label("Open File…", systemImage: "folder") }
                Spacer()
                LibraryStatusLabel()
            }
            .padding(10)
        }
    }
}

@MainActor
struct NowPlayingCard: View {
    @EnvironmentObject var model: AppModel
    private var subtitle: String {
        guard let np = model.nowPlaying else { return "Any Apple Music song — play it in Music first" }
        return np.artist.isEmpty ? np.title : np.title + " — " + np.artist
    }
    var body: some View {
        Button { model.useNowPlaying() } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.18))
                    Image(systemName: "music.note.house.fill").font(.system(size: 18)).foregroundStyle(Theme.accent)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Practice what's playing in Music").font(.system(size: 12, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.panelStroke))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Use the song currently playing in the Music app (⇧⌘P)")
    }
}

@MainActor
struct LibraryList: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.libraryState {
        case .loading where model.library.isEmpty:
            VStack(spacing: 10) {
                ProgressView()
                Text("Reading your Music library…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg) where model.library.isEmpty:
            LibraryProblemView(message: msg)
        default:
            if model.library.isEmpty {
                LibraryProblemView(message: "No songs found. Make sure the Music app has songs in its library, or open an audio file.")
            } else {
                let items = model.filteredLibrary
                List(items, selection: $model.librarySelection) { t in
                    TrackRow(track: t).tag(t.id)
                }
                .listStyle(.sidebar)
                .onChange(of: model.librarySelection) { _, newValue in
                    guard let id = newValue, let t = model.library.first(where: { $0.id == id }) else { return }
                    model.select(t)
                }
            }
        }
    }
}

@MainActor
struct LibraryProblemView: View {
    @EnvironmentObject var model: AppModel
    let message: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note.list").font(.system(size: 30)).foregroundStyle(.secondary)
            Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
            HStack {
                Button("Allow Access…") { model.openPrivacySettings("Privacy_Media") }
                Button("Try Again") { Task { await model.loadLibrary() } }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
struct LibraryStatusLabel: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            switch model.libraryState {
            case .loading: Text("Loading…")
            case .loaded: Text("\(model.library.count) songs")
            case .failed: Text("Library unavailable")
            case .idle: Text("")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}

@MainActor
struct TrackRow: View {
    let track: LibraryTrack
    private var detail: String { [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " — ") }
    private var tip: String {
        track.isLocalPlayable ? "Local file: instant replays, speed control, loop & export"
                              : "Apple Music: drums removed live while it plays"
    }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: track.isLocalPlayable ? "waveform" : "dot.radiowaves.left.and.right")
                .frame(width: 16)
                .foregroundStyle(track.isLocalPlayable ? Theme.music : Theme.accent)
                .help(tip)
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title).lineLimit(1).font(.system(size: 12.5, weight: .medium))
                Text(detail)
                    .lineLimit(1).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if track.duration > 0 {
                Text(formatTime(track.duration)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
