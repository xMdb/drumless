import Foundation

/// Looking a song's BPM up in Deezer's public catalogue (no account or key needed): search by
/// artist and title, keep results whose title, artist and length match, and read the `bpm` field of
/// the track. Spotify's audio-features endpoint is closed to new apps and Apple Music's API has no
/// tempo, which is why Deezer is used. The result is only a hint: the live tracker still has to
/// hear the beats agree with it before the click uses it.
public enum DeezerTempo {
    public struct Candidate: Equatable {
        public var id: Int
        public var exactTitle: Bool
        public var durationError: Double
    }

    /// Lowercased letters and digits only, without bracketed parts, " - Remastered …" style
    /// suffixes and "feat." credits.
    public static func normalizedTitle(_ s: String) -> String {
        var t = s.lowercased()
        t = removeBracketed(t)
        if let r = t.range(of: " - ") { t = String(t[..<r.lowerBound]) }
        for marker in [" feat.", " feat ", " ft.", " ft ", " featuring "] {
            if let r = t.range(of: marker) { t = String(t[..<r.lowerBound]) }
        }
        return alnum(t)
    }

    /// The first credited artist, normalized.
    public static func normalizedArtist(_ s: String) -> String {
        var t = " " + s.lowercased() + " "
        for sep in [" feat.", " feat ", " ft.", " ft ", " featuring ", " & ", ", ", " x ", " and ", " with ", ";"] {
            if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) }
        }
        return alnum(t)
    }

    /// Title without bracketed parts, for the search query.
    public static func searchTitle(_ s: String) -> String {
        let t = removeBracketed(s)
        let parts = t.components(separatedBy: " - ")
        return (parts.first ?? t).trimmingCharacters(in: .whitespaces)
    }

    public static func searchURL(title: String, artist: String, strict: Bool = true) -> URL? {
        let clean = { (s: String) in s.replacingOccurrences(of: "\"", with: " ") }
        let q = strict
            ? "artist:\"\(clean(artist))\" track:\"\(clean(searchTitle(title)))\""
            : "\(clean(artist)) \(clean(searchTitle(title)))"
        var c = URLComponents(string: "https://api.deezer.com/search")
        c?.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "limit", value: "15")]
        return c?.url
    }

    public static func trackURL(id: Int) -> URL? { URL(string: "https://api.deezer.com/track/\(id)") }

    /// Matching tracks of a search response, best first.
    public static func candidates(searchJSON: Data, title: String, artist: String, duration: Double) -> [Candidate] {
        guard let root = try? JSONSerialization.jsonObject(with: searchJSON) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else { return [] }
        let wantTitle = normalizedTitle(title)
        let wantArtist = normalizedArtist(artist)
        guard !wantTitle.isEmpty else { return [] }
        var out: [Candidate] = []
        for item in items {
            guard let id = (item["id"] as? NSNumber)?.intValue else { continue }
            let names = [item["title"] as? String, item["title_short"] as? String].compactMap { $0 }.map(normalizedTitle)
            let exact = names.contains(wantTitle)
            let close = exact || names.contains { n in
                n.count >= 4 && wantTitle.count >= 4 && (n.hasPrefix(wantTitle) || wantTitle.hasPrefix(n))
            }
            guard close else { continue }
            if !wantArtist.isEmpty {
                let a = normalizedArtist(((item["artist"] as? [String: Any])?["name"] as? String) ?? "")
                guard !a.isEmpty, a == wantArtist || a.contains(wantArtist) || wantArtist.contains(a) else { continue }
            }
            var err = 0.0
            if duration > 0, let d = (item["duration"] as? NSNumber)?.doubleValue, d > 0 {
                err = abs(d - duration)
                guard err <= 4 else { continue }
            }
            out.append(Candidate(id: id, exactTitle: exact, durationError: err))
        }
        return out.sorted { a, b in
            if a.exactTitle != b.exactTitle { return a.exactTitle }
            return a.durationError < b.durationError
        }
    }

    /// The tempo of a track response (nil when Deezer has none).
    public static func bpm(trackJSON: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: trackJSON) as? [String: Any],
              let b = (root["bpm"] as? NSNumber)?.doubleValue, b >= 40, b <= 260 else { return nil }
        return b
    }

    private static func removeBracketed(_ s: String) -> String {
        var out = "", depth = 0
        for ch in s {
            if ch == "(" || ch == "[" { depth += 1; continue }
            if ch == ")" || ch == "]" { depth = max(0, depth - 1); continue }
            if depth == 0 { out.append(ch) }
        }
        return out
    }

    private static func alnum(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}
