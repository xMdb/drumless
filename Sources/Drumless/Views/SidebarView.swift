import SwiftUI

@MainActor
struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            NowPlayingCard()
                .padding(.horizontal, 10)
                .padding(.top, 10)
            Picker("", selection: $model.sidebarTab) {
                Text("Music").tag(0)
                Text("Folders").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.top, 8)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(model.sidebarTab == 0 ? "Search your Music library" : "Search your folders", text: $model.search)
                    .textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 1, opacity: 0.06)))
            .padding(10)
            if model.sidebarTab == 0 {
                LibraryList()
            } else {
                FolderBrowser(folders: model.folders)
            }
            Divider()
            HStack {
                if model.sidebarTab == 0 {
                    Button {
                        OpenPanel.chooseAudioFile { model.openFile($0) }
                    } label: { Label("Open File…", systemImage: "doc") }
                } else {
                    Button { model.folders.chooseFolder() } label: { Label("Add Folder…", systemImage: "folder.badge.plus") }
                        .help("Add a folder of audio files from this Mac, an external drive or a network (SMB) share")
                }
                Spacer()
                if model.sidebarTab == 0 { LibraryStatusLabel() } else { FolderStatusLabel(folders: model.folders) }
            }
            .padding(10)
        }
    }
}

@MainActor
struct NowPlayingCard: View {
    @EnvironmentObject var model: AppModel
    private var subtitle: String {
        guard let np = model.nowPlaying else { return "Any Apple Music song. Play it in Music first." }
        return np.artist.isEmpty ? np.title : np.title + " · " + np.artist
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
                    // Next and Previous move the selection too: that song is already starting
                    if let id = newValue, id == model.queueSelection { model.queueSelection = nil; return }
                    guard let id = newValue, let t = model.library.first(where: { $0.id == id }) else { return }
                    model.playFromLibrary(t, list: items)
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
    private var detail: String { [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ") }
    private var tip: String {
        track.isLocalPlayable ? "Local file, with instant replays, speed control, looping and export"
                              : "Apple Music song. Drumless removes the drums live while it plays."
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

@MainActor
struct FolderBrowser: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var folders: FolderLibrary

    var body: some View {
        if folders.roots.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "folder.badge.plus").font(.system(size: 30)).foregroundStyle(.secondary)
                Text("Add a folder of songs (FLAC, MP3, AAC, WAV, AIFF…). To use a network share, connect to it in Finder (⌘K), then add the folder.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
                Button("Add Folder…") { folders.chooseFolder() }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
            let results = folders.search(model.search)
            List(results) { r in
                FolderFileRow(file: r.file, root: r.root, showDir: true)
            }
            .listStyle(.sidebar)
        } else {
            List {
                ForEach(folders.roots) { root in
                    Section {
                        OutlineGroup(root.tree, children: \.children) { node in
                            if let f = node.file {
                                FolderFileRow(file: f, root: root.id, showDir: false)
                            } else {
                                Label(node.name, systemImage: "folder").lineLimit(1).font(.system(size: 12.5))
                                    .contextMenu {
                                        Button("Prepare all songs in \(node.name)") {
                                            model.prepareFolder(root.id, subfolder: String(node.id.dropFirst(root.id.count + 1)))
                                        }
                                    }
                            }
                        }
                    } header: {
                        FolderRootHeader(root: root, folders: folders)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

@MainActor
struct FolderRootHeader: View {
    @EnvironmentObject var model: AppModel
    let root: FolderRoot
    @ObservedObject var folders: FolderLibrary
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: root.isNetwork ? "network" : "folder.fill").foregroundStyle(.secondary)
            Text(root.name).lineLimit(1)
            Spacer(minLength: 4)
            if root.scanning {
                ProgressView().controlSize(.mini)
                Text("\(root.scanned)").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            } else if let e = root.error {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange).help(e)
            }
            Menu {
                Button("Prepare all songs") { model.prepareFolder(root.id) }
                    .help("Make every song in this folder drumless now, so each one opens at once. You can leave it running overnight.")
                    .disabled(model.batch.map { !$0.finished } ?? false)
                Button("Rescan") { folders.rescan(root.id) }
                Button("Show in Finder") { folders.reveal(root.id) }
                Divider()
                Button("Remove from Drumless") { folders.remove(root.id) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
        }
        .help(root.url.path)
    }
}

@MainActor
struct FolderFileRow: View {
    @EnvironmentObject var model: AppModel
    let file: FolderFile
    let root: String
    let showDir: Bool
    var body: some View {
        let ready = model.isReady(file, root: root)
        HStack(spacing: 6) {
            Image(systemName: ready ? "checkmark.circle.fill" : "music.note")
                .foregroundStyle(ready ? Theme.music : Color.secondary)
                .frame(width: 14)
                .help(ready ? "The drumless version is saved, so the song opens at once" : "Opens in a few seconds. Drumless removes the drums once and saves the result.")
            VStack(alignment: .leading, spacing: 1) {
                Text(file.title).lineLimit(1).font(.system(size: 12.5))
                if showDir && !file.dir.isEmpty { Text(file.dir).lineLimit(1).font(.system(size: 10.5)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 2)
            Text((file.name as NSString).pathExtension.uppercased()).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.playFromFolder(file, root: root) }
    }
}

@MainActor
struct FolderStatusLabel: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var folders: FolderLibrary
    var body: some View {
        Group {
            if let b = model.batch, !b.finished {
                HStack(spacing: 4) {
                    Text(b.waiting ? "Preparing \(b.folderName): waiting for your song" : "Preparing \(b.folderName): \(b.done) of \(b.total)")
                        .lineLimit(1)
                        .help(b.current.map { "Now: \($0)" } ?? "")
                    Button { model.pauseBatch(!b.paused) } label: { Image(systemName: b.paused ? "play.fill" : "pause.fill") }
                        .buttonStyle(.plain).help(b.paused ? "Continue" : "Pause")
                    Button { model.stopBatch() } label: { Image(systemName: "stop.fill") }.buttonStyle(.plain).help("Stop")
                }
            } else if let b = model.batch, b.finished, b.total > 0 {
                Text("Prepared \(b.done - b.failed.count) of \(b.total)" + (b.failed.isEmpty ? "" : ", \(b.failed.count) couldn't be read"))
                    .lineLimit(1)
                    .help(b.failed.joined(separator: "\n"))
            } else if let p = model.prefetching {
                Text("Preparing next: \(p)").lineLimit(1)
            } else {
                Text("\(folders.roots.reduce(0) { $0 + $1.files.count }) songs")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
}
