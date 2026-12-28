import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The Music library, the now-playing song and picking what to practise.
extension AppModel {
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
                        self.alertMessage = "This file is copy-protected (DRM), so Drumless can't read it directly. Play it in the Music app and choose \"Practice what's playing in Music\"."
                    } else {
                        self.startLive(persistentID: item.id, fromNowPlaying: false, bpmTag: item.bpm)
                    }
                } else {
                    self.processLocal(url: url, bpmTag: item.bpm)
                }
            }
        } else if item.id.hasPrefix("file:") {
            alertMessage = "This file is copy-protected (DRM), so Drumless can't read it directly. Play it in the Music app and choose \"Practice what's playing in Music\"."
        } else {
            startLive(persistentID: item.id, fromNowPlaying: false, bpmTag: item.bpm)
        }
    }

    /// Stop and clear the library selection (so the same song can be picked again).
    func stopAndDeselect() {
        stopEverything()
        librarySelection = nil
    }

    /// A file opened on its own (Open File, drag and drop): a queue of one, so repeat works.
    func openFile(_ url: URL) {
        let item = LibraryTrack.fileTrack(url: url)
        playFromLibrary(item, list: [item])
    }

    func useNowPlaying() {
        refreshNowPlaying { [weak self] in self?.practiceNowPlaying() }
    }

    func practiceNowPlaying() {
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

    func loadArtwork(_ item: LibraryTrack) {
        Task { [weak self] in
            let img = await Task.detached(priority: .utility) { MusicLibraryLoader.artwork(for: item) }.value
            guard let self = self, self.currentItem?.id == item.id else { return }
            self.artwork = img
        }
    }
}
