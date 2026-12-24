import XCTest
@testable import UrosCore

final class YouTubeTests: XCTestCase {

    // MARK: Links

    func testEveryCommonLinkShapeGivesTheVideoID() {
        let id = "dQw4w9WgXcQ"
        for link in [
            "https://www.youtube.com/watch?v=\(id)",
            "https://youtube.com/watch?v=\(id)&t=42s&list=PL123",
            "https://m.youtube.com/watch?feature=share&v=\(id)",
            "https://music.youtube.com/watch?v=\(id)",
            "https://youtu.be/\(id)",
            "https://youtu.be/\(id)?si=abcDEF123&t=10",
            "https://www.youtube.com/shorts/\(id)",
            "https://www.youtube.com/live/\(id)?feature=shared",
            "https://www.youtube.com/embed/\(id)",
            "https://www.youtube-nocookie.com/embed/\(id)",
            "youtube.com/watch?v=\(id)",
            "  youtu.be/\(id)\n",
        ] {
            XCTAssertEqual(YouTubeLink.videoID(from: link), id, link)
        }
    }

    func testLinksThatArentOneVideoAreRefused() {
        for text in [
            "", "hello", "https://vimeo.com/123456",
            "https://www.youtube.com/@somechannel",
            "https://www.youtube.com/playlist?list=PL123",
            "https://www.youtube.com/watch?v=short",
            "https://notyoutube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com.evil.example/watch?v=dQw4w9WgXcQ",
        ] {
            XCTAssertNil(YouTubeLink.videoID(from: text), text)
        }
    }

    func testFindsALinkInsideSharedText() {
        let text = "Watch this, it's great: https://youtu.be/dQw4w9WgXcQ?si=x (via the YouTube app)"
        XCTAssertEqual(YouTubeLink.firstVideoID(in: text), "dQw4w9WgXcQ")
        XCTAssertNil(YouTubeLink.firstVideoID(in: "no links here"))
    }

    func testTimestampLinksOpenTheVideoAtThatSecond() {
        let v = VideoSource(videoID: "dQw4w9WgXcQ")
        XCTAssertEqual(v.url(at: 760.9).absoluteString, "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=760s")
        XCTAssertEqual(v.url(at: 0), v.url)
    }

    // MARK: Library item

    func testAVideoItemIsNeitherATypedNoteNorPlayableUntilItHasAudio() {
        var item = LibraryItem.youTube(videoID: "dQw4w9WgXcQ")
        XCTAssertFalse(item.isWritten, "a video can be retried and isn't edited like a typed note")
        XCTAssertFalse(item.hasAudio)
        XCTAssertFalse(item.isDocument)
        XCTAssertEqual(item.itemKind, .video)
        XCTAssertEqual(item.status, .queued)
        item.audioFileName = "x.m4a"
        XCTAssertTrue(item.hasAudio, "after the yt-dlp download the audio plays")
        XCTAssertTrue(LibraryItem(title: "t", audioFileName: "").isWritten)
    }

    func testItemsSavedBeforeVideosStillLoad() throws {
        let old = LibraryItem(title: "Old", audioFileName: "a.m4a")
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json.removeValue(forKey: "video")
        let decoded = try JSONDecoder().decode(LibraryItem.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.video)

        var video = LibraryItem.youTube(videoID: "dQw4w9WgXcQ")
        video.video?.chapters = [.init(start: 0, title: "Intro")]
        video.video?.origin = .autoCaptions
        let round = try JSONDecoder().decode(LibraryItem.self, from: JSONEncoder().encode(video))
        XCTAssertEqual(round.video, video.video)
    }

    // MARK: Captions

    func testReadsPlainCaptionsAndDecodesDoubleEscapedText() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?><transcript>\
        <text start="0.5" dur="2.1">[Music]</text>\
        <text start="2.6" dur="3">we&amp;#39;re no strangers\nto love</text>\
        <text start="5.6" dur="2">you know the rules &amp;amp; so do I</text>\
        </transcript>
        """
        let cues = CaptionParser.parse(Data(xml.utf8))
        XCTAssertEqual(cues.map(\.text), ["we're no strangers to love", "you know the rules & so do I"])
        XCTAssertEqual(cues.first?.start, 2.6)
        XCTAssertEqual(cues.first?.duration, 3)
    }

    func testReadsTimedTextFormat3WithWordPieces() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?><timedtext format="3"><body>\
        <p t="1200" d="2400"><s>hello</s><s t="400"> everyone</s></p>\
        <p t="3600" d="1000" a="1"></p>\
        <p t="4000" d="2000">(Applause)</p>\
        <p t="6000" d="2000">thanks for coming</p>\
        </body></timedtext>
        """
        let cues = CaptionParser.parse(Data(xml.utf8))
        XCTAssertEqual(cues.map(\.text), ["hello everyone", "thanks for coming"])
        XCTAssertEqual(cues.first?.start ?? 0, 1.2, accuracy: 0.001)
        XCTAssertEqual(cues.last?.duration ?? 0, 2, accuracy: 0.001)
    }

    func testAutomaticCaptionFragmentsBecomeSentenceSizedSegments() {
        // Automatic captions: a few words at a time, overlapping, no punctuation.
        var cues: [CaptionCue] = []
        for i in 0..<20 { cues.append(CaptionCue(start: Double(i) * 2, duration: 3, text: "word\(i) more words")) }
        // A long pause starts a new segment.
        cues.append(CaptionCue(start: 60, duration: 2, text: "after the break."))
        let segs = CaptionTranscript.segments(cues)
        XCTAssertGreaterThan(segs.count, 1)
        XCTAssertTrue(segs.allSatisfy { $0.end - $0.start <= 22 }, "no segment runs much past 20 seconds")
        XCTAssertEqual(segs.last?.text, "after the break.")
        XCTAssertEqual(segs.last?.start, 60)
        for (a, b) in zip(segs, segs.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start, "overlaps are trimmed") }

        let t = CaptionTranscript.transcript(cues, duration: 75)
        XCTAssertEqual(t.audioDuration, 75)
        XCTAssertTrue(t.text.hasPrefix("word0 more words word1"))
    }

    func testPunctuatedCaptionsBreakAtSentenceEnds() {
        let cues = [
            CaptionCue(start: 0, duration: 3, text: "Today we're looking at how batteries age."),
            CaptionCue(start: 3, duration: 3, text: "First, the chemistry behind it."),
            CaptionCue(start: 6, duration: 3, text: "Then what you can do."),
        ]
        let segs = CaptionTranscript.segments(cues)
        XCTAssertEqual(segs.first?.text, "Today we're looking at how batteries age.")
        XCTAssertEqual(segs.count, 2, "a sentence under 40 characters joins the next")
    }

    // MARK: Video page

    func testFindsThePlayerResponseInAWatchPage() {
        let html = """
        <script>var ytInitialPlayerResponse = null;</script><script>var ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"},\
        "videoDetails":{"videoId":"dQw4w9WgXcQ","title":"A {curly} \\"title\\"","author":"Some Channel",\
        "lengthSeconds":"212","shortDescription":"0:00 Intro\\n1:05 Chorus\\n2:30 Outro"},\
        "captions":{"playerCaptionsTracklistRenderer":{"captionTracks":[\
        {"baseUrl":"https://www.youtube.com/api/timedtext?v=dQw4w9WgXcQ&lang=en&fmt=srv3","name":{"simpleText":"English"},"languageCode":"en"},\
        {"baseUrl":"https://www.youtube.com/api/timedtext?v=dQw4w9WgXcQ&lang=en&kind=asr","name":{"runs":[{"text":"English (auto-generated)"}]},"languageCode":"en","kind":"asr"}\
        ]}}};var meta = {};</script>
        """
        guard let player = YouTubeClient.playerResponse(inWatchPage: html) else { return XCTFail("not found") }
        XCTAssertNoThrow(try YouTubeClient.checkPlayable(player))
        let video = YouTubeClient.parseVideo("dQw4w9WgXcQ", player: player, page: player)
        XCTAssertEqual(video?.title, "A {curly} \"title\"")
        XCTAssertEqual(video?.channel, "Some Channel")
        XCTAssertEqual(video?.duration, 212)
        XCTAssertEqual(video?.captionTracks.count, 2)
        XCTAssertEqual(video?.captionTracks.last?.name, "English (auto-generated)")
        XCTAssertEqual(video?.captionTracks.last?.isAutomatic, true)
        XCTAssertEqual(video?.chapters.map(\.title), ["Intro", "Chorus", "Outro"])
        XCTAssertEqual(video?.chapters.map(\.start), [0, 65, 150])
    }

    func testAnUnplayableVideoSaysWhy() {
        let player: [String: Any] = ["playabilityStatus": ["status": "ERROR", "reason": "This video is private"]]
        XCTAssertThrowsError(try YouTubeClient.checkPlayable(player)) { error in
            XCTAssertEqual(error as? YouTubeError, .unavailable("This video is private"))
        }
    }

    func testPicksCaptionsInALanguageTheUserReads() {
        func track(_ lang: String, auto: Bool) -> YouTubeVideo.CaptionTrack {
            .init(baseURL: URL(string: "https://example.com/\(lang)\(auto)")!, languageCode: lang, name: lang, isAutomatic: auto)
        }
        let video = YouTubeVideo(
            videoID: "x", title: "t", channel: nil, duration: nil, description: "",
            captionTracks: [track("de", auto: false), track("en", auto: true), track("en-GB", auto: false), track("fr", auto: false)])
        XCTAssertEqual(video.bestTrack(preferredLanguages: ["en-US"])?.languageCode, "en-GB", "creator captions first")
        XCTAssertEqual(video.bestTrack(preferredLanguages: ["fr-FR", "en"])?.languageCode, "fr")
        XCTAssertEqual(video.bestTrack(preferredLanguages: ["ja"])?.languageCode, "de", "else the creator's own captions")

        let autoOnly = YouTubeVideo(
            videoID: "x", title: "t", channel: nil, duration: nil, description: "",
            captionTracks: [track("es", auto: true)])
        XCTAssertEqual(autoOnly.bestTrack(preferredLanguages: ["en"])?.languageCode, "es")
        XCTAssertNil(YouTubeVideo(videoID: "x", title: "t", channel: nil, duration: nil, description: "", captionTracks: []).bestTrack())
    }

    func testChaptersNeedToStartAtZeroAndHaveAtLeastThree() {
        XCTAssertEqual(YouTubeChapters.parse("0:00 Intro\n5:00 - Middle\n1:02:03 End").map(\.start), [0, 300, 3723])
        XCTAssertTrue(YouTubeChapters.parse("0:00 Intro\n5:00 End").isEmpty)
        XCTAssertTrue(YouTubeChapters.parse("1:00 A\n2:00 B\n3:00 C").isEmpty)
        XCTAssertEqual(YouTubeChapters.parse("Links below\n(00:00) Start\n[02:10] Setup\n04:45 | Results\nThanks!").map(\.title),
                       ["Start", "Setup", "Results"])
    }

    // MARK: Prompt

    func testTheSummaryIsToldWhatTheVideoIs() {
        var v = VideoSource(videoID: "x")
        v.channel = "Science Channel"
        v.chapters = [.init(start: 0, title: "Intro"), .init(start: 95, title: "How it works")]
        v.origin = .autoCaptions
        let context = RecordingContext(source: RecordingContext.describing(v, title: "Why batteries age"))
        let section = context.promptSection
        XCTAssertTrue(section.contains("\"Why batteries age\" by Science Channel"))
        XCTAssertTrue(section.contains("[01:35] How it works"))
        XCTAssertTrue(section.contains("no speaker labels"))
        XCTAssertTrue(Summarizer.finalPrompt("[00:00] hi", isNotes: false, context: context).contains("Why batteries age"))
        XCTAssertTrue(Summarizer.finalPrompt("[00:00] hi", isNotes: false).contains("## Action items"))

        let talk = RecordingContext(source: "video", isTalk: true)
        let prompt = Summarizer.finalPrompt("[00:00] hi", isNotes: false, context: talk)
        XCTAssertFalse(prompt.contains("## Action items"), "a video's summary has no invented tasks")
        XCTAssertFalse(prompt.contains("## Decisions"))
        XCTAssertTrue(prompt.contains("## TL;DR\nTwo or three sentences.\n\n## Key points"))

        v.origin = .audio
        XCTAssertFalse(RecordingContext.describing(v, title: "t").contains("captions"))
    }
}
