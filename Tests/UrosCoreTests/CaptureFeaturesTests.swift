import AVFoundation
import XCTest
@testable import UrosCore

final class CaptureFeaturesTests: XCTestCase {
    func testScratchpadAndAttendeesReachThePrompt() {
        let context = RecordingContext(notes: "Ship Friday", attendees: ["Sam", "sam", "A"])
        let prompt = Summarizer.finalPrompt("hello", isNotes: false, context: context)
        XCTAssertTrue(prompt.contains("Ship Friday"))
        XCTAssertTrue(prompt.contains("Sam"))
        XCTAssertFalse(prompt.contains("People invited to this meeting: Sam, sam"))
        XCTAssertTrue(RecordingContext().promptSection.isEmpty)
        let question = Summarizer.askPrompt(
            "What did we decide?",
            transcript: Transcript(text: "We ship Friday.", segments: [
                .init(start: 12, end: 14, text: "We ship Friday.", speaker: nil)
            ], audioDuration: 20, processingTime: 1),
            summary: "Ship Friday.", history: [], speakerNames: nil, limit: 4_000)
        XCTAssertTrue(question.contains("What did we decide?"))
        XCTAssertTrue(question.contains("[00:12]"))
    }

    func testVoiceMemoryRemembersAndDoesNotReuseAName() {
        let sam = VoiceMemory.normalize([Float](repeating: 1, count: 8))
        var other = [Float](repeating: 0, count: 8)
        other[0] = 1
        let alex = VoiceMemory.normalize(other)
        var profiles: [VoiceProfile] = []
        VoiceMemory.remember(name: "Sam", embedding: sam, in: &profiles)
        let names = VoiceMemory.assign(embeddings: [1: sam, 2: alex], profiles: profiles)
        XCTAssertEqual(names[1], "Sam")
        XCTAssertNil(names[2])
        VoiceMemory.remember(name: "Samantha", embedding: sam, in: &profiles)
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles[0].name, "Samantha")
        VoiceMemory.remember(name: "Sam", embedding: alex, in: &profiles)
        XCTAssertEqual(profiles.count, 2)
        VoiceMemory.forget(embedding: alex, in: &profiles)
        XCTAssertEqual(profiles.map(\.name), ["Samantha"])
    }

    func testCalendarSkipsAllDayAndPicksTheEventInProgress() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let standup = CalendarMatch.Event(
            title: "Standup", start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60),
            attendees: ["Sam"], allDay: false)
        let later = CalendarMatch.Event(
            title: "Later", start: now.addingTimeInterval(120), end: now.addingTimeInterval(180),
            attendees: [], allDay: false)
        let holiday = CalendarMatch.Event(
            title: "Holiday", start: now.addingTimeInterval(-1_000), end: now.addingTimeInterval(10_000),
            attendees: [], allDay: true)
        XCTAssertEqual(CalendarMatch.current(in: [later, holiday, standup], at: now)?.title, "Standup")
        let soon = CalendarMatch.Event(
            title: "Soon", start: now.addingTimeInterval(300), end: now.addingTimeInterval(600),
            attendees: [], allDay: false)
        XCTAssertEqual(CalendarMatch.current(in: [holiday, soon], at: now)?.title, "Soon")
        let past = CalendarMatch.Event(
            title: "Past", start: now.addingTimeInterval(-3_600), end: now.addingTimeInterval(-60),
            attendees: [], allDay: false)
        XCTAssertNil(CalendarMatch.current(in: [past, holiday], at: now))
    }

    func testMeetingOfferStaysQuietForAnOrdinaryBrowserTab() {
        XCTAssertEqual(MeetingApps.offer(bundleID: "us.zoom.xos", windowTitle: ""), "Zoom")
        XCTAssertEqual(MeetingApps.offer(bundleID: "com.apple.FaceTime", windowTitle: ""), "FaceTime")
        XCTAssertEqual(MeetingApps.offer(bundleID: "com.apple.Safari", windowTitle: "Meet - abc-defg-hij"), "a browser call")
        XCTAssertNil(MeetingApps.offer(bundleID: "com.apple.Safari", windowTitle: "Meet the team"))
        XCTAssertNil(MeetingApps.offer(bundleID: "com.apple.Safari", windowTitle: ""))
        XCTAssertNil(MeetingApps.offer(bundleID: "com.apple.finder", windowTitle: "Zoom Meeting"))
    }

    func testPCMRecordingFileCanBeReadBack() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let samples: [Float] = [0.25, -0.5, 0.75, 0]
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4))
        buffer.frameLength = 4
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for (i, sample) in samples.enumerated() { channel[i] = sample }
        try file.write(from: buffer)
        file.framePosition = file.length
        XCTAssertEqual(LibraryFiles.duration(of: url) ?? 0, 4 / 16_000, accuracy: 0.001)
    }

    func testCallAudioMixesWithTheMicrophone() {
        var mixer = SampleMixer(mixCallAudio: true)
        XCTAssertEqual(mixer.addMic([0.5, 0.5], at: 0), [])
        XCTAssertEqual(mixer.addCall([0.5, 0.5], at: 0), [0.5, 0.5])
        let held = [Float](repeating: 0.25, count: SampleMixer.holdSamples)
        var fresh = SampleMixer(mixCallAudio: true)
        XCTAssertEqual(fresh.addMic(held, at: 0), held)
        // A call buffer that belongs at the start is already behind the written audio, so it is not
        // pasted onto the end of the file.
        XCTAssertEqual(fresh.addCall([Float](repeating: 0.4, count: 4), at: 0), [])
        XCTAssertEqual(fresh.flush(), [])
        XCTAssertEqual(fresh.addCall([0.25, 0.25], at: SampleMixer.holdSamples), [])
        XCTAssertEqual(fresh.addMic([0.25, 0.25], at: SampleMixer.holdSamples), [0.25, 0.25])
        var micOnly = SampleMixer(mixCallAudio: false)
        XCTAssertEqual(micOnly.addMic([0.2]), [0.2])
    }

    func testSavedLibraryItemDecodesWithoutTheNewFields() throws {
        let json = #"{"id":"11111111-1111-1111-1111-111111111111","title":"A","titleIsAutomatic":true,"createdAt":0,"audioFileName":"a.caf","status":"queued","checkedActions":[]}"#
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.title, "A")
        XCTAssertNil(item.scratchpad)
        XCTAssertNil(item.attendees)
        XCTAssertNil(item.speakerEmbeddings)
        XCTAssertNil(item.questions)
    }
}
