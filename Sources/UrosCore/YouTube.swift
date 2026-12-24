import Foundation

// YouTube links: a pasted link becomes a library item whose transcript comes from the video's
// captions. Nothing is uploaded: the app only downloads the public caption track (or, on the Mac
// with yt-dlp installed, the audio) and summarizes it on this device like any recording.

/// The YouTube video a library item came from.
public struct VideoSource: Codable, Sendable, Equatable {
    public enum TranscriptOrigin: String, Codable, Sendable {
        /// Captions written by the creator.
        case captions
        /// YouTube's automatic captions.
        case autoCaptions
        /// The audio was downloaded and transcribed on this device.
        case audio
    }

    public struct Chapter: Codable, Sendable, Equatable {
        public var start: TimeInterval
        public var title: String
        public init(start: TimeInterval, title: String) {
            self.start = start
            self.title = title
        }
    }

    public var videoID: String
    public var channel: String?
    public var chapters: [Chapter]?
    /// Where the transcript came from (nil until it is fetched).
    public var origin: TranscriptOrigin?
    /// The caption language code, like "en" or "de".
    public var language: String?

    public init(videoID: String) { self.videoID = videoID }

    public var url: URL { URL(string: "https://www.youtube.com/watch?v=\(videoID)")! }

    /// The video, opened at `seconds`.
    public func url(at seconds: TimeInterval) -> URL {
        let s = max(0, Int(seconds.rounded(.down)))
        return s == 0 ? url : URL(string: "https://www.youtube.com/watch?v=\(videoID)&t=\(s)s")!
    }

    /// "Creator captions", "Automatic captions", "Transcribed on this device".
    public var originDescription: String? {
        switch origin {
        case .captions: return "Creator captions"
        case .autoCaptions: return "YouTube's automatic captions"
        case .audio: return "Transcribed on this device"
        case nil: return nil
        }
    }
}

// MARK: - Links

public enum YouTubeLink {
    static let hosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
        "youtube-nocookie.com", "www.youtube-nocookie.com", "youtu.be", "www.youtu.be",
    ]

    /// The 11-character video ID in a YouTube link, or nil if it isn't a link to one video.
    /// Takes watch, youtu.be, Shorts, live, embed and music links, with or without "https://".
    public static func videoID(from text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if !s.lowercased().hasPrefix("http://"), !s.lowercased().hasPrefix("https://") { s = "https://" + s }
        guard let comps = URLComponents(string: s), let host = comps.host?.lowercased(), hosts.contains(host) else {
            return nil
        }
        let parts = comps.path.split(separator: "/").map(String.init)
        var candidate: String?
        if host.hasSuffix("youtu.be") {
            candidate = parts.first
        } else if parts.first == "watch" || parts.isEmpty {
            candidate = comps.queryItems?.first { $0.name == "v" }?.value
        } else if parts.count >= 2, ["shorts", "live", "embed", "v", "e"].contains(parts[0]) {
            candidate = parts[1]
        }
        guard let id = candidate, isVideoID(id) else { return nil }
        return id
    }

    /// The first YouTube video link in some pasted text (a message, a share sheet's text…).
    public static func firstVideoID(in text: String) -> String? {
        if let id = videoID(from: text) { return id }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        for match in detector?.matches(in: text, range: range) ?? [] {
            if let url = match.url, let id = videoID(from: url.absoluteString) { return id }
        }
        return nil
    }

    static func isVideoID(_ s: String) -> Bool {
        s.count == 11 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

extension LibraryItem {
    /// A new, queued item for a YouTube video. The title is replaced by the video's own.
    public static func youTube(videoID: String) -> LibraryItem {
        var item = LibraryItem(title: "YouTube video", audioFileName: "")
        item.video = VideoSource(videoID: videoID)
        return item
    }
}

// MARK: - Fetching captions

public enum YouTubeError: LocalizedError, Equatable {
    case unavailable(String)
    case noCaptions
    case noCaptionsOnThisDevice
    case downloadFailed(String)
    case unreadable
    /// YouTube listed captions but sent an empty file (its page links need a token the app doesn't have).
    case captionsBlocked

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return "YouTube won't play this video here: \(reason)"
        case .noCaptions:
            return "This video has no captions. Install yt-dlp (brew install yt-dlp) and Uros will "
                + "download the audio and transcribe it on this Mac instead."
        case .noCaptionsOnThisDevice:
            return "This video has no captions, so it can't be summarized on this device. "
                + "Add the same link on a Mac with yt-dlp installed to transcribe its audio."
        case .downloadFailed(let why): return "Couldn't download the video's audio: \(why)"
        case .unreadable:
            return "Couldn't read this video's page. YouTube may have changed how it works; try again later."
        case .captionsBlocked:
            #if os(macOS)
            return "YouTube didn't send this video's captions. Try again later, or install yt-dlp (brew install yt-dlp) "
                + "and Uros will download the audio and transcribe it on this Mac instead."
            #else
            return "YouTube didn't send this video's captions. Try again later, or add the same link on a Mac."
            #endif
        }
    }
}

/// What the video page says about a video.
public struct YouTubeVideo: Sendable, Equatable {
    public struct CaptionTrack: Sendable, Equatable {
        public var baseURL: URL
        public var languageCode: String
        public var name: String
        /// YouTube's automatic speech recognition ("asr").
        public var isAutomatic: Bool
    }

    public var videoID: String
    public var title: String
    public var channel: String?
    public var duration: TimeInterval?
    public var description: String
    public var captionTracks: [CaptionTrack]

    public var chapters: [VideoSource.Chapter] { YouTubeChapters.parse(description) }
}

public enum YouTubeClient {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["Accept-Language": "en-US,en;q=0.9"]
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    /// The video's details and caption tracks.
    public static func video(_ videoID: String) async throws -> YouTubeVideo {
        let html = try await watchPage(videoID)
        let page = playerResponse(inWatchPage: html)
        // The page's own caption links can need a token the app doesn't have. The Android app's
        // player answer has links that work without one, so ask for that first.
        var player: [String: Any]?
        if let key = firstMatch(#""INNERTUBE_API_KEY":\s*"([^"]+)""#, in: html) {
            player = try? await innertubePlayer(videoID, apiKey: key)
        }
        if let player, (player["playabilityStatus"] as? [String: Any])?["status"] as? String == "OK" {
            if let video = parseVideo(videoID, player: player, page: page), !video.captionTracks.isEmpty { return video }
        }
        guard let page else { throw YouTubeError.unreadable }
        try checkPlayable(page)
        guard let video = parseVideo(videoID, player: page, page: page) else { throw YouTubeError.unreadable }
        return video
    }

    /// The timed lines of one caption track.
    public static func captions(_ track: YouTubeVideo.CaptionTrack) async throws -> [CaptionCue] {
        var comps = URLComponents(url: track.baseURL, resolvingAgainstBaseURL: false)
        // Ask for the plain format (srv1); srv3 is parsed too, in case YouTube sends it anyway.
        let items = comps?.queryItems?.filter { $0.name != "fmt" }
        comps?.queryItems = items
        guard let url = comps?.url else { throw YouTubeError.unreadable }
        let (data, _) = try await session.data(from: url)
        if data.isEmpty { throw YouTubeError.captionsBlocked }
        let cues = CaptionParser.parse(data)
        if cues.isEmpty { throw YouTubeError.noCaptions }
        return cues
    }

    static func watchPage(_ videoID: String) async throws -> String {
        let url = URL(string: "https://www.youtube.com/watch?v=\(videoID)&hl=en")!
        var html = try await get(url, cookie: nil)
        // In the EU the first visit lands on a cookie consent form. Answer it the way
        // "Reject all" does and load the page again.
        if html.contains("action=\"https://consent.youtube.com/s\"") {
            let v = firstMatch(#"name="v" value="([^"]+)""#, in: html) ?? "cb"
            html = try await get(url, cookie: "CONSENT=YES+\(v)")
        }
        return html
    }

    static func get(_ url: URL, cookie: String?) async throws -> String {
        var request = URLRequest(url: url)
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 429 {
            throw YouTubeError.unavailable("YouTube is limiting requests from this network. Try again in a while.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func innertubePlayer(_ videoID: String, apiKey: String) async throws -> [String: Any]? {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "ANDROID", "clientVersion": "20.10.38", "hl": "en"]],
            "videoId": videoID,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await session.data(for: request)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// The `ytInitialPlayerResponse` object embedded in a watch page.
    static func playerResponse(inWatchPage html: String) -> [String: Any]? {
        // The page sets it more than once ("= null;" first), so try each until one is an object.
        var from = html.startIndex
        while let marker = html.range(of: "ytInitialPlayerResponse", range: from..<html.endIndex) {
            from = marker.upperBound
            let afterName = html[marker.upperBound...].drop { $0 == " " }
            guard afterName.first == "=",
                  let json = balancedObject(in: afterName.dropFirst().drop { $0 == " " }),
                  let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            else { continue }
            return object
        }
        return nil
    }

    /// The `{…}` that starts `text`, matched brace for brace (braces inside strings don't count).
    static func balancedObject(in text: Substring) -> Substring? {
        guard text.first == "{" else { return nil }
        var depth = 0, inString = false, escaped = false
        for i in text.indices {
            let c = text[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return text[...i] }
            default: break
            }
        }
        return nil
    }

    static func checkPlayable(_ player: [String: Any]) throws {
        guard let status = player["playabilityStatus"] as? [String: Any] else { return }
        let state = status["status"] as? String ?? "OK"
        guard state != "OK" else { return }
        let reason = (status["reason"] as? String) ?? "it isn't available (\(state.lowercased()))."
        throw YouTubeError.unavailable(reason)
    }

    /// Details from `player`, with the page's copy filling in anything missing.
    static func parseVideo(_ videoID: String, player: [String: Any], page: [String: Any]?) -> YouTubeVideo? {
        let details = (player["videoDetails"] as? [String: Any]) ?? (page?["videoDetails"] as? [String: Any]) ?? [:]
        let pageDetails = (page?["videoDetails"] as? [String: Any]) ?? [:]
        func detail(_ key: String) -> String? { (details[key] as? String) ?? (pageDetails[key] as? String) }
        let title = detail("title")
        let tracks = captionTracks(in: player)
        guard title != nil || !tracks.isEmpty else { return nil }
        return YouTubeVideo(
            videoID: videoID,
            title: title ?? "YouTube video",
            channel: detail("author"),
            duration: detail("lengthSeconds").flatMap(Double.init),
            description: detail("shortDescription") ?? "",
            captionTracks: tracks)
    }

    static func captionTracks(in player: [String: Any]) -> [YouTubeVideo.CaptionTrack] {
        let renderer = ((player["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])
        let raw = renderer?["captionTracks"] as? [[String: Any]] ?? []
        return raw.compactMap { t in
            guard let base = t["baseUrl"] as? String,
                  let url = URL(string: base.hasPrefix("/") ? "https://www.youtube.com" + base : base),
                  let code = t["languageCode"] as? String else { return nil }
            let nameObject = t["name"] as? [String: Any]
            let name = (nameObject?["simpleText"] as? String)
                ?? ((nameObject?["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined())
                ?? code
            return .init(baseURL: url, languageCode: code, name: name, isAutomatic: (t["kind"] as? String) == "asr")
        }
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

extension YouTubeVideo {
    /// The track to summarize: creator captions in a language the user reads, then automatic
    /// ones in such a language, then the creator's captions in any language, then anything.
    public func bestTrack(preferredLanguages: [String] = Locale.preferredLanguages) -> CaptionTrack? {
        let preferred = preferredLanguages.map { String($0.prefix(2)).lowercased() }
        func rank(_ t: CaptionTrack) -> Int {
            let lang = String(t.languageCode.prefix(2)).lowercased()
            let languageRank = preferred.firstIndex(of: lang) ?? preferred.count
            // Automatic captions are in the language spoken, so they beat a creator's translation.
            let manual = t.isAutomatic ? 1 : 0
            return languageRank < preferred.count ? languageRank * 2 + manual : 1_000 + manual * 10
        }
        return captionTracks.min { rank($0) < rank($1) }
    }
}

// MARK: - Caption text

/// One timed caption line.
public struct CaptionCue: Sendable, Equatable {
    public var start: TimeInterval
    public var duration: TimeInterval
    public var text: String
    public init(start: TimeInterval, duration: TimeInterval, text: String) {
        self.start = start
        self.duration = duration
        self.text = text
    }
}

/// Reads YouTube's timed-text XML: `<text start="1.2" dur="3.4">` (srv1) or
/// `<p t="1200" d="3400">` with optional `<s>` word pieces (srv3).
public enum CaptionParser {
    public static func parse(_ data: Data) -> [CaptionCue] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.cues
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var cues: [CaptionCue] = []
        private var current: (start: TimeInterval, duration: TimeInterval)?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            switch name {
            case "text":
                current = (Double(attributes["start"] ?? "") ?? 0, Double(attributes["dur"] ?? "") ?? 0)
                text = ""
            case "p":
                current = ((Double(attributes["t"] ?? "") ?? 0) / 1000, (Double(attributes["d"] ?? "") ?? 0) / 1000)
                text = ""
            case "br":
                if current != nil { text += " " }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if current != nil { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard name == "text" || name == "p", let c = current else { return }
            let clean = CaptionText.clean(text)
            if !clean.isEmpty { cues.append(CaptionCue(start: c.start, duration: c.duration, text: clean)) }
            current = nil
        }
    }
}

enum CaptionText {
    /// Caption text with entities decoded (srv1 escapes them twice), line breaks joined and
    /// sound cues like "[Music]" or "♪" dropped.
    static func clean(_ raw: String) -> String {
        var s = decodeEntities(raw).replacingOccurrences(of: "\n", with: " ")
        s = s.replacingOccurrences(of: #"\[[^\]]{1,30}\]"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([A-Za-z ]{1,20}\)"#, with: { m in
            // "(Applause)" and "(laughs)" are sound cues; "(see below)" isn't worth the risk, so only one-word ones go.
            m.split(separator: " ").count == 1 ? " " : m
        })
        s = s.replacingOccurrences(of: "♪", with: " ")
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        return trimmed.allSatisfy { !$0.isLetter && !$0.isNumber } ? "" : trimmed
    }

    static func decodeEntities(_ raw: String) -> String {
        guard raw.contains("&") else { return raw }
        let named = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&nbsp;": " "]
        var out = raw
        // Twice: "&amp;#39;" → "&#39;" → "'".
        for _ in 0..<2 {
            guard out.contains("&") else { break }
            out = out.replacingOccurrences(of: #"&#(x?[0-9A-Fa-f]+);"#, with: { m in
                let body = m.dropFirst(2).dropLast()
                let value = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
                return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? m
            })
            for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
        }
        return out
    }
}

extension String {
    /// `replacingOccurrences` with a regular expression and a function that writes each replacement.
    func replacingOccurrences(of pattern: String, with transform: (String) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return self }
        var out = ""
        var last = startIndex
        for m in re.matches(in: self, range: NSRange(startIndex..., in: self)) {
            guard let r = Range(m.range, in: self) else { continue }
            out += self[last..<r.lowerBound]
            out += transform(String(self[r]))
            last = r.upperBound
        }
        out += self[last...]
        return out
    }
}

public enum CaptionTranscript {
    /// Caption lines joined into sentence-sized segments, so a summary's [mm:ss] points to where
    /// a thought starts. Automatic captions come in fragments of a few words without punctuation,
    /// so a segment also ends at a pause or after about 20 seconds.
    public static func segments(_ cues: [CaptionCue]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var start: TimeInterval = 0, end: TimeInterval = 0
        var text = ""
        func flush() {
            let t = text.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { out.append(TranscriptSegment(start: start, end: max(end, start), text: t)) }
            text = ""
        }
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            if !text.isEmpty, cue.start - end > 2.5 { flush() }
            if text.isEmpty { start = cue.start }
            text += (text.isEmpty ? "" : " ") + cue.text
            end = cue.start + cue.duration
            let endsSentence = cue.text.last.map { ".?!…".contains($0) } ?? false
            if (endsSentence && text.count >= 40) || end - start >= 20 || text.count >= 320 { flush() }
        }
        flush()
        // Automatic captions overlap: a line's duration runs into the next one's start.
        for i in out.indices.dropLast() where out[i].end > out[i + 1].start {
            out[i].end = max(out[i].start, out[i + 1].start)
        }
        return out
    }

    public static func transcript(_ cues: [CaptionCue], duration: TimeInterval?) -> Transcript {
        let segs = segments(cues)
        return Transcript(
            text: segs.map(\.text).joined(separator: " "),
            segments: segs,
            audioDuration: duration ?? segs.last?.end ?? 0,
            processingTime: 0)
    }
}

public enum YouTubeChapters {
    /// Chapters listed in a video's description ("0:00 Intro", "12:40 - Q&A"). YouTube only
    /// treats a list as chapters when it starts at 0:00 and has at least three, so this does too.
    public static func parse(_ description: String) -> [VideoSource.Chapter] {
        let re = try? NSRegularExpression(
            pattern: #"^\s*[\(\[]?((?:\d{1,2}:)?\d{1,2}:\d{2})[\)\]]?\s*[-–—:|]?\s*(.+?)\s*$"#)
        var chapters: [VideoSource.Chapter] = []
        for line in description.components(separatedBy: .newlines) {
            let ns = NSRange(line.startIndex..., in: line)
            guard let m = re?.firstMatch(in: line, range: ns),
                  let tr = Range(m.range(at: 1), in: line), let nr = Range(m.range(at: 2), in: line) else { continue }
            let seconds = line[tr].split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
            if let last = chapters.last, seconds <= last.start { continue }
            chapters.append(.init(start: seconds, title: String(line[nr])))
        }
        guard chapters.count >= 3, chapters.first?.start == 0 else { return [] }
        return chapters
    }
}

// MARK: - Audio download (Mac, with yt-dlp)

#if os(macOS)
/// Downloads a video's audio with yt-dlp, when the user has installed it. Used only for
/// videos without captions. A sandboxed (App Store) build can't run other programs.
public enum YouTubeAudio {
    public static var executable: URL? {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp", "\(home)/.local/bin/yt-dlp", "/opt/local/bin/yt-dlp"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    public static var isAvailable: Bool { executable != nil }

    /// Saves the audio (an .m4a AVFoundation can read) to `destination`.
    public static func download(_ videoID: String, to destination: URL) async throws {
        guard let exe = executable else { throw YouTubeError.noCaptions }
        let process = Process()
        process.executableURL = exe
        process.arguments = [
            "--no-playlist", "--no-progress", "--quiet", "--no-warnings",
            "-f", "140/bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]",
            "-o", destination.path,
            "https://www.youtube.com/watch?v=\(videoID)",
        ]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        process.environment = env
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { p in
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    if p.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else if p.terminationStatus == 0, FileManager.default.fileExists(atPath: destination.path) {
                        continuation.resume()
                    } else {
                        let line = message.split(separator: "\n").last.map(String.init) ?? "yt-dlp stopped (\(p.terminationStatus))."
                        continuation.resume(throwing: YouTubeError.downloadFailed(
                            line.replacingOccurrences(of: "ERROR: ", with: "")))
                    }
                }
                // Cancelled before it started: don't start it. (terminate() on a process that
                // never launched raises an exception.)
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
#endif
