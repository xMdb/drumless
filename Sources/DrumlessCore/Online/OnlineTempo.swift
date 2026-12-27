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

    /// The recording's ISRC (lets ReccoBeats find exactly the same recording).
    public static func isrc(trackJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: trackJSON) as? [String: Any],
              let i = root["isrc"] as? String, SongMatch.isISRC(i) else { return nil }
        return i.uppercased()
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


/// Title / artist / length matching shared by the tempo databases.
public enum SongMatch {
    public static func isISRC(_ s: String) -> Bool {
        let u = Array(s.uppercased().unicodeScalars)
        guard u.count == 12 else { return false }
        let letters = CharacterSet.uppercaseLetters, alnum = CharacterSet.alphanumerics, digits = CharacterSet.decimalDigits
        return u[0..<2].allSatisfy { letters.contains($0) } && u[2..<5].allSatisfy { alnum.contains($0) } && u[5..<12].allSatisfy { digits.contains($0) }
    }

    /// Same song? Titles equal after normalisation (or one a prefix of the other, ≥ 4 letters),
    /// first artists overlapping, lengths within 4 s when both are known.
    public static func matches(title: String, artist: String, duration: Double,
                               candidateTitle: String, candidateArtists: [String], candidateDuration: Double?) -> (ok: Bool, exact: Bool, error: Double) {
        let want = DeezerTempo.normalizedTitle(title), got = DeezerTempo.normalizedTitle(candidateTitle)
        guard !want.isEmpty, !got.isEmpty else { return (false, false, 0) }
        let exact = want == got
        guard exact || (want.count >= 4 && got.count >= 4 && (want.hasPrefix(got) || got.hasPrefix(want))) else { return (false, false, 0) }
        let wa = DeezerTempo.normalizedArtist(artist)
        if !wa.isEmpty {
            let ok = candidateArtists.map(DeezerTempo.normalizedArtist).contains { a in !a.isEmpty && (a == wa || a.contains(wa) || wa.contains(a)) }
            guard ok else { return (false, false, 0) }
        }
        var err = 0.0
        if duration > 0, let d = candidateDuration, d > 0 {
            err = abs(d - duration)
            guard err <= 4 else { return (false, false, 0) }
        }
        return (true, exact, err)
    }

    static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

/// ReccoBeats (free, no key): Spotify-style audio features, tempo included. A recording is found
/// by its ISRC (from Deezer) or by a title search filtered by artist.
public enum ReccoBeatsTempo {
    static let base = "https://api.reccobeats.com/v1"

    public static func searchURL(title: String, artist: String) -> URL? {
        let t = DeezerTempo.searchTitle(title)
        guard t.count >= 3 else { return nil }
        var q = "\(base)/track/search?searchText=\(SongMatch.encode(t))&size=10"
        if !artist.isEmpty { q += "&artist=\(SongMatch.encode(artist))" }
        return URL(string: q)
    }

    public static func tracksURL(ids: [String]) -> URL? {
        let clean = ids.filter { !$0.isEmpty && $0.count <= 64 && $0.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" } }.prefix(40)
        guard !clean.isEmpty else { return nil }
        return URL(string: "\(base)/track?" + clean.map { "ids=\($0)" }.joined(separator: "&"))
    }

    public static func featuresURL(ids: [String]) -> URL? {
        let clean = ids.filter { !$0.isEmpty && $0.count <= 64 && $0.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" } }.prefix(40)
        guard !clean.isEmpty else { return nil }
        return URL(string: "\(base)/audio-features?" + clean.map { "ids=\($0)" }.joined(separator: "&"))
    }

    /// Matching ReccoBeats track ids of a search or track response, best first.
    public static func matchingIDs(json: Data, title: String, artist: String, duration: Double) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let items = root["content"] as? [[String: Any]] else { return [] }
        var found: [(id: String, exact: Bool, err: Double)] = []
        for it in items {
            guard let id = it["id"] as? String, let t = it["trackTitle"] as? String else { continue }
            let artists = (it["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            let dur = SongMatch.number(it["durationMs"]).map { $0 / 1000 }
            let m = SongMatch.matches(title: title, artist: artist, duration: duration, candidateTitle: t, candidateArtists: artists, candidateDuration: dur)
            if m.ok { found.append((id, m.exact, m.error)) }
        }
        return found.sorted { $0.exact != $1.exact ? $0.exact : $0.err < $1.err }.map(\.id)
    }

    /// Tempo of the first track in an audio-features response that has one.
    public static func tempo(featuresJSON: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: featuresJSON) as? [String: Any],
              let items = root["content"] as? [[String: Any]] else { return nil }
        for it in items { if let t = SongMatch.number(it["tempo"]), t >= 40, t <= 260 { return t } }
        return nil
    }
}

/// GetSongBPM (free with an API key you request at getsongbpm.com; their terms ask for a link
/// back, which Drumless shows next to the key).
public enum GetSongBPMTempo {
    public static func searchURL(title: String, artist: String) -> URL? {
        let t = DeezerTempo.searchTitle(title)
        guard !t.isEmpty else { return nil }
        let lookup = artist.isEmpty ? "song:\(t)" : "song:\(t) artist:\(artist)"
        return URL(string: "https://api.getsong.co/search/?type=\(artist.isEmpty ? "song" : "both")&lookup=\(SongMatch.encode(lookup))&limit=10")
    }

    public static func tempo(json: Data, title: String, artist: String) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let items = root["search"] as? [[String: Any]] else { return nil }   // {"search": {"error": …}} when nothing is found
        var best: (t: Double, exact: Bool)? = nil
        for it in items {
            guard let name = it["title"] as? String, let t = SongMatch.number(it["tempo"]), t >= 40, t <= 260 else { continue }
            var artists: [String] = []
            if let a = it["artist"] as? [String: Any], let n = a["name"] as? String { artists = [n] }
            if let a = it["artist"] as? [[String: Any]] { artists = a.compactMap { $0["name"] as? String } }
            let m = SongMatch.matches(title: title, artist: artist, duration: 0, candidateTitle: name, candidateArtists: artists, candidateDuration: nil)
            if m.ok && (best == nil || (m.exact && !best!.exact)) { best = (t, m.exact) }
        }
        return best?.t
    }
}

/// Several databases' answers combined. Values that are the same tempo, a half or a double of it
/// (±2 %), agree; the largest agreeing group wins, and its value is the most precise of its members
/// at the level most of them report.
public struct TempoConsensus: Equatable, Sendable {
    public var bpm: Double
    public var sources: [String]
    /// At least two independent sources agree.
    public var confirmed: Bool

    public static func combine(_ answers: [(source: String, bpm: Double)]) -> TempoConsensus? {
        let a = answers.filter { $0.bpm >= 40 && $0.bpm <= 260 }
        guard !a.isEmpty else { return nil }
        func same(_ x: Double, _ y: Double) -> Bool { [0.5, 1, 2].contains { abs(x / y / $0 - 1) < 0.02 } }
        var bestGroup: [(source: String, bpm: Double)] = []
        for x in a {
            let g = a.filter { same($0.bpm, x.bpm) }
            if g.count > bestGroup.count { bestGroup = g }   // ties: the earlier (higher-priority) source wins
        }
        // the level most of them report (ties: the first)
        var levelOf = bestGroup[0].bpm
        var bestVotes = 0
        for x in bestGroup {
            let v = bestGroup.filter { abs($0.bpm / x.bpm - 1) < 0.02 }.count
            if v > bestVotes { bestVotes = v; levelOf = x.bpm }
        }
        let atLevel = bestGroup.filter { abs($0.bpm / levelOf - 1) < 0.02 }
        // whole numbers are often rounded: prefer values with decimals
        let precise = atLevel.filter { abs($0.bpm - $0.bpm.rounded()) > 1e-6 }
        let pool = precise.isEmpty ? atLevel : precise
        let value = pool.map(\.bpm).reduce(0, +) / Double(pool.count)
        let distinct = Set(bestGroup.map(\.source))
        return TempoConsensus(bpm: value, sources: bestGroup.map(\.source), confirmed: distinct.count >= 2)
    }
}
