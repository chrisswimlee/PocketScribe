import XCTest
@testable import UrosCore

/// Talks to YouTube, so it only runs when asked:
///   UROS_LIVE_YOUTUBE=1 swift test --filter YouTubeLiveTests
final class YouTubeLiveTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UROS_LIVE_YOUTUBE"] == "1",
                          "Set UROS_LIVE_YOUTUBE=1 to fetch real captions")
    }

    func testFetchesCaptionsForPublicVideos() async throws {
        // Long-standing public videos with captions.
        for id in ["dQw4w9WgXcQ", "jNQXAC9IVRw"] {
            let video = try await YouTubeClient.video(id)
            print("[\(id)] \(video.title) · \(video.channel ?? "?") · \(video.duration ?? 0)s")
            print("  tracks:", video.captionTracks.map { "\($0.languageCode)\($0.isAutomatic ? " (auto)" : "")" })
            let track = try XCTUnwrap(video.bestTrack(preferredLanguages: ["en"]), "\(id) has no caption tracks")
            let cues = try await YouTubeClient.captions(track)
            let transcript = CaptionTranscript.transcript(cues, duration: video.duration)
            print("  \(cues.count) cues → \(transcript.segments.count) segments")
            for seg in transcript.segments.prefix(4) { print("  [\(formatTimestamp(seg.start))] \(seg.text)") }
            XCTAssertFalse(transcript.text.isEmpty)
        }
    }

    /// Which of the two routes works today. In December 2026 the page's caption links came back
    /// empty (they need a token), and only the Android player answer's links worked.
    func testReportsWhichRouteWorks() async throws {
        let id = "jNQXAC9IVRw"
        let html = try await YouTubeClient.watchPage(id)
        let page = try XCTUnwrap(YouTubeClient.playerResponse(inWatchPage: html), "no player response in the page")
        for (route, player) in [("page", page)] + [("android", await android(id, html: html))].compactMap({ r in r.1.map { (r.0, $0) } }) {
            let tracks = YouTubeClient.captionTracks(in: player)
            var result = "no tracks"
            if let first = tracks.first {
                do { result = "\(try await YouTubeClient.captions(first).count) cues" } catch { result = "\(error)" }
            }
            print("  route \(route): \(tracks.count) tracks, first track → \(result)")
        }
    }

    private func android(_ id: String, html: String) async -> [String: Any]? {
        guard let key = YouTubeClient.firstMatch(#""INNERTUBE_API_KEY":\s*"([^"]+)""#, in: html) else { return nil }
        return try? await YouTubeClient.innertubePlayer(id, apiKey: key)
    }

    /// Link → captions → summary through the same worker the apps use, with the default engine.
    @MainActor
    func testALinkBecomesASummary() async throws {
        var item = LibraryItem.youTube(videoID: "jNQXAC9IVRw")
        var stoppedWith: String?
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        await LibraryWorker.run(
            id: item.id, transcriber: Transcriber(), asrModel: .multilingual, labelSpeakers: false,
            engineSettings: EngineSettings(), suggestTitles: true, audioDirectory: dir,
            callbacks: .init(
                progress: { _, text in print("  …", text) },
                update: { $0(&item) },
                current: { item },
                stopped: { stoppedWith = $0 }))
        XCTAssertNil(stoppedWith)
        print("  title:", item.title, "· channel:", item.video?.channel ?? "?", "· from:", item.video?.originDescription ?? "?")
        print(item.summary ?? "(no summary)")
        XCTAssertEqual(item.status, .ready)
        XCTAssertNotEqual(item.title, "YouTube video")
        XCTAssertFalse((item.summary ?? "").isEmpty)
    }
}
