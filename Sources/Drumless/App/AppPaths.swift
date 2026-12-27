import Foundation

/// Where Drumless keeps its files. Everything lives in the user's own Library, created on first
/// use: settings data in Application Support/Drumless, rebuildable data in Caches/Drumless.
enum AppPaths {
    /// ~/Library/Application Support/Drumless (or a subfolder of it).
    static func support(_ sub: String? = nil) -> URL {
        folder(.applicationSupportDirectory, sub)
    }

    /// ~/Library/Caches/Drumless (or a subfolder of it). The system may empty it.
    static func caches(_ sub: String? = nil) -> URL {
        folder(.cachesDirectory, sub)
    }

    private static func folder(_ kind: FileManager.SearchPathDirectory, _ sub: String?) -> URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: kind, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        var d = base.appendingPathComponent("Drumless", isDirectory: true)
        if let s = sub { d = d.appendingPathComponent(s, isDirectory: true) }
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}
