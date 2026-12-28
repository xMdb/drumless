import AppKit
import CoreML
import DrumlessCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Folder songs: playing them and preparing the next ones ahead.
extension AppModel {
    // MARK: - folders


    func playFolderFile(_ f: FolderFile, root: String) {
        guard let url = folders.url(of: f, in: root) else { return }
        librarySelection = nil
        select(LibraryTrack.fileTrack(url: url))
        folderContext = (root, f)   // after select(): stopEverything() clears it
    }

    func isReady(_ f: FolderFile, root: String) -> Bool {
        guard let u = folders.url(of: f, in: root) else { return false }
        return StemCache.isCached(key: StemCache.key(path: u.path, size: f.size, modified: f.modified))
    }

    /// Prepare the next two songs of the queue in the background (low priority), so they open
    /// at once. Stops as soon as you pick something else.
    func prefetchNext() {
        cancelPrefetch()
        guard var q = queue, let model = model else { return }
        var upcoming: [(root: String, file: FolderFile)] = []
        for _ in 0..<2 {
            guard let id = q.next(), case .folder(let root, let f)? = queueEntries[id],
                  !upcoming.contains(where: { $0.root == root && $0.file == f }) else { break }
            upcoming.append((root, f))
        }
        let urls = upcoming.compactMap { e -> URL? in
            guard let u = folders.url(of: e.file, in: e.root), !isReady(e.file, root: e.root) else { return nil }
            return u
        }
        let store = structures
        guard !urls.isEmpty else { return }
        let flag = AtomicInt64(0)
        prefetchCancel = flag
        prefetchTask = Task { [weak self] in
            for u in urls {
                if flag.load() != 0 { break }
                self?.prefetching = u.deletingPathExtension().lastPathComponent
                _ = await Task.detached(priority: .background) {
                    try? AppModel.prepareTrack(url: u, model: model, metadataBPM: nil, title: u.deletingPathExtension().lastPathComponent,
                                               structures: store, structureKey: AppModel.songKey(LibraryTrack.fileTrack(url: u)),
                                               cancelled: { flag.load() != 0 }, report: { _, _ in })
                }.value
            }
            if flag.load() == 0 { self?.prefetching = nil }
        }
    }

    func cancelPrefetch() {
        prefetchCancel.store(1)
        prefetchTask = nil
        prefetching = nil
    }
}

/// Progress of "Prepare all songs" for the status line.
struct FolderBatchStatus: Equatable {
    var folderName: String
    var done: Int
    var total: Int
    var skipped: Int
    var failed: [String]
    var current: String?
    var paused: Bool
    var finished: Bool
    /// Waiting while you separate a song yourself.
    var waiting: Bool
}

extension AppModel {
    // MARK: - preparing a whole folder

    /// Makes every song in a folder (or one of its subfolders) drumless ahead of time, at low
    /// priority, one after another. It waits while you separate a song yourself, skips songs that
    /// are ready, keeps the Mac from going to sleep while it works, and reports unreadable files.
    func prepareFolder(_ rootID: String, subfolder: String? = nil) {
        guard batchQueue == nil || batch?.finished == true, let root = folders.roots.first(where: { $0.id == rootID }) else { return }
        let prefix = subfolder.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let files = root.files.filter { f in prefix.map { f.rel.hasPrefix($0) } ?? true }
        let q = BatchQueue(files.map(\.rel), isDone: { rel in files.first { $0.rel == rel }.map { isReady($0, root: rootID) } ?? true })
        batchQueue = q
        batchRoot = rootID
        batchCancel.store(0)
        let name = subfolder.map { ($0 as NSString).lastPathComponent } ?? root.name
        batch = FolderBatchStatus(folderName: name, done: 0, total: q.total, skipped: q.skipped, failed: [], current: nil, paused: false, finished: q.isFinished, waiting: false)
        guard !q.isFinished else { return }
        batchActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                              reason: "Preparing drumless versions of a folder")
        batchTask = Task { [weak self] in await self?.runBatch() }
    }

    func pauseBatch(_ p: Bool) {
        batchQueue?.paused = p
        batch?.paused = p
        if !p, batchTask == nil { batchTask = Task { [weak self] in await self?.runBatch() } }
    }

    func stopBatch() {
        batchCancel.store(1)
        batchQueue?.cancel()
        finishBatch()
    }

    private func finishBatch() {
        if let a = batchActivity { ProcessInfo.processInfo.endActivity(a) }
        batchActivity = nil
        batch?.finished = true
        batch?.current = nil
        batchTask = nil
    }

    private func runBatch() async {
        while let q = batchQueue, !q.isFinished, batchCancel.load() == 0 {
            if q.paused { batchTask = nil; return }
            // your own song first: wait while one is being separated
            if mode == .processing {
                batch?.waiting = true
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            batch?.waiting = false
            guard let rel = q.next, let rootID = batchRoot, let root = folders.roots.first(where: { $0.id == rootID }),
                  let model = await requireModel() else { break }
            let url = root.url.appendingPathComponent(rel)
            batch?.current = (rel as NSString).lastPathComponent
            let store = structures, key = AppModel.songKey(LibraryTrack.fileTrack(url: url))
            let flag = batchCancel, fg = foregroundBusy
            // stop this song (it is redone later) if you start separating one yourself
            let busy = { () -> Bool in flag.load() != 0 || fg.load() != 0 }
            let r: Result<Void, Error> = await Task.detached(priority: .utility) {
                Result {
                    _ = try AppModel.prepareTrack(url: url, model: model, metadataBPM: nil, title: url.deletingPathExtension().lastPathComponent,
                                                  structures: store, structureKey: key, cancelled: busy, report: { _, _ in })
                }
            }.value
            switch r {
            case .success: batchQueue?.finish(rel)
            case .failure(let e):
                if (e as? SeparationError) == .cancelled { continue }   // try it again after your song
                batchQueue?.fail(rel, e.localizedDescription)
                batch?.failed.append((rel as NSString).lastPathComponent)
            }
            batch?.done = (batchQueue?.done.count ?? 0) + (batchQueue?.failed.count ?? 0)
        }
        finishBatch()
    }
}
