import DrumlessCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Online BPM lookup (Deezer's public API). Sends only the song's title and artist.
enum TempoLookup {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3
        c.timeoutIntervalForResource = 5
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpAdditionalHeaders = ["Accept": "application/json"]
        return URLSession(configuration: c)
    }()

    static func bpm(title: String, artist: String, duration: Double) async -> Double? {
        guard !title.isEmpty else { return nil }
        for strict in [true, false] {
            guard let url = DeezerTempo.searchURL(title: title, artist: artist, strict: strict),
                  let data = await fetch(url) else { continue }
            let found = DeezerTempo.candidates(searchJSON: data, title: title, artist: artist, duration: duration)
            if found.isEmpty { continue }
            for c in found.prefix(3) {
                if Task.isCancelled { return nil }
                if let u = DeezerTempo.trackURL(id: c.id), let d = await fetch(u), let b = DeezerTempo.bpm(trackJSON: d) {
                    return b
                }
            }
            return nil   // the song is there, but without a tempo
        }
        return nil
    }

    private static func fetch(_ url: URL) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            let task = session.dataTask(with: url) { data, response, error in
                guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200 else { c.resume(returning: nil); return }
                c.resume(returning: data)
            }
            task.resume()
        }
    }
}
