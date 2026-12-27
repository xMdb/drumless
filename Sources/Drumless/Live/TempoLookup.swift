import DrumlessCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

/// Which online tempo databases to ask (Settings › Song tempos).
struct TempoSources: Codable, Equatable {
    var deezer = true
    var reccoBeats = true
    var getSongBPM = false
}

/// Online BPM lookup. Sends only the song's title and artist (and, to ReccoBeats, the ISRC that
/// Deezer returns) over HTTPS; nothing about you or your library.
enum TempoLookup {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        c.timeoutIntervalForResource = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.httpAdditionalHeaders = ["Accept": "application/json", "User-Agent": "Drumless/1.0 (macOS)"]
        return URLSession(configuration: c)
    }()
    /// Answers larger than this aren't tempo data: ignored.
    private static let maxResponseBytes = 2 * 1024 * 1024

    static func lookup(title: String, artist: String, duration: Double, sources: TempoSources, getSongBPMKey: String?) async -> SongTempoStore.Online {
        guard !title.isEmpty else { return .init(bpm: nil, sources: [], confirmed: false) }
        async let dz: (bpm: Double?, isrc: String?) = sources.deezer ? deezer(title: title, artist: artist, duration: duration) : (nil, nil)
        async let rb: Double? = sources.reccoBeats ? reccoBeatsSearch(title: title, artist: artist, duration: duration) : nil
        async let gsb: Double? = (sources.getSongBPM && !(getSongBPMKey ?? "").isEmpty)
            ? getSongBPM(title: title, artist: artist, key: getSongBPMKey!) : nil
        let d = await dz
        var r = await rb
        let g = await gsb
        if r == nil, sources.reccoBeats, let isrc = d.isrc {
            r = await reccoBeatsISRC(isrc, title: title, artist: artist, duration: duration)
        }
        // order = priority for ties: analysed float tempos first
        var answers: [(source: String, bpm: Double)] = []
        if let x = r { answers.append(("ReccoBeats", x)) }
        if let x = d.bpm { answers.append(("Deezer", x)) }
        if let x = g { answers.append(("GetSongBPM", x)) }
        guard let c = TempoConsensus.combine(answers) else { return .init(bpm: nil, sources: [], confirmed: false) }
        return .init(bpm: c.bpm, sources: c.sources, confirmed: c.confirmed)
    }

    // MARK: sources

    private static func deezer(title: String, artist: String, duration: Double) async -> (bpm: Double?, isrc: String?) {
        for strict in [true, false] {
            guard let url = DeezerTempo.searchURL(title: title, artist: artist, strict: strict),
                  let data = await fetch(url) else { continue }
            let found = DeezerTempo.candidates(searchJSON: data, title: title, artist: artist, duration: duration)
            if found.isEmpty { continue }
            var isrc: String? = nil
            for c in found.prefix(3) {
                if Task.isCancelled { return (nil, isrc) }
                guard let u = DeezerTempo.trackURL(id: c.id), let d = await fetch(u) else { continue }
                if isrc == nil { isrc = DeezerTempo.isrc(trackJSON: d) }
                if let b = DeezerTempo.bpm(trackJSON: d) { return (b, isrc ?? DeezerTempo.isrc(trackJSON: d)) }
            }
            return (nil, isrc)   // the song is there, but without a tempo
        }
        return (nil, nil)
    }

    private static func reccoBeatsSearch(title: String, artist: String, duration: Double) async -> Double? {
        guard let url = ReccoBeatsTempo.searchURL(title: title, artist: artist), let data = await fetch(url) else { return nil }
        let ids = ReccoBeatsTempo.matchingIDs(json: data, title: title, artist: artist, duration: duration)
        return await reccoBeatsFeatures(ids)
    }

    private static func reccoBeatsISRC(_ isrc: String, title: String, artist: String, duration: Double) async -> Double? {
        guard let url = ReccoBeatsTempo.tracksURL(ids: [isrc]), let data = await fetch(url) else { return nil }
        var ids = ReccoBeatsTempo.matchingIDs(json: data, title: title, artist: artist, duration: duration)
        if ids.isEmpty {
            // the ISRC itself identifies the recording: accept its tracks even if the title differs
            ids = ReccoBeatsTempo.matchingIDs(json: data, title: title, artist: "", duration: 0)
        }
        return await reccoBeatsFeatures(ids)
    }

    private static func reccoBeatsFeatures(_ ids: [String]) async -> Double? {
        guard !ids.isEmpty, let u = ReccoBeatsTempo.featuresURL(ids: Array(ids.prefix(3))), let d = await fetch(u) else { return nil }
        return ReccoBeatsTempo.tempo(featuresJSON: d)
    }

    private static func getSongBPM(title: String, artist: String, key: String) async -> Double? {
        guard let url = GetSongBPMTempo.searchURL(title: title, artist: artist),
              let data = await fetch(url, headers: ["X-API-KEY": key]) else { return nil }
        return GetSongBPMTempo.tempo(json: data, title: title, artist: artist)
    }

    // MARK: transport

    private static func fetch(_ url: URL, headers: [String: String] = [:]) async -> Data? {
        guard url.scheme == "https" else { return nil }
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            let task = session.dataTask(with: req) { data, response, error in
                guard error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let d = data, d.count <= maxResponseBytes else { c.resume(returning: nil); return }
                c.resume(returning: d)
            }
            task.resume()
        }
    }
}

/// The GetSongBPM API key lives in your login keychain, not in the preferences file.
enum TempoAPIKeys {
    private static let service = "app.drumless.Drumless.tempo"
    private static let account = "getsongbpm"

    static func getSongBPM() -> String? {
        #if canImport(Security)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
        #else
        return nil
        #endif
    }

    static func setGetSongBPM(_ key: String?) {
        #if canImport(Security)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        let k = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, k.count <= 200, let d = k.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        SecItemAdd(add as CFDictionary, nil)
        #endif
    }
}
