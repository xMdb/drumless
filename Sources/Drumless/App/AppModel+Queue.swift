import DrumlessCore
import Foundation

/// A song in the queue: from the Music library list, or a file in a folder.
enum QueueEntry {
    case library(LibraryTrack)
    case folder(root: String, file: FolderFile)
}

/// Previous, Next, shuffle and repeat, like Apple Music's controls. Songs picked in Drumless play
/// through Drumless's own queue (the list they were picked from). While you practise what Music
/// is playing, the buttons drive Music's own queue, shuffle and repeat.
extension AppModel {
    // MARK: - building the queue

    /// A song picked from the library list: the queue is the list as shown.
    func playFromLibrary(_ t: LibraryTrack, list: [LibraryTrack]) {
        select(t)
        setQueue(list.map { ($0.id, QueueEntry.library($0)) }, current: t.id)
    }

    /// A song picked in a folder: the queue is the other songs of that folder.
    func playFromFolder(_ f: FolderFile, root: String) {
        playFolderFile(f, root: root)
        let files = folders.siblings(of: f, in: root)
        // the next songs are prepared once this one has opened (`prefetchNext`)
        setQueue(files.map { (Self.folderQueueID(root, $0), QueueEntry.folder(root: root, file: $0)) }, current: Self.folderQueueID(root, f))
    }

    static func folderQueueID(_ root: String, _ f: FolderFile) -> String { "folder:" + root + "/" + f.rel }

    private func setQueue(_ list: [(String, QueueEntry)], current: String) {
        queueEntries = Dictionary(list, uniquingKeysWith: { a, _ in a })
        queue = PlayQueue(items: list.map(\.0), current: current, shuffle: shuffleOn, repeatMode: repeatMode,
                          seed: UInt64(truncatingIfNeeded: Date().timeIntervalSince1970.bitPattern))
    }

    /// Plays a queue entry (the queue itself stays as it is).
    private func play(_ id: String) {
        guard let entry = queueEntries[id] else { return }
        let q = queue, entries = queueEntries
        switch entry {
        case .library(let t):
            select(t)
            if librarySelection != t.id {
                queueSelection = t.id
                librarySelection = t.id
            }
        case .folder(let root, let f):
            playFolderFile(f, root: root)
        }
        // select() stops everything, which forgets the queue: keep it
        queue = q
        queueEntries = entries
    }

    /// Practising what Music plays: the buttons follow Music's queue.
    var usesMusicQueue: Bool { mode == .live && queue == nil }

    // MARK: - buttons

    /// Previous: back to the start of the song after its first few seconds, otherwise the song
    /// before it (or the start of this one at the top of the list).
    func previousSong() {
        if PlayQueue.restartsInstead(atSeconds: position) { restart(); return }
        if usesMusicQueue { skipInMusic(forward: false); return }
        guard var q = queue, let id = q.previous() else { restart(); return }
        queue = q
        play(id)
    }

    /// Next: the next song of the queue (or of Music's queue).
    func nextSong() {
        if usesMusicQueue { skipInMusic(forward: true); return }
        guard var q = queue, let id = q.next() else { return }
        queue = q
        play(id)
    }

    var hasNextSong: Bool { usesMusicQueue || queue?.peekNext != nil }

    var shuffleShown: Bool { usesMusicQueue ? musicShuffle : shuffleOn }
    var repeatShown: PlayQueue.Repeat { usesMusicQueue ? musicRepeat : repeatMode }

    func toggleShuffle() {
        if usesMusicQueue {
            musicShuffle.toggle()
            let on = musicShuffle
            MusicAppBridge.shared.send { try $0.setShuffle(on) }
            return
        }
        shuffleOn.toggle()
        queue?.setShuffle(shuffleOn)
        prefetchNext()
    }

    /// Off → all → one, like Apple Music.
    func cycleRepeat() {
        if usesMusicQueue {
            musicRepeat = musicRepeat.next
            let r = musicRepeat.rawValue
            MusicAppBridge.shared.send { try $0.setRepeat(r) }
            return
        }
        repeatMode = repeatMode.next
        queue?.repeatMode = repeatMode
    }

    /// Reads Music's shuffle and repeat, for the buttons while practising what Music plays.
    func refreshMusicShuffleAndRepeat() {
        Task { [weak self] in
            guard let r = try? await MusicAppBridge.shared.perform({ try $0.shuffleAndRepeat() }) else { return }
            self?.musicShuffle = r.shuffle
            self?.musicRepeat = PlayQueue.Repeat(rawValue: r.repeatMode) ?? .off
        }
    }

    // MARK: - the end of a song

    /// A song played to its end. Returns false when nothing follows (the song stays at its end).
    func playNextAfterSongEnded() -> Bool {
        guard var q = queue, let id = q.songEnded() else { return false }
        queue = q
        if q.repeatMode == .one {
            if mode == .live { replayLive() } else { seek(to: 0); play() }
            return true
        }
        play(id)
        return true
    }

    // MARK: - Music's queue

    /// Next or Previous in Music: Music moves on, then Drumless starts the new song from its
    /// start straight away (without playing out the old one).
    private func skipInMusic(forward: Bool) {
        guard live != nil, !liveSkipping else { return }
        liveSkipping = true
        live?.setPaused(true)   // nothing more of the old song
        Task { [weak self] in
            let bridge = MusicAppBridge.shared
            _ = try? await bridge.perform { b in forward ? try b.nextTrack() : try b.previousTrack() }
            var np: NowPlaying? = nil
            if case .track(let t) = await bridge.poll() { np = t }
            guard let self = self else { return }
            self.liveSkipping = false
            guard self.mode == .live, self.live != nil else { return }
            if let np = np {
                self.switchLive(to: np)
            } else {
                // the end of Music's queue: the song is over
                self.live?.setPaused(!self.isPlaying)
                self.finishLiveSong(next: nil)
            }
        }
    }
}
